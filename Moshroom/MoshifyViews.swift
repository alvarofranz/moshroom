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

// Moshify's UI: the progress line, the track row, the top-bar mini player and the music tab with
// its library picker.

import UIKit

import MoshroomConfig

// MARK: - Progress line

// A hand-rolled progress line: UIProgressView renders its fill GRAY under Mac Catalyst no matter
// what progressTintColor says, so the mushroom-red progress look is painted by us — a faint red
// track with a red fill whose width follows `progress`.
final class MoshifyProgressLine: UIView {
  private let fill = UIView()

  var progress: Float = 0 {
    didSet { setNeedsLayout() }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = UIColor.moshroomTint.withAlphaComponent(Moshstyle.faintTintAlpha)
    layer.cornerRadius = 2
    clipsToBounds = true
    fill.backgroundColor = .moshroomTint
    addSubview(fill)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let w = bounds.width * CGFloat(min(max(progress, 0), 1))
    fill.frame = CGRect(x: 0, y: 0, width: w, height: bounds.height)
  }
}

// MARK: - Track row

/// The active track is marked by a waveform as well as color.
final class MoshifyTrackCell: UITableViewCell {

  static let reuseID = "MoshifyTrackCell"

  private let card = UIView()
  private let title = UILabel()
  private let meta = UILabel()
  private let indicator = UIImageView()

  override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
    super.init(style: style, reuseIdentifier: reuseIdentifier)
    backgroundColor = .clear
    selectionStyle = .none

    card.translatesAutoresizingMaskIntoConstraints = false
    card.layer.cornerRadius = Moshstyle.rowRadius
    contentView.addSubview(card)

    title.translatesAutoresizingMaskIntoConstraints = false
    title.adjustsFontForContentSizeCategory = true
    title.numberOfLines = 2
    title.lineBreakMode = .byTruncatingMiddle
    meta.translatesAutoresizingMaskIntoConstraints = false
    meta.font = .preferredFont(forTextStyle: .footnote)
    meta.adjustsFontForContentSizeCategory = true
    meta.numberOfLines = 0
    indicator.translatesAutoresizingMaskIntoConstraints = false
    indicator.contentMode = .center
    indicator.setContentHuggingPriority(.required, for: .horizontal)

    let labels = UIStackView(arrangedSubviews: [title, meta])
    labels.axis = .vertical
    labels.spacing = 3
    labels.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(labels)
    card.addSubview(indicator)

    NSLayoutConstraint.activate([
      card.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 3),
      card.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -3),
      card.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
      card.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
      labels.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
      labels.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
      labels.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
      labels.trailingAnchor.constraint(lessThanOrEqualTo: indicator.leadingAnchor, constant: -10),
      indicator.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
      indicator.centerYAnchor.constraint(equalTo: card.centerYAnchor),
      indicator.widthAnchor.constraint(equalToConstant: 24),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func configure(title trackTitle: String, meta metaText: String, isCurrent: Bool, cached: Bool) {
    title.text = trackTitle
    title.font = UIFontMetrics(forTextStyle: .body).scaledFont(
      for: .systemFont(ofSize: 16, weight: isCurrent ? .semibold : .regular))
    title.textColor = .label
    meta.text = metaText
    meta.textColor = .secondaryLabel
    card.backgroundColor = isCurrent ? UIColor.moshroomTint.withAlphaComponent(0.17) : UIColor.white.withAlphaComponent(0.05)
    card.layer.borderColor = UIColor.moshroomTint.withAlphaComponent(0.55).cgColor
    card.layer.borderWidth = isCurrent ? 1 : 0
    indicator.isHidden = !cached && !isCurrent
    indicator.image = UIImage(systemName: isCurrent ? "waveform" : "checkmark.circle.fill")
    indicator.tintColor = isCurrent ? .moshroomTint : .secondaryLabel
    isAccessibilityElement = true
    accessibilityLabel = trackTitle
    accessibilityValue = cached ? "\(metaText), cached" : metaText
    accessibilityTraits = isCurrent ? [.button, .selected] : .button
  }
}

// MARK: - Mini player (top bar of every other tab)

/// The music keeps playing when you leave its tab, so the chrome carries the controls: one compact
/// white capsule to the LEFT of the launcher key with play/pause, skip and the song's title. Tapping
/// the title jumps to the tab that owns the music. Sized to sit on one line next to the Tabs key and
/// the tab pill on a phone, with the title taking whatever room is left.
final class MoshifyMiniPlayer: UIView {

  private let playButton = moshButton()
  private let nextButton = moshButton()
  private let titleLabel = UILabel()
  var onOpen: (() -> Void)?

  static let height: CGFloat = 44

  init() {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    backgroundColor = Moshstyle.chipFill
    layer.cornerRadius = Self.height / 2
    Moshstyle.applyChipShadow(layer)

    playButton.setMoshIcon("play.fill", pointSize: 12, weight: .semibold)
    playButton.accessibilityLabel = "Play"
    playButton.addAction(UIAction { _ in MoshifyEngine.shared.togglePlayPause() }, for: .touchUpInside)
    nextButton.setMoshIcon("forward.end.fill", pointSize: 11, weight: .semibold)
    nextButton.accessibilityLabel = "Next track"
    nextButton.addAction(UIAction { _ in MoshifyEngine.shared.next() }, for: .touchUpInside)

    titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
    titleLabel.textColor = Moshstyle.ink
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    titleLabel.isUserInteractionEnabled = true
    titleLabel.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(_open)))
    titleLabel.accessibilityTraits = .button
    titleLabel.accessibilityHint = "Opens the music tab."

    let stack = UIStackView(arrangedSubviews: [playButton, nextButton, titleLabel])
    stack.axis = .horizontal
    stack.alignment = .fill
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(stack)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: Self.height),
      stack.leadingAnchor.constraint(equalTo: leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
      stack.topAnchor.constraint(equalTo: topAnchor),
      stack.bottomAnchor.constraint(equalTo: bottomAnchor),
      playButton.widthAnchor.constraint(equalToConstant: 44),
      nextButton.widthAnchor.constraint(equalToConstant: 44),
      titleLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 40),
      // Long titles truncate instead of pushing the tab pill off the bar.
      titleLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 220),
    ])
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  @objc private func _open() { onOpen?() }

  /// True when there is music to control. Reads the engine; the caller owns the visibility.
  @discardableResult
  func sync() -> Bool {
    let engine = MoshifyEngine.shared
    playButton.isEnabled = true
    switch engine.state {
    case .playing(let t):
      titleLabel.text = t.title
      playButton.setMoshIcon("pause.fill", pointSize: 12, weight: .semibold)
      playButton.accessibilityLabel = "Pause"
      return true
    case .paused(let t):
      titleLabel.text = t.title
      playButton.setMoshIcon("play.fill", pointSize: 12, weight: .semibold)
      playButton.accessibilityLabel = "Play"
      return true
    case .downloading(let t, _):
      titleLabel.text = t.title
      playButton.setMoshIcon("arrow.down", pointSize: 13, weight: .semibold)
      playButton.isEnabled = false
      playButton.accessibilityLabel = "Downloading"
      return true
    default:
      return false
    }
  }
}

// MARK: - The Moshify tab

// A thin observer over the engine, plus the one-time setup flow (pick a host → pick a folder).
// Plain UIKit on purpose — a UIHostingController page renders nothing on Catalyst inside the
// tabs page VC. The page rests on the live root ground (the Part A rule) so it never cuts a
// different black into the strips around the viewport.
final class MoshifyTabController: UIViewController, MoshroomTabPage,
                                  UITableViewDataSource, UITableViewDelegate {

  let moshroomTabKey: UUID
  var moshroomTabKind: MoshroomTabKind { .moshify }
  /// The library this tab plays — host and folder name — because the row's music glyph already
  /// says what kind of tab it is. A tab still choosing (its picker is up, or another tab took the
  /// engine) has no library to name yet.
  var moshroomTabTitle: String? {
    let engine = MoshifyEngine.shared
    guard engine.ownerKey == moshroomTabKey,
          let host = Moshify.configuredHost,
          let folder = Moshify.configuredFolder
    else { return "Moshify" }
    return "\(host) · \(Moshify.folderName(folder))"
  }

  weak var space: SpaceController?

  private enum Step { case host, folder, player }
  private var step: Step = .player

  // Setup state: the folder step is the shared server-folder browser (MoshFolderBrowserView).
  private var setupBrowser: MoshFolderBrowserView?
  private var hostsObservers: [NSObjectProtocol] = []

  // Player chrome.
  private let table = UITableView(frame: .zero, style: .plain)
  private let statusLabel = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let bottomBar = UIView()
  private let nowPlayingLabel = UILabel()
  private let playerStack = UIStackView()
  private let seekBar = UISlider()
  private let elapsedLabel = UILabel()
  private let durationLabel = UILabel()
  private let shuffleButton = moshkeyRoundButton(diameter: 44)
  private let previousButton = moshkeyRoundButton(diameter: 44)
  private let playButton = moshkeyRoundButton(diameter: 52)
  private let nextButton = moshkeyRoundButton(diameter: 44)
  private var scrubTrack: MoshifyTrack?

  // Setup chrome (built per step into `setupContainer`).
  private let setupContainer = UIView()
  private var observers: [NSObjectProtocol] = []
  /// The track the list is already centred on — see _centerCurrentTrack.
  private var _centeredKey: String?
  private var progressTimer: Timer?

  init(key: UUID = UUID()) {
    moshroomTabKey = key
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  deinit {
    observers.forEach { NotificationCenter.default.removeObserver($0) }
    hostsObservers.forEach(NotificationCenter.default.removeObserver)
    progressTimer?.invalidate()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = space?.view.backgroundColor ?? .moshroomBackground

    _buildPlayerChrome()
    #if MOSHROOM_PUBLISHING_OPTION_DEVELOPER
    // A read-only catalog scene uses the real controls without initializing the audio engine.
    if MoshroomStoreCaptureMode.enabled {
      nowPlayingLabel.text = Self.sampleTitles[2]
      playButton.setMoshIcon("pause.fill", pointSize: 24, weight: .semibold)
      _setPosition(81, duration: 225)
      playButton.accessibilityLabel = "Pause"
      return
    }
    #endif
    let engine = MoshifyEngine.shared
    _buildSetupContainer()

    let nc = NotificationCenter.default
    observers = [
      nc.addObserver(forName: .moshifyStateDidChange, object: nil, queue: .main) { [weak self] _ in
        self?._syncControls()
      },
      nc.addObserver(forName: .moshifyLibraryDidChange, object: nil, queue: .main) { [weak self] _ in
        self?._syncControls()
      },
      nc.addObserver(forName: .moshifyProgressDidChange, object: nil, queue: .main) { [weak self] _ in
        self?._syncProgress()
      },
      // Another music tab took the engine: this one is no longer a player, so it goes back to its
      // picker instead of showing controls that would drive someone else's library.
      nc.addObserver(forName: .moshifyOwnerDidChange, object: nil, queue: .main) { [weak self] _ in
        guard let self, self.step == .player,
              MoshifyEngine.shared.ownerKey != self.moshroomTabKey else { return }
        self._show(step: .host)
      },
    ]

    // A music tab is its own thing: it ALWAYS opens on the picker (recents make that one tap),
    // never as a silent continuation of whatever played last. The one exception is the tab that
    // already owns the engine — switching back to it must find its player, not a wizard.
    if engine.ownerKey == moshroomTabKey, engine.isConfigured {
      _show(step: .player)
      if case .idle = engine.state { engine.refreshLibrary() }
    } else {
      _show(step: .host)
    }
    _syncControls()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !MoshroomStoreCaptureMode.enabled else { return }
    // Coming back to this tab should show where the music IS, not wherever the list happened to be
    // left (a tab switch or a resize rebuilds the table and its offset). Forget what was centred so
    // the playing row is brought back to the middle.
    _centeredKey = nil
    _centerCurrentTrack()
  }

  func moshroomTabWillClose() {
    // Tab semantics: closing the tab stops the music — but only if this tab is the one playing.
    // Closing a music tab that had handed the engine over must not silence the tab that owns it.
    setupBrowser?.stop()
    setupBrowser = nil
    if MoshifyEngine.shared.ownerKey == moshroomTabKey {
      MoshifyEngine.shared.shutdown()
    }
  }

  // MARK: chrome building

  private func _buildPlayerChrome() {
    table.translatesAutoresizingMaskIntoConstraints = false
    table.backgroundColor = .clear
    table.separatorStyle = .none
    table.dataSource = self
    table.delegate = self
    table.register(MoshifyTrackCell.self, forCellReuseIdentifier: MoshifyTrackCell.reuseID)
    table.rowHeight = UITableView.automaticDimension
    table.estimatedRowHeight = 66
    view.addSubview(table)

    bottomBar.translatesAutoresizingMaskIntoConstraints = false
    bottomBar.backgroundColor = .secondarySystemGroupedBackground
    bottomBar.layer.cornerRadius = 20
    bottomBar.layer.cornerCurve = .continuous
    bottomBar.layer.borderWidth = 1
    bottomBar.layer.borderColor = UIColor.white.withAlphaComponent(0.09).cgColor
    view.addSubview(bottomBar)

    nowPlayingLabel.font = .preferredFont(forTextStyle: .headline)
    nowPlayingLabel.adjustsFontForContentSizeCategory = true
    nowPlayingLabel.textColor = .label
    nowPlayingLabel.textAlignment = .center
    nowPlayingLabel.lineBreakMode = .byTruncatingMiddle
    nowPlayingLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    for label in [elapsedLabel, durationLabel] {
      label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
      label.textColor = .secondaryLabel
      label.setContentCompressionResistancePriority(.required, for: .horizontal)
    }
    #if targetEnvironment(macCatalyst)
    // The Mac slider throws when setting track colors. Keep its native appearance.
    seekBar.tintColor = .moshroomTint
    #else
    seekBar.minimumTrackTintColor = .moshroomTint
    #endif
    seekBar.accessibilityLabel = "Playback position"
    seekBar.accessibilityIdentifier = "music.position"
    seekBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
    seekBar.addAction(UIAction { [weak self] _ in
      self?.scrubTrack = MoshifyEngine.shared.currentTrack
    }, for: .touchDown)
    seekBar.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      let engine = MoshifyEngine.shared
      if self.seekBar.isTracking {
        self.elapsedLabel.text = Self._clock(Double(self.seekBar.value) * engine.duration)
      } else if self.scrubTrack == nil {
        self._commitSeek()
      }
    }, for: .valueChanged)
    seekBar.addAction(UIAction { [weak self] _ in self?._commitSeek() }, for: [.touchUpInside, .touchUpOutside])
    seekBar.addAction(UIAction { [weak self] _ in
      self?.scrubTrack = nil
      self?._syncProgress()
    }, for: .touchCancel)
    let timeline = UIStackView(arrangedSubviews: [elapsedLabel, seekBar, durationLabel])
    timeline.alignment = .center
    timeline.spacing = 8
    let info = UIStackView(arrangedSubviews: [nowPlayingLabel, timeline])
    info.axis = .vertical
    previousButton.setMoshIcon("backward.end.fill", pointSize: 17, weight: .semibold)
    previousButton.accessibilityLabel = "Restart or previous track"
    previousButton.addAction(UIAction { _ in MoshifyEngine.shared.previous() }, for: .touchUpInside)
    shuffleButton.setMoshIcon("shuffle", pointSize: 17, weight: .semibold)
    shuffleButton.accessibilityLabel = "Shuffle"
    shuffleButton.addAction(UIAction { _ in
      MoshifyEngine.shared.shuffle.toggle()
    }, for: .touchUpInside)
    playButton.setMoshIcon("play.fill", pointSize: 24, weight: .semibold)
    playButton.accessibilityLabel = "Play"
    playButton.addAction(UIAction { _ in
      MoshifyEngine.shared.togglePlayPause()
    }, for: .touchUpInside)
    nextButton.setMoshIcon("forward.end.fill", pointSize: 17, weight: .semibold)
    nextButton.accessibilityLabel = "Next track"
    nextButton.addAction(UIAction { _ in
      MoshifyEngine.shared.next()
    }, for: .touchUpInside)
    let controls = UIStackView(arrangedSubviews: [shuffleButton, previousButton, playButton, nextButton])
    controls.spacing = 14
    controls.alignment = .center
    let group = UIView()
    controls.translatesAutoresizingMaskIntoConstraints = false
    group.addSubview(controls)
    // Keep transport controls together and give extra width to the playhead.
    // In a vertical stack the group can still fill the available width.
    let fitControls = group.widthAnchor.constraint(equalTo: controls.widthAnchor)
    fitControls.priority = .init(700)
    fitControls.isActive = true
    seekBar.setContentHuggingPriority(.init(200), for: .horizontal)
    NSLayoutConstraint.activate([
      controls.topAnchor.constraint(equalTo: group.topAnchor),
      controls.bottomAnchor.constraint(equalTo: group.bottomAnchor),
      controls.leadingAnchor.constraint(greaterThanOrEqualTo: group.leadingAnchor),
      controls.centerXAnchor.constraint(equalTo: group.centerXAnchor),
    ])
    playerStack.translatesAutoresizingMaskIntoConstraints = false
    playerStack.axis = .vertical
    playerStack.addArrangedSubview(info)
    playerStack.addArrangedSubview(group)
    bottomBar.addSubview(playerStack)

    statusLabel.translatesAutoresizingMaskIntoConstraints = false
    statusLabel.font = .preferredFont(forTextStyle: .callout)
    statusLabel.textColor = .secondaryLabel
    statusLabel.textAlignment = .center
    statusLabel.numberOfLines = 0
    view.addSubview(statusLabel)
    spinner.translatesAutoresizingMaskIntoConstraints = false
    spinner.hidesWhenStopped = true
    view.addSubview(spinner)

    let safe = view.safeAreaLayoutGuide
    let fill = table.widthAnchor.constraint(equalTo: safe.widthAnchor, constant: -28)
    fill.priority = .defaultHigh
    NSLayoutConstraint.activate([
      table.topAnchor.constraint(equalTo: safe.topAnchor),
      table.centerXAnchor.constraint(equalTo: safe.centerXAnchor),
      table.widthAnchor.constraint(lessThanOrEqualToConstant: 860),
      table.widthAnchor.constraint(lessThanOrEqualTo: safe.widthAnchor, constant: -28),
      fill,
      table.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -8),
      bottomBar.leadingAnchor.constraint(equalTo: table.leadingAnchor),
      bottomBar.trailingAnchor.constraint(equalTo: table.trailingAnchor),
      bottomBar.bottomAnchor.constraint(equalTo: safe.bottomAnchor, constant: -8),
      playerStack.topAnchor.constraint(equalTo: bottomBar.topAnchor, constant: 12),
      playerStack.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor, constant: -10),
      playerStack.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor, constant: 14),
      playerStack.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor, constant: -14),
      statusLabel.centerXAnchor.constraint(equalTo: table.centerXAnchor),
      statusLabel.centerYAnchor.constraint(equalTo: table.centerYAnchor),
      statusLabel.leadingAnchor.constraint(greaterThanOrEqualTo: table.leadingAnchor, constant: 16),
      statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: table.trailingAnchor, constant: -16),
      spinner.centerXAnchor.constraint(equalTo: table.centerXAnchor),
      spinner.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -12),
    ])
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let wide = view.safeAreaLayoutGuide.layoutFrame.width >= 580
    let axis: NSLayoutConstraint.Axis = wide ? .horizontal : .vertical
    if playerStack.axis != axis {
      playerStack.axis = axis
      playerStack.spacing = wide ? 20 : 0
      playerStack.alignment = wide ? .center : .fill
    }
  }

  private func _commitSeek() {
    let engine = MoshifyEngine.shared
    defer {
      scrubTrack = nil
      _syncProgress()
    }
    guard engine.ownerKey == moshroomTabKey, scrubTrack == nil || scrubTrack == engine.currentTrack else { return }
    engine.seek(to: Double(seekBar.value) * engine.duration)
  }

  private func _buildSetupContainer() {
    setupContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(setupContainer)
    NSLayoutConstraint.activate([
      setupContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      setupContainer.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
      setupContainer.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
      setupContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
    ])
    hostsObservers = [HostsCloudMirror.didSaveNotification, HostsCloudMirror.didChangeNotification].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self, self.step == .host else { return }
        self._buildHostStep()
      }
    }
  }

  private func _show(step: Step) {
    self.step = step
    defer { space?.moshroomSyncMusicChrome() }   // the folder key hides while the picker is up
    let player = (step == .player)
    [table, bottomBar].forEach { $0.isHidden = !player }
    setupContainer.isHidden = player
    statusLabel.isHidden = !player
    if !player {
      spinner.stopAnimating()
      // _syncControls only runs for the player, so the progress timer stops here.
      progressTimer?.invalidate()
      progressTimer = nil
      switch step {
      case .host: _buildHostStep()
      case .folder: _buildFolderStep()
      case .player: break
      }
    }
    _syncControls()
  }

  /// True while this tab shows its player. The top bar's folder key only makes sense then: with the
  /// picker already up there is nothing to change.
  var moshroomIsChoosingLibrary: Bool { step != .player }

  /// Choose another library from this tab (the folder key in the top bar).
  func moshroomChooseLibrary() { _startSetup() }

  private func _startSetup() {
    setupBrowser?.stop()
    setupBrowser = nil
    _show(step: .host)
  }

  private func _clearSetupContainer() {
    setupContainer.subviews.forEach { $0.removeFromSuperview() }
  }

  private func _setupTitle(_ text: String) -> UILabel {
    let l = UILabel()
    l.translatesAutoresizingMaskIntoConstraints = false
    l.text = text
    l.font = .preferredFont(forTextStyle: .title2)
    l.numberOfLines = 0
    l.adjustsFontForContentSizeCategory = true
    l.textColor = .label
    return l
  }

  /// A quiet heading inside the setup list ("Recent", "Browse a host").
  private func _setupGroupLabel(_ text: String) -> UILabel {
    let l = UILabel()
    l.text = text.uppercased()
    l.font = .systemFont(ofSize: 12, weight: .semibold)
    l.textColor = .secondaryLabel
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
  }

  private func _buildHostStep() {
    _clearSetupContainer()
    let cards = space?.moshroomSavedHostCards ?? []
    let recents = Moshify.recents
    let hasPlayer = MoshifyEngine.shared.ownerKey == moshroomTabKey
    if cards.isEmpty && recents.isEmpty && !hasPlayer {
      MoshonboardView(
        symbol: "music.note", heading: "Play your music",
        detail: "Add an SSH host, then choose the folder with your audio files.",
        onAddHost: { [weak self] in self?.space?.moshroomOpenTourSetup(.addHost) }
      ).install(in: setupContainer, inset: 16)
      return
    }

    let title = _setupTitle("Choose a music library")
    let subtitle = UILabel()
    subtitle.translatesAutoresizingMaskIntoConstraints = false
    subtitle.text = "Pick a saved host, then the folder with your audio files."
    subtitle.font = .preferredFont(forTextStyle: .callout)
    subtitle.textColor = .secondaryLabel
    subtitle.numberOfLines = 0
    subtitle.adjustsFontForContentSizeCategory = true

    let scroll = UIScrollView()
    scroll.translatesAutoresizingMaskIntoConstraints = false
    let stack = UIStackView()
    stack.axis = .vertical
    stack.spacing = 12
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    if hasPlayer {
      let back = moshHostCardButton(alias: "Back to player", description: moshroomTabTitle ?? "", icon: "chevron.left")
      back.addAction(UIAction { [weak self] _ in
        guard let self, MoshifyEngine.shared.ownerKey == self.moshroomTabKey else { return }
        self._show(step: .player)
      }, for: .touchUpInside)
      stack.addArrangedSubview(back)
    }

    // Recents first: a library you have played before is one tap away, host AND folder, no
    // browsing. This is what makes "every music tab asks" cheap instead of tedious.
    if !recents.isEmpty {
      stack.addArrangedSubview(_setupGroupLabel("Recent"))
      for recent in recents {
        let b = moshHostCardButton(alias: recent.host, description: recent.folderName, icon: "music.note")
        b.addAction(UIAction { [weak self] _ in
          self?._start(host: recent.host, folder: recent.folder)
        }, for: .touchUpInside)
        stack.addArrangedSubview(b)
      }
    }

    if cards.isEmpty {
      subtitle.text = "Add a host to browse a new library."
      let add = moshHostCardButton(alias: "Add a host", description: "", icon: "plus")
      add.addAction(UIAction { [weak self] _ in self?.space?.moshroomOpenTourSetup(.addHost) }, for: .touchUpInside)
      stack.addArrangedSubview(add)
    }
    if !cards.isEmpty && !recents.isEmpty {
      stack.addArrangedSubview(_setupGroupLabel("Browse a host"))
    }
    for card in cards {
      let b = moshHostCardButton(alias: card.alias, description: card.description)
      b.addAction(UIAction { [weak self] _ in self?._pickHost(card.alias) }, for: .touchUpInside)
      stack.addArrangedSubview(b)
    }

    stack.insertArrangedSubview(subtitle, at: 0)
    stack.insertArrangedSubview(title, at: 0)
    stack.setCustomSpacing(6, after: title)
    stack.setCustomSpacing(20, after: subtitle)
    setupContainer.addSubview(scroll)
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: setupContainer.topAnchor, constant: 12),
      scroll.centerXAnchor.constraint(equalTo: setupContainer.centerXAnchor),
      scroll.widthAnchor.constraint(lessThanOrEqualToConstant: 680),
      {
        let fit = scroll.widthAnchor.constraint(equalTo: setupContainer.widthAnchor, constant: -40)
        fit.priority = .defaultHigh
        return fit
      }(),
      scroll.bottomAnchor.constraint(equalTo: setupContainer.bottomAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])
  }

  private func _pickHost(_ alias: String) {
    // A music tab stands on its own and connects HEADLESS, here and in the worker: a prompt it
    // cannot answer fails with a reason instead of waiting in a terminal tab nobody is looking at.
    // The browser is the shared one (MoshFolderBrowserView), the same a project's folder is picked in.
    setupBrowser?.stop()
    let browser = MoshFolderBrowserView(title: "Pick the music folder")
    browser.onChangeHost = { [weak self] in self?._startSetup() }
    browser.onUse = { [weak self] folder in self?._start(host: alias, folder: folder) }
    setupBrowser = browser
    _show(step: .folder)
    browser.start(hostAlias: alias)
  }

  private func _buildFolderStep() {
    _clearSetupContainer()
    guard let browser = setupBrowser else { return }
    setupContainer.addSubview(browser)
    NSLayoutConstraint.activate([
      browser.topAnchor.constraint(equalTo: setupContainer.topAnchor),
      browser.leadingAnchor.constraint(equalTo: setupContainer.leadingAnchor),
      browser.trailingAnchor.constraint(equalTo: setupContainer.trailingAnchor),
      browser.bottomAnchor.constraint(equalTo: setupContainer.bottomAnchor),
    ])
  }

  /// Take the engine and play this library here. The one door into the player, from both the folder
  /// browser and a recents row.
  private func _start(host: String, folder: String) {
    setupBrowser?.stop()
    setupBrowser = nil
    _show(step: .player)
    MoshifyEngine.shared.configure(hostAlias: host, folder: folder, owner: moshroomTabKey)
    MoshLog.log("moshify", "library started in this tab")
  }

  // MARK: live sync

  private func _syncControls() {
    guard step == .player else { return }
    let engine = MoshifyEngine.shared
    let state = engine.state
    let hasTracks = !engine.tracks.isEmpty
    previousButton.isEnabled = engine.currentTrack != nil
    nextButton.isEnabled = hasTracks
    shuffleButton.isEnabled = hasTracks
    playButton.isEnabled = true
    playButton.accessibilityLabel = "Play"
    playButton.setMoshIcon("play.fill", pointSize: 22, weight: .semibold)

    // The center status only speaks when the list has nothing to say.
    switch state {
    case .connecting:
      statusLabel.text = engine.tracks.isEmpty ? "Connecting…" : nil
      engine.tracks.isEmpty ? spinner.startAnimating() : spinner.stopAnimating()
    case .error(let message):
      statusLabel.text = hasTracks ? nil : message
      spinner.stopAnimating()
    case .ready where engine.tracks.isEmpty:
      statusLabel.text = "No audio files in this folder yet."
      spinner.stopAnimating()
    default:
      statusLabel.text = nil
      spinner.stopAnimating()
    }
    statusLabel.isHidden = (statusLabel.text == nil)

    switch state {
    case .playing(let t):
      nowPlayingLabel.text = t.title
      playButton.setMoshIcon("pause.fill", pointSize: 22, weight: .semibold)
      playButton.accessibilityLabel = "Pause"
    case .paused(let t):
      nowPlayingLabel.text = t.title
    case .downloading(let t, _):
      nowPlayingLabel.text = "Downloading \(t.title)"
      playButton.isEnabled = false
      previousButton.isEnabled = false
      playButton.accessibilityLabel = "Downloading"
      playButton.setMoshIcon("arrow.down", pointSize: 20)
    case .connecting:
      nowPlayingLabel.text = "Opening library…"
      playButton.isEnabled = false
    case .error(let message):
      nowPlayingLabel.text = hasTracks ? message : "Retry connection"
      previousButton.isEnabled = false
      if !hasTracks {
        playButton.accessibilityLabel = "Retry connection"
        playButton.setMoshIcon("arrow.clockwise", pointSize: 20, weight: .semibold)
      }
    case .ready, .idle:
      nowPlayingLabel.text = hasTracks ? "\(engine.tracks.count) \(engine.tracks.count == 1 ? "track" : "tracks")" : "Refresh library"
      if !hasTracks {
        playButton.accessibilityLabel = "Refresh library"
        playButton.setMoshIcon("arrow.clockwise", pointSize: 20, weight: .semibold)
      }
    }
    for button in [previousButton, playButton, nextButton, shuffleButton] {
      button.alpha = button.isEnabled ? 1 : 0.38
    }

    // Shuffle ON = the one filled-red round key.
    shuffleButton.accessibilityValue = engine.shuffle ? "On" : "Off"
    if engine.shuffle {
      shuffleButton.backgroundColor = .moshroomTint
      shuffleButton.setMoshIcon("shuffle", pointSize: 17, weight: .semibold, color: .white)
    } else {
      shuffleButton.backgroundColor = Moshstyle.chipFill
      shuffleButton.setMoshIcon("shuffle", pointSize: 17, weight: .semibold)
    }

    _syncProgress()
    _syncProgressTimer()
    table.reloadData()
    _centerCurrentTrack()
  }

  /// Every song change (tapped, continued or shuffled) brings the playing row to the MIDDLE of the
  /// list, so the eye never has to hunt for where the music is. Only on an actual change of track:
  /// re-centering on every state tick would fight the user scrolling through the library.
  private func _centerCurrentTrack() {
    let engine = MoshifyEngine.shared
    guard let track = engine.currentTrack else { _centeredKey = nil; return }
    guard _centeredKey != track.cacheKey, let row = engine.currentIndex,
          engine.tracks.indices.contains(row) else { return }
    _centeredKey = track.cacheKey
    let path = IndexPath(row: row, section: 0)
    // After the reload above, so the row exists to scroll to.
    DispatchQueue.main.async { [weak self] in
      guard let self, self.step == .player, engine.ownerKey == self.moshroomTabKey,
            engine.currentIndex == row, self.table.numberOfRows(inSection: 0) > row else { return }
      self.table.scrollToRow(at: path, at: .middle, animated: !UIAccessibility.isReduceMotionEnabled)
    }
  }

  private func _setPosition(_ elapsed: TimeInterval, duration: TimeInterval) {
    let known = duration.isFinite && duration > 0 && elapsed.isFinite
    seekBar.isEnabled = known
    seekBar.value = known ? Float(elapsed / duration) : 0
    elapsedLabel.text = Self._clock(elapsed)
    durationLabel.text = known ? Self._clock(duration) : "–:––"
    seekBar.accessibilityLabel = "Playback position"
    seekBar.accessibilityValue = known ? "\(Self._clock(elapsed)) of \(Self._clock(duration))" : "Unavailable"
  }

  private func _syncProgress() {
    guard step == .player, !seekBar.isTracking else { return }
    let engine = MoshifyEngine.shared
    switch engine.state {
    case .downloading(_, let progress):
      let fraction = progress.isFinite ? min(1, max(0, progress)) : 0
      seekBar.isEnabled = false
      seekBar.value = Float(fraction)
      elapsedLabel.text = "Download"
      durationLabel.text = "\(Int(fraction * 100))%"
      seekBar.accessibilityLabel = "Download progress"
      seekBar.accessibilityValue = durationLabel.text
    case .playing, .paused:
      _setPosition(engine.elapsed, duration: engine.duration)
    default:
      _setPosition(0, duration: 0)
    }
  }

  private func _syncProgressTimer() {
    if case .playing = MoshifyEngine.shared.state {
      guard progressTimer == nil else { return }
      progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
        self?._syncProgress()
      }
    } else {
      progressTimer?.invalidate()
      progressTimer = nil
    }
  }

  // MARK: table

  #if MOSHROOM_PUBLISHING_OPTION_DEVELOPER
  private static let sampleTitles = ["Quiet Hours", "Northbound", "After the Rain", "Slow Motion", "Midnight Train",
                                     "The Last Ferry", "Blue Hour", "Signals", "A Long Way Home", "Daybreak", "Echoes"]
  #endif

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    #if MOSHROOM_PUBLISHING_OPTION_DEVELOPER
    if MoshroomStoreCaptureMode.enabled { return Self.sampleTitles.count }
    #endif
    return MoshifyEngine.shared.tracks.count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: MoshifyTrackCell.reuseID, for: indexPath)
    #if MOSHROOM_PUBLISHING_OPTION_DEVELOPER
    if MoshroomStoreCaptureMode.enabled {
      (cell as? MoshifyTrackCell)?.configure(title: Self.sampleTitles[indexPath.row], meta: "3:45 · 8 MB",
                                             isCurrent: indexPath.row == 2, cached: indexPath.row < 5)
      return cell
    }
    #endif
    let engine = MoshifyEngine.shared
    guard let cell = cell as? MoshifyTrackCell,
          engine.tracks.indices.contains(indexPath.row) else { return cell }
    let track = engine.tracks[indexPath.row]
    cell.configure(title: track.title,
                   meta: Self._meta(for: track, engine: engine),
                   isCurrent: track == engine.currentTrack,
                   cached: engine.isCached(track))
    return cell
  }

  /// Length and size, with the length only when it is KNOWN (the file has been on the device) —
  /// a guessed time would be worse than none.
  private static func _meta(for track: MoshifyTrack, engine: MoshifyEngine) -> String {
    let size = ByteCountFormatter.string(fromByteCount: Int64(track.size), countStyle: .file)
    guard let seconds = engine.duration(of: track), seconds > 0 else { return size }
    return "\(_clock(seconds)) · \(size)"
  }

  private static func _clock(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "–:––" }
    let total = Int(seconds.rounded())
    let minutes = total / 60, secs = total % 60
    if minutes >= 60 {
      return String(format: "%d:%02d:%02d", minutes / 60, minutes % 60, secs)
    }
    return String(format: "%d:%02d", minutes, secs)
  }

  func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell,
                 forRowAt indexPath: IndexPath) {
    guard !MoshroomStoreCaptureMode.enabled else { return }
    // Reading a length costs a small header read, so only the rows on screen ask for one.
    let engine = MoshifyEngine.shared
    guard engine.tracks.indices.contains(indexPath.row) else { return }
    engine.ensureDuration(for: engine.tracks[indexPath.row])
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    let engine = MoshifyEngine.shared
    guard engine.ownerKey == moshroomTabKey else { return }
    if case .playing = engine.state, engine.currentIndex == indexPath.row {
      engine.togglePlayPause()
    } else {
      engine.play(at: indexPath.row)
    }
  }

  // The one delete flow: confirm, unlink on the server, only then forget locally.
  private func _confirmDelete(_ track: MoshifyTrack, done: ((Bool) -> Void)? = nil) {
    let engine = MoshifyEngine.shared
    let host = Moshify.configuredHost
    let folder = Moshify.configuredFolder
    guard engine.ownerKey == moshroomTabKey else { done?(false); return }
    let alert = UIAlertController(
      title: "Delete \"\(track.title)\"?",
      message: "The file is removed from the server. This cannot be undone.",
      preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done?(false) })
    alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { [weak self] _ in
      guard let self, self.step == .player, engine.ownerKey == self.moshroomTabKey,
            Moshify.configuredHost == host, Moshify.configuredFolder == folder,
            engine.tracks.contains(track) else { done?(false); return }
      engine.deleteTrack(track) { [weak self] errorMessage in
        if let errorMessage {
          let oops = UIAlertController(title: "Could not delete", message: errorMessage, preferredStyle: .alert)
          oops.addAction(UIAlertAction(title: "OK", style: .default))
          self?.present(oops, animated: true)
        }
        done?(errorMessage == nil)
      }
    })
    present(alert, animated: true)
  }

  func tableView(_ tableView: UITableView,
                 trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
    let engine = MoshifyEngine.shared
    guard engine.tracks.indices.contains(indexPath.row) else { return nil }
    let track = engine.tracks[indexPath.row]
    let delete = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, done in
      guard let self else { done(false); return }
      self._confirmDelete(track, done: done)
    }
    delete.backgroundColor = .moshroomTint   // destructive is mushroom red, never system red
    return UISwipeActionsConfiguration(actions: [delete])
  }

  // A mouse cannot reveal swipe actions on Mac Catalyst, so delete also lives in the row's
  // context menu (right-click on the Mac, long-press on iPhone).
  func tableView(_ tableView: UITableView,
                 contextMenuConfigurationForRowAt indexPath: IndexPath,
                 point: CGPoint) -> UIContextMenuConfiguration? {
    let engine = MoshifyEngine.shared
    guard engine.tracks.indices.contains(indexPath.row) else { return nil }
    let track = engine.tracks[indexPath.row]
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      UIMenu(children: [
        UIAction(title: "Delete from server", image: UIImage(systemName: "trash"),
                 attributes: .destructive) { [weak self] _ in
          self?._confirmDelete(track)
        },
      ])
    }
  }
}

// MARK: - SpaceController glue

extension SpaceController {
  // Open a new music tab on its picker. The engine is a singleton, so only the tab that owns it
  // plays; every other music tab shows its picker (see MoshifyEngine.ownerKey).
  func openMoshifyTab() {
    if presentedViewController != nil { dismiss(animated: false) }
    // Always a NEW tab with its picker: tapping Moshify means "I want to open a library", and
    // jumping to the one already playing took that choice away (the playing tab is one tap away in
    // Tabs, or through the title in the top-bar controls).
    let ctrl = MoshifyTabController()
    ctrl.space = self
    moshroomOpenTabPage(ctrl)
  }
}
