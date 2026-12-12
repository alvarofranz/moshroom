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

// Only virtualized forms supply a request. Each editor owns its own binding.
private struct PendingFormField: EnvironmentKey {
  static let defaultValue: Binding<String?>? = nil
}

extension EnvironmentValues {
  var pendingFormField: Binding<String?>? {
    get { self[PendingFormField.self] }
    set { self[PendingFormField.self] = newValue }
  }
}

/// Native form entry. Focus stays within the list that owns the field, including
/// when two windows or a sheet and its parent use the same field identifiers.
struct FixedTextField: UIViewRepresentable {
  private let placeholder: String
  @Binding private var text: String
  private let id: String
  private let label: String?
  private let nextId: String?
  private let returnKeyType: UIReturnKeyType
  private let onReturn: (() -> Void)?
  private let secureTextEntry: Bool
  private let keyboardType: UIKeyboardType
  private let autocorrectionType: UITextAutocorrectionType
  private let autocapitalizationType: UITextAutocapitalizationType
  private let autofocus: Bool
  @Environment(\.pendingFormField) private var pendingFormField
  @State private var requestedFocus = false

  init(
    _ placeholder: String,
    text: Binding<String>,
    id: String,
    label: String? = nil,
    nextId: String? = nil,
    returnKeyType: UIReturnKeyType? = nil,
    onReturn: (() -> Void)? = nil,
    secureTextEntry: Bool = false,
    keyboardType: UIKeyboardType = .default,
    autocorrectionType: UITextAutocorrectionType = .default,
    autocapitalizationType: UITextAutocapitalizationType = .sentences,
    autofocus: Bool = false
  ) {
    self.placeholder = placeholder
    _text = text
    self.id = id
    self.label = label
    self.nextId = nextId
    self.returnKeyType = returnKeyType ?? (nextId == nil ? .done : .next)
    self.onReturn = onReturn
    self.secureTextEntry = secureTextEntry
    self.keyboardType = keyboardType
    self.autocorrectionType = autocorrectionType
    self.autocapitalizationType = autocapitalizationType
    self.autofocus = autofocus
  }

  func makeUIView(context: Context) -> ViewWrapper {
    ViewWrapper(field: self)
  }

  func updateUIView(_ view: ViewWrapper, context: Context) {
    view.field = self
    let input = view.input
    input.isEnabled = context.environment.isEnabled
    input.accessibilityIdentifier = "field." + id
    input.accessibilityLabel = label ?? placeholder
    input.placeholder = placeholder
    input.autocapitalizationType = autocapitalizationType
    input.autocorrectionType = autocorrectionType
    input.returnKeyType = returnKeyType
    if input.isSecureTextEntry != secureTextEntry { input.isSecureTextEntry = secureTextEntry }
    if input.markedTextRange == nil, input.text != text { input.text = text }
    view.applyPendingFocus()
  }

  final class ViewWrapper: UIView, UITextFieldDelegate {
    fileprivate var field: FixedTextField
    fileprivate let input = UITextField()

    init(field: FixedTextField) {
      self.field = field
      super.init(frame: .zero)
      input.delegate = self
      input.keyboardType = field.keyboardType
      input.font = .preferredFont(forTextStyle: .body)
      input.adjustsFontForContentSizeCategory = true
      input.addTarget(self, action: #selector(changed), for: .editingChanged)
      if field.autocorrectionType == .no {
        input.smartDashesType = .no
        input.smartQuotesType = .no
        input.smartInsertDeleteType = .no
        input.spellCheckingType = .no
        if #available(iOS 17.0, *) { input.inlinePredictionType = .no }
      }
      #if !targetEnvironment(macCatalyst)
      if field.keyboardType == .numberPad, field.nextId != nil {
        let toolbar = UIToolbar()
        let next = UIBarButtonItem(title: "Next", style: .done, target: self, action: #selector(advance))
        next.accessibilityIdentifier = "field.next"
        toolbar.items = [UIBarButtonItem(systemItem: .flexibleSpace), next]
        toolbar.sizeToFit()
        input.inputAccessoryView = toolbar
      }
      #endif
      addSubview(input)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
      super.layoutSubviews()
      input.frame = bounds
    }

    fileprivate func applyPendingFocus() {
      guard window != nil, field.pendingFormField?.wrappedValue == field.id else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.window?.isKeyWindow == true, self.input.isEnabled,
              let pending = self.field.pendingFormField, pending.wrappedValue == self.field.id else { return }
        pending.wrappedValue = nil
        self.input.becomeFirstResponder()
      }
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      applyPendingFocus()
      guard window != nil, field.autofocus, !field.requestedFocus else { return }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.window != nil, !self.field.requestedFocus else { return }
        self.field.requestedFocus = true
        guard self.input.isEnabled, self.window?.isKeyWindow == true else { return }
        if let current = UIResponder.moshroomCurrentFirst as? UIView, current.window === self.window,
           current is UITextInput, !(current is MoshroomDirectInput) { return }
        self.input.becomeFirstResponder()
      }
    }

    func textFieldDidBeginEditing(_ textField: UITextField) {
      // A manual tap takes precedence over any queued navigation.
      if let pending = field.pendingFormField, pending.wrappedValue != nil {
        pending.wrappedValue = nil
      }
    }

    @objc private func changed() {
      // Do not feed a partially composed character back into the keyboard.
      guard input.markedTextRange == nil else { return }
      let entered = input.text ?? ""
      field.text = entered
      let normalized = field.text
      guard entered != normalized else { return }
      let offset = input.selectedTextRange.map { input.offset(from: input.beginningOfDocument, to: $0.start) }
      input.text = normalized
      if let offset, let caret = input.position(from: input.beginningOfDocument, offset: min(offset, normalized.utf16.count)) {
        input.selectedTextRange = input.textRange(from: caret, to: caret)
      }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
      advance()
      return false
    }

    @objc private func advance() {
      guard input.isFirstResponder, input.markedTextRange == nil else { return }
      if let id = field.nextId, let list = enclosingList,
         let next = findField(id, in: list), next.input.becomeFirstResponder() { return }
      // A List may not yet have created a field beyond the visible rows.
      if let id = field.nextId, let pending = field.pendingFormField {
        pending.wrappedValue = id
        return
      }
      input.resignFirstResponder()
      field.onReturn?()
    }

    private var enclosingList: UIView? {
      var parent = superview
      while let view = parent {
        if view is UICollectionView || view is UITableView { return view }
        parent = view.superview
      }
      return nil
    }

    private func findField(_ id: String, in view: UIView) -> ViewWrapper? {
      if let candidate = view as? ViewWrapper, candidate.field.id == id,
         candidate.input.isEnabled, candidate.window === window { return candidate }
      for child in view.subviews where !child.isHidden {
        if let result = findField(id, in: child) { return result }
      }
      return nil
    }
  }
}
