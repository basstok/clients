import SwiftUI
import UIKit
import UniformTypeIdentifiers


@MainActor
enum RichEmailMarkdown {
    static let maximumSourceBytes = 16 * 1024
    enum Failure: Error { case tooLong }

    private struct Style: Equatable {
        var bold = false
        var italic = false
        var link: URL?

        var markers: [Marker] {
            var result: [Marker] = []
            if bold { result.append(.bold) }
            if italic { result.append(.italic) }
            if let link { result.append(.link(link)) }
            return result
        }
    }

    private enum Marker: Equatable {
        case bold, italic, link(URL)
        var opening: String {
            switch self {
            case .bold: "**"
            case .italic: "_"
            case .link: "["
            }
        }
        var closing: String {
            switch self {
            case .bold: "**"
            case .italic: "_"
            case .link(let url): "](<" + url.absoluteString
                .replacingOccurrences(of: "\\", with: "%5C")
                .replacingOccurrences(of: "<", with: "%3C")
                .replacingOccurrences(of: ">", with: "%3E") + ">)"
            }
        }
    }

    private struct Piece {
        var text: String
        var style: Style
    }

    static func safeLink(_ value: String) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.utf8.count <= 2048,
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              let components = URLComponents(string: value), let scheme = components.scheme?.lowercased(),
              ["https", "http", "mailto"].contains(scheme),
              (scheme == "mailto" ? !components.path.isEmpty : components.host?.isEmpty == false) else { return nil }
        return components.url
    }

    static func font(_ base: UIFont, bold: Bool, italic: Bool) -> UIFont {
        var traits: UIFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }
        return base.fontDescriptor.withSymbolicTraits(traits).map { UIFont(descriptor: $0, size: base.pointSize) } ?? base
    }

    static func attributed(_ source: String, font base: UIFont) throws -> NSAttributedString {
        guard source.utf8.count <= maximumSourceBytes else { throw Failure.tooLong }
        let parsed = try AttributedString(markdown: source,
            options: .init(allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let result = NSMutableAttributedString(string: "")
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(base, bold: intent.contains(.stronglyEmphasized), italic: intent.contains(.emphasized)),
                .foregroundColor: UIColor.label
            ]
            if let link = run.link.flatMap({ safeLink($0.absoluteString) }) { attributes[.link] = link }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return result
    }

    static func normalized(_ text: NSAttributedString, font base: UIFont) throws -> NSAttributedString {
        guard text.length <= maximumSourceBytes, text.string.utf8.count <= maximumSourceBytes else { throw Failure.tooLong }
        let result = NSMutableAttributedString(string: "")
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            let traits = (attributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits ?? []
            var kept: [NSAttributedString.Key: Any] = [
                .font: font(base, bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic)),
                .foregroundColor: UIColor.label
            ]
            if let link = link(in: attributes) { kept[.link] = link }
            let value = (text.string as NSString).substring(with: range)
                .replacingOccurrences(of: "\u{FFFC}", with: "")
            result.append(NSAttributedString(string: value, attributes: kept))
        }
        return result
    }

    private static func link(in attributes: [NSAttributedString.Key: Any]) -> URL? {
        if let url = attributes[.link] as? URL { return safeLink(url.absoluteString) }
        return (attributes[.link] as? String).flatMap(safeLink)
    }

    static func source(_ text: NSAttributedString) throws -> String {
        guard text.length <= maximumSourceBytes, text.string.utf8.count <= maximumSourceBytes else { throw Failure.tooLong }
        var pieces: [Piece] = []
        var offset = 0
        for character in text.string {
            let attributes = text.attributes(at: offset, effectiveRange: nil)
            let traits = (attributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits ?? []
            pieces.append(Piece(text: String(character), style: Style(
                bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic), link: link(in: attributes))))
            offset += String(character).utf16.count
        }
        var index = 0
        while index < pieces.count {
            guard pieces[index].text.allSatisfy(\.isWhitespace) else { index += 1; continue }
            let start = index
            while index < pieces.count && pieces[index].text.allSatisfy(\.isWhitespace) { index += 1 }
            let left = start > 0 ? pieces[start - 1].style : Style()
            let right = index < pieces.count ? pieces[index].style : Style()
            let containsNewline = pieces[start..<index].contains { $0.text.contains(where: \.isNewline) }
            let style = containsNewline ? Style() : Style(
                bold: left.bold && right.bold, italic: left.italic && right.italic,
                link: left.link == right.link ? left.link : nil)
            for whitespace in start..<index { pieces[whitespace].style = style }
        }
        var runs: [Piece] = []
        for piece in pieces {
            if runs.last?.style == piece.style { runs[runs.count - 1].text += piece.text }
            else { runs.append(piece) }
        }
        var result = ""
        var opened: [Marker] = []
        var lineStart = true
        for (index, run) in runs.enumerated() {
            let desired = run.style.markers
            let common = zip(opened, desired).prefix { pair in pair.0 == pair.1 }.count
            for marker in opened.dropFirst(common).reversed() { result += marker.closing }
            for marker in desired.dropFirst(common) { result += marker.opening }
            opened = desired
            let touchesFormatting = !desired.isEmpty ||
                (index > 0 && !runs[index - 1].style.markers.isEmpty) ||
                (index + 1 < runs.count && !runs[index + 1].style.markers.isEmpty)
            let scalars = Array(run.text.unicodeScalars)
            for (position, scalar) in scalars.enumerated() {
                if scalar == "\n" || scalar == "\r" {
                    result.unicodeScalars.append(scalar)
                    lineStart = true
                    continue
                }
                let boundary = touchesFormatting && (position == 0 || position == scalars.count - 1)
                if boundary || scalar == "\t" || (scalar == " " && (lineStart || position == scalars.count - 1)) {
                    result += "&#\(scalar.value);"
                } else {
                    if scalar.isASCII && CharacterSet.punctuationCharacters.union(.symbols).contains(scalar) {
                        result += "\\"
                    }
                    result.unicodeScalars.append(scalar)
                }
                if scalar != " " && scalar != "\t" { lineStart = false }
            }
            guard result.utf8.count <= maximumSourceBytes else { throw Failure.tooLong }
        }
        for marker in opened.reversed() { result += marker.closing }
        guard result.utf8.count <= maximumSourceBytes else { throw Failure.tooLong }
        return result
    }
}

// A transient native editing request; this carries no delivery or resource authority.
struct RichEmailLinkEdit: Identifiable {
    let id = UUID()
    let url: String
    let commit: @MainActor (String) -> Bool
    let cancel: @MainActor () -> Void
}

@MainActor
struct RichEmailLinkEditor: View {
    let request: RichEmailLinkEdit
    let finish: () -> Void
    @State private var url: String
    @State private var couldNotApply = false
    @FocusState private var focused: Bool

    init(request: RichEmailLinkEdit, finish: @escaping () -> Void) {
        self.request = request; self.finish = finish
        _url = State(initialValue: request.url)
    }

    var body: some View {
        Form {
            Section {
                TextField(localized("URL"), text: $url)
                    .keyboardType(.URL).textContentType(.URL)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($focused).accessibilityIdentifier("email-link-url")
            }
            if couldNotApply { Text(localized("Couldn’t update this link. Cancel and check the selected text.")).foregroundStyle(.secondary) }
        }
        .navigationTitle(localized("Link")).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel")) { request.cancel(); finish() }
                    .accessibilityIdentifier("email-link-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Done")) {
                    if request.commit(url) { finish() } else { couldNotApply = true }
                }
                .disabled(RichEmailMarkdown.safeLink(url) == nil)
                .accessibilityIdentifier("email-link-done")
            }
        }
        .task { focused = true }
        .onDisappear { url = "" }
    }
}

@MainActor
struct RichEmailEditor: UIViewRepresentable {
    @Binding var text: String
    @Environment(\.isEnabled) private var enabled

    let onEditLink: (RichEmailLinkEdit) -> Void
    let onFailure: (String) -> Void
    let isCurrent: @MainActor () -> Bool
    var focus: Binding<Bool>?
    var attachmentMenu: UIMenu?
    var attachmentEnabled: Bool

    init(text: Binding<String>, focus: Binding<Bool>? = nil, attachmentMenu: UIMenu? = nil,
         attachmentEnabled: Bool = false,
         isCurrent: @escaping @MainActor () -> Bool,
         onEditLink: @escaping (RichEmailLinkEdit) -> Void,
         onFailure: @escaping (String) -> Void) {
        _text = text; self.focus = focus; self.isCurrent = isCurrent
        self.onEditLink = onEditLink; self.onFailure = onFailure
        self.attachmentMenu = attachmentMenu
        self.attachmentEnabled = attachmentEnabled
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeUIView(context: Context) -> RichEmailTextView {
        let view = RichEmailTextView()
        view.accessibilityIdentifier = "email-compose-body"
        view.accessibilityLabel = localized("Message")
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        context.coordinator.presentLinkEditor = onEditLink
        context.coordinator.reportFailure = onFailure
        context.coordinator.authoringIsCurrent = isCurrent
        context.coordinator.focus = focus
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.allowsEditingTextAttributes = true
        view.dataDetectorTypes = []
        view.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.plainText.identifier, UTType.rtf.identifier])
        view.delegate = context.coordinator
        view.pasteDelegate = context.coordinator
        view.didFormat = { [weak coordinator = context.coordinator] view in coordinator?.textViewDidChange(view) }
        view.mayFormat = { [weak coordinator = context.coordinator] view, trait in coordinator?.canFormat(view, trait: trait) == true }
        if let attachmentMenu {
            let toolbar = UIToolbar()
            let item = UIBarButtonItem(image: UIImage(systemName: "paperclip"), menu: attachmentMenu)
            item.accessibilityLabel = localized("Add attachment")
            item.accessibilityIdentifier = "email-add-attachment"
            item.isEnabled = attachmentEnabled
            toolbar.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil), item]
            toolbar.sizeToFit()
            view.inputAccessoryView = toolbar
            context.coordinator.attachmentItem = item
        }
        context.coordinator.load(text, into: view)
        return view
    }

    func updateUIView(_ view: RichEmailTextView, context: Context) {
        let endsEditing = context.coordinator.lastRequestedFocus == true && focus?.wrappedValue == false
        context.coordinator.lastRequestedFocus = focus?.wrappedValue
        context.coordinator.text = $text
        context.coordinator.presentLinkEditor = onEditLink
        context.coordinator.reportFailure = onFailure
        context.coordinator.authoringIsCurrent = isCurrent
        context.coordinator.focus = focus
        // Replacing a live keyboard menu during every SwiftUI focus/text update
        // reenters accessory layout. Its actions keep this editor's exact owner;
        // update only eligibility, without replacing the native menu hierarchy.
        if let item = context.coordinator.attachmentItem {
            let available = enabled && isCurrent() && attachmentEnabled
            if item.isEnabled != available { item.isEnabled = available }
        }
        context.coordinator.load(text, into: view)
        view.isEditable = enabled && context.coordinator.acceptsInput
        view.isUserInteractionEnabled = enabled
        // Only an explicit true-to-false request ends native editing. An initial
        // false value must not revoke the tap which is becoming first responder.
        if (!view.isEditable || endsEditing), view.isFirstResponder { view.resignFirstResponder() }
    }

    static func dismantleUIView(_ view: RichEmailTextView, coordinator: Coordinator) {
        coordinator.active = false
        coordinator.presentLinkEditor = nil
        coordinator.reportFailure = nil
        coordinator.authoringIsCurrent = nil
        coordinator.focus = nil
        coordinator.attachmentItem?.menu = nil
        coordinator.attachmentItem = nil
        view.inputAccessoryView = nil
        view.delegate = nil
        view.pasteDelegate = nil
        view.didFormat = nil
        view.mayFormat = nil
        view.resignFirstResponder()
        view.attributedText = NSAttributedString(string: "")
        coordinator.accepted = NSAttributedString(string: "")
        coordinator.text = .constant("")
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RichEmailTextView, context: Context) -> CGSize? {
        guard let width = proposal.width else { return nil }
        return CGSize(width: width, height: proposal.height ?? max(180, (uiView.font?.lineHeight ?? 20) * 6))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UITextPasteDelegate {
        var text: Binding<String>
        private(set) var lastSource: String?
        var accepted = NSAttributedString(string: "")
        private var selection = NSRange(location: 0, length: 0)
        private var updating = false
        private(set) var acceptsInput = true
        var active = true
        var presentLinkEditor: ((RichEmailLinkEdit) -> Void)?
        var reportFailure: ((String) -> Void)?
        var authoringIsCurrent: (@MainActor () -> Bool)?
        var focus: Binding<Bool>?
        var lastRequestedFocus: Bool?
        var attachmentItem: UIBarButtonItem?

        init(text: Binding<String>) { self.text = text }

        func load(_ source: String, into view: UITextView) {
            guard active, source != lastSource else { return }
            updating = true
            defer { updating = false }
            view.unmarkText()
            let parsed = try? RichEmailMarkdown.attributed(source, font: .preferredFont(forTextStyle: .body))
            acceptsInput = parsed != nil
            let value = parsed ?? NSAttributedString(string: "")
            let previous = view.selectedRange
            view.attributedText = value
            let location = min(previous.location, value.length)
            view.selectedRange = NSRange(location: location, length: min(previous.length, value.length - location))
            view.typingAttributes = [.font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label]
            view.undoManager?.removeAllActions()
            accepted = value
            selection = view.selectedRange
            lastSource = source
            view.isEditable = acceptsInput
            if !acceptsInput { limit(view) }
        }

        func textView(_ view: UITextView, shouldChangeTextIn range: NSRange, replacementText value: String) -> Bool {
            guard active, acceptsInput, range.location >= 0, range.length >= 0,
                  range.location <= view.textStorage.length,
                  range.length <= view.textStorage.length - range.location,
                  value.utf8.count <= RichEmailMarkdown.maximumSourceBytes else { return false }
            let buffer = view.text as NSString
            func isScalarBoundary(_ offset: Int) -> Bool {
                guard offset > 0, offset < buffer.length else { return true }
                return !((0xD800...0xDBFF).contains(buffer.character(at: offset - 1)) &&
                    (0xDC00...0xDFFF).contains(buffer.character(at: offset)))
            }
            guard isScalarBoundary(range.location), isScalarBoundary(range.location + range.length) else { return false }
            let candidate = NSMutableAttributedString(attributedString: view.attributedText)
            candidate.replaceCharacters(in: range, with: NSAttributedString(string: value, attributes: view.typingAttributes))
            if view.markedTextRange != nil { return candidate.length <= RichEmailMarkdown.maximumSourceBytes }
            guard (try? RichEmailMarkdown.source(candidate)) != nil else { limit(view); return false }
            return true
        }

        func textViewDidChange(_ view: UITextView) {
            guard active, acceptsInput, !updating, view.markedTextRange == nil else { return }
            guard let source = try? RichEmailMarkdown.source(view.attributedText) else {
                updating = true
                view.attributedText = accepted
                view.selectedRange = selection
                view.undoManager?.removeAllActions()
                updating = false
                limit(view)
                return
            }
            accepted = NSAttributedString(attributedString: view.attributedText)
            selection = view.selectedRange
            lastSource = source
            if text.wrappedValue != source { text.wrappedValue = source }
        }

        func textViewDidBeginEditing(_ view: UITextView) {
            if focus?.wrappedValue == false { focus?.wrappedValue = true }
        }
        func textViewDidEndEditing(_ view: UITextView) {
            textViewDidChange(view)
            if focus?.wrappedValue == true { focus?.wrappedValue = false }
        }


        func textView(_ view: UITextView, primaryActionFor item: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link = item.content else { return defaultAction }
            return primaryLinkAction(in: view, range: item.range, defaultAction: defaultAction)
        }

        func primaryLinkAction(in view: UITextView, range: NSRange, defaultAction: UIAction) -> UIAction? {
            // This delegate belongs to the authoring editor only. Ordinary
            // nonauthoring/read-only text retains UIKit's supplied action.
            guard let isCurrent = authoringIsCurrent, view.isEditable else { return defaultAction }
            guard active, isCurrent(), presentLinkEditor != nil, let request = linkEditRequest(in: view, range: range),
                  !request.url.isEmpty else {
                // Returning nil lets UIKit offer its default text-item menu.
                // An obsolete authoring action must instead do nothing.
                return UIAction(title: localized("Edit Link")) { _ in }
            }
            let original = NSAttributedString(attributedString: view.attributedText)
            var performed = false
            return UIAction(title: localized("Edit Link"), image: UIImage(systemName: "link")) { [weak self, weak view] _ in
                guard !performed, let self, let view, self.active, isCurrent(),
                      view.window != nil, view.isEditable, view.markedTextRange == nil,
                      view.attributedText.isEqual(to: original), let present = self.presentLinkEditor else { return }
                performed = true
                view.resignFirstResponder()
                present(request)
            }
        }

        func canFormat(_ view: UITextView, trait: UIFontDescriptor.SymbolicTraits) -> Bool {
            guard active, view.isEditable, view.markedTextRange == nil else { return false }
            let range = view.selectedRange
            guard range.length > 0 else { return true }
            let candidate = NSMutableAttributedString(attributedString: view.attributedText)
            var removing = true
            candidate.enumerateAttribute(.font, in: range) { value, _, _ in
                if (value as? UIFont)?.fontDescriptor.symbolicTraits.contains(trait) != true { removing = false }
            }
            candidate.enumerateAttribute(.font, in: range) { value, span, _ in
                var traits = (value as? UIFont)?.fontDescriptor.symbolicTraits ?? []
                if removing { traits.remove(trait) } else { traits.insert(trait) }
                candidate.addAttribute(.font, value: RichEmailMarkdown.font(.preferredFont(forTextStyle: .body),
                    bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic)), range: span)
            }
            guard (try? RichEmailMarkdown.source(candidate)) != nil else { limit(view); return false }
            return true
        }

        func textView(_ view: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            let actions = suggestedActions.filter {
                guard let menu = $0 as? UIMenu else { return true }
                return menu.identifier != .format && menu.identifier != .textStyle
            }
            guard active, view.isEditable, range.length > 0, range.location < view.textStorage.length,
                  range.length <= view.textStorage.length - range.location,
                  view.markedTextRange == nil else { return UIMenu(children: actions) }
            let original = NSAttributedString(attributedString: view.attributedText)
            var formatting: [UIMenuElement] = [
                UICommand(title: localized("Bold"), image: UIImage(systemName: "bold"), action: #selector(UIResponderStandardEditActions.toggleBoldface(_:)), propertyList: nil),
                UICommand(title: localized("Italic"), image: UIImage(systemName: "italic"), action: #selector(UIResponderStandardEditActions.toggleItalics(_:)), propertyList: nil)
            ]
            formatting.append(UIAction(title: localized("Add link"), image: UIImage(systemName: "link")) { [weak self, weak view] _ in
                guard let self, let view, view.attributedText.isEqual(to: original) else { return }
                self.editLink(in: view, range: range)
            })
            if view.textStorage.attribute(.link, at: range.location, effectiveRange: nil) != nil {
                formatting.append(UIAction(title: localized("Remove link")) { [weak self, weak view] _ in
                    guard let self, let view, self.active, view.attributedText.isEqual(to: original) else { return }
                    let candidate = NSMutableAttributedString(attributedString: original)
                    candidate.removeAttribute(.link, range: range)
                    self.applyLinkChange(candidate, to: view)
                })
            }
            return UIMenu(children: actions + [UIMenu(title: localized("Format"), identifier: .format, children: formatting)])
        }

        func textPasteConfigurationSupporting(_ supporting: any UITextPasteConfigurationSupporting,
            combineItemAttributedStrings strings: [NSAttributedString], for range: UITextRange) -> NSAttributedString {
            guard let view = supporting as? UITextView, active, acceptsInput else { return NSAttributedString(string: "") }
            let location = view.offset(from: view.beginningOfDocument, to: range.start)
            let length = view.offset(from: range.start, to: range.end)
            let target = NSRange(location: location, length: length)
            let combined = NSMutableAttributedString(string: "")
            do {
                for string in strings {
                    guard string.length <= RichEmailMarkdown.maximumSourceBytes - combined.length else { throw RichEmailMarkdown.Failure.tooLong }
                    combined.append(try RichEmailMarkdown.normalized(string, font: .preferredFont(forTextStyle: .body)))
                }
                if combined.length == 0 && strings.contains(where: { $0.length > 0 }) {
                    return view.attributedText.attributedSubstring(from: target)
                }
                let candidate = NSMutableAttributedString(attributedString: view.attributedText)
                candidate.replaceCharacters(in: target, with: combined)
                _ = try RichEmailMarkdown.source(candidate)
                return combined
            } catch {
                limit(view)
                return view.attributedText.attributedSubstring(from: target)
            }
        }

        private func limit(_ view: UITextView) {
            reportFailure?(localized("Shorten the message before adding more text or formatting."))
        }

        private func applyLinkChange(_ value: NSAttributedString, to view: UITextView) {
            guard active, view.isEditable, (try? RichEmailMarkdown.source(value)) != nil else { limit(view); return }
            let previous = NSAttributedString(attributedString: view.attributedText)
            let selected = view.selectedRange
            view.undoManager?.registerUndo(withTarget: view) { [weak self] target in
                MainActor.assumeIsolated { self?.applyLinkChange(previous, to: target) }
            }
            view.textStorage.setAttributedString(value)
            view.selectedRange = selected
            textViewDidChange(view)
        }

        private func editLink(in view: UITextView, range: NSRange) {
            guard let presentLinkEditor, let request = linkEditRequest(in: view, range: range) else { return }
            view.resignFirstResponder()
            presentLinkEditor(request)
        }

        func linkEditRequest(in view: UITextView, range: NSRange) -> RichEmailLinkEdit? {
            let isCurrent = authoringIsCurrent
            guard active, view.isEditable, view.markedTextRange == nil, range.location >= 0, range.length > 0,
                  range.location <= view.textStorage.length,
                  range.length <= view.textStorage.length - range.location,
                  isCurrent?() != false else { return nil }
            let original = NSAttributedString(attributedString: view.attributedText)
            let url = (view.textStorage.attribute(.link, at: range.location, effectiveRange: nil) as? URL)?.absoluteString ?? ""
            return RichEmailLinkEdit(url: url, commit: { [weak self, weak view] value in
                guard let self, self.active, isCurrent?() != false, let view, view.window != nil, view.isEditable, view.markedTextRange == nil,
                      view.attributedText.isEqual(to: original), let url = RichEmailMarkdown.safeLink(value) else { return false }
                let candidate = NSMutableAttributedString(attributedString: original)
                candidate.addAttribute(.link, value: url, range: range)
                guard (try? RichEmailMarkdown.source(candidate)) != nil else { self.limit(view); return false }
                view.selectedRange = range
                self.applyLinkChange(candidate, to: view)
                view.becomeFirstResponder()
                return true
            }, cancel: { [weak self, weak view] in
                guard self?.active == true, isCurrent?() != false, let view, view.window != nil,
                      view.isEditable, view.markedTextRange == nil,
                      view.attributedText.isEqual(to: original) else { return }
                view.selectedRange = range
                view.becomeFirstResponder()
            })
        }
    }
}

@MainActor
final class RichEmailTextView: UITextView {
    var didFormat: ((UITextView) -> Void)?
    var mayFormat: ((UITextView, UIFontDescriptor.SymbolicTraits) -> Bool)?

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.toggleUnderline(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }

    override func toggleBoldface(_ sender: Any?) {
        guard mayFormat?(self, .traitBold) != false else { return }
        super.toggleBoldface(sender)
        didFormat?(self)
    }
    override func toggleItalics(_ sender: Any?) {
        guard mayFormat?(self, .traitItalic) != false else { return }
        super.toggleItalics(sender)
        didFormat?(self)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
        let base = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traitCollection)
        let selection = selectedRange
        textStorage.beginEditing()
        textStorage.enumerateAttribute(.font, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
            let traits = (value as? UIFont)?.fontDescriptor.symbolicTraits ?? []
            textStorage.addAttribute(.font, value: RichEmailMarkdown.font(base,
                bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic)), range: range)
        }
        textStorage.endEditing()
        selectedRange = selection
        let traits = (typingAttributes[.font] as? UIFont)?.fontDescriptor.symbolicTraits ?? []
        typingAttributes[.font] = RichEmailMarkdown.font(base, bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic))
    }
}
