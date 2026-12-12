// Copyright (C) 2026 Moshroom. Licensed under GPLv3; see COPYING.

import SwiftUI
import UIKit

enum Moshtour {
  static let version = 1
  static let versionKey = "MoshroomWelcomeTourVersion"
  static var hasBeenSeen: Bool { UserDefaults.standard.integer(forKey: versionKey) >= version }
  enum Finish { case close, addHost, keys }
}

final class MoshtourModel: ObservableObject {
  @Published var step = 0
  @Published var usesMosh = false
  @Published var usesTmux = true
  @Published var showDetails = false
  @Published var hostCount: Int
  let simulatedEmpty: Bool
  var finish: (Moshtour.Finish) -> Void = { _ in }
  private var observers: [NSObjectProtocol] = []
  private let countHosts: () -> Int

  init(countHosts: @escaping () -> Int) {
    self.countHosts = countHosts
    simulatedEmpty = MoshroomDevelopment.enabled("tour-no-hosts")
    hostCount = simulatedEmpty ? 0 : countHosts()
    for name in [HostsCloudMirror.didChangeNotification, HostsCloudMirror.didSaveNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self, !self.simulatedEmpty else { return }
        self.hostCount = self.countHosts()
      })
    }
  }
  // On the last page with no hosts, Return picks the main action, Add a host.
  var lastPageAddsHost: Bool { hostCount == 0 && !simulatedEmpty }
  func next() {
    if step < 5 { step += 1; showDetails = false }
    else { finish(lastPageAddsHost ? .addHost : .close) }
  }
  func back() { if step > 0 { step -= 1; showDetails = false } }
  func choose(_ number: Int) {
    if step == 2 {
      if number < 3 { usesMosh = number == 2 } else { usesTmux.toggle() }
    } else if step == 3 {
      MoshroomTyping.shared.select(MoshroomTypingMode.allCases[number - 1])
    }
  }
  deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

final class MoshtourController: UIHostingController<MoshtourView> {
  let model: MoshtourModel
  init(model: MoshtourModel) {
    self.model = model
    super.init(rootView: MoshtourView(model: model))
  }
  @MainActor required dynamic init?(coder aDecoder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override var canBecomeFirstResponder: Bool { true }
  override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); becomeFirstResponder() }
  override var keyCommands: [UIKeyCommand]? {
    [(UIKeyCommand.inputRightArrow, "next"), ("\r", "next"), (UIKeyCommand.inputLeftArrow, "back"),
     (UIKeyCommand.inputEscape, "close"), ("1", "1"), ("2", "2"), ("3", "3")].map { input, action in
      let key = UIKeyCommand(title: "", action: #selector(navigate(_:)), input: input, modifierFlags: [], propertyList: action)
      key.wantsPriorityOverSystemBehavior = true
      return key
    }
  }
  @objc private func navigate(_ command: UIKeyCommand) {
    switch command.propertyList as? String {
    case "next": model.next()
    case "back": model.back()
    case "close": model.finish(.close)
    case "1": model.choose(1)
    case "2": model.choose(2)
    case "3": model.choose(3)
    default: break
    }
  }
}

struct MoshtourView: View {
  @ObservedObject var model: MoshtourModel
  @ObservedObject private var typing = MoshroomTyping.shared
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var typeSize
  private let ground = Color(UIColor.moshroomBackground)

  private var title: String {
    switch model.step {
    case 0: return "Open your first terminal"
    case 1: return "One host, many projects"
    case 2: return "Pick a connection"
    case 3: return "Choose how to type"
    case 4: return "Send files with your text"
    default: return model.hostCount == 0 ? "Add your server" : "Ready to connect"
    }
  }

  private var subtitle: String {
    switch model.step {
    case 0: return "Use SSH to reach a computer you already have. Your shell and tools run there."
    case 1: return "Save a server as a host. Add a project for each folder you want to open in one tap."
    case 2: return "Try the options below. Choose SSH or Mosh when connecting, and set up tmux per host."
    case 3: return "Your choice takes effect now. Change it anytime in Settings › Terminal."
    case 4: return "Attach an image, PDF or code file in Composer. Sending uploads it to this tab’s host and inserts its path."
    default: return model.hostCount == 0
      ? "Have the host address, username and a password or SSH key ready."
      : "\(model.hostCount) saved \(model.hostCount == 1 ? "host" : "hosts"). Open a new tab and choose a host or project to connect."
    }
  }

  var body: some View {
    GeometryReader { geometry in
      let short = geometry.size.height < 500
      let wide = geometry.size.width >= 740 && !typeSize.isAccessibilitySize
      let inset: CGFloat = geometry.size.width < 375 ? 16 : 24
      let width = min(960, max(0, geometry.size.width - 2 * inset))
      VStack(spacing: 0) {
        HStack(spacing: 9) {
          MoshMushroomGlyph(style: .solid).frame(width: 21, height: 23).accessibilityHidden(true)
          Text("Moshroom").font(.headline).lineLimit(1).minimumScaleFactor(0.75)
          Spacer(minLength: 4)
          Button { model.finish(.close) } label: {
            MoshNavGlyph(systemName: "xmark")
          }
          .buttonStyle(.plain)
          .moshCatalystPlainButtons()
          .accessibilityLabel("Skip welcome tour")
          .accessibilityIdentifier("tour.skip")
        }
        .padding(.horizontal, inset)
        .padding(.vertical, short ? 2 : 8)

        ScrollView {
          let layout = wide ? AnyLayout(HStackLayout(alignment: .center, spacing: 36))
                            : AnyLayout(VStackLayout(alignment: .leading, spacing: 20))
          layout {
            if !short && !typeSize.isAccessibilitySize {
              illustration(height: wide ? 320 : min(218, max(158, geometry.size.height * 0.26)))
                .dynamicTypeSize(.large)
                .accessibilityHidden(true)
                .frame(maxWidth: wide ? width * 0.44 : .infinity)
            }
            VStack(alignment: .leading, spacing: short ? 10 : 16) {
              VStack(alignment: .leading, spacing: 8) {
                Text(title)
                  .font(.system(short ? .title2 : .largeTitle, design: .rounded).bold())
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityAddTraits(.isHeader)
                  .accessibilityIdentifier("tour.title")
                Text(subtitle)
                  .font(.body)
                  .foregroundStyle(.secondary)
                  .fixedSize(horizontal: false, vertical: true)
              }
              pageControls(width: wide && !short ? width * 0.56 - 36 : width)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
          }
          .frame(maxWidth: wide && !short ? 960 : 540)
          .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - (short ? 132 : 164)))
          .padding(.horizontal, inset)
          .padding(.vertical, short ? 6 : 12)
        }
        // Each page begins at the top even if the previous one was scrolled to its details.
        .id(model.step)
        .contentShape(Rectangle())
        .scrollBounceBehavior(.basedOnSize)
        .simultaneousGesture(DragGesture(minimumDistance: 50).onEnded { gesture in
          guard abs(gesture.translation.width) > abs(gesture.translation.height) * 2 else { return }
          if gesture.translation.width < 0 {
            if model.step < 5 { model.next() }
          } else { model.back() }
        })

        footer
          .id(model.step == 5)
          .frame(maxWidth: wide && !short ? 960 : 540)
          .padding(.horizontal, inset)
          .padding(.vertical, short ? 4 : 12)
          .frame(maxWidth: .infinity)
          .background(ground)
          .overlay(alignment: .top) { Divider() }
          .zIndex(1)
      }
      .background(ground.ignoresSafeArea())
    }
    .preferredColorScheme(.dark)
    .tint(.moshTint)
    .onChange(of: model.step) { _, _ in UIAccessibility.post(notification: .screenChanged, argument: title) }
  }

  private var footer: some View {
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(spacing: 12))
      : AnyLayout(HStackLayout(spacing: 16))
    return layout {
      HStack(spacing: 8) {
        if model.step > 0 {
          Button { model.back() } label: {
            Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium))
              .frame(width: 44, height: 44)
              .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .moshCatalystPlainButtons()
          .accessibilityLabel("Previous page")
          .accessibilityIdentifier("tour.back")
        }
        HStack(spacing: 5) {
          ForEach(0..<6) { index in
            Capsule().fill(index == model.step ? Color.moshTint : Color.white.opacity(0.18))
              .frame(width: index == model.step ? 22 : 6, height: 6)
          }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(model.step + 1) of 6")
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.step)
        if typeSize.isAccessibilitySize { Spacer(minLength: 0) }
      }
      if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
      // With no hosts the last page's main action is Add a host, so Later stays a quiet text button.
      let later = model.step == 5 && model.hostCount == 0
      Button {
        if model.step == 5 { model.finish(.close) } else { model.next() }
      } label: {
        HStack(spacing: 10) {
          Text(model.step == 5 ? (later ? "Later" : "Start") : "Next")
            .fixedSize(horizontal: false, vertical: true)
          if model.step < 5 { Image(systemName: "arrow.right").accessibilityHidden(true) }
        }
        .font(.body.weight(.semibold))
        .padding(.horizontal, 22)
        .frame(maxWidth: typeSize.isAccessibilitySize ? .infinity : nil, minHeight: 46)
        .foregroundStyle(later ? Color.secondary : model.step == 5 ? .white : Color(UIColor.moshroomBackground))
        .background(later ? Color.clear : model.step == 5 ? Color.moshTint : .white, in: Capsule())
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
      .moshCatalystPlainButtons()
      .accessibilityIdentifier("tour.next")
    }
  }

  @ViewBuilder private func pageControls(width: CGFloat) -> some View {
    switch model.step {
    case 1:
      note("Each tmux project has its own session. Open the project again to return to your work.", symbol: "arrow.uturn.backward")
    case 2: connectionChoices
    case 3:
      Picker("Typing", selection: Binding(get: { typing.mode }, set: { typing.select($0) })) {
        ForEach(MoshroomTypingMode.allCases) { mode in Text(mode.title).tag(mode) }
      }
      .pickerStyle(.segmented)
      .accessibilityIdentifier("tour.typing")
      Text(typing.mode.detail).font(.subheadline).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      note(Self.composerHint, symbol: "square.and.pencil")
    case 4:
      // These four rows need no lazy loading. Keep their accessibility identity while
      // switching to a single column for narrow windows and accessibility text sizes.
      let rowLayout = typeSize.isAccessibilitySize || width < 452
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
      VStack(alignment: .leading, spacing: 12) {
        rowLayout {
          feature("Select to copy", detail: "Drag or hold text, then Copy.", symbol: "selection.pin.in.out")
          feature("Files", detail: "Browse, edit and download.", symbol: "folder")
        }
        rowLayout {
          feature("Vault", detail: "Passwords and 2FA codes.", symbol: "key")
          feature("Snips", detail: "Your saved prompts and commands.", symbol: "text.badge.plus")
        }
      }
    case 5:
      if model.hostCount == 0 {
        addHostButton
        Button { model.finish(.keys) } label: {
          Label("Set up an SSH key", systemImage: "key").frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain).moshCatalystPlainButtons()
        .disabled(model.simulatedEmpty)
        .accessibilityIdentifier("tour.keys")
      }
      note("Find this tour again in Settings › Welcome Tour.", symbol: "sparkles")
    default:
      if model.hostCount == 0 {
        addHostButton
      } else {
        note("Choose a saved host on a new tab to start.", symbol: "terminal")
      }
    }
  }

  private var addHostButton: some View {
    Button { model.finish(.addHost) } label: {
      Label("Add a host", systemImage: "plus")
        .font(.body.weight(.semibold))
        .frame(maxWidth: .infinity, minHeight: 50)
        .foregroundStyle(.white)
        .background(Color.moshTint, in: RoundedRectangle(cornerRadius: Moshstyle.cardRadius))
    }
    .buttonStyle(.plain).moshCatalystPlainButtons()
    .disabled(model.simulatedEmpty)
    .accessibilityIdentifier("tour.add-host")
  }

  private var connectionChoices: some View {
    VStack(alignment: .leading, spacing: 16) {
      Picker("Connection", selection: $model.usesMosh) {
        Text("SSH").tag(false)
        Text("Mosh").tag(true)
      }.pickerStyle(.segmented).accessibilityIdentifier("tour.transport")
      Toggle(isOn: $model.usesTmux) {
        VStack(alignment: .leading, spacing: 3) {
          Text("Keep work running with tmux").font(.subheadline.weight(.medium))
          Text("Preview how a persistent session works.").font(.caption).foregroundStyle(.secondary)
        }
      }.accessibilityIdentifier("tour.tmux")

      VStack(alignment: .leading, spacing: 12) {
        feature(model.usesMosh ? "Made for changing networks" : "SSH, with your usual credentials",
                detail: model.usesMosh ? "Keeps the connection through temporary outages and Wi-Fi / mobile changes."
                  : model.usesTmux ? "Moshroom reconnects to the tmux session if the connection drops."
                  : "A dropped connection may end the shell and its attached programs.",
                symbol: model.usesMosh ? "wifi" : "network")
        feature(model.usesTmux ? "Come back from another device" : "An ordinary remote shell",
                detail: model.usesTmux ? "Reconnect to the same named session while it is running on the server."
                  : "There is no tmux session to attach to from a new connection.",
                symbol: model.usesTmux ? "arrow.triangle.2.circlepath" : "terminal")
      }
      DisclosureGroup("Requirements & details", isExpanded: $model.showDetails) {
        VStack(alignment: .leading, spacing: 12) {
          detail("On the server", model.usesMosh
                 ? "Mosh needs SSH, mosh-server and an open UDP port (60000–61000 by default).\(model.usesTmux ? " Install tmux to keep project sessions." : "")"
                 : model.usesTmux ? "Use SSH with tmux 3 or later. A new connection can fall back to plain SSH if tmux is unavailable."
                   : "You only need SSH access.")
          detail("Choosing a connection", "Change the tmux default in Settings › Hosts & Projects. \(Self.oneOffGesture) a host for a one-time choice. Mosh runs the host’s startup command and uses tmux for projects when available.")
          detail("Coming back", "A saved Mosh connection can resume if its server is still running. With tmux, a new connection can rejoin the session. Ending the session or restarting the server stops the work.")
          detail("Scrolling", "SSH with tmux includes session history. Mosh syncs the visible screen. Use the remote program or tmux to read older output.")
        }.padding(.top, 10)
      }.font(.subheadline)
    }
  }

  private static var composerHint: String {
    #if targetEnvironment(macCatalyst)
    return "Open the composer with File › Compose (⌘E by default): room for long prompts, snips and attachments."
    #else
    return UIDevice.current.userInterfaceIdiom == .pad
      ? "Tap the pencil button, or press ⌘E with a keyboard, to open the composer: room for long prompts, snips and attachments."
      : "Tap the pencil button to open the composer: room for long prompts, snips and attachments."
    #endif
  }
  private static var oneOffGesture: String {
    #if targetEnvironment(macCatalyst)
    return "Right-click"
    #else
    return "Long-press"
    #endif
  }

  private func detail(_ title: String, _ body: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.subheadline.weight(.semibold))
      Text(body).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
  }
  private func note(_ text: String, symbol: String) -> some View {
    Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol) }
      .font(.footnote).foregroundStyle(.secondary)
      .padding(14).frame(maxWidth: .infinity, alignment: .leading)
      .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: Moshstyle.cardRadius))
  }
  private func feature(_ title: String, detail: String, symbol: String) -> some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: symbol).foregroundStyle(Color.moshTint).frame(width: 24).padding(.top, 2)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
        Text(detail).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
    }.frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine)
  }

  @ViewBuilder private func illustration(height: CGFloat) -> some View {
    TimelineView(.animation(minimumInterval: 0.08, paused: reduceMotion)) { timeline in
      let phase = reduceMotion ? 0.85 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5) / 5
      Group {
        switch model.step {
        case 0: TourWelcomeArt(phase: phase)
        case 1: TourProjectArt(phase: phase)
        case 2: TourConnectionArt(phase: phase, usesMosh: model.usesMosh, usesTmux: model.usesTmux)
        case 3: TourEditorArt(phase: phase, direct: typing.mode == .direct || (typing.mode == .automatic && typing.hardwareKeyboard))
        case 4: TourEditorArt(phase: phase, direct: false, attachment: true)
        default:
          ZStack {
            Circle().stroke(Color.moshTint.opacity(0.15), lineWidth: 1).frame(width: height * 0.8, height: height * 0.8)
            Circle().fill(Color.moshTint.opacity(0.08)).frame(width: height * 0.62, height: height * 0.62)
            Image(systemName: model.hostCount == 0 ? "server.rack" : "checkmark")
              .font(.system(size: height * 0.28, weight: .medium)).foregroundStyle(Color.moshTint)
              .scaleEffect(reduceMotion ? 1 : 1 + 0.03 * sin(phase * .pi * 2))
          }.frame(maxWidth: .infinity)
        }
      }
      .padding(.horizontal, 12)
      .frame(maxWidth: .infinity)
      .frame(height: height)
      .background {
        ZStack {
          LinearGradient(colors: [Color.white.opacity(0.075), Color.white.opacity(0.018)],
                         startPoint: .topLeading, endPoint: .bottomTrailing)
          RadialGradient(colors: [Color.moshTint.opacity(0.23), .clear], center: .topTrailing,
                         startRadius: 0, endRadius: height * 1.5)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.10)))

    }
  }
}

// Illustrations contain only deterministic sample data. Their labels are decorative; the page
// explains the idea in accessible text, and no host names, sessions or uploaded files are read.
private struct TourWelcomeArt: View {
  let phase: Double

  var body: some View {
    HStack(spacing: 12) {
      MoshMushroomGlyph(style: .solid)
        .frame(width: 64, height: 74)
        .rotationEffect(.degrees(-8))
        .offset(y: 3 * sin(phase * 2 * .pi))
      VStack(alignment: .leading, spacing: 12) {
        HStack(spacing: 5) {
          ForEach(0..<3) { _ in Circle().fill(.white.opacity(0.3)).frame(width: 6, height: 6) }
          Spacer()
          Image(systemName: "lock.fill").foregroundStyle(.secondary)
        }
        Text("dev@atlas").foregroundStyle(.secondary)
        HStack(spacing: 6) {
          Text("~ ❯").foregroundStyle(Color.moshTint)
          Rectangle().fill(.white).frame(width: 8, height: 15)
        }
      }
      .font(.system(.subheadline, design: .monospaced))
      .padding(16)
      .frame(maxWidth: 198)
      .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
      .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.14)))
    }
  }
}

private struct TourConnectionArt: View {
  let phase: Double
  let usesMosh: Bool
  let usesTmux: Bool
  static var deviceSymbol: String {
    #if targetEnvironment(macCatalyst)
    return "laptopcomputer"
    #else
    return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    #endif
  }
  var body: some View {
    HStack(spacing: 10) {
      Image(systemName: Self.deviceSymbol).font(.system(size: 44, weight: .light)).foregroundStyle(.white)
      GeometryReader { geometry in
        ZStack {
          Path { path in path.move(to: CGPoint(x: 0, y: geometry.size.height / 2)); path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2)) }
            .stroke(Color.moshTint.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: usesMosh ? [4, 6] : []))
          ForEach(0..<3) { index in
            Circle().fill(Color.moshTint).frame(width: 6, height: 6)
              .position(x: geometry.size.width * (phase + Double(index) / 3).truncatingRemainder(dividingBy: 1), y: geometry.size.height / 2)
          }
          Image(systemName: usesMosh ? (phase < 0.5 ? "wifi" : "antenna.radiowaves.left.and.right") : "lock.shield")
            .font(.title3).foregroundStyle(.secondary).offset(y: -30)
        }
      }
      VStack(spacing: 10) {
        Image(systemName: "server.rack").font(.system(size: 36, weight: .light))
        Text(usesTmux ? "tmux" : "server").font(.system(.caption, design: .monospaced))
          .foregroundStyle(usesTmux ? Color.moshTint : .secondary)
      }
      .frame(width: 80, height: 104)
      .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: Moshstyle.cardRadius))
      .overlay(RoundedRectangle(cornerRadius: Moshstyle.cardRadius).stroke(Color.white.opacity(0.1), lineWidth: 1))
    }.padding(.horizontal, 8)
  }
}

private struct TourProjectArt: View {
  let phase: Double
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        Image(systemName: "server.rack").foregroundStyle(Color.moshTint)
        VStack(alignment: .leading, spacing: 2) {
          Text("atlas").font(.body.weight(.semibold))
          Text("Development server").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
      }
      ForEach(["api", "website"], id: \.self) { project in
        HStack(spacing: 12) {
          Text(project == "api" ? "├" : "└").foregroundStyle(.secondary)
          Image(systemName: "folder").foregroundStyle(project == "api" ? Color.moshTint : .secondary)
          Text(project)
          Spacer()
          if project == "api", phase > 0.4 { Image(systemName: "arrow.up.forward").foregroundStyle(Color.moshTint) }
        }
        .font(.system(.subheadline, design: .monospaced))
        .padding(.leading, 8)
      }
    }
    .padding(14)
    .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: Moshstyle.cardRadius))
    .overlay(RoundedRectangle(cornerRadius: Moshstyle.cardRadius).stroke(Color.moshTint.opacity(phase > 0.4 ? 0.7 : 0.15), lineWidth: 1))
    .frame(maxWidth: 420)
    .frame(maxWidth: .infinity)
  }
}

private struct TourEditorArt: View {
  let phase: Double
  let direct: Bool
  var attachment = false
  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      HStack {
        Text(direct ? "TERMINAL" : "COMPOSER").font(.system(.caption2, design: .monospaced)).tracking(2).foregroundStyle(.secondary)
        Spacer()
        Image(systemName: direct ? "terminal" : "square.and.pencil").foregroundStyle(.secondary)
      }
      if direct {
        HStack(spacing: 0) {
          Text("$ ").foregroundStyle(Color.moshTint)
          Text(String("git status".prefix(min(10, Int(phase * 18)))))
          Rectangle().fill(Color.moshTint).frame(width: 8, height: 19).opacity(phase < 0.75 || Int(phase * 20) % 2 == 0 ? 1 : 0)
          Spacer()
        }.font(.custom("JetBrainsMono-Regular", size: 17, relativeTo: .body))
        Text(phase > 0.65 ? "On branch main" : " ").font(.custom("JetBrainsMono-Regular", size: 13, relativeTo: .caption)).foregroundStyle(.secondary)
      } else {
        Text(attachment ? "Review this screenshot" : "Run the project tests").font(.body)
        HStack(spacing: 10) {
          Image(systemName: attachment ? (phase < 0.65 ? "photo" : "doc") : "text.cursor")
            .foregroundStyle(Color.moshTint).frame(width: 36, height: 32)
            .background(Color.moshTint.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
          Text(attachment ? (phase < 0.65 ? "screen.png" : "…/screen.png") : "Draft")
            .font(.custom("JetBrainsMono-Regular", size: 12, relativeTo: .caption))
            .foregroundStyle(.secondary).lineLimit(1)
          Spacer(minLength: 0)
          Image(systemName: "arrow.up").font(.body.weight(.semibold))
            .foregroundStyle(Color(UIColor.moshroomBackground)).frame(width: 34, height: 34)
            .background(.white, in: Circle())
        }
      }
    }
    .padding(14)
    .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: Moshstyle.cardRadius))
    .overlay(RoundedRectangle(cornerRadius: Moshstyle.cardRadius).stroke(Color.white.opacity(0.12), lineWidth: 1))
    .frame(maxWidth: 460).frame(maxWidth: .infinity)
  }
}

extension SpaceController {
  func openMoshtour() {
    let host = moshroomTopPresenter
    moshroomPresentFullScreen(from: host) { [weak self, weak host] in
      let model = MoshtourModel(countHosts: { [weak self] in self?.moshroomSavedHostAliases.count ?? 0 })
      let simulatedEmpty = model.simulatedEmpty
      model.finish = { [weak self, weak host] destination in
        guard let self, let host else { return }
        if !MoshroomDevelopment.enabled("welcome-tour") && !simulatedEmpty {
          UserDefaults.standard.set(Moshtour.version, forKey: Moshtour.versionKey)
        }
        host.dismiss(animated: false) { [weak self] in
          guard let self else { return }
          self.moshroomRestoreKeyboardOwner()
          self.showMoshnectorIfIdle()
          if destination != .close {
            // A first-launch tour has no Settings underneath. Open setup directly then;
            // dismiss only when returning through an existing modal stack.
            if self.presentedViewController != nil {
              self.dismiss(animated: false) { [weak self] in self?.moshroomOpenTourSetup(destination) }
            } else {
              self.moshroomOpenTourSetup(destination)
            }
          }
        }
      }
      return MoshtourController(model: model)
    }
  }

  /// The tour's and the onboarding card's setup step: the host editor or the key list, opened
  /// directly. Saving the first host from here returns to the terminal, where it is now listed.
  func moshroomOpenTourSetup(_ destination: Moshtour.Finish) {
    guard !MoshroomDevelopment.enabled("tour-no-hosts") else { return }
    moshroomPresentFullScreen(from: self) {
      let nav = UINavigationController()
      let settings = SettingsHostingController.createSettings(nav: nav, onClose: { [weak self] in self?.dismiss(animated: false) },
                                                              onWelcomeTour: { [weak self] in self?.openMoshtour() })
      let content: UIViewController
      if destination == .addHost {
        content = UIHostingController(rootView: NavView(navController: nav) { [weak self] in
          HostView(host: nil, reloadList: { [weak self] in
            // Called right after a successful Save, before the editor pops itself.
            DispatchQueue.main.async { self?.dismiss(animated: false) }
          })
        })
      } else {
        content = UIHostingController(rootView: NavView(navController: nav) { KeyListView(startSetup: true) })
      }
      nav.setViewControllers([settings, content], animated: false)
      return nav
    }
  }
}
