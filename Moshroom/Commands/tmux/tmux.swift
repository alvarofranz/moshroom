////////////////////////////////////////////////////////////////////////////////
//
// M O S H R O O M
//
// Copyright (C) 2026 Moshroom
//
// This file is part of Moshroom.
//
// Moshroom is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Moshroom is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Moshroom. If not, see <http://www.gnu.org/licenses/>.
//
////////////////////////////////////////////////////////////////////////////////


// The `tmux <host>` child session: SSH + tmux control mode, park, wake, detach.
//
// A tmux tab is a plain terminal tab whose local shell runs this child, exactly like mosh: MCPSession
// dispatches `tmux` natively and keeps the child marker ("tmux" + TmuxParams) for as long as the tab is
// attached to its session. The session is the host's (`main` unless the host names another), shared by
// every tab on that host and by any other client the user has, each attached as its own client. Over
// one SSH exec channel it runs `tmux -u -C new-session -A -s <name>` (never -D: nobody else is
// detached) and
// renders the pane's %output itself, so the terminal receives an ordinary byte stream: output banks in
// the local scrollback and scrolls locally, keys go back as `send-keys -H` (exact bytes), and the
// session lives on the host whatever happens to the app.
//
// Its life, in the order things happen:
// - CONNECT: only a user-initiated login or a deliberate retry after a refusal
//   may ask for a password or host-key confirmation. Automatic attempts stay headless.
// - REFILL: tmux sends nothing about the past on attach, so each attach is followed by a resync
//   (TmuxResync): a full refill for an empty terminal, an overlap append for one that still shows
//   what it showed when the connection went away.
// - PARK: the app going to sleep (MCPSession.suspend) detaches the client cleanly and steps off the
//   network. MCPSession keeps the marker; waking runs a new child that re-attaches headless.
// - LOST: a dropped connection (heartbeat, network change, channel error) reconnects by itself with a
//   backoff, keys typed meanwhile are queued, and the refill catches the terminal up.
// - END: the session ending on the host (its last window exits) returns the tab to its local prompt.
//   Closing the tab only detaches: the session stays on the host for the next tab, or another client.

import Combine
import Dispatch
import Foundation
import Network
import SSH
import ios_system

@objc public class MoshroomTmux: Session {
  private let mcpSession: MCPSession

  private enum Outcome {
    case parked
    case killed
    /// The session is over (the shell exited, or it no longer exists): back to the local prompt.
    case ended(String?)
    /// The connection went away; worth reconnecting.
    case lost(String)
    /// The host turned the connection down for a reason a retry cannot fix (authentication, host key).
    case refused(String)
    /// tmux is missing or too old: connect with plain SSH instead.
    case fallback(String)
  }

  private enum ResyncKind: Int, Comparable {
    case overlap = 0, full, fullKeepingScreen

    static func < (a: ResyncKind, b: ResyncKind) -> Bool { a.rawValue < b.rawValue }
  }

  // MARK: Session-thread state

  private var runLoop: CFRunLoop!
  private var gateway: TmuxGateway?
  private var outcome: Outcome?
  private var version = TmuxVersion(3, 2)
  private var sessionExisted = false
  private var preamble: [String] = []
  private var attached = false
  private var everAttached = false
  /// The first resync after an attach is done: pane output reaches the terminal.
  // Only the session thread changes this flag. The composer checks it on the main queue.
  private var _live = false
  private var live: Bool {
    get { lock.withLock { _live } }
    set { lock.withLock { _live = newValue } }
  }

  @objc var moshroomReadyForInput: Bool {
    lock.withLock { _live && !killRequested && !parkRequested && !reconnectRequested }
  }
  private var resyncing = false
  private var pendingResync: ResyncKind?
  private var renderedPane: Int?
  /// Keys typed while nothing could take them, as they were written (never cut inside one).
  private var keyQueue: [[UInt8]] = []
  private var firstQueuedAt: TimeInterval?
  private var keyQueueBytes = 0
  /// While a composer paste is on its way (see moshroomPaste), keys that arrive meanwhile wait here and
  /// follow it, in order, once its Enter has gone out. nil = nothing in flight.
  private var heldAfterPaste: [[UInt8]]?
  /// The gap between a paste landing in the pane and its Enter: an agent reads an Enter that arrives on
  /// the heels of pasted text as part of it (Codex makes it a newline within ~120 ms).
  private static let enterGapAfterPaste: TimeInterval = 0.3
  private var modeTracker = TmuxModeTracker()
  private var titleFilter = TmuxTitleFilter()
  private var parking = false
  private var killing = false
  private var awaitingDevice = false
  private var sentSize: (Int, Int)?
  private var resizeDue: TimeInterval?
  private var foreignSize = false
  private var waitingForRetry = false
  private var recovery = TmuxRecovery()
  private var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private var splitNoted = false
  private var pendingCommandOnConnect: String?
  private var keyPump: DispatchInputStream?
  private var keyPumpCancellable: AnyCancellable?
  private var pathMonitor: NWPathMonitor?
  /// This child runs a typed `tmux <host>` (not a wake, not a relaunch) and has not painted yet.
  private var freshCommand = false
  /// Counts connections, so callbacks from one that is gone are recognised and ignored.
  private var connection = 0

  // MARK: Cross-thread state (under `lock`)

  private let lock = NSLock()
  private var isRunning = false
  private var killRequested = false
  private var parkRequested = false
  private var reconnectRequested = false
  private var repaintRequested = false
  private let parkAnswered = DispatchSemaphore(value: 0)

  /// The child detached because the app went to sleep: the session is still there, MCPSession keeps
  /// the marker and a later child re-attaches. Read once the child's thread has been joined.
  @objc private(set) var moshroomParked = false
  /// tmux cannot be used on the host (missing, too old): the command MCPSession runs instead.
  @objc private(set) var moshroomFallbackCommand: String?

  private var params: TmuxParams {
    // swiftlint:disable:next force_cast
    sessionParams as! TmuxParams
  }

  private static let historyLines = 1000
  private static let keyChunk = 300
  private static let keyQueueCap = 64 * 1024

  @objc init!(mcpSession: MCPSession, device: TermDevice!, andParams params: TmuxParams!) {
    self.mcpSession = mcpSession
    super.init(device: device, andParams: params)
  }

  // MARK: - Main

  @objc public override func main(_ argc: Int32, argv: Argv) -> Int32 {
    mcpSession.setActiveSession()
    runLoop = CFRunLoopGetCurrent()

    let p = params
    let resuming = !(p.sessionName ?? "").isEmpty
    if !resuming {
      let args = Array(argv.args(count: argc).dropFirst())
      guard args.count >= 1, let alias = args.first, !alias.hasPrefix("-"), !alias.isEmpty else {
        _say("usage: tmux <host> [project]")
        _say("Opens a tmux session on a saved host over SSH (the host's own, or one of its projects). It survives the app closing, and comes back with its history.")
        return -1
      }
      p.hostAlias = alias
      if args.count > 1 {
        // A project: its own session, created in its folder, with its own command.
        let words = Array(args.dropFirst())
        guard let project = MoshHosts.withHost(alias)?.moshroomProject(matching: words) else {
          let known = (MoshHosts.withHost(alias)?.moshroomProjects ?? []).map(\.session)
          _say("No project \u{201C}\(words.joined(separator: " "))\u{201D} on \(alias).")
          if !known.isEmpty { _say("Its projects: \(known.joined(separator: ", "))") }
          return -1
        }
        p.projectId = project.id
        p.sessionName = project.session
        pendingCommandOnConnect = Self._typeable(project.trimmedCommand)
      } else {
        // The host's session (main unless it names another); an alias that is not a saved host gets main.
        p.sessionName = MoshroomDevelopment.testSession ?? MoshHosts.withHost(alias)?.moshroomTmuxSession ?? MoshHosts.moshroomDefaultTmuxSession
        pendingCommandOnConnect = Self._typeable(MoshHosts.withHost(alias)?.commandOnConnect)
      }
      // The tab's archive must know about the session from now on: a relaunch after a crash finds it.
      mcpSession.moshroomCheckpointDidChange()
    }
    guard let host = p.hostAlias, !host.isEmpty else { return -1 }
    modeTracker = TmuxModeTracker(TmuxTrackedModes(bracketedPaste: p.bracketedPaste, mouseAnyMotion: p.mouseAnyMotion,
                                                   alternateScroll: p.alternateScroll))

    // Keeps the run loop alive between events and drives the heartbeat and the resize debounce.
    let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
      self?._tick()
    }
    RunLoop.current.add(timer, forMode: .default)
    let originalRawMode = device.rawMode
    _startKeyPump()
    _startPathMonitor()
    lock.lock()
    isRunning = true
    lock.unlock()
    defer {
      lock.lock()
      isRunning = false
      lock.unlock()
      timer.invalidate()
      _stopKeyPump()
      pathMonitor?.cancel()
      pathMonitor = nil
      _setReconnecting(false)
      device.rawMode = originalRawMode
      // Whoever is waiting for this child to park is answered whatever happened.
      parkAnswered.signal()
    }

    if !resuming {
      freshCommand = true
      _say("Connecting to \(host)...")
    }

    if resuming {
      // A tab coming back by itself (the app reopened, a parked session waking) keeps showing the
      // session as it was while it re-attaches, so nothing said it was not live yet; on a slow network
      // that read as a frozen terminal, and "Reconnecting" only ever appeared after a FAILED try. If
      // the re-attach has not answered within a second, say so now; attaching takes it away.
      _after(1.0) { [weak self] in
        guard let self, self.gateway != nil, self.outcome == nil, !self.live,
              !self._killRequested, !self._parkWanted, !self.device.readingLine else { return }
        self._setReconnecting(true)
      }
    }

    var interactive = !resuming
    var raced = false
    while true {
      if _killRequested {
        return 0
      }
      if _parkWanted || mcpSession.moshroomSuspended {
        _park()
        return 0
      }

      let result = _connectOnce(host: host, interactive: interactive)
      interactive = false

      if !everAttached && !resuming {
        switch result {
        case .lost(let message) where message.contains("duplicate session") && !raced:
          // Another tab created the same session a moment earlier: it exists now, attach to it.
          raced = true
          continue
        case .refused(let message), .lost(let message):
          // The user's own connect did not work: say why and give the prompt back.
          _say("Connection failed - \(message)")
          return -1
        default:
          break
        }
      }

      switch result {
      case .parked:
        _park()
        return 0
      case .killed:
        return 0
      case .ended(let message):
        _setReconnecting(false)
        if let message { _say(message) }
        return 0
      case .fallback(let message):
        // A restored tab must never open a different shell or run a startup command.
        guard !resuming && !everAttached else {
          _say("Can’t restore the session. Check that tmux 3 or later is available on \(host).")
          return -1
        }
        // Said once per host: from then on the host simply gets plain SSH, quietly.
        if !Self._fallbackNoted(host) {
          Self._noteFallback(host, true)
          _say("\u{1b}[2m\(message)\u{1b}[0m")
        }
        // A project still opens in its folder, with its command, typed once the shell is up.
        if let project = _project(host: host) {
          MoshroomProjectHandoff.set(MoshProjectShell.typedStart(project), for: device)
        }
        moshroomFallbackCommand = "ssh \(host)"
        return 0
      case .refused(let message):
        _setReconnecting(false)
        _dropQueuedKeys()
        _say("\u{1b}[2mCouldn't reconnect to \(host): \(message)\u{1b}[0m")
        _say("\u{1b}[2mTap the tab name to try again.\u{1b}[0m")
        // Ctrl-C/D must still reach the retry loop after a failed prompt.
        device.rawMode = true
        recovery.refused()
        guard _waitForRetry() else { return 0 }
        // Only an explicit retry of a refusal may show an authentication prompt.
        interactive = true
      case .lost:
        _setReconnecting(true)
        if _skipBackoff {
          _skipBackoff = false
          continue
        }
        recovery.lost(now: uptime)
        MoshLog.log("tmux", "connection lost, retry scheduled")
        while recovery.waiting(now: uptime) {
          if _killRequested || _parkWanted || mcpSession.moshroomSuspended || _takeReconnectRequest() { break }
          CFRunLoopRunInMode(.defaultMode, 0.25, false)
        }
      }
    }
  }

  /// The host's "Command on connect" (or a project's command), unless it starts a session manager of
  /// its own. Such a command is there for mosh (`tmux new -A -s main` and friends): typed inside this
  /// tmux session it would nest, or grab and detach a session the user keeps for other clients.
  private static func _typeable(_ raw: String?) -> String? {
    if MoshroomDevelopment.enabled("no-on-connect") { return nil }
    guard let command = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else { return nil }
    let first = command.split(whereSeparator: { " \t;&|".contains($0) }).first.map(String.init) ?? ""
    let program = (first as NSString).lastPathComponent
    if ["tmux", "screen", "byobu", "zellij", "abduco", "dtach"].contains(program) {
      return nil
    }
    return command
  }

  /// The project this tab's session belongs to, read fresh from the saved host (nil for the host's
  /// own session, or a project deleted since).
  private func _project(host: String) -> MoshProject? {
    guard let id = params.projectId, !id.isEmpty else { return nil }
    return MoshHosts.withHost(host)?.moshroomProject(id: id)
  }

  // MARK: - One connection

  private func _connectOnce(host: String, interactive: Bool) -> Outcome {
    outcome = nil
    attached = false
    live = false
    resyncing = false
    pendingResync = nil
    preamble = []
    sessionExisted = false
    sentSize = nil
    parking = false
    awaitingDevice = false
    recovery.begin(interactive: interactive, now: uptime)
    // A connection that went away inside a title sequence must not swallow the next one's output.
    titleFilter = TmuxTitleFilter()

    let target: (hostName: String, host: MoshSSHHost, config: SSHClientConfig)
    do {
      // Only the user's own connect may ask anything (a password, an unknown host key).
      target = try MoshroomSSH.resolveTarget(hostAlias: host, device: interactive ? device : nil)
    } catch {
      return .refused(Self._describe(error))
    }

    let p = params
    let name = p.sessionName ?? ""
    // A project's session is created in its folder, and only there: a folder that is gone stops the
    // connect with a reason (an existing session is attached wherever it stands).
    let project = _project(host: host)
    let folderCheck = project.map { MoshProjectShell.folderCheck($0.folder) + "; " } ?? ""
    let createIn = project.map { " -c " + MoshProjectShell.folderWord($0.folder) } ?? ""
    // Attach only to the session this tab created (an exact name, never a prefix match); before it
    // exists the same name creates it.
    let exactName = MoshProjectShell.quote("=" + name)
    // A restored archive can predate the first successful attach. Never
    // create a replacement session just because this tab was foregrounded.
    let restoreOnly = p.everAttached || !freshCommand
    let tmuxCommand = restoreOnly ? "attach-session -t \(exactName)" : "new-session -A -s \(MoshProjectShell.quote(name))\(createIn)"
    let checkWhenCreating = restoreOnly ? "" : folderCheck
    MoshLog.log("tmux", "\(restoreOnly ? "re-attaching to" : "attaching to or creating") session \(name) on \(host)")
    var tmuxProbe = "tmux"
    // Debug builds only (this target's Swift Debug condition is MOSHROOM_PUBLISHING_OPTION_DEVELOPER).
    #if DEBUG || MOSHROOM_PUBLISHING_OPTION_DEVELOPER
    // Test hook: a program name in <Application Support>/Moshroom/debug-tmux-program makes the
    // preflight look for that program instead, which is how "tmux is missing" is tested without
    // uninstalling it anywhere. Read fresh on every connect.
    if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
       let text = try? String(contentsOf: support.appendingPathComponent("Moshroom/debug-tmux-program"), encoding: .utf8) {
      let program = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if !program.isEmpty, program.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
        tmuxProbe = program
      }
    }
    #endif
    // The plain SSH fallback goes into the folder too, so a missing one is said before falling back.
    let script = [
      "command -v \(tmuxProbe) >/dev/null 2>&1 || PATH=\"$PATH:/usr/local/bin:/opt/homebrew/bin:/snap/bin\"",
      "command -v \(tmuxProbe) >/dev/null 2>&1 || { \(folderCheck)echo MOSHROOM_TMUX_MISSING; exit 127; }",
      "v=\"$(tmux -V 2>/dev/null)\"",
      "echo \"MOSHROOM_TMUX_VERSION $v\"",
      "case \"$v\" in \"tmux 0.\"*|\"tmux 1.\"*|\"tmux 2.\"*) \(folderCheck)echo MOSHROOM_TMUX_OLD; exit 126;; esac",
      "if tmux has-session -t \(exactName) 2>/dev/null; then echo MOSHROOM_TMUX_EXISTS; else \(checkWhenCreating):; fi",
      "exec tmux -u -C \(tmuxCommand) 2>&1",
    ].joined(separator: "; ")
    let command = "exec sh -c " + MoshProjectShell.quote(script)

    let gw = TmuxGateway()
    gateway = gw
    connection += 1
    let thisConnection = connection
    gw.onEvent = { [weak self] event in
      guard let self, self.connection == thisConnection else { return }
      self._handle(event)
    }
    gw.onClosed = { [weak self] error in
      // A previous connection's late goodbye must not end this one.
      guard let self, self.connection == thisConnection else { return }
      self._closed(error)
    }
    gw.connect(hostName: target.hostName,
               config: target.config,
               command: command,
               proxy: { [weak self] command, sockIn, sockOut in
                 self?.mcpSession.setActiveSession()
                 MoshroomSSH.executeProxyCommand(command: command, sockIn: sockIn, sockOut: sockOut)
               },
               attached: { [weak self] reply in
                 self?._attached(reply)
               })

    // A park or a kill asked while nothing was running yet is picked up by the first tick.
    while outcome == nil {
      CFRunLoopRunInMode(.defaultMode, 0.5, false)
    }
    live = false
    gateway = nil
    gw.close()
    // Let the gateway release its SSH objects before anything else starts.
    CFRunLoopRunInMode(.defaultMode, 0, true)
    attached = false
    return outcome ?? .lost("closed")
  }

  private func _finish(_ result: Outcome) {
    if outcome == nil {
      outcome = result
    }
  }

  private func _attached(_ reply: TmuxReply) {
    if reply.skipped {
      // The connection went away before tmux answered (see _closed).
      return
    }
    if reply.isError {
      _finish(_classifyEarlyFailure(reply.text))
      return
    }
    attached = true
    recovery.attached(now: uptime)
    let firstAttach = !everAttached
    everAttached = true
    let p = params
    let wasEverAttached = p.everAttached
    p.everAttached = true
    p.version = "\(version.major).\(version.minor)"
    if !wasEverAttached {
      mcpSession.moshroomCheckpointDidChange()
    }
    // From here every key goes to tmux.
    device.rawMode = true
    // A brand-new session gets the host's "Command on connect" once it is painted; an existing one
    // (a re-attach) never does.
    if !(firstAttach && !wasEverAttached && !sessionExisted) {
      pendingCommandOnConnect = nil
    }
    awaitingDevice = true
    _proceedWhenDeviceReady()
  }

  // The terminal's size is what the pane is set to, so nothing is asked of tmux until the page knows
  // its size (a relaunched tab connects while its page is still loading).
  private func _proceedWhenDeviceReady() {
    guard awaitingDevice, attached, outcome == nil else { return }
    guard device.cols > 0 && device.rows > 0 && device.isReady else { return }
    awaitingDevice = false
    if _takeRepaintRequest() {
      params.viewHoldsSession = false
    }
    let kind: ResyncKind
    if params.viewHoldsSession {
      // The terminal still shows the session as it was: only what it missed.
      kind = .overlap
    } else if freshCommand {
      // A fresh connect keeps the local transcript (pushed up into the scrollback).
      kind = .fullKeepingScreen
    } else {
      // A rebuilt or relaunched page has nothing to keep.
      kind = .full
    }
    _sendSize(force: true) { [weak self] in
      guard let self else { return }
      if self.version.hasFlowControl {
        // tmux discards a pane's queued output (and says %pause) rather than let it pile up for more
        // than this many seconds; the resync after %continue repaints what was dropped.
        self.gateway?.send("refresh-client -f pause-after=10")
      }
      self._resync(kind)
    }
  }

  private func _classifyEarlyFailure(_ text: String) -> Outcome {
    let lower = text.lowercased()
    if lower.contains("can't find session") || lower.contains("no server running") || lower.contains("no sessions") {
      let host = params.hostAlias ?? "the host"
      return .ended("\u{1b}[2mThe tmux session on \(host) has ended.\u{1b}[0m")
    }
    return .lost(text.isEmpty ? "tmux did not start" : text)
  }

  private func _closed(_ error: Error?) {
    guard outcome == nil else { return }
    if parking {
      _finish(.parked)
      return
    }
    if killing {
      _finish(.killed)
      return
    }
    if !attached {
      if let error, Self._isDefinitive(error) {
        _finish(.refused(Self._describe(error)))
        return
      }
      let text = preamble.joined(separator: "\n")
      if !text.isEmpty {
        _finish(_classifyEarlyFailure(text))
        return
      }
      _finish(.lost(error.map(Self._describe) ?? "The connection closed before tmux started."))
      return
    }
    _finish(.lost(error.map(Self._describe) ?? "The connection closed."))
  }

  // MARK: - Events

  private func _handle(_ event: TmuxEvent) {
    switch event {
    case .output(let pane, let bytes):
      guard live, !resyncing, pane == renderedPane else { return }
      let bytes = titleFilter.filter(bytes)
      let before = modeTracker.modes
      modeTracker.scan(bytes)
      if modeTracker.modes != before {
        params.bracketedPaste = modeTracker.modes.bracketedPaste
        params.mouseAnyMotion = modeTracker.modes.mouseAnyMotion
        params.alternateScroll = modeTracker.modes.alternateScroll
      }
      _write(bytes)
    case .pause(let pane):
      // tmux dropped this pane's output that was waiting too long (a slow link): let it flow again
      // and paint what was dropped.
      gateway?.send("refresh-client -A '%\(pane):continue'")
      if pane == renderedPane {
        _resync(.overlap)
      }
    case .exit(let reason):
      if parking {
        _finish(.parked)
      } else if killing {
        _finish(.killed)
      } else if let reason, reason.contains("too far behind") {
        _finish(.lost(reason))
      } else {
        // Unasked: the session is over (its last window closed) or someone else detached this client.
        _finish(.ended(nil))
      }
    case .layoutChange(_, let width, let height):
      if let sent = sentSize, width > 0, height > 0, (width, height) != sent {
        // Another client holds the window at its own size: claim it back on the next key.
        foreignSize = true
      } else {
        foreignSize = false
      }
    case .windowPaneChanged, .sessionWindowChanged:
      if live {
        _resync(.fullKeepingScreen)
      }
    case .sessionChanged(_, let name):
      if attached, let ours = params.sessionName, name != ours {
        // This client was moved to another session: it is not this tab's any more.
        gateway?.send("detach-client")
        _finish(.ended("\u{1b}[2mDetached: the client was switched to another tmux session.\u{1b}[0m"))
      }
    case .text(let line):
      _preambleLine(line)
    case .reply, .resume, .windowAdd, .windowClose, .paneModeChanged, .notification:
      break
    }
  }

  private func _preambleLine(_ line: String) {
    if line.hasPrefix("MOSHROOM_TMUX_VERSION") {
      let text = String(line.dropFirst("MOSHROOM_TMUX_VERSION".count))
      if let v = TmuxVersion(text) {
        version = v
      }
      // tmux is there now: if it ever was missing, the next time it is, say so again.
      if let host = params.hostAlias, Self._fallbackNoted(host) {
        Self._noteFallback(host, false)
      }
      return
    }
    let host = params.hostAlias ?? "the host"
    if line.hasPrefix(MoshProjectShell.noFolderMarker) {
      let home = String(line.dropFirst(MoshProjectShell.noFolderMarker.count))
      let folder = _project(host: host)?.folder ?? "?"
      _finish(.ended(MoshProjectShell.noFolderMessage(folder, host: host, home: home)))
      return
    }
    switch line {
    case "MOSHROOM_TMUX_MISSING":
      _finish(.fallback("tmux isn't installed on \(host), connected with plain SSH. Install tmux for sessions that survive."))
    case "MOSHROOM_TMUX_OLD":
      _finish(.fallback("tmux on \(host) is too old (3.0 or newer is needed), connected with plain SSH."))
    case "MOSHROOM_TMUX_EXISTS":
      sessionExisted = true
    default:
      if !attached && !line.isEmpty {
        preamble.append(line)
      }
    }
  }

  // MARK: - Resync

  private func _resync(_ kind: ResyncKind) {
    guard gateway != nil, attached, outcome == nil else { return }
    if resyncing {
      pendingResync = max(pendingResync ?? kind, kind)
      return
    }
    resyncing = true
    if kind == .overlap {
      let generation = connection
      _readLocalTail { [weak self] tail in
        guard let self, self.connection == generation else { return }
        self._sendFence(kind, tail: tail)
      }
    } else {
      _sendFence(kind, tail: nil)
    }
  }

  private func _sendFence(_ kind: ResyncKind, tail: TmuxLocalTail?) {
    guard let gw = gateway, attached, outcome == nil else {
      resyncing = false
      return
    }
    // No usable tail (the page could not say): only a full refill can be trusted.
    let overlap = kind == .overlap && tail != nil
    let commands = TmuxResync.fence(historyLines: Self.historyLines, overlap: overlap, version: version)
    var replies: [TmuxReply] = []
    gw.send(commands.map { command in
      (command, { [weak self] reply in
        replies.append(reply)
        if replies.count == commands.count {
          self?._applyFence(replies, kind: kind, overlapFence: overlap, tail: tail)
        }
      })
    })
  }

  private func _applyFence(_ replies: [TmuxReply], kind: ResyncKind, overlapFence: Bool, tail: TmuxLocalTail?) {
    defer {
      resyncing = false
      if outcome == nil, let next = pendingResync {
        pendingResync = nil
        _resync(next)
      }
    }
    // A closing gateway drains skipped replies before it reports its close
    // reason. Let the close callback distinguish a park from a failure.
    guard outcome == nil, gateway?.isClosed == false else { return }
    guard let snap = TmuxResync.snapshot(from: replies, overlap: overlapFence) else {
      // A refused command skips the rest of the line even on a healthy channel.
      // Retry an overlap with the simpler full capture. A failed full capture
      // must not unlock input on a stale screen or leave the loader up forever.
      if overlapFence {
        pendingResync = .full
      } else {
        _finish(.lost("Could not read the tmux screen."))
      }
      return
    }

    let p = params
    let rows = device.rows > 0 ? device.rows : snap.state.height
    // The snapshot is authoritative when tmux exposes the flag. Do not carry a previous TUI's
    // mouse mode into later reconnects after it turned that mode off while we were away.
    modeTracker.restoreSnapshot(mouseAny: snap.state.mouseAny, pendingEscape: snap.pendingEscape)
    let modes = modeTracker.modes
    p.mouseAnyMotion = modes.mouseAnyMotion
    MoshLog.log("tmux", "resync: kind=\(kind.rawValue) alternate=\(snap.state.alternateOn) history=\(snap.state.historySize) mouse=\(snap.state.mouseStandard || snap.state.mouseButton || (snap.state.mouseAny ?? modes.mouseAnyMotion))")
    let bytes: [UInt8]
    switch kind {
    case .full:
      bytes = TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: nil)
    case .fullKeepingScreen:
      bytes = TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: "")
    case .overlap:
      bytes = _overlapBytes(snap, tail: overlapFence ? tail : nil, rows: rows, modes: modes)
    }
    freshCommand = false
    // The refill starts the stream over: a title sequence cut short before it is not continued after.
    titleFilter = TmuxTitleFilter()
    _write(bytes)

    if renderedPane != snap.state.paneId, let old = renderedPane, version.hasFlowControl {
      // A pane we no longer show stops sending.
      gateway?.send("refresh-client -A '%\(old):off'")
      gateway?.send("refresh-client -A '%\(snap.state.paneId):on'")
    }
    renderedPane = snap.state.paneId
    if p.sessionCreated != nil && (p.sessionCreated != snap.state.sessionCreated || p.paneId != snap.state.paneId) {
      _dropQueuedKeys()
    }
    let changed = p.sessionCreated != snap.state.sessionCreated || p.lastCols != snap.state.width || p.paneId != snap.state.paneId
    p.sessionCreated = snap.state.sessionCreated
    p.paneId = snap.state.paneId
    p.lastCols = snap.state.width
    p.lastHistorySize = snap.state.historySize
    p.viewHoldsSession = true
    if changed {
      mcpSession.moshroomCheckpointDidChange()
    }
    if snap.state.inMode {
      // Another attached client may be reading history. Leave its mode alone.
      _dropQueuedKeys()
      pendingCommandOnConnect = nil
    }
    if snap.state.windowPanes > 1 {
      _quietOtherPanes(active: snap.state.paneId)
    }
    let wasLive = live
    live = true
    recovery.painted(now: uptime)
    _setReconnecting(false)
    _flushKeys()
    if !wasLive, let onConnect = pendingCommandOnConnect, !onConnect.isEmpty {
      pendingCommandOnConnect = nil
      _sendKeys(Array((onConnect + "\r").utf8))
    }
    pendingCommandOnConnect = nil
  }

  private func _overlapBytes(_ snap: TmuxSnapshot, tail: TmuxLocalTail?, rows: Int, modes: TmuxTrackedModes) -> [UInt8] {
    let p = params
    if let created = p.sessionCreated, !created.isEmpty, created != snap.state.sessionCreated {
      return TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: "\u{2500}\u{2500} new session \u{2500}\u{2500}")
    }
    let reconnected = "\u{2500}\u{2500} reconnected \u{2500}\u{2500}"
    guard let tail else {
      return TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: reconnected)
    }
    if !tail.primary {
      // The terminal is on its alternate screen: a full-screen program, which banks no history.
      if snap.state.alternateOn {
        return TmuxResync.alternateRepaint(snap, rows: rows, modes: modes)
      }
      return TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: reconnected)
    }
    if p.lastCols > 0, p.lastCols != snap.state.width {
      // tmux reflowed its history to another width: lines no longer compare.
      return TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: reconnected)
    }
    if snap.history.isEmpty {
      // Nothing has scrolled off on the host: the screen is all there is to paint.
      return TmuxResync.overlapAppend(snap, newFrom: 0, rows: rows, modes: modes)
    }
    if let start = TmuxResync.newHistoryStart(localTail: tail.lines, remotePlain: snap.plainHistory ?? []) {
      return TmuxResync.overlapAppend(snap, newFrom: start, rows: rows, modes: modes)
    }
    if p.lastHistorySize == 0 {
      // The host had no history at the last paint, so this terminal's scrollback holds only what came
      // before the session (the connect line): everything the host banked since is new here.
      return TmuxResync.overlapAppend(snap, newFrom: 0, rows: rows, modes: modes)
    }
    return TmuxResync.fullRefill(snap, rows: rows, modes: modes, marker: reconnected)
  }

  private func _quietOtherPanes(active: Int) {
    guard let gw = gateway else { return }
    gw.send("list-panes -F '#{pane_id}'") { [weak self] reply in
      guard let self, !reply.isError else { return }
      let others = reply.text.split(separator: "\n").compactMap { TmuxControlParser._paneNumber(String($0)) }.filter { $0 != active }
      if self.version.hasFlowControl {
        for pane in others {
          self.gateway?.send("refresh-client -A '%\(pane):off'")
        }
      }
      if !self.splitNoted && !others.isEmpty {
        self.splitNoted = true
        MoshLog.log("tmux", "window has \(others.count + 1) panes, showing the active one")
      }
    }
  }

  /// The last lines the terminal banked in its scrollback, read from the page (term.js). Nil when the
  /// page cannot say (not ready, an older page without the reader).
  private func _readLocalTail(_ done: @escaping (TmuxLocalTail?) -> Void) {
    let loop = runLoop!
    // What this child already wrote is on its way to the page before the page is asked.
    if let out = stream.out {
      fflush(out)
    }
    // Answered once: by the page, or by the timeout (a page whose renderer died never answers).
    var answered = false
    let finish: (TmuxLocalTail?) -> Void = { tail in
      guard !answered else { return }
      answered = true
      done(tail)
    }
    // Longer than the page's own 2 s wait for its output to drain.
    _after(3.0) {
      finish(nil)
    }
    let deliver: (TmuxLocalTail?) -> Void = { tail in
      CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
        finish(tail)
      }
      CFRunLoopWakeUp(loop)
    }
    let device = self.device
    DispatchQueue.main.async {
      guard let view = device?.view, view.isReady else {
        deliver(nil)
        return
      }
      // Behind the output pipeline: a tail read while earlier output is still on its way would match
      // too early and the overlap append would repeat lines.
      view.moshroomEvaluate(afterPendingOutput: "term_moshroomScrollbackTail(8)") { result in
        guard let json = result as? String,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let primary = object["primary"] as? Bool,
              let lines = object["lines"] as? [String] else {
          deliver(nil)
          return
        }
        deliver(TmuxLocalTail(primary: primary, lines: lines))
      }
    }
  }

  // MARK: - Size

  private func _sendSize(force: Bool, then: (() -> Void)? = nil) {
    guard let gw = gateway, attached else {
      then?()
      return
    }
    let cols = device.cols > 0 ? device.cols : 80
    let rows = device.rows > 0 ? device.rows : 24
    if !force, let sent = sentSize, sent == (cols, rows), !foreignSize {
      then?()
      return
    }
    let reclaim = foreignSize
    sentSize = (cols, rows)
    foreignSize = false
    if reclaim, let name = params.sessionName, !name.isEmpty {
      // tmux sizes a shared window for its LATEST client (window-size latest, the default), and once
      // another device has attached, neither refresh-client -C nor send-keys from this one makes it
      // latest again: the window stays at the other device's size (measured on tmux 3.2a with two
      // control clients). Switching this client to its own session does, without changing window.
      gw.send("switch-client -t \(MoshProjectShell.quote("=" + name))")
    }
    // WIDTH,HEIGHT: accepted by every tmux this connects to (measured on 3.0a and 3.4).
    gw.send("refresh-client -C \(cols),\(rows)") { reply in
      if reply.isError {
        MoshLog.log("tmux", "refresh-client -C refused: \(reply.text)")
      }
      then?()
    }
  }

  // MARK: - Keys

  private func _startKeyPump() {
    guard let input = stream.in else { return }
    let fd = dup(fileno(input))
    guard fd >= 0 else { return }
    let pump = DispatchInputStream(stream: fd, closesDescriptor: true)
    keyPump = pump
    let loop = runLoop!
    keyPumpCancellable = pump.writeTo(TmuxKeysWriter { [weak self] bytes in
      CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
        self?._keys(bytes)
      }
      CFRunLoopWakeUp(loop)
    })
    .sink(receiveCompletion: { _ in }, receiveValue: { _ in })
  }

  private func _stopKeyPump() {
    keyPumpCancellable = nil
    keyPump?.close()
    keyPump = nil
  }

  private func _keys(_ bytes: [UInt8]) {
    if waitingForRetry {
      // Never use a stray key or terminal reply to start another login.
      if bytes.contains(0x03) || bytes.contains(0x04) {
        _giveUp = true
      }
      return
    }
    guard live, !resyncing, gateway != nil, outcome == nil else {
      _queueKeys(bytes)
      return
    }
    _sendKeys(bytes)
  }

  private var _giveUp = false

  // Whole writes only, oldest dropped first: a key's escape sequence is never cut in half.
  private func _queueKeys(_ bytes: [UInt8]) {
    guard !bytes.isEmpty else { return }
    if keyQueue.isEmpty { firstQueuedAt = uptime }
    keyQueue.append(bytes)
    keyQueueBytes += bytes.count
    while keyQueueBytes > Self.keyQueueCap, !keyQueue.isEmpty {
      keyQueueBytes -= keyQueue.removeFirst().count
    }
  }

  /// Keys typed before the connection was given up on belong to a moment that is gone: a retry
  /// minutes later must not type them into whatever the pane shows by then.
  private func _dropQueuedKeys() {
    keyQueue = []
    keyQueueBytes = 0
    firstQueuedAt = nil
  }

  private func _flushKeys() {
    guard !keyQueue.isEmpty else { return }
    guard let firstQueuedAt, uptime - firstQueuedAt <= 15 else { return _dropQueuedKeys() }
    let queued = keyQueue
    _dropQueuedKeys()
    for bytes in queued { _sendKeys(bytes) }
  }

  private func _sendKeys(_ bytes: [UInt8]) {
    guard let gw = gateway, !gw.isClosed, let pane = renderedPane, !bytes.isEmpty else {
      _queueKeys(bytes)
      return
    }
    // Behind a composer paste still on its way: wait for it and its Enter.
    if heldAfterPaste != nil {
      heldAfterPaste?.append(bytes)
      return
    }
    // Take the window size back only for a PERSON typing here. The terminal answers queries by itself
    // (Codex asks for the cursor position on every redraw, focus reports, device attributes), and those
    // bytes come through here too: with two devices on one session, each redraw made the other device
    // answer, claim the size, resize the window and trigger the next redraw, a loop that flickered
    // both screens between their two widths.
    if foreignSize, CFAbsoluteTimeGetCurrent() - device.moshroomLastUserInputAt < 2 {
      _sendSize(force: true)
    }
    _writeKeys(bytes, gateway: gw, pane: pane)
  }

  /// One literal byte per argument: tmux writes exactly these bytes to the pane (UTF-8, mouse reports
  /// and paste markers included), with no key-name lookup in between.
  private func _writeKeys(_ bytes: [UInt8], gateway gw: TmuxGateway, pane: Int, then: ((TmuxReply) -> Void)? = nil) {
    var i = 0
    while i < bytes.count {
      let end = min(i + Self.keyChunk, bytes.count)
      var command = "send-keys -t %\(pane) -H"
      command.reserveCapacity(24 + (end - i) * 3)
      for b in bytes[i..<end] {
        command += b < 16 ? " 0" + String(b, radix: 16) : " " + String(b, radix: 16)
      }
      gw.send(command, end == bytes.count ? then : nil)
      i = end
    }
  }

  // MARK: - Composer paste

  /// The composer's own way into the pane (TermDevice -> TermController -> MCPSession), instead of the
  /// keystroke pipe: through tmux's paste (`set-buffer` + `paste-buffer -p`), then its Enter.
  ///
  /// Why: a tab that attached to an agent already running cannot know whether the agent turned
  /// bracketed paste on (tmux has no format for it), so a composer send typed as keys reached it as a
  /// burst of keystrokes; Codex folds such a burst into "[Pasted Content …]" chunks and holds the tail
  /// until the next key, and that key was our Enter, spent releasing the tail: long texts sat unsent.
  /// tmux knows the pane's real mode and brackets the text when the program asked for it. The Enter
  /// leaves once tmux has run the paste plus `enterGapAfterPaste`, and keys that arrive meanwhile wait
  /// behind it. `completion` runs on the main queue once all of that is out (or given up).
  /// Returns false when this session cannot take it (not running): the caller sends it the old way.
  @objc func moshroomPaste(_ text: String, submit: Bool, completion: @escaping () -> Void) -> Bool {
    // Local authentication prompts own pastes while they are reading a line.
    guard let loop = runLoop, !device.readingLine else { return false }
    lock.lock()
    let running = isRunning && !killRequested
    lock.unlock()
    guard running else { return false }
    let bytes = Array(text.utf8).filter { $0 != 0 }
    CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
      guard let self else { return DispatchQueue.main.async(execute: completion) }
      self._composerPaste(bytes, submit: submit, completion: completion)
    }
    CFRunLoopWakeUp(loop)
    return true
  }

  private func _composerPaste(_ text: [UInt8], submit: Bool, completion: @escaping () -> Void) {
    let done = { DispatchQueue.main.async(execute: completion) }
    guard !waitingForRetry else { return done() }
    if heldAfterPaste != nil, live, outcome == nil {
      // Another paste is still on its way (the terminal stops waiting for one after 5 s): this one
      // goes after it, never around it.
      _after(0.2) { [weak self] in
        guard let self else { return done() }
        self._composerPaste(text, submit: submit, completion: completion)
      }
      return
    }
    guard live, !resyncing, outcome == nil, heldAfterPaste == nil,
          let gw = gateway, !gw.isClosed, let pane = renderedPane, !text.isEmpty else {
      // Not attached right now (or nothing to paste): typed when it is back, as a terminal would.
      let typed = text.map { $0 == 0x0A ? 0x0D : $0 }
      _queueKeys(typed)
      if submit { _queueKeys([0x0D]) }
      return done()
    }
    heldAfterPaste = []
    let buffer = "moshroom-" + UUID().uuidString.prefix(13).lowercased()
    // ~2 KB per set-buffer, cut only between UTF-8 characters, ALL on one line with the paste: tmux
    // skips the rest of a line after a failing command, so a partial buffer can never be pasted.
    var steps: [String] = []
    var start = 0
    while start < text.count {
      var end = min(start + 2048, text.count)
      while end < text.count, end > start, text[end] & 0xC0 == 0x80 { end -= 1 }
      if end == start { end = min(start + 2048, text.count) }
      let quoted = Self.tmuxQuoted(text[start..<end])
      steps.append(start == 0 ? "set-buffer -b \(buffer) -- \(quoted)" : "set-buffer -a -b \(buffer) -- \(quoted)")
      start = end
    }
    // -p: bracketed when the program asked for it. No -r: line feeds become carriage returns, the
    // Enter a terminal sends for a new line, exactly what a paste typed as keys did.
    steps.append("paste-buffer -p -d -b \(buffer) -t %\(pane)")
    var refused = false
    var commands: [(String, TmuxGateway.Completion?)] = steps.dropLast().map { step in
      (step, { reply in if reply.isError && !reply.skipped { refused = true } })
    }
    commands.append((steps.last!, { [weak self] reply in
      guard let self else { return done() }
      if !reply.isError {
        self._afterPaste(submit: submit, gateway: gw, pane: pane, done: done)
      } else if refused || !reply.skipped {
        // tmux said no (not the connection): type it instead, as before, so the text is never lost.
        MoshLog.log("tmux", "paste-buffer refused (\(reply.text)): sending the text as keys")
        gw.send("delete-buffer -b \(buffer)")
        let typed = text.map { $0 == 0x0A ? 0x0D : $0 }
        self._writeKeys(typed, gateway: gw, pane: pane) { [weak self] _ in
          self?._afterPaste(submit: submit, gateway: gw, pane: pane, done: done)
        }
      } else {
        // The connection went away under it: whether tmux ran the paste is unknown, so neither type it
        // again (it could land twice) nor send its Enter (it could submit something else).
        MoshLog.log("tmux", "connection lost during a composer paste: its Enter is not sent")
        self._releaseHeld(sendEnter: false)
        done()
      }
    }))
    gw.send(commands)
  }

  /// The paste is in: its Enter after the gap, then whatever waited behind it.
  private func _afterPaste(submit: Bool, gateway gw: TmuxGateway, pane: Int, done: @escaping () -> Void) {
    guard submit else {
      _releaseHeld(sendEnter: false)
      return done()
    }
    _after(Self.enterGapAfterPaste) { [weak self] in
      guard let self else { return done() }
      self._releaseHeld(sendEnter: true)
      done()
    }
  }

  private func _releaseHeld(sendEnter: Bool) {
    let held = heldAfterPaste ?? []
    heldAfterPaste = nil
    let writes = (sendEnter ? [[UInt8(0x0D)]] : []) + held
    if live, !resyncing, outcome == nil, let gw = gateway, !gw.isClosed, let pane = renderedPane {
      for bytes in writes { _writeKeys(bytes, gateway: gw, pane: pane) }
    } else {
      // Not attached: ahead of anything queued since, in their order.
      if keyQueue.isEmpty, !writes.isEmpty { firstQueuedAt = uptime }
      keyQueue.insert(contentsOf: writes, at: 0)
      keyQueueBytes += writes.reduce(0) { $0 + $1.count }
    }
  }

  /// Bytes as a tmux double-quoted string: quotes, backslash, $ and control bytes escaped, UTF-8 as is
  /// (the caller cuts between characters). Round trip verified byte for byte on tmux 3.4.
  static func tmuxQuoted(_ bytes: ArraySlice<UInt8>) -> String {
    var out: [UInt8] = [0x22]
    out.reserveCapacity(bytes.count + 16)
    for b in bytes {
      switch b {
      case 0x5C: out += [0x5C, 0x5C]
      case 0x22: out += [0x5C, 0x22]
      case 0x24: out += [0x5C, 0x24]
      case 0x0A: out += Array("\\n".utf8)
      case 0x0D: out += Array("\\r".utf8)
      case 0x09: out += Array("\\t".utf8)
      case 0x1B: out += Array("\\e".utf8)
      case 0x00: break
      case 0x01..<0x20, 0x7F: out += Array(String(format: "\\%03o", b).utf8)
      default: out.append(b)
      }
    }
    out.append(0x22)
    return String(decoding: out, as: UTF8.self)
  }

  // MARK: - Heartbeat, network

  private func _tick() {
    let now = uptime
    if let firstQueuedAt, now - firstQueuedAt > 15 { _dropQueuedKeys() }
    if _killRequested && !killing {
      _beginKill()
    }
    if _parkWanted && !parking && outcome == nil {
      _beginPark()
    }
    // While connected the tick answers a reconnect request; between connections the waits do.
    if gateway != nil, outcome == nil, _takeReconnectRequest() {
      if device.readingLine || (!everAttached && freshCommand) {
        // Never interrupt the initial dial or an interactive login.
        MoshLog.log("tmux", "reconnect asked during the first connect: carrying on")
      } else {
        _skipBackoff = true
        _finish(.lost("reconnect"))
      }
    }
    if gateway != nil, outcome == nil, !parking, !killing, recovery.joinTimedOut(now: uptime) {
      _finish(.lost("Timed out restoring the tmux screen."))
    }
    if _peekRepaintRequest(), live, outcome == nil, !awaitingDevice {
      _ = _takeRepaintRequest()
      params.viewHoldsSession = false
      _resync(.full)
    }
    if awaitingDevice {
      _proceedWhenDeviceReady()
    }

    guard attached, outcome == nil, let gw = gateway else { return }
    switch recovery.heartbeat(now: now, bytes: gw.bytesIn, readingScreen: resyncing) {
    case .timedOut:
      MoshLog.log("tmux", "heartbeat unanswered")
      _finish(.lost("The connection stopped answering."))
      return
    case .send:
      let generation = connection
      gw.send("display -p 1") { [weak self] reply in
        guard let self, self.connection == generation, !reply.skipped else { return }
        self.recovery.answered(now: self.uptime)
      }
    case .none: break
    }
    if let due = resizeDue, now >= due {
      resizeDue = nil
      if live {
        _sendSize(force: false)
      }
    }
  }

  private var _skipBackoff = false

  private func _startPathMonitor() {
    let monitor = NWPathMonitor()
    var first = true
    let loop = runLoop!
    monitor.pathUpdateHandler = { [weak self] path in
      if first {
        first = false
        return
      }
      CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
        guard let self, path.status == .satisfied || self.live else { return }
        self._checkConnection()
      }
      CFRunLoopWakeUp(loop)
    }
    monitor.start(queue: DispatchQueue(label: "moshroom.tmux.path"))
    pathMonitor = monitor
  }

  // MARK: - Waiting

  /// A live connection gets a read-only probe on the next tick. Repeated focus
  /// events must not keep pushing an outstanding heartbeat’s deadline forward.
  private func _checkConnection() {
    guard !mcpSession.moshroomSuspended, !_killRequested, !parking, !killing else { return }
    if recovery.wake(now: uptime) == .retry {
      MoshLog.log("tmux", "retrying on focus or network recovery")
    }
  }

  /// Refusal needs the user's attention. Only Reconnect can restart authentication.
  private func _waitForRetry() -> Bool {
    waitingForRetry = true
    _giveUp = false
    defer { waitingForRetry = false }
    while !_giveUp {
      if _killRequested { return false }
      if _parkWanted || mcpSession.moshroomSuspended {
        _park()
        return false
      }
      if _takeReconnectRequest() { break }
      CFRunLoopRunInMode(.defaultMode, 0.25, false)
    }
    if _giveUp {
      let host = params.hostAlias ?? "the host"
      _say("\u{1b}[2mLeft the tmux session on \(host) running.\u{1b}[0m")
      return false
    }
    return true
  }

  // MARK: - Park, kill, let go

  private func _beginPark() {
    parking = true
    guard let gw = gateway, attached else {
      _finish(.parked)
      return
    }
    // Detach cleanly: a client that just vanishes keeps pinning the window size and collecting output
    // on the host until tmux gives up on it.
    gw.send("detach-client")
    _after(1.0) { [weak self] in
      self?._finish(.parked)
    }
  }

  private func _park() {
    let p = params
    p.bracketedPaste = modeTracker.modes.bracketedPaste
    p.mouseAnyMotion = modeTracker.modes.mouseAnyMotion
    p.alternateScroll = modeTracker.modes.alternateScroll
    lock.lock()
    moshroomParked = true
    lock.unlock()
    mcpSession.moshroomCheckpointDidChange()
    parkAnswered.signal()
  }

  // The tab is closing: this client detaches and the session stays on the host (other tabs, other
  // clients and the next connect all use it). Between connections there is nothing to tell the host.
  private func _beginKill() {
    killing = true
    guard let gw = gateway, attached else {
      _finish(.killed)
      return
    }
    gw.send("detach-client")
    _after(1.0) { [weak self] in
      self?._finish(.killed)
    }
  }

  private func _after(_ seconds: TimeInterval, _ block: @escaping () -> Void) {
    let timer = Timer(timeInterval: seconds, repeats: false) { _ in block() }
    RunLoop.current.add(timer, forMode: .default)
  }

  private func _wake() {
    guard let loop = runLoop else { return }
    CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {}
    CFRunLoopWakeUp(loop)
  }

  /// The tab is closing: detach from the session (it stays on the host) and stop.
  @objc public override func kill() {
    lock.lock()
    killRequested = true
    let running = isRunning
    lock.unlock()
    if running {
      _wake()
    }
  }

  /// The app is going to sleep: detach and step off the network. Blocks for at most two seconds.
  @objc public override func suspend() {
    moshroomRequestPark()
    moshroomAwaitPark(until: Date().addingTimeInterval(2))
  }

  /// Ask for the park without waiting for it (the app parks every tab first, then waits once).
  @objc func moshroomRequestPark() {
    lock.lock()
    guard isRunning, !moshroomParked, !killRequested else {
      lock.unlock()
      return
    }
    parkRequested = true
    lock.unlock()
    _wake()
  }

  /// Wait for a park asked for with moshroomRequestPark, until `deadline` at the latest.
  @objc func moshroomAwaitPark(until deadline: Date) {
    lock.lock()
    let waiting = isRunning && parkRequested && !moshroomParked
    lock.unlock()
    guard waiting else { return }
    _ = parkAnswered.wait(timeout: .now() + max(0, deadline.timeIntervalSinceNow))
  }

  /// The user asked to reconnect (the tab pill): drop whatever connection there is and attach again
  /// now, to the same session.
  @objc func moshroomReconnectNow() {
    lock.lock()
    reconnectRequested = true
    lock.unlock()
    _wake()
  }

  /// The terminal page was rebuilt and shows nothing: paint everything again.
  @objc func moshroomRepaintRebuiltView() -> Bool {
    lock.lock()
    repaintRequested = true
    let running = isRunning
    lock.unlock()
    if running {
      _wake()
    }
    return true
  }

  /// A rebuilt page would be painted by this child (it is attached and showing the pane).
  @objc var moshroomCanRepaint: Bool {
    lock.lock()
    defer { lock.unlock() }
    return isRunning && !moshroomParked && !killRequested
  }

  /// On focus, check liveness or wake a delayed reconnect. If another device
  /// on the same session set the window to its own size meanwhile, take the size back now instead of
  /// waiting for the next key: a program drawn at a phone's width on a Mac reads as broken.
  @objc func moshroomDidFocus() {
    guard let loop = runLoop else { return }
    CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
      guard let self else { return }
      self._checkConnection()
      guard self.live, self.attached, self.foreignSize else { return }
      self._sendSize(force: true)
    }
    CFRunLoopWakeUp(loop)
  }

  @objc public override func sigwinch() {
    guard let loop = runLoop else { return }
    CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
      // Coalesced: a window being dragged sends a burst of these.
      guard let self else { return }
      self.resizeDue = self.uptime + 0.05
    }
    CFRunLoopWakeUp(loop)
  }

  private var _killRequested: Bool {
    lock.lock(); defer { lock.unlock() }
    return killRequested
  }

  /// A park was asked for and the app is still asleep. One the app came back from before this child
  /// could act on it (a password prompt held the thread) is dropped, never acted on in the foreground.
  private var _parkWanted: Bool {
    lock.lock(); defer { lock.unlock() }
    if parkRequested && !mcpSession.moshroomSuspended {
      parkRequested = false
    }
    return parkRequested
  }

  private func _takeReconnectRequest() -> Bool {
    lock.lock(); defer { lock.unlock() }
    let asked = reconnectRequested
    reconnectRequested = false
    return asked
  }

  private func _peekRepaintRequest() -> Bool {
    lock.lock(); defer { lock.unlock() }
    return repaintRequested
  }

  private func _takeRepaintRequest() -> Bool {
    lock.lock(); defer { lock.unlock() }
    let asked = repaintRequested
    repaintRequested = false
    return asked
  }

  // MARK: - Output

  private func _write(_ bytes: [UInt8]) {
    guard !bytes.isEmpty, !_killRequested, let out = stream.out else { return }
    bytes.withUnsafeBufferPointer { buf in
      _ = fwrite(buf.baseAddress, 1, buf.count, out)
    }
  }

  private func _say(_ text: String) {
    _write(Array((text + "\r\n").utf8))
  }

  private func _setReconnecting(_ on: Bool) {
    guard on != _reconnectingShown else { return }
    _reconnectingShown = on
    let host = params.hostAlias ?? ""
    let mcp = mcpSession
    DispatchQueue.main.async {
      NotificationCenter.default.post(name: .moshroomTmuxReconnecting, object: mcp,
                                      userInfo: ["reconnecting": on, "host": host])
    }
  }

  private var _reconnectingShown = false

  // "tmux is missing on this host" was already said (UserDefaults, per alias).
  private static func _fallbackKey(_ host: String) -> String { "MoshroomTmuxMissingNoted." + host }

  private static func _fallbackNoted(_ host: String) -> Bool {
    UserDefaults.standard.bool(forKey: _fallbackKey(host))
  }

  private static func _noteFallback(_ host: String, _ noted: Bool) {
    if noted {
      UserDefaults.standard.set(true, forKey: _fallbackKey(host))
    } else {
      UserDefaults.standard.removeObject(forKey: _fallbackKey(host))
    }
  }

  private static func _isDefinitive(_ error: Error) -> Bool {
    if let ssh = error as? SSHError {
      switch ssh {
      case .authFailed, .authError: return true
      default: return false
      }
    }
    // A question nobody can answer headless (host key, password) does not go away by retrying.
    return error is CommandError || error is MoshroomHeadlessNeed
  }

  static func _describe(_ error: Error) -> String {
    if let ssh = error as? SSHError {
      return ssh.description
    }
    return error.localizedDescription
  }
}

/// What the page reported about its own scrollback (term_moshroomScrollbackTail).
struct TmuxLocalTail {
  /// The page is on its primary screen (the only one that banks history).
  let primary: Bool
  /// The last lines it scrolled off, oldest first, trailing blanks trimmed.
  let lines: [String]
}

extension Notification.Name {
  /// A tmux tab lost its connection and is reconnecting (userInfo "reconnecting": Bool, "host":
  /// String), object = the tab's MCPSession. Posted on the main queue.
  static let moshroomTmuxReconnecting = Notification.Name("MoshroomTmuxReconnectingNotification")
}

/// The terminal's keys as they arrive on the child's stdin.
private final class TmuxKeysWriter: Writer {
  private let onBytes: ([UInt8]) -> Void

  init(_ onBytes: @escaping ([UInt8]) -> Void) {
    self.onBytes = onBytes
  }

  func write(_ buf: DispatchData, max length: Int) -> AnyPublisher<Int, Error> {
    onBytes([UInt8](buf))
    return Just(length).setFailureType(to: Error.self).eraseToAnyPublisher()
  }
}
