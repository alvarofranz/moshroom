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

import SwiftUI

struct StyleCustomizationView: View {
  @Environment(\.verticalSizeClass) private var verticalSize
  @ObservedObject private var store = TerminalStyleStore.shared

  @State private var editingStyle: TerminalStyle = TerminalStyle.makeBuiltInDefault()
  @State private var isLoaded = false
  @State private var themes: [MoshTheme] = []
  @State private var fonts: [MoshFont] = []
  @State private var previewRevision: Int = 0

  var body: some View {
    VStack(spacing: 0) {
      // -- Pinned Preview --
      TerminalPreviewCell(style: editingStyle, revision: previewRevision)
        .frame(height: verticalSize == .compact ? 82 : 174)

      Text("Changes apply to new terminal sessions.")
        .font(.footnote)
        .foregroundColor(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.vertical, 6)

      // -- Scrollable Settings --
      List {
        // -- Themes --
        Section("Themes") {
          ForEach(themes, id: \.name) { theme in
            Button {
              editingStyle.themeName = theme.name
              applyToPreview()
            } label: {
              HStack {
                Text(theme.name).foregroundColor(.primary)
                Spacer()
                if editingStyle.themeName == theme.name {
                  Image(systemName: "checkmark")
                    .foregroundColor(.accentColor)
                }
              }
            }
          }
          .onDelete { offsets in
            deleteThemes(at: offsets)
          }

          Row {
            Label("Add a theme", systemImage: "plus.circle")
          } details: {
            StyleImportView(kind: .theme)
          }
        }

        // -- Fonts --
        Section("Fonts") {
          ForEach(fonts, id: \.name) { font in
            Button {
              editingStyle.fontName = font.name
              applyToPreview()
            } label: {
              HStack {
                Text(font.name).foregroundColor(.primary)
                Spacer()
                if editingStyle.fontName == font.name {
                  Image(systemName: "checkmark")
                    .foregroundColor(.accentColor)
                }
              }
            }
          }
          .onDelete { offsets in
            deleteFonts(at: offsets)
          }

          Row {
            Label("Add a font", systemImage: "plus.circle")
          } details: {
            StyleImportView(kind: .font)
          }
        }

        // -- Font Size & Options --
        Section {
          HStack {
            Text("Font Size")
            Spacer()
            Text("\(Int(editingStyle.fontSize)) px")
              .foregroundColor(.secondary)
            Stepper("", value: $editingStyle.fontSize, in: 1...100, step: 1)
              .labelsHidden()
              .accessibilityLabel("Font size")
              .accessibilityValue("\(Int(editingStyle.fontSize)) pixels")
              .onChange(of: editingStyle.fontSize) { applyToPreview() }
          }

          HStack {
            Text("Enable Bold")
            Spacer()
            Picker("Enable Bold", selection: $editingStyle.boldMode) {
              Text("Auto").tag(TerminalStyle.BoldMode.auto)
              Text("On").tag(TerminalStyle.BoldMode.on)
              Text("Off").tag(TerminalStyle.BoldMode.off)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .onChange(of: editingStyle.boldMode) { applyToPreview() }
          }

          Toggle("Bold as Bright", isOn: $editingStyle.boldAsBright)
            .onChange(of: editingStyle.boldAsBright) { applyToPreview() }

          Toggle("Cursor Blink", isOn: $editingStyle.cursorBlink)
            .onChange(of: editingStyle.cursorBlink) { applyToPreview() }
        } footer: {
          Text("Auto follows the theme’s bold setting. Bold as Bright also uses brighter colors for bold text.")
        }
      }
      .listStyle(.insetGrouped)
      .moshReadableWidth()
    }
    .moshHubChromeBack(title: "Theme & Font")
    .onAppear {
      if !isLoaded {
        ensureEditableStyle()
        isLoaded = true
      }
      reloadResources()
    }
    .onDisappear {
      saveChanges()
    }
  }

  // MARK: - Style Management

  private func ensureEditableStyle() {
    if store.selectedStyleID == nil {
      let custom = store.createStyle(
        name: "Custom",
        themeName: store.builtInDefault.themeName,
        fontName: store.builtInDefault.fontName,
        fontSize: store.builtInDefault.fontSize,
        cursorBlink: store.builtInDefault.cursorBlink,
        boldMode: store.builtInDefault.boldMode,
        boldAsBright: store.builtInDefault.boldAsBright
      )
      store.setSelected(custom.id)
    }
    editingStyle = store.selectedStyle
  }

  /// Persist current editing state to the store so the MoshroomDefaults bridge
  /// exposes the new values, then bump revision to trigger TermView reload.
  private func applyToPreview() {
    store.updateStyle(editingStyle)
    previewRevision += 1
  }

  private func saveChanges() {
    store.updateStyle(editingStyle)
    MoshroomDefaults.save()
    NotificationCenter.default.post(name: NSNotification.Name(MoshAppearanceChanged), object: nil)
  }

  // MARK: - Resources

  private func reloadResources() {
    themes = (MoshTheme.all() as? [MoshTheme]) ?? []
    fonts = (MoshFont.all() as? [MoshFont]) ?? []
  }

  private func deleteThemes(at offsets: IndexSet) {
    let defaultCount = Int(MoshTheme.defaultResourcesCount())
    for offset in offsets.sorted().reversed() {
      if offset >= defaultCount {
        MoshTheme.remove(at: Int32(offset))
      }
    }
    reloadResources()
  }

  private func deleteFonts(at offsets: IndexSet) {
    let defaultCount = Int(MoshFont.defaultResourcesCount())
    for offset in offsets.sorted().reversed() {
      if offset >= defaultCount {
        MoshFont.remove(at: Int32(offset))
      }
    }
    reloadResources()
  }

}

// Each form owns its task. Closing one window must never cancel an import in another.
struct StyleImportView: View {
  enum Kind {
    case font, theme
    var fileExtension: String { self == .font ? "css" : "js" }
    var resource: MoshResource.Type { self == .font ? MoshFont.self : MoshTheme.self }
    var types: Set<String> {
      self == .font ? ["text/css", "text/plain"] : ["application/javascript", "text/javascript", "text/plain"]
    }
  }

  let kind: Kind
  @EnvironmentObject private var nav: Nav
  @State private var name = ""
  @State private var address = ""
  @State private var content: Data?
  @State private var download: Task<Void, Never>?
  @State private var problem = ""

  private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
  private var source: URL? {
    guard var url = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
          let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
          let host = url.host, !host.isEmpty else { return nil }
    if host.lowercased() == "github.com" {
      url.percentEncodedPath = url.percentEncodedPath.replacingOccurrences(of: "/blob/", with: "/raw/")
    }
    guard let result = url.url, result.pathExtension.lowercased() == kind.fileExtension else { return nil }
    return result
  }

  var body: some View {
    Form {
      Section("Name") {
        TextField(kind == .font ? "Font name" : "Theme name", text: $name)
          .autocorrectionDisabled().accessibilityIdentifier("style.name")
      }
      Section {
        TextField("https://example.com/style." + kind.fileExtension, text: $address)
          .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
          .accessibilityLabel("File URL").accessibilityIdentifier("style.url")
          .disabled(download != nil)
          .onChange(of: address) {
            content = nil
            problem = ""
          }
        if download != nil {
          HStack {
            ProgressView()
            Button("Cancel download", action: cancel)
          }
        } else if let content {
          Label("Downloaded · \(ByteCountFormatter.string(fromByteCount: Int64(content.count), countStyle: .file))",
                systemImage: "checkmark.circle.fill")
        } else {
          Button("Download") { if let source { fetch(source) } }
            .disabled(source == nil)
        }
      } header: {
        Text("File URL")
      } footer: {
        Text(kind == .font ? "Use a .css file that defines the font." : "Use a .js terminal theme from a source you trust.")
      }
      if !problem.isEmpty {
        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.primary)
      }
    }
    .frame(maxWidth: 720).frame(maxWidth: .infinity)
    .moshHubChromeBack(title: kind == .font ? "Add a font" : "Add a theme") {
      Button(action: save) { MoshNavLabel(title: "Save") }
        .buttonStyle(.plain).moshCatalystPlainButtons()
        .disabled(trimmedName.isEmpty || content == nil)
    }
    .onDisappear(perform: cancel)
  }

  private func cancel() {
    download?.cancel()
    download = nil
  }

  private func fetch(_ source: URL) {
    problem = ""
    download = Task { @MainActor in
      defer { if !Task.isCancelled { download = nil } }
      do {
        let (file, response) = try await URLSession.shared.download(from: source)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
          problem = "The server didn’t return a file. Check the URL and try again."
          return
        }
        guard kind.types.contains(response.mimeType ?? "") else {
          problem = "Expected a .\(kind.fileExtension) file. Check that the link points to the file itself."
          return
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard !bytes.isEmpty else {
          problem = "The file is empty."
          return
        }
        content = bytes
      } catch {
        if !Task.isCancelled { problem = error.localizedDescription }
      }
    }
  }

  private func save() {
    guard let content, !trimmedName.isEmpty else { return }
    guard kind.resource.withName(trimmedName) == nil else {
      problem = "This name is already in use. Choose another name."
      return
    }
    do {
      _ = try kind.resource.save(trimmedName, withContent: content)
      nav.navController.popViewController(animated: true)
    } catch {
      problem = error.localizedDescription
    }
  }
}

// MARK: - Terminal Preview

struct TerminalPreviewCell: UIViewRepresentable {
  var style: TerminalStyle
  /// Bump this to force a reload in updateUIView.
  var revision: Int

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeUIView(context: Context) -> TermView {
    let termView = TermView(frame: .zero, termUIState: TermUIState(style: style))
    termView.backgroundColor = .systemGroupedBackground
    termView.isUserInteractionEnabled = false
    termView.device = context.coordinator
    context.coordinator.termView = termView
    termView.load()
    return termView
  }

  func updateUIView(_ termView: TermView, context: Context) {
    termView.applyTermUIState(TermUIState(style: style))
    termView.setCursorBlink(style.cursorBlink)
  }

  class Coordinator: NSObject, TermViewDeviceProtocol {
    weak var termView: TermView?

    var rawMode: Bool = false

    func viewIsReady() {
      guard let tv = termView else { return }
      tv.setWidth(60)
      writeColorShowcase()
    }

    func viewFontSizeChanged(_ size: Int) {}
    func viewSelectionChanged() {}
    func viewWinSizeChanged(_ win: winsize) {}
    func viewSend(_ data: String!) {}
    func viewCopy(_ text: String!) {}
    func viewShowAlert(_ title: String!, andMessage message: String!) {}
    func viewSubmitLine(_ line: String!) {}
    func viewAPICall(_ api: String!, andJSONRequest request: String!) {}
    func viewNotify(_ data: [AnyHashable: Any]!) {}
    func viewDidReceiveBellRing() {}

    private func writeColorShowcase() {
      let fgs = ["    m","   1m","  30m","1;30m","  31m","1;31m","  32m","1;32m",
                 "  33m","1;33m","  34m","1;34m","  35m","1;35m","  36m","1;36m","  37m","1;37m"]
      let bgs = ["40m","41m","42m","43m","44m","45m","46m","47m"]
      var lines: [String] = []
      for fg in fgs {
        let line = bgs.map { " \u{1b}[\(fg)\u{1b}[\($0)  gYw \u{1b}[0m" }.joined()
        lines.append(line)
      }
      termView?.write(lines.joined(separator: "\r\n"))
    }
  }
}
