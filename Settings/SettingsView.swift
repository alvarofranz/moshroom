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


import Combine
import Foundation
import SwiftUI

struct SettingsView: View {

  @ObservedObject private var typing = MoshroomTyping.shared
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var query = ""
  @State private var selection: Category?

  private enum Category: String, CaseIterable {
    case connect = "Connections"
    case terminal = "Terminal"
    case tools = "Files & Music"
    case security = "Security"
    case sync = "iCloud"
    case help = "Help & About"

    var icon: String {
      switch self {
      case .connect: return "server.rack"
      case .terminal: return "terminal"
      case .tools: return "folder"
      case .security: return "lock"
      case .sync: return "icloud"
      case .help: return "questionmark.circle"
      }
    }
  }

  private enum Item: String, CaseIterable {
    case hosts = "hosts projects ssh tmux mosh server address port"
    case keys = "keys certificates ssh identity passkey"
    case agent = "default agent ssh forwarding"
    case typing = "typing keyboard composer automatic direct"
    case style = "style appearance theme font size colors"
    case keyboard = "keyboard shortcuts bindings"
    case notifications = "notifications bell"
    case editor = "moshxplore editor text size"
    case music = "moshify cache audio storage"
    case security = "lock password face id touch id passcode biometric"
    case sync = "sync keychain secrets 2fa snippets"
    case tour = "welcome tour onboarding setup"
    case about = "version licenses"
    case support = "support guide documentation"
    case logs = "export logs diagnostics"

    var category: Category {
      switch self {
      case .hosts, .keys, .agent: return .connect
      case .typing, .style, .keyboard, .notifications: return .terminal
      case .editor, .music: return .tools
      case .security: return .security
      case .sync: return .sync
      case .tour, .about, .support, .logs: return .help
      }
    }
  }

  private var search: some View {
    HStack(spacing: 10) {
      Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
      TextField(typeSize.isAccessibilitySize ? "Search" : "Search settings", text: $query)
        .accessibilityLabel("Search settings")
        .textFieldStyle(.plain)
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .accessibilityIdentifier("settings.search")
      if !query.isEmpty {
        Button { query = "" } label: {
          Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
        }
        .buttonStyle(.plain).moshCatalystPlainButtons()
        .accessibilityLabel("Clear search")
      }
    }
    .padding(.leading, 14)
    .padding(.trailing, 4)
    .frame(minHeight: 44)
    .background(Color(UIColor.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
  }

  private func categoryButton(_ category: Category?) -> some View {
    let selected = category == selection && searchWords.isEmpty
    return Button {
      query = ""
      selection = category
    } label: {
      HStack(spacing: 12) {
        Image(systemName: category?.icon ?? "square.grid.2x2").frame(width: 22)
          .foregroundStyle(selected ? .white : Color.moshTint)
        Text(category?.rawValue ?? "All settings")
          .font(.body.weight(selected ? .semibold : .regular))
        Spacer(minLength: 0)
      }
      .padding(.horizontal, 12)
      .frame(minHeight: 46)
      .foregroundStyle(.primary)
      .background(selected ? Color.moshTint : .clear, in: RoundedRectangle(cornerRadius: 12))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain).moshCatalystPlainButtons()
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var searchWords: [Substring] {
    query.split { $0.isWhitespace || $0 == "&" }
  }

  private func matches(_ item: Item) -> Bool {
    let text = item.category.rawValue + " " + item.rawValue
    return searchWords.allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
  }

  private func visible(_ category: Category, wide: Bool) -> Bool {
    if searchWords.isEmpty { return !wide || selection == nil || selection == category }
    return Item.allCases.contains { $0.category == category && matches($0) }
  }

  var onClose: () -> Void = {}
  var onWelcomeTour: () -> Void = {}

  @State private var _moshroomVersion = UIApplication.moshroomShortVersion() ?? ""
  @State private var _iCloudSyncOn = MoshroomDefaults.isICloudSyncEnabled()
  @State private var _requireBiometric = MoshroomDefaults.isRequireBiometricUnlock()
  @State private var _lockError = ""
  @AppStorage(MoshxploreStyle.textSizeKey) private var _moshxploreTextSize: Int = MoshxploreStyle.defaultTextSize
  @AppStorage(Moshify.cacheGBKey) private var _moshifyCacheGB: Int = 2
  private var _iCloudAvailable: Bool { !MoshroomStoreCaptureMode.enabled && FileManager.default.ubiquityIdentityToken != nil }

  // Sync status for the iCloud section: "Syncing…" while a pass runs, then "2m ago" plus one
  // honest line about what the pass saw and did ("2 hosts · 14 snips · fetched from iCloud").
  @State private var _isSyncing = HostsCloudMirror.isSyncing
  @State private var _lastSync = HostsCloudMirror.lastSyncDate
  @State private var _syncSummary = HostsCloudMirror.lastSyncSummary
  @State private var _syncStatus = HostsCloudMirror.lastSyncStatus
  // The secrets half of sync — how much rides the iCloud Keychain, how much is still device-only, and
  // whether any identity is stuck holding a public half with no private one. Counts only (Moshsync).
  @State private var _health: Moshsync.Health? = nil
  @State private var _now = Date()
  private let _clock = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

  var body: some View {
    GeometryReader { geometry in
      let wide = geometry.size.width >= 780 && !typeSize.isAccessibilitySize
      HStack(alignment: .top, spacing: 0) {
        if wide {
          ScrollView {
            VStack(spacing: 6) {
              search.padding(.bottom, 10)
              categoryButton(nil)
              ForEach(Category.allCases, id: \.self) { categoryButton($0) }
            }
            .padding(16)
          }
          .frame(width: 244)
          Divider()
        }
        List {
          if !wide {
            search.listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
          }
          if visible(.connect, wide: wide) { connectionsSection }
          if visible(.terminal, wide: wide) { terminalSection }
          if visible(.tools, wide: wide) { toolsSection }
          if visible(.security, wide: wide) { securitySection }
          if visible(.sync, wide: wide) { syncSection }
          if visible(.help, wide: wide) { helpSection }
          if !Category.allCases.contains(where: { visible($0, wide: wide) }) {
            ContentUnavailableView.search(text: query).listRowBackground(Color.clear)
          }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(18)
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: 850)
        .frame(maxWidth: .infinity)
      }
    }
    .onAppear {
      guard !MoshroomStoreCaptureMode.enabled else { return }
      MoshLog.ensureFileExists()   // so Export Logs always has a real file to share
      _iCloudSyncOn = MoshroomDefaults.isICloudSyncEnabled()
      _requireBiometric = MoshroomDefaults.isRequireBiometricUnlock()
      refreshSyncStatus()
    }
    .onReceive(NotificationCenter.default.publisher(for: HostsCloudMirror.syncStateNotification)) { _ in
      refreshSyncStatus()
    }
    .onReceive(_clock) { now in
      _now = now   // keeps the "2m ago" label honest while the screen sits open
    }
    .alert(errorMessage: $_lockError)
    .moshReadableWidth()
    .moshHubChrome(title: "Settings", leading: {
      Button(action: onClose) { MoshNavGlyph(systemName: "xmark") }
        .buttonStyle(.plain)
        .moshCatalystPlainButtons()
        .accessibilityLabel("Close")
    })
    .tint(.moshTint)

  }

  private var connectionsSection: some View {
    Section {
      if matches(.hosts) {
        Row {
          Label("Hosts & Projects", systemImage: "server.rack")
        } details: {
          HostListView()
        }
      }
      if matches(.keys) {
        Row {
          Label("Keys & Certificates", systemImage: "key")
        } details: {
          KeyListView()
        }
      }
      if matches(.agent) {
        Row {
          Label("Default Agent", systemImage: "key.viewfinder")
        } details: {
          DefaultAgentSettingsView()
        }
      }
    } header: {
      Text(Category.connect.rawValue)
    }
  }

  private var terminalSection: some View {
    Section {
      if matches(.typing) {
        Picker(selection: Binding(get: { typing.mode }, set: { typing.select($0) })) {
          ForEach(MoshroomTypingMode.allCases) { mode in Text(mode.title).tag(mode) }
        } label: {
          Label("Typing", systemImage: "keyboard")
        }
        .id(typing.mode) // Refresh Catalyst's native popup after a choice in the covering tour.
        .accessibilityIdentifier("settings.typing")
        Text(typing.mode.detail)
          .font(.footnote)
          .foregroundColor(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if matches(.style) {
        Row {
          Label("Theme & Font", systemImage: "paintpalette")
        } details: {
          StyleCustomizationView()
        }
      }
      if matches(.keyboard) {
        Row {
          Label("Keyboard", systemImage: "keyboard")
        } details: {
          KBConfigView(config: KBTracker.shared.loadConfig())
        }
      }
      if matches(.notifications) {
        Row {
          Label("Notifications", systemImage: "bell")
        } details: {
          MoshNotificationsView()
        }
      }
    } header: {
      Text(Category.terminal.rawValue)
    }
  }

  private var toolsSection: some View {
    Section {
      if matches(.editor) {
        adjustment("Editor text size", icon: "textformat.size", value: $_moshxploreTextSize,
                   range: MoshxploreStyle.textSizeRange, unit: "px")
      }
      if matches(.music) {
        adjustment("Music cache", icon: "music.note", value: $_moshifyCacheGB,
                   range: 1...8, unit: "GB")
      }
    } header: {
      Text(Category.tools.rawValue)
    } footer: {
      if matches(.music) {
        Text("All music libraries share this space. The least recently played tracks leave the cache first.")
      }
    }
  }

  private func adjustment(_ title: String, icon: String, value: Binding<Int>,
                          range: ClosedRange<Int>, unit: String) -> some View {
    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                                            : AnyLayout(HStackLayout())
    let reading = "\(value.wrappedValue) \(unit)"
    return layout {
      Label(title, systemImage: icon)
      HStack {
        Spacer(minLength: 0)
        Text(reading).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        Stepper(title, value: value, in: range)
          .labelsHidden()
          .accessibilityLabel(title)
          .accessibilityValue(reading)
      }
    }
  }

  private var securitySection: some View {
    Section {
      Toggle(isOn: $_requireBiometric) {
        Label(MoshAppLock.unlockMethod.icon == "lock" ? "Require password" : "Require \(MoshAppLock.unlockMethod.name) / passcode",
              systemImage: MoshAppLock.unlockMethod.icon)
      }
      .onChange(of: _requireBiometric) { _, on in
        // A lock this device cannot open (no passcode set) would shut the user out of the app.
        if on && !MoshAppLock.canAuthenticate {
          _requireBiometric = false
          _lockError = "Set a device passcode first: without one there is nothing to unlock Moshroom with."
          return
        }
        MoshroomDefaults.setRequireBiometricUnlock(on)
        MoshroomDefaults.save()
      }
    } header: {
      Text("Security")
    } footer: {
      Text(MoshAppLock.unlockMethod.icon == "lock"
           ? "Ask for your password to open Moshroom, and hide its contents in the app switcher."
           : "Ask for \(MoshAppLock.unlockMethod.name) or your passcode to open Moshroom, and hide its contents in the app switcher.")
    }
  }

  private var syncSection: some View {
    Section {
      Toggle(isOn: $_iCloudSyncOn) {
        Label("Sync with iCloud", systemImage: "icloud")
      }
      .disabled(!_iCloudAvailable)
      .onChange(of: _iCloudSyncOn) { _, on in
        guard on != MoshroomDefaults.isICloudSyncEnabled() else { return }
        MoshroomDefaults.setICloudSyncEnabled(on)
        MoshroomDefaults.save()
        // Turning it on is a full pass, secrets included: everything already on this device gets
        // re-written into the iCloud Keychain, not just what gets saved from now on. Either way the
        // mirror forgets the previous sync period, so nothing removed meanwhile reads as a deletion.
        HostsCloudMirror.syncSettingDidChange(enabled: on)
        _refreshHealth()
      }

      if _iCloudSyncOn && _iCloudAvailable {
        // What the last pass saw, one line per kind. A single trailing paragraph of counts was
        // unreadable; a row each reads like a receipt and has room to breathe.
        if let status = _syncStatus {
          ForEach(status.counts, id: \.label) { item in
            HStack {
              Text(item.label).foregroundColor(.secondary)
              Spacer()
              Text("\(item.count)").monospacedDigit()
            }
            .font(.subheadline)
          }
          HStack(alignment: .firstTextBaseline) {
            Text("Last sync").foregroundColor(.secondary)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
              if _isSyncing {
                HStack(spacing: 6) { ProgressView(); Text("Syncing…") }
              } else if let last = _lastSync {
                Text(_agoLabel(last))
              }
              Text(status.state)
            }
            .multilineTextAlignment(.trailing)
          }
          .font(.subheadline)
        } else if let summary = _syncSummary {
          // Before the first structured pass (or an unavailable container): the plain sentence.
          Text(summary).font(.subheadline).foregroundColor(.secondary)
        }

        if let health = _health, !health.isEmpty {
          HStack {
            Text("Secrets").foregroundColor(.secondary)
            Spacer()
            Text(health.label).monospacedDigit()
          }
          .font(.subheadline)
        }

        if let health = _health, health.incompleteKeys > 0 {
          // The one state a user cannot diagnose alone: the record travelled, the private half did
          // not. Named here, in the sync section, because that is where they come looking.
          VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
              Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
              Text(health.incompleteKeys == 1
                   ? "1 key is waiting for its private half"
                   : "\(health.incompleteKeys) keys are waiting for their private half")
            }
            Text(Moshsync.incompleteKeysHint)
              .font(.footnote)
              .foregroundColor(.secondary)
              .fixedSize(horizontal: false, vertical: true)
          }
          .font(.subheadline)
        }

        // Sync Now closes the section: the status above is what you read, this is what you press.
        Button {
          HostsCloudMirror.syncNow()
        } label: {
          HStack {
            Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
              .foregroundColor(.primary)
            Spacer()
            if _isSyncing { ProgressView() }
          }
        }
        .disabled(_isSyncing)
      }
    } header: {
      Text(Category.sync.rawValue)
    } footer: {
      Text(_iCloudAvailable
           ? "Includes existing hosts, snippets, keys, passwords and 2FA codes. Secure Enclave keys stay on this device.\n\nTurning sync off stops new items. Secrets already in iCloud Keychain still update or delete across all your devices."
           : "Sign in to iCloud to sync your hosts, keys, snippets, passwords and 2FA codes across your devices.")
    }
  }

  private var helpSection: some View {
    Section {
      if matches(.tour) {
        Button(action: onWelcomeTour) {
          Label("Welcome Tour", systemImage: "sparkles")
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .moshCatalystPlainButtons()
        .accessibilityIdentifier("settings.welcome-tour")
      }
      if matches(.about) {
        NavButton { _ in
          UIStoryboard(name: "Settings", bundle: nil).instantiateViewController(identifier: "MoshAboutViewController")
        } content: {
          HStack {
            Label("About", systemImage: "questionmark.circle")
            Spacer()
            Text(_moshroomVersion).foregroundColor(.secondary)
            Chevron().accessibilityHidden(true)
          }
        }
      }
      if matches(.support) {
        Row {
          Label("Support", systemImage: "book")
        } details: {
          SupportView()
        }
      }
      if matches(.logs) {
        ShareLink(item: MoshLog.fileURL) {
          Label("Export Logs", systemImage: "square.and.arrow.up")
        }
      }
    } header: {
      Text(Category.help.rawValue)
    } footer: {
      if matches(.logs) {
        Text("Export diagnostic logs to troubleshoot a connection. Review the file before sharing it.")
      }
    }
  }

  private func refreshSyncStatus() {
    guard !MoshroomStoreCaptureMode.enabled else { return }
    _isSyncing = HostsCloudMirror.isSyncing
    _lastSync = HostsCloudMirror.lastSyncDate
    _syncSummary = HostsCloudMirror.lastSyncSummary
    _syncStatus = HostsCloudMirror.lastSyncStatus
    _now = Date()
    _refreshHealth()
  }

  private func _refreshHealth() {
    _health = MoshroomDefaults.isICloudSyncEnabled() ? Moshsync.health() : nil
  }

  // Best-fitting single unit — "just now", "5m ago", "3h ago", "2d ago". Simple and clean.
  private func _agoLabel(_ date: Date) -> String {
    let seconds = Int(_now.timeIntervalSince(date))
    if seconds < 60 { return "just now" }
    if seconds < 3600 { return "\(seconds / 60)m ago" }
    if seconds < 86400 { return "\(seconds / 3600)h ago" }
    return "\(seconds / 86400)d ago"
  }
}
