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

  @State private var editingStyle = TerminalStyleStore.shared.selectedStyle
  @State private var hasChanges = false
  @State private var themes: [MoshTheme] = []
  @State private var fonts: [MoshFont] = []
  @State private var previewReady = false

  var body: some View {
    VStack(spacing: 0) {
      // -- Pinned Preview --
      TerminalPreviewCell(style: editingStyle, ready: $previewReady)
        .frame(height: verticalSize == .compact ? 82 : 150)
        .overlay {
          if !previewReady { ProgressView().accessibilityLabel("Loading terminal preview") }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityIdentifier("style.preview")
        .accessibilityLabel("Terminal preview")
        .accessibilityValue(previewReady ? editingStyle.themeName : "Loading")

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
      reloadResources()
    }
    .onDisappear {
      saveChanges()
    }
  }

  // MARK: - Style Management

  // Viewing the settings should never create a custom style or change other windows.
  private func applyToPreview() {
    guard editingStyle != store.selectedStyle else { return }
    if editingStyle.id == store.builtInDefault.id {
      editingStyle = store.createStyle(
        name: "Custom", themeName: editingStyle.themeName, fontName: editingStyle.fontName,
        fontSize: editingStyle.fontSize, cursorBlink: editingStyle.cursorBlink,
        boldMode: editingStyle.boldMode, boldAsBright: editingStyle.boldAsBright
      )
      store.setSelected(editingStyle.id)
    } else {
      store.updateStyle(editingStyle)
    }
    hasChanges = true
  }

  private func saveChanges() {
    guard hasChanges else { return }
    hasChanges = false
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
  @Binding var ready: Bool

  func makeCoordinator() -> Coordinator {
    Coordinator(style: style, ready: $ready)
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
    guard style != context.coordinator.style else { return }
    context.coordinator.style = style
    termView.applyTermUIState(TermUIState(style: style))
    termView.setCursorBlink(style.cursorBlink)
  }

  class Coordinator: NSObject, TermViewDeviceProtocol {
    weak var termView: TermView?
    var style: TerminalStyle
    @Binding var ready: Bool

    init(style: TerminalStyle, ready: Binding<Bool>) {
      self.style = style
      _ready = ready
    }

    var rawMode: Bool = false

    func viewIsReady() {
      guard let tv = termView else { return }
      let palette = (40...47).map { "\u{1b}[\($0)m   \u{1b}[0m" }.joined()
      tv.write([
        "\u{1b}[1;32mstudio\u{1b}[0m \u{1b}[36m~/music\u{1b}[0m $ ls",
        "\u{1b}[1;34malbums/\u{1b}[0m  \u{1b}[35mmix.flac\u{1b}[0m  notes.txt",
        palette, "\u{1b}[1;32mstudio\u{1b}[0m \u{1b}[36m~/music\u{1b}[0m $ "
      ].joined(separator: "\r\n"))
      ready = true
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
  }
}
