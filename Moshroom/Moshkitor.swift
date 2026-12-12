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

import UIKit
import UniformTypeIdentifiers

// MARK: - The Moshkitor composer window

final class MoshkitorComposer: UIViewController, UITextViewDelegate {

  private weak var device: TermDevice?
  private let textView = UITextView()
  private let controls = UIView()

  // The unsent draft survives closing the composer; it's cleared once the text is sent. It's
  // attributed so inline Moshdrop attachments ride along with the typed text. One per TAB: a draft
  // written for one session must not turn up in another (and upload its files to that tab's host).
  private static var drafts: [UUID: NSAttributedString] = [:]
  private let tabKey: UUID?
  private var didSend = false

  // Deferred Moshdrop uploads run on send; these hold the uploader + progress overlay alive.
  private var uploader: MoshdropUploader?
  private var progressOverlay: UIView?
  private var progressLabel: UILabel?
  private var progressBar: MoshifyProgressLine?
  private var isSending = false   // a send/upload is in flight (blocks re-entrancy + editing)
  private var isClosing = false   // the composer is going away (cancels a late upload completion)

  // Optional text to seed the composer with (used by the hardware-keyboard hand-off).
  private let seed: String
  // Set when Cmd+V opened the composer on a closed editor: drop the clipboard in once, on first
  // appearance (see viewDidAppear). One-shot so returning from a sub-picker never re-pastes.
  private var _pastesOnAppear: Bool

  // Suggestions strip (command completions), shown above the control bar only when non-empty.
  private let suggestionsScroll = UIScrollView()
  private let suggestionsStack = UIStackView()
  private var suggestionsHeight: NSLayoutConstraint!

  // The Share-tray button in the control bar. Present only when the tray holds items (images shared
  // to Moshroom via the system share sheet); tapping it opens the tray grid — see openTray / Moshtray.
  private var trayButton: UIButton?
  // Shown only while the clipboard holds something; re-read when the app comes back to the front.
  private var pasteButton: UIButton?
  private static var _clipboardHasContent: Bool {
    let pb = UIPasteboard.general
    return pb.hasStrings || pb.hasImages || pb.hasURLs || pb.contains(pasteboardTypes: [UTType.pdf.identifier])
  }

  // The host attachments upload to (see TermController.moshroomUploadHost), or nil when this tab has
  // no session to attach for.
  private let connectedHost: String?
  // Fired with the final command as it's written to the terminal, so SpaceController can notice an
  // `ssh`/`mosh` connect and record its host as the next upload target.
  var onSend: ((String) -> Void)?
  var canSendToTmux: (() -> Bool)?

  // Local built-ins (ssh, mosh, help…) mean something only at this tab's own fresh prompt.
  private let offersLocalCommands: Bool
  // Images inserted from the Share tray, by staged copy. They leave the tray only once sent.
  private static var trayOrigins: [URL: URL] = [:]
  private let placeholder = UILabel()

  init(device: TermDevice, tabKey: UUID?, seed: String = "", connectedHost: String? = nil,
       offersLocalCommands: Bool = true, pasteOnAppear: Bool = false) {
    self.device = device
    self.tabKey = tabKey
    self.seed = seed
    self.connectedHost = connectedHost
    self.offersLocalCommands = offersLocalCommands
    self._pastesOnAppear = pasteOnAppear
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  private var _draft: NSAttributedString {
    get { tabKey.flatMap { Self.drafts[$0] } ?? NSAttributedString() }
    set {
      guard let tabKey else { return }
      Self.drafts[tabKey] = newValue.length > 0 ? newValue : nil
    }
  }

  /// Forget the drafts of tabs that are gone (their staged files then become sweepable).
  static func pruneDrafts(keeping tabKeys: Set<UUID>) {
    drafts = drafts.filter { tabKeys.contains($0.key) }
  }

  /// The staged files every saved draft still points at: the staging sweep must leave them alone, or
  /// a draft kept open for a while (or holding a file whose copied modification date is old) sends
  /// with a chip whose file is gone.
  private static func _draftAttachmentURLs(excluding excludedTab: UUID? = nil) -> Set<URL> {
    var urls = Set<URL>()
    for (key, draft) in drafts where key != excludedTab {
      draft.enumerateAttribute(.attachment, in: NSRange(location: 0, length: draft.length), options: []) { value, _, _ in
        if let a = value as? MoshdropAttachment { urls.insert(a.localURL) }
      }
    }
    return urls
  }

  // The composer's baseline text style — kept on `typingAttributes` so typing never inherits an
  // attachment's styling and inserted runs match the rest of the prose.
  private var _defaultTypingAttributes: [NSAttributedString.Key: Any] {
    [.font: Self._editorFont, .foregroundColor: UIColor.label]
  }
  // Follows the Dynamic Type setting, like the rest of the text in the app.
  private static var _editorFont: UIFont {
    UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: .regular), maximumPointSize: 40)
  }

  private static let _placeholderPrompt = "Write a command or a prompt…"

  /// The keys line under the prompt, only where a hardware keyboard is there to use it.
  private static var _placeholderHint: String? {
    #if targetEnvironment(macCatalyst)
    return "Return adds a line. ⌘+Return or Ctrl+Return sends. Esc closes."
    #else
    return MoshroomTyping.shared.hardwareKeyboard
      ? "Return adds a line. Ctrl+Return or ⌘+Return sends. Esc closes."
      : nil
    #endif
  }

  private static var _placeholderText: String {
    [_placeholderPrompt, _placeholderHint].compactMap { $0 }.joined(separator: " ")
  }

  /// The prompt at the editor's own size, where the first typed line will sit; the keys hint a step
  /// smaller and set apart below it, so the two read as a title and its note, not one crowded block.
  private static var _placeholderAttributed: NSAttributedString {
    let text = NSMutableAttributedString(string: _placeholderPrompt, attributes: [
      .font: UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: 40),
      .foregroundColor: UIColor.tertiaryLabel,
    ])
    if let hint = _placeholderHint {
      let para = NSMutableParagraphStyle()
      para.paragraphSpacingBefore = 10
      para.lineSpacing = 3
      text.append(NSAttributedString(string: "\n" + hint, attributes: [
        .font: UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14), maximumPointSize: 32),
        .foregroundColor: UIColor.tertiaryLabel,
        .paragraphStyle: para,
      ]))
    }
    return text
  }

  private func _refreshPlaceholder() {
    placeholder.isHidden = textView.textStorage.length > 0
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    // Drop staging files orphaned by an abandoned/relaunched draft, never one a saved draft still uses.
    if !MoshroomStoreCaptureMode.enabled { Moshdrop.sweepStaging(keeping: Self._draftAttachmentURLs()) }

    textView.delegate = self
    textView.accessibilityLabel = "Composer text"
    textView.accessibilityIdentifier = "composer.input"
    textView.font = Self._editorFont
    textView.adjustsFontForContentSizeCategory = true
    textView.textColor = .label
    textView.allowsEditingTextAttributes = false
    textView.textContainerInset = UIEdgeInsets(top: 14, left: 12, bottom: 14, right: 12)
    // A terminal composer must NEVER touch what you type: no autocorrect, no spell underlines,
    // no smart quotes/dashes (curly quotes corrupt commands), no auto-capitalization ("clear"
    // must never become "Clear"). What you write is exactly what the agent gets.
    textView.autocapitalizationType = .none
    textView.autocorrectionType = .no
    textView.spellCheckingType = .no
    textView.smartQuotesType = .no
    textView.smartDashesType = .no
    textView.smartInsertDeleteType = .no
    textView.keyboardDismissMode = .interactive
    textView.alwaysBounceVertical = true
    textView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(textView)

    placeholder.attributedText = Self._placeholderAttributed
    placeholder.numberOfLines = 0
    placeholder.isAccessibilityElement = false
    placeholder.isUserInteractionEnabled = false
    placeholder.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(placeholder)
    textView.accessibilityHint = Self._placeholderText

    suggestionsScroll.translatesAutoresizingMaskIntoConstraints = false
    suggestionsScroll.showsHorizontalScrollIndicator = false
    suggestionsScroll.clipsToBounds = true
    suggestionsScroll.backgroundColor = .secondarySystemBackground
    view.addSubview(suggestionsScroll)

    suggestionsStack.axis = .horizontal
    suggestionsStack.spacing = 8
    suggestionsStack.alignment = .center
    suggestionsStack.translatesAutoresizingMaskIntoConstraints = false
    suggestionsScroll.addSubview(suggestionsStack)

    controls.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(controls)

    suggestionsHeight = suggestionsScroll.heightAnchor.constraint(equalToConstant: 0)

    // The control bar rides just above the software keyboard on iOS. On the Mac there is no
    // software keyboard, so the keyboard layout guide is an unreliable anchor (it can resolve to
    // the wrong edge under .overFullScreen and hide the bar) — pin it to the safe-area bottom so
    // Back / Snips / Attach / Send are ALWAYS on screen.
    #if targetEnvironment(macCatalyst)
    let controlsBottom = controls.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
    #else
    let controlsBottom = controls.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8)
    #endif

    NSLayoutConstraint.activate([
      textView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      // Where the first line of text starts: the text container inset plus the line padding.
      placeholder.topAnchor.constraint(equalTo: textView.topAnchor, constant: 14),
      placeholder.leadingAnchor.constraint(equalTo: textView.leadingAnchor, constant: 17),
      placeholder.trailingAnchor.constraint(lessThanOrEqualTo: textView.trailingAnchor, constant: -17),
      textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      textView.bottomAnchor.constraint(equalTo: suggestionsScroll.topAnchor),

      suggestionsScroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      suggestionsScroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      suggestionsScroll.bottomAnchor.constraint(equalTo: controls.topAnchor),
      suggestionsHeight,

      suggestionsStack.leadingAnchor.constraint(equalTo: suggestionsScroll.contentLayoutGuide.leadingAnchor, constant: 10),
      suggestionsStack.trailingAnchor.constraint(equalTo: suggestionsScroll.contentLayoutGuide.trailingAnchor, constant: -10),
      suggestionsStack.topAnchor.constraint(equalTo: suggestionsScroll.contentLayoutGuide.topAnchor),
      suggestionsStack.bottomAnchor.constraint(equalTo: suggestionsScroll.contentLayoutGuide.bottomAnchor),
      suggestionsStack.heightAnchor.constraint(equalTo: suggestionsScroll.frameLayoutGuide.heightAnchor),

      // A little breathing room above the keyboard.
      controls.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      controls.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      controlsBottom,
      controls.heightAnchor.constraint(equalToConstant: 50),
    ])

    _buildControls()

    let initial = NSMutableAttributedString(attributedString: _draft)
    if !seed.isEmpty {
      initial.append(NSAttributedString(string: seed, attributes: _defaultTypingAttributes))
    }
    textView.attributedText = initial
    textView.typingAttributes = _defaultTypingAttributes
    textView.selectedRange = NSRange(location: initial.length, length: 0)
    _updateSuggestions()

    // A share can land (via the share extension) while this composer is open but backgrounded — the
    // tray button must appear on return, when viewDidAppear won't fire for an already-presented VC.
    NotificationCenter.default.addObserver(self, selector: #selector(_refreshTrayButton),
                                           name: UIApplication.didBecomeActiveNotification, object: nil)
    // Coming back to the app, or to this window (Cmd+Tab, a window switch on the Mac): the editor
    // must be the one reading the keyboard again. Nothing else re-asserts it for a presented
    // controller, whose viewDidAppear never re-fires.
    NotificationCenter.default.addObserver(self, selector: #selector(_appDidBecomeActive),
                                           name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(_windowDidBecomeKey(_:)),
                                           name: UIWindow.didBecomeKeyNotification, object: nil)
  }

  @objc private func _appDidBecomeActive() {
    // Only the composer in the key window: on the Mac each window may hold one.
    guard view.window?.isKeyWindow == true else { return }
    restoreFocusIfNeeded("app active")
  }

  @objc private func _windowDidBecomeKey(_ n: Notification) {
    guard let window = n.object as? UIWindow, window === view.window else { return }
    restoreFocusIfNeeded("window key")
  }

  /// The editor must hold the keyboard whenever it is the frontmost thing. UIKit does not hand it
  /// back by itself in every case once a sheet of ours (Snips, the file picker, the tray, an alert)
  /// goes away, nor when the window loses and regains key, and a composer on screen that is not
  /// reading the keys looks dead (on the Mac every keystroke then beeps). Idempotent, and it never
  /// takes the keyboard from a sheet of its own or from a closing editor. A refusal is logged (never
  /// the text), so a report can say which it was.
  func restoreFocusIfNeeded(_ reason: String) {
    guard isViewLoaded, view.window != nil, !isClosing, presentedViewController == nil,
          !textView.isFirstResponder else { return }
    if reason == "settled" {
      // The editor had the keyboard when it appeared and something took it since. Named (a class,
      // never text), so the next report says who.
      let holder = UIResponder.moshroomCurrentFirst.map { String(describing: type(of: $0)) } ?? "nobody"
      MoshLog.log("composer", "focus was taken after appearing by \(holder); taking it back")
    }
    if !textView.becomeFirstResponder() {
      MoshLog.log("composer", "focus (\(reason)) REFUSED: editable=\(textView.isEditable) key window=\(view.window?.isKeyWindow ?? false)")
    }
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    navigationController?.setNavigationBarHidden(true, animated: false)
    // Grab focus as early as possible (before viewDidAppear, which for an animated present only
    // fires after the slide). For the hardware-keyboard hand-off — presented un-animated — this
    // makes the text view first responder synchronously, so the next keystroke lands in the editor
    // instead of falling through to an empty responder chain (the Mac Catalyst beep). (Measured on
    // Catalyst: an unanimated present still appears 100 to 400 ms after the call, and this runs
    // before the view is in the window, so it mostly fails here and succeeds in viewDidAppear; the
    // hand-off in between is acceptHardwareKeyInTransition.)
    textView.becomeFirstResponder()
  }

  // Called by SpaceController when a hardware keystroke arrives while this composer is presented but
  // its text view isn't first responder yet (the present hand-off). Takes focus and routes the key
  // in, so Mac Catalyst never beeps on — or drops — the key that lands mid-transition. Returns
  // false (let the normal path run) once the text view is already first responder.
  @discardableResult
  func acceptHardwareKeyInTransition(_ presses: Set<UIPress>) -> Bool {
    // Only act while WE are the frontmost VC and don't yet hold focus. If a snips/Moshdrop picker
    // is presented over us (presentedViewController != nil) it owns the keyboard — never steal it.
    if presentedViewController != nil { return false }
    if textView.isFirstResponder {
      // The editor holds the keyboard and a key still reached the space behind it: the key went to
      // another window's responder. Logged, never the key itself, so a report can say so.
      MoshLog.log("composer", "key reached the space while the editor holds focus (key window=\(view.window?.isKeyWindow ?? false))")
      return false
    }
    guard let key = presses.first(where: { $0.key != nil })?.key,
          !key.modifierFlags.contains(.command) else { return false }
    if !textView.becomeFirstResponder(), view.window != nil {
      MoshLog.log("composer", "focus on key in transition REFUSED (editable=\(textView.isEditable))")
    }
    // Only real characters: an arrow pressed mid-transition must not insert "UIKeyInputUpArrow".
    let text = key.characters
    if MoshroomKeyboard.isTypable(text) {
      textView.insertText(text)
    }
    return true
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    // A cancelled interactive dismiss (drag the sheet down, then release) routes back through here
    // after viewWillDisappear already set isClosing — clear it so sends/uploads aren't stuck blocked.
    isClosing = false
    _refreshTrayButton()   // a share may have landed (or the tray emptied) while we were away
    restoreFocusIfNeeded("appeared")
    // Whatever settles after a present (a window regaining key, a web view finishing a reload, a
    // late responder hand-back) lands in the first second: check again once it has.
    for delay in [0.25, 0.7, 1.5] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        self?.restoreFocusIfNeeded("settled")
      }
    }
    // Cmd+V opened us on a closed editor — drop the clipboard in now that we're on screen and first
    // responder. One-shot: a return from a sub-picker must not paste again.
    if _pastesOnAppear {
      _pastesOnAppear = false
      smartPaste()
    }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    isClosing = true
    // Keep the unsent draft so it's still there next time; clear it once sent.
    _draft = didSend ? NSAttributedString() : (textView.attributedText ?? NSAttributedString())
    // Hand the first responder back to SpaceController so chain-dispatched commands
    // (config, etc.) keep working after the composer closes.
    if let space = navigationController?.presentingViewController as? SpaceController {
      space.moshroomRestoreKeyboardOwner()
    } else {
      navigationController?.presentingViewController?.becomeFirstResponder()
    }
  }

  override var keyCommands: [UIKeyCommand]? {
    let sendCtrl = UIKeyCommand(input: "\r", modifierFlags: .control, action: #selector(sendAndClose))
    sendCtrl.wantsPriorityOverSystemBehavior = true
    let sendCmd = UIKeyCommand(input: "\r", modifierFlags: .command, action: #selector(sendAndClose))
    sendCmd.wantsPriorityOverSystemBehavior = true
    let esc = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(close))
    return [sendCtrl, sendCmd, esc]
  }

  // A tight control bar sitting just above the keyboard (back on the left, the rest right),
  // styled with the same round Moshkeys buttons so the whole app matches.
  private func _buildControls() {
    let back = _barButton(systemImage: "chevron.left", action: #selector(close))

    var rightItems: [UIView] = [_barButton(systemImage: "chevron.left.forwardslash.chevron.right", action: #selector(openSnips))]
    let paste = _barButton(systemImage: "doc.on.clipboard", action: #selector(smartPaste))
    paste.isHidden = !Self._clipboardHasContent
    pasteButton = paste
    rightItems.append(paste)
    let tray = _barButton(systemImage: "photo.on.rectangle.angled", action: #selector(openTray))
    tray.isHidden = MoshroomStoreCaptureMode.enabled || MoshroomShareTray.isEmpty()
    trayButton = tray
    rightItems.append(tray)
    rightItems.append(_barButton(systemImage: "paperclip", action: #selector(openMoshdrop)))
    rightItems.append(_barButton(systemImage: "paperplane.fill", action: #selector(sendAndClose)))

    let rightStack = UIStackView(arrangedSubviews: rightItems)
    rightStack.axis = .horizontal
    rightStack.spacing = 20
    rightStack.alignment = .center

    let spacer = UIView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

    let bar = UIStackView(arrangedSubviews: [back, spacer, rightStack])
    bar.axis = .horizontal
    bar.alignment = .center
    bar.translatesAutoresizingMaskIntoConstraints = false
    controls.addSubview(bar)
    NSLayoutConstraint.activate([
      bar.leadingAnchor.constraint(equalTo: controls.leadingAnchor, constant: 10),
      bar.trailingAnchor.constraint(equalTo: controls.trailingAnchor, constant: -10),
      bar.topAnchor.constraint(equalTo: controls.topAnchor),
      bar.bottomAnchor.constraint(equalTo: controls.bottomAnchor),
    ])
  }

  private func _barButton(systemImage: String, action: Selector) -> UIButton {
    let b = moshkeyRoundButton()
    b.setMoshIcon(systemImage)
    let identity: (String, String)
    switch action {
    case #selector(close): identity = ("close", "Close composer")
    case #selector(openSnips): identity = ("snips", "Snips")
    case #selector(smartPaste): identity = ("paste", "Paste")
    case #selector(openTray): identity = ("tray", "Shared images")
    case #selector(openMoshdrop): identity = ("attach", "Attach a file")
    case #selector(sendAndClose): identity = ("send", "Send")
    default: identity = (systemImage, systemImage)
    }
    b.accessibilityIdentifier = "composer." + identity.0
    b.accessibilityLabel = identity.1
    b.setContentHuggingPriority(.required, for: .horizontal)
    b.addTarget(self, action: action, for: .touchUpInside)
    return b
  }

  // MARK: Actions

  @objc private func close() {
    dismissComposer()
  }

  private func dismissComposer() {
    // Dismissing from the child can bypass SpaceController.dismiss. Route through the presenter
    // so terminal focus is restored after the modal and its keyboard have actually gone away.
    let presenter = navigationController?.presentingViewController ?? presentingViewController
    if let presenter { presenter.dismiss(animated: false) }
    else { dismiss(animated: false) }
  }

  // Paste, smart about the clipboard. An image or a real (agent-readable) file becomes an inline
  // Moshdrop attachment — dropped at the cursor exactly like the paperclip, uploaded on send;
  // anything else pastes as text. This is BOTH the control-bar paste button and where SpaceController
  // routes Cmd+V while the composer is up (the Edit-menu key command would otherwise paste into the
  // hidden terminal behind us — see SpaceController._onCommand). All local: nothing uploads until send.
  @objc func smartPaste() {
    guard !isSending, isViewLoaded, presentedViewController == nil else {
      MoshLog.log("paste", "smartPaste skipped (sending=\(isSending) loaded=\(isViewLoaded) subPresented=\(presentedViewController != nil))")
      return
    }
    if !textView.isFirstResponder { textView.becomeFirstResponder() }

    let pb = UIPasteboard.general
    MoshLog.log("paste", "smartPaste: hasImages=\(pb.hasImages) hasStrings=\(pb.hasStrings) hasURLs=\(pb.hasURLs)")

    // An image / file on the clipboard → inline attachment. Materialized into a temp file we own.
    if let (url, name) = Moshdrop.clipboardAttachable() {
      defer { try? FileManager.default.removeItem(at: url) }
      switch Moshdrop.makeAttachment(localURL: url, displayName: name) {
      case .success(let attachment):
        let attrs = try? FileManager.default.attributesOfItem(atPath: attachment.localURL.path)
        let bytes = (attrs?[.size] as? Int) ?? -1
        MoshLog.log("paste", "attached inline: name=\(attachment.displayName) image=\(attachment.isImage) staged=\(bytes)B")
        _insertAttachment(attachment)
        return
      case .failure(.notReadable):
        MoshLog.log("paste", "attachable rejected (not agent-readable): \(name)")
        _composerAlert(title: "Can't attach that",
                       message: "Moshdrop takes images, PDFs and text/code files: what your agent can read. Not video, audio, archives or apps.")
        return
      case .failure(.failed):
        MoshLog.log("paste", "attach staging failed for \(name) → falling back to text")
        break   // staging hiccup — fall through and at least paste any text that's there
      }
    }

    // Plain text → insert at the cursor. (Length only — never the pasted content.)
    if let s = UIPasteboard.general.string, !s.isEmpty {
      MoshLog.log("paste", "inserted text (\(s.count) chars)")
      textView.insertText(s)
    } else {
      MoshLog.log("paste", "nothing pasteable")
    }
  }

  @objc private func openSnips() {
    let picker = MoshkitorSnipsPicker(onPick: { [weak self] content in
      guard let self else { return }
      if !self.textView.isFirstResponder { self.textView.becomeFirstResponder() }
      self.textView.insertText(content)
    })
    present(UINavigationController(rootViewController: picker), animated: true)
  }

  // Moshdrop: attach a local file → shown inline right here; the upload waits until you send.
  @objc private func openMoshdrop() {
    Moshdrop.pick(over: self) { [weak self] attachment in
      self?._insertAttachment(attachment)
    }
  }

  // The Share tray: images shared to Moshroom (system share sheet → the Moshroom share extension)
  // wait in a small App-Group tray. This opens the grid to drop one inline; it leaves the tray once
  // the message carrying it is sent (a shared screenshot is a one-shot). Works on any tab.
  @objc private func openTray() {
    MoshLog.log("tray", "open: \(MoshroomShareTray.count()) item(s)")
    // Focus comes back through MoshkitorNavigationController.dismiss, like every other sheet.
    let tray = MoshtrayController(
      onPick: { [weak self] url in self?._insertFromTray(url) },
      onFinished: { [weak self] in self?._refreshTrayButton() })
    // Full-screen + instant, matching every other Moshroom surface (Moshxplore/Moshtabs/launcher):
    // .overFullScreen keeps the terminal in the window, and a stable full width sidesteps the sheet's
    // animate-to-final-width cell-sizing race.
    tray.modalPresentationStyle = .overFullScreen
    present(tray, animated: false)
  }

  private func _insertFromTray(_ url: URL) {
    if !textView.isFirstResponder { textView.becomeFirstResponder() }
    switch Moshdrop.makeAttachment(localURL: url, displayName: url.lastPathComponent) {
    case .success(let attachment):
      // Kept in the tray until the send succeeds: removing the chip or quitting must not lose it.
      Self.trayOrigins[attachment.localURL] = url
      MoshLog.log("tray", "inserted 1 inline")
      _insertAttachment(attachment)
    case .failure:
      MoshLog.log("tray", "insert failed (not agent-readable / staging)")
      _composerAlert(title: "Couldn't insert",
                     message: "That shared image couldn't be added. It may have been removed.")
    }
  }

  @objc private func _refreshTrayButton() {
    pasteButton?.isHidden = !Self._clipboardHasContent
    guard !MoshroomStoreCaptureMode.enabled else { return }
    trayButton?.isHidden = MoshroomShareTray.isEmpty()
  }

  // Drop the inline chip at the cursor, fenced by spaces so its remote path stays a lone token.
  private func _insertAttachment(_ attachment: MoshdropAttachment) {
    if !textView.isFirstResponder { textView.becomeFirstResponder() }
    let insertAt = textView.selectedRange
    let piece = NSMutableAttributedString()
    if insertAt.location > 0, !_isBreak(before: insertAt.location) {
      piece.append(NSAttributedString(string: " ", attributes: _defaultTypingAttributes))
    }
    piece.append(NSAttributedString(attachment: attachment))
    piece.append(NSAttributedString(string: " ", attributes: _defaultTypingAttributes))
    textView.textStorage.beginEditing()
    textView.textStorage.replaceCharacters(in: insertAt, with: piece)
    textView.textStorage.endEditing()
    textView.selectedRange = NSRange(location: insertAt.location + piece.length, length: 0)
    textView.typingAttributes = _defaultTypingAttributes
    textView.scrollRangeToVisible(textView.selectedRange)
    _updateSuggestions()
  }

  // Is the character before `loc` a space / tab / newline (so no extra spacer is needed)?
  private func _isBreak(before loc: Int) -> Bool {
    guard loc > 0 else { return true }
    let ch = (textView.text as NSString).substring(with: NSRange(location: loc - 1, length: 1))
    return ch == " " || ch == "\n" || ch == "\t"
  }

  // Send: if there are no attachments, write the text straight away. Otherwise upload every
  // attachment first (with a "Uploading N of M" overlay), then write the command — each inline
  // chip swapped for its remote path. Any failure drops you back in the editor, nothing lost.
  private func _checkDestination() -> Bool {
    guard canSendToTmux?() == false else { return true }
    _endSending()
    _composerAlert(title: "Session unavailable",
                   message: "Your draft is here. Return to this tab and wait for it to reconnect before sending.")
    return false
  }

  @objc private func sendAndClose() {
    guard !isSending else { return }
    guard device != nil else {
      _composerAlert(title: "No active session", message: "This tab's session has ended. Open a new tab to send.")
      return
    }
    guard _checkDestination() else { return }
    let attachments = _attachments()
    if attachments.isEmpty {
      isSending = true
      _writeAndDismiss(_composeCommand())
      return
    }
    guard let host = connectedHost else {
      _composerAlert(title: "Can't upload yet",
                     message: "Attachments upload to the saved host this tab is connected to. Connect to one of your hosts, then send again, or remove the attachments to send just the text.")
      return
    }
    isSending = true
    _uploadThenSend(attachments, host: host)
  }

  // Write the composed command to the session, then close.
  private func _writeAndDismiss(_ text: String) {
    didSend = true
    onSend?(text)
    let device = self.device
    // Deliver the whole composed message through the terminal's paste path, which frames it as a
    // bracketed paste (ESC[200~ … ESC[201~) whenever the remote program has bracketed-paste mode on.
    // This is exactly what a real paste does — and what agent TUIs expect: opencode
    // drop the framed text straight into their prompt as literal input. A raw keystroke burst instead
    // gets misread (opencode ran even a SINGLE line as a shell command — "line 5: … command not
    // found", the well-known unframed-paste failure), so we must frame every send, not just
    // multi-line ones. hterm only adds the markers when the program actually turned bracketed paste
    // on, so the local `moshroom>` prompt and plain shells still receive it raw (unchanged).
    // The Enter trails the paste (outside the bracketed-paste end marker, so the agent doesn't read it
    // as part of the same burst) and leaves from the same place: a page being rebuilt holds both, so
    // the Enter can never reach the agent without its text.
    device?.sendBracketedPaste(text, submit: true)
    dismissComposer()
  }

  // The command as the agent will read it: typed text verbatim, each inline attachment swapped
  // for its remote path (valid only once uploaded — see _uploadThenSend).
  private func _composeCommand() -> String {
    let attr = textView.attributedText ?? NSAttributedString()
    let ns = attr.string as NSString
    var out = ""
    attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length), options: []) { value, range, _ in
      let sub = ns.substring(with: range)
      if let a = value as? MoshdropAttachment {
        // The run is the chip glyph (U+FFFC) plus any text that may have inherited its attribute:
        // map each glyph to the remote path, keep everything else as the literal text it is.
        for ch in sub { out += (ch == "\u{FFFC}") ? a.remotePath : String(ch) }
      } else if value == nil {
        out += sub
      }
      // else: a foreign attachment (e.g. a system-pasted image) — drop its U+FFFC placeholder.
    }
    // Bullets are an editor nicety — the agent receives a plain "- " list.
    var cmd = Self._visibleOnly(out)
    if cmd.hasPrefix("• ") { cmd = "- " + String(cmd.dropFirst(2)) }
    return cmd.replacingOccurrences(of: "\n• ", with: "\n- ")
  }

  // What you see is what is sent: control characters (a pasted ESC sequence, ^U, ^C, DEL, the C1
  // range) draw as NOTHING in the editor, yet a program without bracketed paste would act on them.
  // Tab and line breaks are the only ones that show, so they are the only ones kept.
  private static func _visibleOnly(_ text: String) -> String {
    var scalars = String.UnicodeScalarView()
    for s in text.unicodeScalars {
      let v = s.value
      let control = v < 0x20 || (v >= 0x7F && v <= 0x9F)
      if !control || v == 0x09 || v == 0x0A || v == 0x0D { scalars.append(s) }
    }
    return String(scalars)
  }

  // Inline attachments in document (left-to-right, top-to-bottom) order.
  private func _attachments() -> [MoshdropAttachment] {
    guard let attr = textView.attributedText else { return [] }
    var found: [MoshdropAttachment] = []
    attr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attr.length), options: []) { value, _, _ in
      if let a = value as? MoshdropAttachment { found.append(a) }
    }
    return found
  }

  // Upload each attachment in turn (one at a time, so the count reads cleanly), updating the
  // overlay, then send. On the first failure: tear the overlay down and stay in the editor.
  private func _uploadThenSend(_ attachments: [MoshdropAttachment], host: String) {
    guard device != nil else { return }
    _showProgress("Uploading 1 of \(attachments.count)…")
    _uploadStep(attachments, index: 0, host: host)
  }

  private func _uploadStep(_ attachments: [MoshdropAttachment], index: Int, host: String) {
    // Bail if the composer is gone / closing / cancelled mid-upload, so a command never fires after
    // the fact and a late completion can't silently resume an already-cancelled send.
    guard isSending, !isClosing, view.window != nil, device != nil else { _endSending(); return }
    guard _checkDestination() else { return }
    if index >= attachments.count {
      // Same content stages under the same name, so another tab's draft may hold this very file.
      let stillUsed = Self._draftAttachmentURLs(excluding: tabKey)
      attachments.filter { !stillUsed.contains($0.localURL) }
        .forEach { try? FileManager.default.removeItem(at: $0.localURL) }
      for a in attachments {
        if let origin = Self.trayOrigins.removeValue(forKey: a.localURL) { MoshroomShareTray.remove(origin) }
      }
      _hideProgress()
      _writeAndDismiss(_composeCommand())
      return
    }
    let a = attachments[index]
    _setProgress("Uploading \(index + 1) of \(attachments.count)\n\(a.displayName) → \(host)")
    progressBar?.progress = 0
    let up = MoshdropUploader()
    uploader = up
    // Headless (no device): the upload connects on the user's behalf, so a question it cannot answer
    // must fail with a reason instead of printing a prompt into the terminal hidden behind us.
    up.upload(localURL: a.localURL, hostAlias: host, device: nil, remoteName: a.remoteName,
              progress: { [weak self] frac in self?._setProgressFraction(frac) }) { [weak self] result in
      guard let self else { return }
      switch result {
      case .success:
        self._uploadStep(attachments, index: index + 1, host: host)
      case .failure(let error):
        self._endSending()
        MoshLog.log("upload", "\(a.displayName) failed: \(error.localizedDescription)")
        self._composerAlert(title: "Upload failed",
                            message: "Couldn't upload \(a.displayName):\n\(error.localizedDescription)\n\nYou're back in the editor: fix it and send again.")
      }
    }
  }

  // MARK: Upload progress overlay

  private func _showProgress(_ text: String) {
    _hideProgress()
    // Lock the editor while uploading: no edits (which would desync the command) and no keyboard.
    textView.isEditable = false
    let dim = UIView()
    dim.translatesAutoresizingMaskIntoConstraints = false
    dim.backgroundColor = UIColor.black.withAlphaComponent(0.35)

    let card = UIView()
    card.translatesAutoresizingMaskIntoConstraints = false
    card.backgroundColor = .secondarySystemBackground
    card.layer.cornerRadius = 18   // the one card radius, everywhere

    let spinner = UIActivityIndicatorView(style: .large)
    spinner.color = .moshroomTint
    spinner.startAnimating()
    spinner.translatesAutoresizingMaskIntoConstraints = false

    let label = UILabel()
    label.translatesAutoresizingMaskIntoConstraints = false
    label.numberOfLines = 0
    label.textAlignment = .center
    label.font = .systemFont(ofSize: 15, weight: .medium)
    label.textColor = .label
    label.text = text

    // A real (mushroom-red) progress bar, driven by true SFTP byte counts — see _uploadStep.
    // Hand-painted: UIProgressView fills gray on Mac Catalyst whatever its tint says.
    let bar = MoshifyProgressLine()
    bar.translatesAutoresizingMaskIntoConstraints = false
    bar.progress = 0

    // Top-right ✕ — cancel the upload and drop straight back into the editor with everything intact.
    let cancel = moshButton()
    cancel.translatesAutoresizingMaskIntoConstraints = false
    cancel.setMoshIcon("xmark.circle.fill", pointSize: 22, color: .tertiaryLabel)
    cancel.accessibilityLabel = "Cancel upload"
    cancel.addTarget(self, action: #selector(_cancelUpload), for: .touchUpInside)

    card.addSubview(spinner)
    card.addSubview(label)
    card.addSubview(bar)
    card.addSubview(cancel)
    dim.addSubview(card)
    view.addSubview(dim)

    NSLayoutConstraint.activate([
      dim.topAnchor.constraint(equalTo: view.topAnchor),
      dim.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      dim.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      dim.trailingAnchor.constraint(equalTo: view.trailingAnchor),

      card.centerXAnchor.constraint(equalTo: dim.centerXAnchor),
      card.centerYAnchor.constraint(equalTo: dim.centerYAnchor),
      card.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
      card.widthAnchor.constraint(lessThanOrEqualTo: dim.widthAnchor, multiplier: 0.82),

      spinner.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
      spinner.centerXAnchor.constraint(equalTo: card.centerXAnchor),

      label.topAnchor.constraint(equalTo: spinner.bottomAnchor, constant: 16),
      label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
      label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),

      bar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 16),
      bar.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
      bar.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
      bar.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -22),
      bar.heightAnchor.constraint(equalToConstant: 4),

      cancel.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
      cancel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
    ])
    progressOverlay = dim
    progressLabel = label
    progressBar = bar
  }

  private func _setProgress(_ text: String) { progressLabel?.text = text }

  private func _setProgressFraction(_ fraction: Double) {
    progressBar?.progress = Float(fraction)
  }

  private func _hideProgress() {
    progressOverlay?.removeFromSuperview()
    progressOverlay = nil
    progressLabel = nil
    progressBar = nil
    uploader = nil
  }

  // Failure / cancellation: tear the overlay down and hand the editor back, ready to retry.
  private func _endSending() {
    _hideProgress()
    isSending = false
    textView.isEditable = true
  }

  // The upload modal's ✕: abort the in-flight upload and return to the editor — text and every chip
  // stay exactly as they were, so you can change the text, remove a file, and send again.
  @objc private func _cancelUpload() {
    uploader?.cancel()
    _endSending()
  }

  private func _composerAlert(title: String, message: String) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }

  // MARK: Suggestions (command completion)

  // A suggestion chip is either a plain command (inserted as `cmd `) or a snip matched by its
  // filename (inserted as the snip's content).
  private enum Suggestion {
    case command(String)
    case snip(label: String, url: URL)
    var label: String {
      switch self {
      case .command(let c): return c
      case .snip(let label, _): return label
      }
    }
  }

  // Common remote agent commands worth suggesting even though they aren't local built-ins —
  // you run them after connecting.
  private static let _extraCommands = ["opencode"]

  func textViewDidChange(_ textView: UITextView) {
    _updateSuggestions()
  }

  // Never let typed text inherit a chip's `.attachment` attribute when the caret sits right after
  // one — that would mis-style the characters and make them vanish from the composed command.
  func textViewDidChangeSelection(_ textView: UITextView) {
    if textView.typingAttributes[.attachment] != nil {
      textView.typingAttributes = _defaultTypingAttributes
    }
  }

  // Auto-continue an unordered "- " list, iPhone-Notes style: Enter after a non-empty bullet starts
  // the next one; Enter on an empty bullet ends the list. It's all literal text — the agent just
  // receives "- item\n- item" on send. (ul only, no numbering.)
  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    guard range.length == 0 else { return true }   // only at a plain caret, never over a selection
    let ns = textView.text as NSString
    let priorNL = ns.range(of: "\n", options: .backwards, range: NSRange(location: 0, length: range.location))
    let lineStart = (priorNL.location == NSNotFound) ? 0 : priorNL.location + 1
    let line = ns.substring(with: NSRange(location: lineStart, length: range.location - lineStart))

    // Typing the space after a line-leading "-" turns it into a pretty "•" bullet. The bullet is an
    // editor nicety only — `_composeCommand` sends it to the agent as a literal "- ".
    if text == " ", line == "-" {
      textView.textStorage.beginEditing()
      textView.textStorage.replaceCharacters(in: NSRange(location: lineStart, length: 1),
                                             with: NSAttributedString(string: "• ", attributes: _defaultTypingAttributes))
      textView.textStorage.endEditing()
      textView.selectedRange = NSRange(location: lineStart + 2, length: 0)
      textView.typingAttributes = _defaultTypingAttributes
      return false
    }

    // Enter inside a bullet list: continue with a fresh bullet, or end the list on an empty one.
    guard text == "\n", line.hasPrefix("• ") else { return true }
    if line.dropFirst(2).trimmingCharacters(in: .whitespaces).isEmpty {
      // Empty bullet + Enter → end the list: drop the marker, stay on the now-clean line.
      let markerRange = NSRange(location: lineStart, length: range.location - lineStart)
      textView.textStorage.beginEditing()
      textView.textStorage.replaceCharacters(in: markerRange, with: NSAttributedString(string: "", attributes: _defaultTypingAttributes))
      textView.textStorage.endEditing()
      textView.selectedRange = NSRange(location: lineStart, length: 0)
    } else {
      // Continue the list with a fresh bullet on the next line.
      textView.textStorage.beginEditing()
      textView.textStorage.replaceCharacters(in: range, with: NSAttributedString(string: "\n• ", attributes: _defaultTypingAttributes))
      textView.textStorage.endEditing()
      textView.selectedRange = NSRange(location: range.location + 3, length: 0)
    }
    textView.typingAttributes = _defaultTypingAttributes
    textView.scrollRangeToVisible(textView.selectedRange)
    _updateSuggestions()
    return false
  }

  private func _updateSuggestions() {
    _refreshPlaceholder()
    guard !MoshroomStoreCaptureMode.enabled else { return }
    let items = _commandSuggestions()
    suggestionsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if items.isEmpty {
      suggestionsHeight.constant = 0
    } else {
      items.forEach { suggestionsStack.addArrangedSubview(_chip($0)) }
      suggestionsHeight.constant = min(76, UIFontMetrics(forTextStyle: .subheadline).scaledValue(for: 44))
    }
  }

  private func _chip(_ suggestion: Suggestion) -> UIButton {
    let isSnip: Bool = { if case .snip = suggestion { return true } else { return false } }()
    var cfg = UIButton.Configuration.plain()
    var attr = AttributeContainer()
    attr.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 15, weight: .medium), maximumPointSize: 26)
    attr.foregroundColor = UIColor.label
    cfg.attributedTitle = AttributedString(suggestion.label, attributes: attr)
    // Snips read in a red tint so they stand apart from plain commands.
    cfg.background.backgroundColor = isSnip
      ? UIColor.moshroomTint.withAlphaComponent(Moshstyle.faintTintAlpha) : .tertiarySystemFill
    cfg.background.cornerRadius = Moshstyle.cardRadius
    cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
    let b = UIButton(configuration: cfg)
    #if targetEnvironment(macCatalyst)
    b.preferredBehavioralStyle = .pad
    #endif
    b.addAction(UIAction { [weak self] _ in self?._applySuggestion(suggestion) }, for: .touchUpInside)
    return b
  }

  private func _commandSuggestions() -> [Suggestion] {
    guard let range = _commandTokenRange(), range.length > 0 else { return [] }
    let word = (textView.text as NSString).substring(with: range)
    let lower = word.lowercased()

    let commands = (Self._extraCommands + (offersLocalCommands ? Complete._allCommands() : []))
      .filter { $0.hasPrefix(word) && $0 != word }
      .map { Suggestion.command($0) }

    // Snips matched by their leaf name or full "folder/name" path (case-insensitive).
    let snips = MoshkitorSnips.flat()
      .filter { ($0.label as NSString).lastPathComponent.lowercased().hasPrefix(lower)
                || $0.label.lowercased().hasPrefix(lower) }
      .map { Suggestion.snip(label: $0.label, url: $0.url) }

    return Array((commands + snips).prefix(12))
  }

  // NSRange of the word at the cursor IF it sits in command position (line-leading), else nil.
  private func _commandTokenRange() -> NSRange? {
    guard textView.selectedRange.length == 0 else { return nil }
    let ns = textView.text as NSString
    let cursor = textView.selectedRange.location
    guard cursor <= ns.length else { return nil }

    func isSpace(_ i: Int) -> Bool {
      let c = ns.substring(with: NSRange(location: i, length: 1))
      return c == " " || c == "\t" || c == "\n"
    }

    var start = cursor
    while start > 0, !isSpace(start - 1) { start -= 1 }

    var i = start
    while i > 0 {
      let c = ns.substring(with: NSRange(location: i - 1, length: 1))
      if c == "\n" { break }
      if c != " " && c != "\t" { return nil }
      i -= 1
    }
    return NSRange(location: start, length: cursor - start)
  }

  private func _applySuggestion(_ suggestion: Suggestion) {
    guard let range = _commandTokenRange() else { return }
    let replacement: String
    switch suggestion {
    case .command(let c):
      replacement = c + " "
    case .snip(_, let url):
      replacement = MoshkitorSnips.content(of: url) ?? suggestion.label
    }
    // Mutate textStorage (not textView.text) so any inline attachments elsewhere survive.
    textView.textStorage.beginEditing()
    textView.textStorage.replaceCharacters(in: range, with: NSAttributedString(string: replacement, attributes: _defaultTypingAttributes))
    textView.textStorage.endEditing()
    let newCursor = range.location + (replacement as NSString).length
    textView.selectedRange = NSRange(location: newCursor, length: 0)
    textView.typingAttributes = _defaultTypingAttributes
    _updateSuggestions()
  }
}

// M O S H K I T O R   S N I P S
//
// Single source of truth for the on-disk snip tree: root-level `.sh` files plus one tier of
// folders that hold `.sh` snips. Used by both the Snips picker and the composer autocomplete.

enum MoshkitorSnips {
  typealias Snip = (name: String, url: URL)
  typealias Folder = (name: String, snips: [Snip])

  /// Where the snips live. With "Sync with iCloud" on (and an iCloud account present) it is the
  /// app's iCloud Drive folder, the one every device of the user shares; otherwise the local
  /// Documents folder. The gallery, the editor and the completion strip all resolve it here, so
  /// they can never disagree about which folder they mean.
  static var root: URL? {
    let fm = FileManager.default
    if MoshroomICloudSyncEnabled(), fm.ubiquityIdentityToken != nil, let cloud = _cloudRoot() {
      return cloud
    }
    return MoshroomPaths.localSnippetsLocationURL()
  }

  // The completion strip asks on every keystroke, and looking the container up can be slow while
  // iCloud is unreachable: a miss is remembered for a while instead of asked again each time.
  private static var _cloudRootChecked: (at: Date, url: URL?)?
  private static func _cloudRoot() -> URL? {
    if let checked = _cloudRootChecked, checked.url != nil || Date().timeIntervalSince(checked.at) < 30 {
      return checked.url
    }
    let fm = FileManager.default
    var url = MoshroomPaths.iCloudSnippetsLocationURL()
    if let found = url, !fm.fileExists(atPath: found.path) {
      try? fm.createDirectory(at: found, withIntermediateDirectories: true)
      if !fm.fileExists(atPath: found.path) { url = nil }
    }
    _cloudRootChecked = (Date(), url)
    return url
  }

  /// A folder's visible entries under their REAL names. A file iCloud has not downloaded yet can be
  /// listed as a hidden ".name.icloud" placeholder: it is shown as "name" and asked for, so a snip
  /// made on another device appears at once and is readable a moment later.
  private static func _entries(of dir: URL) -> [URL] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
    var seen = Set<String>()
    var out: [URL] = []
    for raw in names {
      var name = raw
      if raw.hasPrefix("."), raw.hasSuffix(".icloud"), raw.count > 8 {
        name = String(raw.dropFirst().dropLast(7))
        try? fm.startDownloadingUbiquitousItem(at: dir.appendingPathComponent(name))
      } else if raw.hasPrefix(".") {
        continue
      }
      if seen.insert(name).inserted { out.append(dir.appendingPathComponent(name)) }
    }
    return out.sorted { $0.lastPathComponent < $1.lastPathComponent }
  }

  /// A snip's text, or nil while iCloud is still bringing the file down (the download is asked for).
  static func content(of url: URL) -> String? {
    if let text = try? String(contentsOf: url, encoding: .utf8) { return text }
    try? FileManager.default.startDownloadingUbiquitousItem(at: url)
    return nil
  }

  static func grouped() -> (root: [Snip], folders: [Folder]) {
    var root: [Snip] = []
    var folders: [Folder] = []
    guard let dir = self.root else { return (root, folders) }
    for entry in _entries(of: dir) {
      var isDir: ObjCBool = false
      FileManager.default.fileExists(atPath: entry.path, isDirectory: &isDir)
      if isDir.boolValue {
        let snips = _entries(of: entry)
          .filter { $0.pathExtension == "sh" }
          .map { (name: $0.deletingPathExtension().lastPathComponent, url: $0) }
        if !snips.isEmpty { folders.append((name: entry.lastPathComponent, snips: snips)) }
      } else if entry.pathExtension == "sh" {
        root.append((name: entry.deletingPathExtension().lastPathComponent, url: entry))
      }
    }
    return (root, folders)
  }

  // MARK: SNIPSYNC-BEGIN
  /// Snips written before they lived in iCloud (or while sync was off, or while iCloud could not be
  /// reached) sit in the local folder, which no other device can see: that is why they never synced.
  /// Every sync pass COPIES into the iCloud folder each local snip that is new or was changed since
  /// it was last taken along. Nothing is deleted and nothing is overwritten: a name that already
  /// holds different text there is kept beside it as "name-local". A snip already taken along is
  /// remembered by its local modification time, so one deleted on another device is not brought
  /// back by its old local copy. Returns false when a file has to wait for the next pass.
  @discardableResult
  static func adopt(from local: URL, into cloud: URL, record: inout [String: Double]) -> Bool {
    let fm = FileManager.default
    guard fm.fileExists(atPath: local.path) else { return true }
    try? fm.createDirectory(at: cloud, withIntermediateDirectories: true)
    // RELATIVE paths, from the folder itself: URL-based walks can answer under another spelling of
    // the same folder (/var and /private/var on iOS), and a prefix cut then matches nothing.
    guard fm.fileExists(atPath: cloud.path), let walker = fm.enumerator(atPath: local.path) else { return false }
    var complete = true
    var copied = 0
    while let relative = walker.nextObject() as? String {
      if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
      let file = local.appendingPathComponent(relative)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue else { continue }
      let modified = ((try? fm.attributesOfItem(atPath: file.path)[.modificationDate]) as? Date)?
        .timeIntervalSince1970 ?? 0
      if let taken = record[relative], modified <= taken { continue }
      let target = cloud.appendingPathComponent(relative)
      let folder = target.deletingLastPathComponent()
      let placeholder = folder.appendingPathComponent("." + target.lastPathComponent + ".icloud")
      if fm.fileExists(atPath: placeholder.path) {
        // Another device already has this name, and its text is not here yet to compare with.
        try? fm.startDownloadingUbiquitousItem(at: target)
        complete = false
        continue
      }
      do {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let mine = try Data(contentsOf: file)
        if !fm.fileExists(atPath: target.path) {
          try mine.write(to: target, options: .atomic)
          copied += 1
        } else {
          guard let theirs = try? Data(contentsOf: target) else { complete = false; continue }
          if mine != theirs {
            let ext = target.pathExtension
            let stem = target.deletingPathExtension().lastPathComponent + "-local"
            let beside = folder.appendingPathComponent(ext.isEmpty ? stem : stem + "." + ext)
            if (try? Data(contentsOf: beside)) != mine {
              try mine.write(to: beside, options: .atomic)
              copied += 1
            }
          }
        }
        record[relative] = modified
      } catch {
        MoshLog.log("sync", "snips: a local snip could not be copied into iCloud (\(error.localizedDescription))")
        complete = false
      }
    }
    if copied > 0 || !complete {
      MoshLog.log("sync", "snips: \(copied) local snips copied into iCloud, complete=\(complete)")
    }
    return complete
  }

  /// The other direction, for the moment sync is switched OFF: the snips shown from then on are the
  /// local ones, so what iCloud holds is copied down first (it is the newer truth: every local snip
  /// was already taken up). Local snips that iCloud does not have are left alone.
  static func mirror(from cloud: URL, into local: URL, record: inout [String: Double]) {
    let fm = FileManager.default
    guard fm.fileExists(atPath: cloud.path), let walker = fm.enumerator(atPath: cloud.path) else { return }
    try? fm.createDirectory(at: local, withIntermediateDirectories: true)
    while let relative = walker.nextObject() as? String {
      if relative.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { continue }
      let file = cloud.appendingPathComponent(relative)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue,
            let theirs = try? Data(contentsOf: file) else { continue }
      let target = local.appendingPathComponent(relative)
      if (try? Data(contentsOf: target)) == theirs { continue }
      try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      guard (try? theirs.write(to: target, options: .atomic)) != nil else { continue }
      // Not a local edit: the next time sync is on, this copy must not go up as a "-local" twin.
      record[relative] = ((try? fm.attributesOfItem(atPath: target.path)[.modificationDate]) as? Date)?
        .timeIntervalSince1970 ?? Date().timeIntervalSince1970
    }
  }
  // MARK: SNIPSYNC-END

  private static let adoptedKey = "MoshroomSnipsTakenIntoCloud"

  /// One sync pass's worth of `adopt`, for the app's own two folders.
  @discardableResult
  static func adoptLocalIntoCloud() -> Bool {
    guard MoshroomICloudSyncEnabled(), FileManager.default.ubiquityIdentityToken != nil,
          let cloud = MoshroomPaths.iCloudSnippetsLocationURL(),
          let local = MoshroomPaths.localSnippetsLocationURL() else { return false }
    var record = (UserDefaults.standard.dictionary(forKey: adoptedKey) as? [String: Double]) ?? [:]
    let complete = adopt(from: local, into: cloud, record: &record)
    UserDefaults.standard.set(record, forKey: adoptedKey)
    return complete
  }

  /// Sync was just switched off (Settings).
  static func keepCloudSnipsLocally() {
    guard FileManager.default.ubiquityIdentityToken != nil,
          let cloud = MoshroomPaths.iCloudSnippetsLocationURL(),
          let local = MoshroomPaths.localSnippetsLocationURL() else { return }
    var record = (UserDefaults.standard.dictionary(forKey: adoptedKey) as? [String: Double]) ?? [:]
    mirror(from: cloud, into: local, record: &record)
    UserDefaults.standard.set(record, forKey: adoptedKey)
  }

  // Every snip flattened to (label, url): "name" for root snips, "folder/name" for nested.
  static func flat() -> [(label: String, url: URL)] {
    let g = grouped()
    return g.root.map { (label: $0.name, url: $0.url) }
      + g.folders.flatMap { folder in folder.snips.map { (label: "\(folder.name)/\($0.name)", url: $0.url) } }
  }
}

// MARK: - Moshkitor's snippet gallery (accordion)
//
// Reads local snippets straight from disk: root-level `.moshroom/snippets/*.sh` first, then
// every nested folder that holds snips (shown by its full relative path, one open at a
// time, no indent). Tap inserts; swipe edits/deletes; `+` creates a brand-new snip in a
// dedicated editor (independent of the composer text).

final class MoshkitorSnipsPicker: UITableViewController {

  private enum Row {
    case folder(name: String, expanded: Bool)
    case snip(name: String, url: URL)
  }

  private struct Folder { let name: String; let snips: [(name: String, url: URL)] }

  private var rootSnips: [(name: String, url: URL)] = []
  private var folders: [Folder] = []
  private var expandedFolder: String?
  private var rows: [Row] = []

  private let onPick: (String) -> Void

  init(onPick: @escaping (String) -> Void) {
    self.onPick = onPick
    super.init(style: .plain)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = "Snips"
    navigationItem.leftBarButtonItem = moshNavChipBarItem(icon: "xmark", label: "Close", target: self, action: #selector(close))
    navigationItem.rightBarButtonItem = moshNavChipBarItem(icon: "plus", label: "New snip", target: self, action: #selector(newSnip))
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "c")
    _reloadFromDisk()
  }

  // One level only: root-level `.sh` files, plus one tier of
  // folders each holding their own `.sh` snips.
  private func _reloadFromDisk() {
    let g = MoshkitorSnips.grouped()
    rootSnips = g.root
    folders = g.folders.map { Folder(name: $0.name, snips: $0.snips) }
    _rebuildRows()
  }

  private func _rebuildRows() {
    rows = rootSnips.map { .snip(name: $0.name, url: $0.url) }
    for folder in folders {
      let expanded = folder.name == expandedFolder
      rows.append(.folder(name: folder.name, expanded: expanded))
      if expanded { rows.append(contentsOf: folder.snips.map { .snip(name: $0.name, url: $0.url) }) }
    }
    tableView.reloadData()
  }

  @objc private func close() { dismiss(animated: true) }

  @objc private func newSnip() {
    let editor = MoshkitorSnipEditor(existingURL: nil, name: "", content: "") { [weak self] in self?._reloadFromDisk() }
    navigationController?.pushViewController(editor, animated: true)
  }

  private func _editSnip(_ url: URL) {
    // Never open the editor on text that could not be read (a snip iCloud is still downloading):
    // saving it would replace the real snip with an empty one.
    guard let content = MoshkitorSnips.content(of: url) else {
      let alert = UIAlertController(title: "Still downloading", message: "This snip is coming from iCloud. Try again in a moment.", preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "OK", style: .default))
      present(alert, animated: true)
      return
    }
    let editor = MoshkitorSnipEditor(existingURL: url, name: MoshkitorSnipEditor.displayName(for: url), content: content) { [weak self] in
      self?._reloadFromDisk()
    }
    navigationController?.pushViewController(editor, animated: true)
  }

  // MARK: Table

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { rows.count }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "c", for: indexPath)
    var config = cell.defaultContentConfiguration()
    switch rows[indexPath.row] {
    case .folder(let name, let expanded):
      config.text = name
      config.image = UIImage(systemName: "folder")
      config.textProperties.font = .systemFont(ofSize: 16, weight: .semibold)
      cell.contentConfiguration = config
      let chevron = UIImageView(image: UIImage(systemName: expanded ? "chevron.down" : "chevron.right"))
      chevron.tintColor = .tertiaryLabel
      cell.accessoryView = chevron
    case .snip(let name, _):
      config.text = name
      cell.contentConfiguration = config
      cell.accessoryView = nil
    }
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    switch rows[indexPath.row] {
    case .folder(let name, _):
      expandedFolder = (expandedFolder == name) ? nil : name   // accordion: only one open
      _rebuildRows()
    case .snip(_, let url):
      if let content = MoshkitorSnips.content(of: url) {
        onPick(content)
        dismiss(animated: true)
      }
    }
  }

  override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
    guard case .snip(_, let url) = rows[indexPath.row] else { return nil }

    let edit = UIContextualAction(style: .normal, title: "Edit") { [weak self] _, _, done in
      self?._editSnip(url); done(true)
    }
    edit.backgroundColor = .systemGray

    let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
      self?._confirmDelete(url, done: done)
    }
    delete.backgroundColor = .moshroomTint

    return UISwipeActionsConfiguration(actions: [delete, edit])
  }

  // The same two actions for a pointer: a mouse cannot reveal swipe actions on the Mac.
  override func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                          point: CGPoint) -> UIContextMenuConfiguration? {
    guard case .snip(_, let url) = rows[indexPath.row] else { return nil }
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      UIMenu(children: [
        UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { _ in self?._editSnip(url) },
        UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
          self?._confirmDelete(url, done: { _ in })
        },
      ])
    }
  }

  private func _confirmDelete(_ url: URL, done: @escaping (Bool) -> Void) {
    let prompt = MoshDeletePrompt(name: url.deletingPathExtension().lastPathComponent, what: "this snip") {}
    let alert = UIAlertController(title: prompt.title, message: prompt.message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false) })
    alert.addAction(UIAlertAction(title: prompt.confirmTitle, style: .destructive) { [weak self] _ in
      try? FileManager.default.removeItem(at: url)
      self?._reloadFromDisk()
      done(true)
    })
    present(alert, animated: true)
  }
}

// MARK: - Snip editor (create + edit, independent of the composer)

final class MoshkitorSnipEditor: UIViewController {

  private let nameField = UITextField()
  private let contentView = UITextView()
  private let existingURL: URL?
  private let onSaved: () -> Void

  init(existingURL: URL?, name: String, content: String, onSaved: @escaping () -> Void) {
    self.existingURL = existingURL
    self.onSaved = onSaved
    super.init(nibName: nil, bundle: nil)
    nameField.text = name
    contentView.text = content
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  // "folder/name" for a snip in a folder, or just "name" at the root (one level).
  static func displayName(for url: URL) -> String {
    let name = url.deletingPathExtension().lastPathComponent
    guard let root = MoshkitorSnips.root else { return name }
    let parent = url.deletingLastPathComponent().standardizedFileURL
    if parent == root.standardizedFileURL { return name }
    return "\(parent.lastPathComponent)/\(name)"
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    title = existingURL == nil ? "New snip" : "Edit snip"
    navigationItem.rightBarButtonItem = moshNavChipLabelItem(title: "Save", target: self, action: #selector(save))

    nameField.placeholder = "name  or  folder/name"
    nameField.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
    nameField.autocapitalizationType = .none
    nameField.autocorrectionType = .no
    nameField.clearButtonMode = .whileEditing
    nameField.borderStyle = .roundedRect
    nameField.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(nameField)

    contentView.font = .monospacedSystemFont(ofSize: 16, weight: .regular)
    contentView.autocapitalizationType = .none
    contentView.autocorrectionType = .no
    contentView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
    contentView.layer.borderColor = UIColor.separator.cgColor
    contentView.layer.borderWidth = 1
    contentView.layer.cornerRadius = 8
    contentView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(contentView)

    NSLayoutConstraint.activate([
      nameField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
      nameField.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
      nameField.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),

      contentView.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 12),
      contentView.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
      contentView.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
      contentView.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -12),
    ])
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if (nameField.text ?? "").isEmpty { nameField.becomeFirstResponder() } else { contentView.becomeFirstResponder() }
  }

  @objc private func save() {
    guard let raw = nameField.text?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
          let root = MoshkitorSnips.root else {
      _alert(title: "Name required"); return
    }
    // One level only: "folder/name" or "name".
    let parts = raw.split(separator: "/", maxSplits: 1).map(String.init)
    let folder = parts.count == 2 ? parts[0] : nil
    let name = parts.count == 2 ? parts[1] : parts[0]
    guard !name.isEmpty, !name.contains("/") else {
      _alert(title: "Use one level", message: "Name it \"name\" or \"folder/name\"."); return
    }
    // "." and ".." would land the file outside the snips folder (or hide it).
    let nameParts = [folder, name].compactMap { $0?.trimmingCharacters(in: .whitespaces) }
    guard !nameParts.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else {
      _alert(title: "Pick another name", message: "A name can't be empty or start with a dot."); return
    }
    let dir = folder.map { root.appendingPathComponent($0) } ?? root
    let newURL = dir.appendingPathComponent(name + ".sh")

    // The same snip under a new spelling ("Deploy" → "deploy" on a case-insensitive disk) is a rename,
    // not a collision: writing the new name and deleting the old one there deleted the snip itself.
    let fm = FileManager.default
    let isSelf = existingURL.map { Self._sameFile($0, newURL) } ?? false
    if fm.fileExists(atPath: newURL.path), !isSelf {
      let alert = UIAlertController(title: "Replace \"\(raw)\"?",
                                    message: "A snip with that name already exists. Saving replaces it.",
                                    preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
      alert.addAction(UIAlertAction(title: "Replace", style: .destructive) { [weak self] _ in
        self?._write(to: newURL, in: dir, isSelf: false)
      })
      present(alert, animated: true)
      return
    }
    _write(to: newURL, in: dir, isSelf: isSelf)
  }

  private func _write(to newURL: URL, in dir: URL, isSelf: Bool) {
    let fm = FileManager.default
    let content = contentView.text ?? ""
    do {
      try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      if isSelf, let old = existingURL, old.standardizedFileURL.path != newURL.standardizedFileURL.path {
        // Case-only rename of the same file: update it in place, then rename it.
        try content.write(to: old, atomically: true, encoding: .utf8)
        try fm.moveItem(at: old, to: newURL)
      } else {
        try content.write(to: newURL, atomically: true, encoding: .utf8)
        // Renamed/moved: drop the old file.
        if !isSelf, let old = existingURL, old.standardizedFileURL != newURL.standardizedFileURL {
          try? fm.removeItem(at: old)
        }
      }
    } catch {
      _alert(title: "Couldn't save", message: error.localizedDescription); return
    }
    onSaved()
    navigationController?.popViewController(animated: true)
  }

  // Two URLs naming one file on disk (what a case-insensitive volume does with "A.sh" and "a.sh").
  private static func _sameFile(_ a: URL, _ b: URL) -> Bool {
    if a.standardizedFileURL == b.standardizedFileURL { return true }
    let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
    guard let ia = try? a.resourceValues(forKeys: key).fileResourceIdentifier,
          let ib = try? b.resourceValues(forKeys: key).fileResourceIdentifier else { return false }
    return ia.isEqual(ib)
  }

  private func _alert(title: String, message: String? = nil) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "OK", style: .default))
    present(alert, animated: true)
  }
}

/// The composer's container: a sheet it presents (Snips, the file picker, an alert) is dismissed
/// THROUGH this controller, which is the one place that sees every such dismissal end, cancelled or
/// not, and the moment the editor has to take the keyboard back.
final class MoshkitorNavigationController: UINavigationController {
  override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
    // With nothing presented of its own this call closes the composer itself (UIKit forwards it to
    // the presenting controller): nothing to restore then.
    guard presentedViewController != nil else {
      super.dismiss(animated: flag, completion: completion)
      return
    }
    super.dismiss(animated: flag) { [weak self] in
      completion?()
      (self?.viewControllers.first as? MoshkitorComposer)?.restoreFocusIfNeeded("sheet closed")
    }
  }
}

// MARK: - Opening Moshkitor

extension SpaceController {
  // Opened by the Moshkeys compose button, by the hardware keyboard once typing exceeds a
  // single probe keystroke, or by a tap on the terminal's input line (the cursor row — see
  // the tap dispatch in WKWebView.swift/term.js). Long-press select/copy is untouched.
  func openMoshkitor(seed: String = "", pasteOnOpen: Bool = false) {
    // The composer owns the whole screen, on every device — writing to the agent is the main event,
    // and a sheet (iPhone) or centered card (iPad) wastes canvas. Close is the ✕ up top. Presenting
    // instantly also keeps the hardware-keyboard guarantee: with a seed, the editor must be on
    // screen and first responder immediately, or the next keystroke lands with no responder and Mac
    // Catalyst beeps (and drops the key). See moshroomPresentFullScreen for the rest of the rules.
    moshroomPresentFullScreen(from: self) {
      guard let device = currentDevice else { return nil }
      MoshkitorComposer.pruneDrafts(keeping: Set(moshroomTabs().map { $0.key }))
      let composer = MoshkitorComposer(device: device, tabKey: currentTerm()?.meta.key, seed: seed,
                                       connectedHost: currentTerm()?.moshroomUploadHost,
                                       offersLocalCommands: currentTerm()?.moshroomIsFreshShell ?? true,
                                       pasteOnAppear: pasteOnOpen)
      if let term = currentTerm(), term.moshroomIsTmuxSession, !device.readingLine {
        composer.canSendToTmux = { [weak term] in term?.moshroomTmuxReadyForInput == true }
      }
      composer.onSend = { [weak self] command in
        // The user ran something in this tab → the terminal now has content; don't pop Quick Connect back.
        self?.currentTerm()?.moshroomUserHasInteracted = true
        // Catch an `ssh`/`mosh` typed here so the next attachment uploads to that host.
        self?.noteConnectionCommand(command)
      }
      return MoshkitorNavigationController(rootViewController: composer)
    }
  }

  // Cmd+V while no composer is up: everything the user SENDS goes through Moshkitor, so a paste
  // opens the composer and drops the clipboard in (see viewDidAppear → smartPaste), rather than
  // injecting into the read-only transcript. No-op on an empty clipboard so a stray Cmd+V is quiet.
  func openMoshkitorPasting() {
    let pb = UIPasteboard.general
    guard pb.hasStrings || pb.hasImages || pb.hasURLs || pb.contains(pasteboardTypes: [UTType.pdf.identifier]) else { return }
    openMoshkitor(pasteOnOpen: true)
  }

  // Settings = the built-in config screen (same as the `config` command), so everything
  // lives in one place.
  func openSettings() {
    moshroomCloseQuickKeys()
    showConfigAction()
  }
}

// MARK: - Hardware keyboard routing (Bluetooth)
//
// In keyboard-less terminal mode SpaceController is the first responder, so it receives
// hardware key presses. We route them so single-key TUI reactions keep working while
// real typing flows into Moshkitor:
//
//   • control combos / Return / Tab / Esc / arrows / Backspace  → straight to the agent
//   • the first printable keystroke                              → live to the agent (a probe)
//   • a second printable keystroke in quick succession          → open Moshkitor seeded with
//                                                                  both chars (the probe is erased)
//
// Send from Moshkitor with Ctrl+Enter (Enter inserts a newline).

enum MoshroomKeyboard {
  private static var pendingChar: String?
  private static var resetItem: DispatchWorkItem?

  @discardableResult
  static func handle(_ presses: Set<UIPress>, device: TermDevice?, openComposer: (String) -> Void) -> Bool {
    guard let key = presses.first(where: { $0.key != nil })?.key else { return false }
    let mods = key.modifierFlags

    // Leave ⌘ shortcuts (new tab, etc.) to the terminal core.
    if mods.contains(.command) { return false }

    // Arrows, navigation and function keys, by KEY CODE and with their modifiers encoded the xterm
    // way. First, because for these keys UIKit reports names ("UIKeyInputLeftArrow") or private-use
    // characters as their text: read as text, Ctrl+Left became ^U (erase the line) and PageUp typed
    // its own name into the session.
    if let bytes = navigationBytes(for: key.keyCode, modifiers: mods,
                                   applicationCursor: device?.moshroomApplicationCursor ?? false) {
      device?.write(bytes)
      _clearPending()
      return true
    }

    // Ctrl-combos pass through as their control byte.
    if mods.contains(.control) {
      guard let bytes = _controlBytes(for: key) else { return false }
      device?.write(bytes)
      _clearPending()
      return true
    }

    // Non-text keys go live to the agent/TUI.
    if let bytes = _specialBytes(for: key) {
      device?.write(bytes)
      _clearPending()
      return true
    }

    // Printable text.
    let text = key.characters
    guard isTypable(text) else { return false }

    if let first = pendingChar {
      // Second keystroke: hand off to Moshkitor, erasing the probe char already sent.
      _clearPending()
      device?.write("\u{7F}")
      openComposer(first + text)
    } else {
      // First keystroke: live to the agent, remembered briefly.
      device?.write(text)
      _setPending(text)
    }
    return true
  }

  /// Text a key may type: not empty, not a line break, and never one of the names or private-use
  /// characters UIKit reports for keys that have no character (F-keys, Home, an unmapped key).
  static func isTypable(_ text: String) -> Bool {
    guard !text.isEmpty, !(text.first?.isNewline ?? true), !text.hasPrefix("UIKeyInput") else { return false }
    return !text.unicodeScalars.contains { (0xE000...0xF8FF).contains($0.value) }
  }

  /// The xterm sequence for an arrow, navigation or function key, or nil for any other key.
  /// Modifiers ride as xterm's parameter (1 + Shift 1 + Alt 2 + Ctrl 4, e.g. Ctrl+Left = ESC[1;5D).
  /// Unmodified arrows (and Home/End) follow the cursor-key mode the program asked for: SS3 in
  /// application mode, CSI otherwise. Shared by the hardware keyboard and the quick-key arrows.
  static func navigationBytes(for code: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags,
                              applicationCursor: Bool) -> String? {
    let isArrow = [.keyboardUpArrow, .keyboardDownArrow, .keyboardLeftArrow, .keyboardRightArrow,
                   .keyboardHome, .keyboardEnd].contains(code)
    let relevant = modifiers.intersection([.shift, .alternate, .control])
    // Option+Left/Right is word motion, as the Mac terminals send it: ESC b / ESC f is bound by
    // readline and understood by the agent TUIs, while an unbound ESC[1;3D prints ";3D" at a bash
    // prompt. Shift alone on an arrow stays a plain arrow (what it always sent), for the same reason.
    if relevant == .alternate, code == .keyboardLeftArrow { return "\u{1B}b" }
    if relevant == .alternate, code == .keyboardRightArrow { return "\u{1B}f" }
    var m = 1
    if modifiers.contains(.shift), !(isArrow && relevant == .shift) { m += 1 }
    if modifiers.contains(.alternate) { m += 2 }
    if modifiers.contains(.control) { m += 4 }

    // CSI <final> / SS3 <final> keys: arrows, Home, End and F1-F4.
    func letter(_ final: String, ss3WhenPlain: Bool) -> String {
      if m > 1 { return "\u{1B}[1;\(m)\(final)" }
      return ss3WhenPlain ? "\u{1B}O\(final)" : "\u{1B}[\(final)"
    }
    // CSI <n> ~ keys: Insert, Delete, PageUp/Down and F5-F12.
    func tilde(_ n: Int) -> String {
      m > 1 ? "\u{1B}[\(n);\(m)~" : "\u{1B}[\(n)~"
    }

    switch code {
    case .keyboardUpArrow: return letter("A", ss3WhenPlain: applicationCursor)
    case .keyboardDownArrow: return letter("B", ss3WhenPlain: applicationCursor)
    case .keyboardRightArrow: return letter("C", ss3WhenPlain: applicationCursor)
    case .keyboardLeftArrow: return letter("D", ss3WhenPlain: applicationCursor)
    case .keyboardHome: return letter("H", ss3WhenPlain: applicationCursor)
    case .keyboardEnd: return letter("F", ss3WhenPlain: applicationCursor)
    case .keyboardF1: return letter("P", ss3WhenPlain: true)
    case .keyboardF2: return letter("Q", ss3WhenPlain: true)
    case .keyboardF3: return letter("R", ss3WhenPlain: true)
    case .keyboardF4: return letter("S", ss3WhenPlain: true)
    case .keyboardInsert: return tilde(2)
    case .keyboardDeleteForward: return tilde(3)
    case .keyboardPageUp: return tilde(5)
    case .keyboardPageDown: return tilde(6)
    case .keyboardF5: return tilde(15)
    case .keyboardF6: return tilde(17)
    case .keyboardF7: return tilde(18)
    case .keyboardF8: return tilde(19)
    case .keyboardF9: return tilde(20)
    case .keyboardF10: return tilde(21)
    case .keyboardF11: return tilde(23)
    case .keyboardF12: return tilde(24)
    default: return nil
    }
  }

  private static func _setPending(_ s: String) {
    pendingChar = s
    resetItem?.cancel()
    let item = DispatchWorkItem { pendingChar = nil }
    resetItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9, execute: item)
  }

  private static func _clearPending() {
    resetItem?.cancel()
    resetItem = nil
    pendingChar = nil
  }

  // Return / Tab / Esc / Backspace (the arrows live in navigationBytes). Shift+Tab is the backtab
  // agent TUIs use to cycle backwards.
  private static func _specialBytes(for key: UIKey) -> String? {
    switch key.keyCode {
    case .keyboardReturnOrEnter, .keypadEnter: return "\r"
    case .keyboardTab: return key.modifierFlags.contains(.shift) ? "\u{1B}[Z" : "\t"
    case .keyboardEscape: return "\u{1B}"
    case .keyboardDeleteOrBackspace: return "\u{7F}"
    default: return nil
    }
  }

  static func _controlBytes(for key: UIKey) -> String? {
    // One real character only: a key with no character reports a name ("UIKeyInput…") whose first
    // letter would otherwise be folded into a control byte.
    MoshroomControlKey.bytes(for: key.charactersIgnoringModifiers)
  }
}

// MARK: - Who holds the keyboard

extension UIResponder {
  private static weak var _moshroomFound: UIResponder?

  /// The responder that currently reads the keyboard, or nil when nothing does.
  static var moshroomCurrentFirst: UIResponder? {
    _moshroomFound = nil
    UIApplication.shared.sendAction(#selector(_moshroomReportFirst(_:)), to: nil, from: nil, for: nil)
    return _moshroomFound
  }

  @objc private func _moshroomReportFirst(_ sender: Any?) { UIResponder._moshroomFound = self }
}
