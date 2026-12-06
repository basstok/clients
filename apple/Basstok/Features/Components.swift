import AVFoundation
import AVKit
import ImageIO
import Observation
import PDFKit
import QuickLook
import SwiftUI
import Synchronization
import UniformTypeIdentifiers
import UIKit

@MainActor
func openBasstokSettings() {
    if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url)
    }
}

// Current Apple toolbars provide their own enclosing material. Keep More's
// symbol and accessible label shared instead of drawing a second circle.
struct MoreActionsLabel: View {
    var title: String = localized("More")

    var body: some View {
        SwiftUI.Label(title, systemImage: "ellipsis").labelStyle(.iconOnly)
    }
}

// Render the row's disclosure as an inline typographic mark. This keeps its
// baseline with the date and avoids a separately adapting List image accessory.
struct InboxDisclosureMark: View {
    var body: some View {
        Text(Image(systemName: "chevron.forward"))
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Color(uiColor: .tertiaryLabel))
            .accessibilityHidden(true)
    }
}

struct UnreadIndicator: View {
    let unread: Bool
    var announcesUnread = false

    var body: some View {
        Circle().fill(.tint).frame(width: 8, height: 8)
            .opacity(unread ? 1 : 0).accessibilityHidden(!announcesUnread || !unread)
            .accessibilityLabel(localized("Unread"))
    }
}


struct EmptyCollectionView: View {
    let title: String
    let systemImage: String
    var actionTitle: String? = nil
    var actionIdentifier = "empty-collection-create"
    var action: () -> Void = {}

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            ContentUnavailableView {
                SwiftUI.Label(title, systemImage: systemImage)
            } actions: {
                if let actionTitle {
                    Button(action: action) {
                        Text(actionTitle).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(actionIdentifier)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("empty-collection")
    }
}

extension View {
    func basstokProminentButton() -> some View {
        buttonStyle(.borderedProminent)
    }

    // Apply directly to the parent
    // List, before navigation destinations, tasks and data/editing modifiers.
    @ViewBuilder func resetParentListScroll(enabled: Bool = true, keepsContentMounted: Bool = false) -> some View {
        if enabled { modifier(ParentListScrollReset(keepsContentMounted: keepsContentMounted)) }
        else { self }
    }

    // The system owns search chrome,
    // focus, cancellation and its navigation transition. Query work stays local.
    @ViewBuilder func pullDownSearch(text: Binding<String>, isPresented: Binding<Bool>? = nil, enabled: Bool = true,
                        displayMode: SearchFieldPlacement.NavigationBarDrawerDisplayMode = .automatic,
                        minimizesWhenInactive: Bool = false, prompt: String = "Search", onOverflowChange: ((Bool) -> Void)? = nil,
                        onSubmit: @escaping () -> Void = {}) -> some View {
        if enabled {
            modifier(PullDownSearch(text: text, presentation: isPresented, displayMode: displayMode,
                                    minimizesWhenInactive: minimizesWhenInactive, prompt: prompt,
                                    overflowChanged: onOverflowChange, submit: onSubmit))
        } else { self }
    }
}

private struct ParentListScrollReset: ViewModifier {
    let keepsContentMounted: Bool
    @State private var revision = 0
    @State private var visible = false

    func body(content: Self.Content) -> some View {
        // Lifecycle belongs to this stable container, not each replacement List.
        ZStack {
            if visible || keepsContentMounted {
                Group {
                    content.id(revision)
                }
                .transition(.identity)
            } else { Color.clear }
        }
        .onAppear { visible = true }
        .onDisappear {
            guard visible else { return }
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { visible = false; revision &+= 1 }
        }
    }
}

// The deliberately repeated tab tap
// reveals its real parent, then lets that same path owner restore its default.
struct NativeTabReturnOnAppearance: UIViewControllerRepresentable {
    let returnToDefault: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.returnToDefault = returnToDefault
    }
    final class Controller: UIViewController {
        var returnToDefault: () -> Void = {}
        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // The deliberate parent reveal has finished its native transition.
            // No guessed delay, scroll offset or second navigation owner.
            returnToDefault()
        }
    }
}

// The navigation destination owns its List's scroll edge and Search together,
// before UIKit captures a push/pop transition. Mail and Phone Recents attach
// their UISearchController on a deliberate pull or explicit accessibility action.
struct CollapsedListSearch: ViewModifier {
    @Binding var text: String
    @Binding var isPresented: Bool
    let enabled: Bool
    var entry = 0

    func body(content: Content) -> some View {
        content
            .scrollBounceBehavior(.always, axes: .vertical)
            .background(NativeSearchListContainment(enabled: enabled,
                search: .init(text: $text, isPresented: $isPresented, revealsOnPull: true)).id(entry).frame(width: 0, height: 0))
    }
}

struct NativeSearchListContainment: UIViewControllerRepresentable {
    let enabled: Bool
    var search: Search? = nil

    struct Search {
        var text: Binding<String>
        var isPresented: Binding<Bool>
        var revealsOnPull = false
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.enabled = enabled
        controller.input = search
        return controller
    }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.enabled = enabled
        controller.input = search
        controller.bindScrollView()
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.unbindScrollView() }

    final class Controller: UIViewController, UISearchBarDelegate, UISearchControllerDelegate {
        var enabled = false
        var input: Search?
        private weak var boundOwner: UIViewController?
        private weak var boundScroll: UIScrollView?
        private weak var boundSearch: UISearchController?
        private weak var previousScroll: UIScrollView?
        private weak var previousSearch: UISearchController?
        private var previousDefinesPresentationContext = false
        private var ownedSearch: UISearchController?
        private var synchronizing = false
        private var departing = false
        private var appeared = false
        private var revealedSearch = false

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.backgroundColor = .clear
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil { unbindScrollView() } else { bindScrollView() }
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            departing = false
            appeared = false
            // Establish the destination's scroll edge before UIKit captures its
            // navigation transition, not only after the destination appears.
            bindScrollView()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            // SwiftUI may finish this background controller's appearance before
            // its navigation destination finishes moving. The destination's own
            // transition completion, not this child's callback, reveals Search.
            let reveal = { [weak self] in
                guard let self, !self.departing else { return }
                if let owner = self.boundOwner,
                   owner.navigationController?.topViewController !== owner { return }
                self.appeared = true
                self.ownedSearch?.searchBar.alpha = 1
            }
            if let transition = boundOwner?.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in reveal() }) {
                return
            }
            reveal()
        }
        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            departing = true
            appeared = false
            // Search belongs only to this collection. Remove it before UIKit
            // snapshots the outgoing bar; otherwise its collapsed drawer is
            // expanded briefly while animating back to the search-free parent.
            if let owner = boundOwner, let search = ownedSearch,
               owner.navigationItem.searchController === search {
                synchronizing = true
                search.isActive = false
                search.searchBar.isHidden = true
                owner.navigationItem.searchController = nil
                synchronizing = false
            }
        }
        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            bindScrollView()
        }
        override func viewWillLayoutSubviews() {
            super.viewWillLayoutSubviews()
            bindScrollView()
        }

        func bindScrollView() {
            guard enabled else {
                revealedSearch = false
                unbindScrollView()
                return
            }
            guard !departing else { return }
            var candidate = parent
            while let owner = candidate {
                if owner.navigationController?.viewControllers.contains(where: { $0 === owner }) == true {
                    // A declarative list reset can mount this child while its
                    // owning destination is already leaving. Do not attach a
                    // replacement Search to the outgoing navigation snapshot.
                    guard !owner.isMovingFromParent,
                          owner.transitionCoordinator?.viewController(forKey: .from) !== owner else { return }
                    guard owner.isViewLoaded, let scroll = scrollView(in: owner.view) else { return }
                    if boundOwner !== owner || boundScroll !== scroll {
                        unbindScrollView()
                        previousScroll = owner.contentScrollView(for: .top)
                        boundOwner = owner; boundScroll = scroll
                        boundSearch = owner.navigationItem.searchController
                        previousSearch = boundSearch
                        previousDefinesPresentationContext = owner.definesPresentationContext
                        owner.setContentScrollView(scroll, for: .top)
                        if input?.revealsOnPull == true {
                            scroll.panGestureRecognizer.addTarget(self, action: #selector(revealSearchOnPull(_:)))
                        }
                    } else if boundSearch !== owner.navigationItem.searchController {
                        // SwiftUI may attach Search after mounting the List.
                        // Bind that controller before its first bar layout too.
                        boundSearch = owner.navigationItem.searchController
                        owner.setContentScrollView(scroll, for: .top)
                    }
                    if !owner.navigationItem.hidesSearchBarWhenScrolling {
                        owner.navigationItem.hidesSearchBarWhenScrolling = true
                    }
                    synchronizeSearch(in: owner)
                    return
                }
                candidate = owner.parent
            }
        }

        private func synchronizeSearch(in owner: UIViewController) {
            guard let input else { return }
            if input.revealsOnPull {
                // UIKit can expand a stacked drawer on a short List. Wait for
                // the List's own pull or the explicit accessibility action so
                // collapsed Search occupies no space, even while loading.
                if input.isPresented.wrappedValue { revealedSearch = true }
                guard revealedSearch else { return }
            }
            synchronizing = true
            defer { synchronizing = false }
            if ownedSearch == nil {
                let search = UISearchController(searchResultsController: nil)
                search.obscuresBackgroundDuringPresentation = false
                search.searchBar.placeholder = localized("Search")
                search.searchBar.autocapitalizationType = .none
                search.searchBar.autocorrectionType = .no
                search.searchBar.delegate = self
                search.delegate = self
                ownedSearch = search
            }
            guard let search = ownedSearch else { return }
            search.searchBar.isHidden = false
            search.searchBar.alpha = input.revealsOnPull || appeared ? 1 : 0
            owner.definesPresentationContext = true
            owner.navigationItem.preferredSearchBarPlacement = .stacked
            if owner.navigationItem.searchController !== search {
                owner.navigationItem.searchController = search
                boundSearch = search
            }
            if search.searchBar.text != input.text.wrappedValue {
                search.searchBar.text = input.text.wrappedValue
            }
            if search.isActive != input.isPresented.wrappedValue,
               !input.isPresented.wrappedValue || owner.view.window != nil {
                search.isActive = input.isPresented.wrappedValue
            }
        }

        @objc private func revealSearchOnPull(_ pan: UIPanGestureRecognizer) {
            guard !revealedSearch, !departing, pan.state == .changed,
                  let scroll = boundScroll, let owner = boundOwner,
                  owner.navigationController?.topViewController === owner,
                  scroll.contentOffset.y <= -scroll.adjustedContentInset.top else { return }
            let motion = pan.velocity(in: scroll)
            guard motion.y > abs(motion.x) else { return }
            revealedSearch = true
            synchronizeSearch(in: owner)
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            guard !synchronizing, let input, input.text.wrappedValue != searchText else { return }
            input.text.wrappedValue = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            searchBar.resignFirstResponder()
        }

        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            guard !synchronizing, let input else { return }
            input.text.wrappedValue = ""
            input.isPresented.wrappedValue = false
        }

        func willPresentSearchController(_ searchController: UISearchController) {
            guard !synchronizing, let input, !input.isPresented.wrappedValue else { return }
            input.isPresented.wrappedValue = true
        }

        func didDismissSearchController(_ searchController: UISearchController) {
            guard !synchronizing, let input, input.isPresented.wrappedValue else { return }
            input.isPresented.wrappedValue = false
        }

        private func scrollView(in root: UIView) -> UIScrollView? {
            if let scroll = root as? UIScrollView { return scroll }
            for child in root.subviews where !child.isHidden {
                if let scroll = scrollView(in: child) { return scroll }
            }
            return nil
        }

        func unbindScrollView() {
            let owner = boundOwner, scroll = boundScroll, previous = previousScroll
            scroll?.panGestureRecognizer.removeTarget(self, action: #selector(revealSearchOnPull(_:)))
            synchronizing = true
            if let owner, let search = ownedSearch, owner.navigationItem.searchController === search {
                search.isActive = false
                owner.navigationItem.searchController = previousSearch
                owner.definesPresentationContext = previousDefinesPresentationContext
            }
            ownedSearch?.searchBar.delegate = nil
            ownedSearch?.delegate = nil
            ownedSearch = nil
            previousSearch = nil
            synchronizing = false
            boundOwner = nil; boundScroll = nil; boundSearch = nil; previousScroll = nil
            if let owner, let scroll,
               owner.navigationController?.viewControllers.contains(where: { $0 === owner }) == true,
               owner.contentScrollView(for: .top) === scroll {
                owner.setContentScrollView(previous, for: .top)
            }
        }
    }
}

private struct PullDownSearch: ViewModifier {
    @Binding var text: String
    let presentation: Binding<Bool>?
    let displayMode: SearchFieldPlacement.NavigationBarDrawerDisplayMode
    let minimizesWhenInactive: Bool
    let prompt: String
    let overflowChanged: ((Bool) -> Void)?
    let submit: () -> Void
    @State private var localPresentation = false

    func body(content: Self.Content) -> some View {
        Group {
            if #available(iOS 26.0, *), minimizesWhenInactive {
                content
                    .searchable(text: $text, isPresented: presentation ?? $localPresentation,
                                placement: .automatic, prompt: Text(localized(prompt)))
                    .searchToolbarBehavior(.minimize)
            } else if minimizesWhenInactive {
                legacyMinimizedSearch(content)
            } else {
                content
                    .searchable(text: $text, isPresented: presentation ?? $localPresentation,
                                placement: .navigationBarDrawer(displayMode: displayMode), prompt: Text(localized(prompt)))
            }
        }
            .onSubmit(of: .search, submit)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.containerSize.height > 0 &&
                    geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom >
                        geometry.containerSize.height + 1
            } action: { _, overflows in overflowChanged?(overflows) }
    }

    // Older systems have no initially-collapsed drawer mode. Use the same
    // deliberate activation as minimized toolbar search, with no search field
    // mounted until intent. The query and presentation keep their current owner.
    @ViewBuilder private func legacyMinimizedSearch(_ content: Self.Content) -> some View {
        let presented = presentation ?? $localPresentation
        Group {
            if presented.wrappedValue || !text.isEmpty {
                content.searchable(text: $text, isPresented: presented,
                    placement: .navigationBarDrawer(displayMode: .always), prompt: Text(localized(prompt)))
            } else {
                content.toolbar { ToolbarItem(placement: .topBarTrailing) {
                    Button(localized("Search"), systemImage: "magnifyingglass") { presented.wrappedValue = true }
                        .labelStyle(.iconOnly)
                } }
            }
        }
        .onChange(of: presented.wrappedValue) { _, active in
            if !active { text = "" }
        }
    }
}



// Keep ordinary spacing while presenting native emphasis, code and links.
// Never interpret HTML or extended attributes as an executable surface.
func memberMarkdown(_ source: String, baseURL: URL?) -> AttributedString {
    let text = (try? AttributedString(markdown: source,
        options: .init(allowsExtendedAttributes: false,
                       interpretedSyntax: .inlineOnlyPreservingWhitespace),
        baseURL: baseURL)) ?? AttributedString(source)
    return safeMarkdownLinks(text)
}

private func safeMarkdownLinks(_ source: AttributedString) -> AttributedString {
    var text = source
    for run in source.runs {
        if let link = run.link,
           !["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") {
            text[run.range].link = nil
        }
    }
    return text
}

private struct NewsHeading: Equatable {
    let identity: Int
    let level: Int

    init?(_ intent: PresentationIntent?) {
        guard let components = intent?.components, components.count == 1,
              let component = components.first, case let .header(level) = component.kind else { return nil }
        identity = component.identity; self.level = level
    }
}

// Foundation proves real top-level
// headings, including their original source lines. Replace only those lines
// in the existing whitespace-preserving inline parse; other Markdown (code,
// lists, links, quotations) keeps its established ordinary presentation.
// The header's own attributed runs retain inline formatting and block intent.
func newsMarkdown(_ source: String, baseURL: URL?) -> AttributedString {
    func ordinary() -> AttributedString { memberMarkdown(source, baseURL: baseURL) }
    guard source.contains("#") || source.contains("=") || source.contains("-"),
          let full = try? AttributedString(markdown: source,
            options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full,
                failurePolicy: .throwError, appliesSourcePositionAttributes: true),
            baseURL: baseURL) else { return ordinary() }

    struct Heading {
        let kind: NewsHeading
        var text = AttributedString()
        var firstLine = Int.max
        var lastLine = 0
    }
    var headings: [Heading] = []
    for run in full.runs {
        guard let kind = NewsHeading(run.presentationIntent) else { continue }
        if headings.last?.kind != kind { headings.append(.init(kind: kind)) }
        let index = headings.count - 1
        headings[index].text += AttributedString(full[run.range])
        if let position = run.markdownSourcePosition {
            headings[index].firstLine = min(headings[index].firstLine, position.startLine)
            headings[index].lastLine = max(headings[index].lastLine, position.endLine)
        }
    }
    guard !headings.isEmpty else { return ordinary() }

    let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
    let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    var rewritten = "", start = source.startIndex
    var replacements: [(marker: String, text: AttributedString)] = []
    for heading in headings {
        guard heading.firstLine >= 1, heading.firstLine <= heading.lastLine, heading.lastLine <= lines.count else { continue }
        let first = lines[heading.firstLine - 1]
        var last = lines[heading.lastLine - 1]
        let firstText = first.trimmingCharacters(in: .whitespaces)
        let opening = firstText.prefix { $0 == "#" }
        let isATX = opening.count == heading.kind.level &&
            (firstText.dropFirst(opening.count).first?.isWhitespace ?? true)
        if !isATX {
            // Setext heading proof covers the visible runs rather than its
            // underline. Consume the adjacent, actual underline as well.
            let expected: Character = heading.kind.level == 1 ? "=" : "-"
            func isUnderline(_ line: Substring) -> Bool {
                let marker = line.trimmingCharacters(in: .whitespaces)
                return !marker.isEmpty && marker.allSatisfy { $0 == expected }
            }
            if heading.lastLine == heading.firstLine || !isUnderline(last) {
                guard heading.lastLine < lines.count, isUnderline(lines[heading.lastLine]) else { continue }
                last = lines[heading.lastLine]
            }
        }
        guard first.startIndex >= start else { return ordinary() }
        let marker = "BasstokHeader" + nonce + "h" + String(replacements.count) + "q"
        rewritten.append(contentsOf: source[start..<first.startIndex])
        rewritten.append(contentsOf: marker)
        start = last.endIndex
        var text = safeMarkdownLinks(heading.text)
        for run in heading.text.runs where run.imageURL != nil {
            text[run.range].imageURL = nil; text[run.range].link = nil
        }
        replacements.append((marker, text))
    }
    guard !replacements.isEmpty else { return ordinary() }
    rewritten.append(contentsOf: source[start...])
    let inline = memberMarkdown(rewritten, baseURL: baseURL)
    var result = AttributedString(), cursor = inline.startIndex
    for replacement in replacements {
        guard let range = inline[cursor..<inline.endIndex].range(of: replacement.marker, options: .literal) else { return ordinary() }
        result += AttributedString(inline[cursor..<range.lowerBound]); result += replacement.text
        cursor = range.upperBound
    }
    result += AttributedString(inline[cursor..<inline.endIndex])
    return result
}

// A position is presentation of
// an existing root-owned Asset, not an authority or another attachment owner.
struct StoryArticlePhotoLayout {
    struct Photo: Equatable {
        let reference: CanonicalReference
        let description: String?
    }

    enum Part {
        case markdown(AttributedString)
        case photo(Photo)
    }

    let ordinaryReferences: [CanonicalReference]
    let parts: [Part]

    private struct Candidate {
        let line: Range<String.Index>
        let id: String
        let alt: String
        let proofURL: String
        let token: String
    }

    private struct ParagraphProof {
        var candidate: Int?
        var invalid = false
    }

    // Native Text is not an image renderer. Retire image attributes and any
    // associated link from ordinary Story text; only the explicit typed
    // positions below may display an image. Ordinary safe links stay intact.
    private static func ordinaryText(_ text: AttributedString) -> AttributedString {
        var value = text
        for run in text.runs where run.imageURL != nil {
            value[run.range].imageURL = nil
            value[run.range].link = nil
        }
        return value
    }

    private static func replacingLines(in source: String, candidates: [Candidate],
                                       with replacement: (Candidate) -> String) -> String {
        var result = "", start = source.startIndex
        for candidate in candidates {
            result.append(contentsOf: source[start..<candidate.line.lowerBound])
            result.append(contentsOf: replacement(candidate))
            start = candidate.line.upperBound
        }
        result.append(contentsOf: source[start..<source.endIndex])
        return result
    }

    // An unknown Asset type reserves the exact owned slot until the existing
    // authorized metadata read resolves it; an admitted non-photo stays in
    // ordinary attachment order and its Markdown remains ordinary text.
    static func make(source: String, references: [CanonicalReference], baseURL: URL?,
                     imageEligibility: (String) -> Bool?) -> Self {
        func ordinary() -> Self {
            .init(ordinaryReferences: references, parts: [.markdown(ordinaryText(newsMarkdown(source, baseURL: baseURL)))])
        }
        let suffix = "](/asset?id="
        guard !references.isEmpty, source.contains(suffix) else { return ordinary() }
        let owned = Set(references.map(\.id))
        // These temporary proof/partition tokens are never persisted, sent,
        // displayed or used for Asset delivery. A source cannot supply one.
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        var candidates: [Candidate] = []
        var start = source.startIndex
        while start < source.endIndex {
            var end = start
            while end < source.endIndex {
                let character = source[end]
                if character == "\n" || character == "\r" || character == "\r\n" { break }
                source.formIndex(after: &end)
            }
            let line = source[start..<end]
            if line.hasPrefix("!["), line.hasSuffix(")"),
               let destination = line.range(of: suffix, options: .backwards),
               destination.lowerBound >= line.index(line.startIndex, offsetBy: 2) {
                let id = String(line[destination.upperBound..<line.index(before: line.endIndex)])
                if UUID(uuidString: id)?.uuidString.lowercased() == id, owned.contains(id), imageEligibility(id) != false {
                    let alt = String(line[line.index(line.startIndex, offsetBy: 2)..<destination.lowerBound])
                    let token = "BasstokPhoto" + nonce + "p" + String(candidates.count) + "q"
                    // Absolute, deliberately non-deliverable proof URL. Only
                    // Foundation's in-memory Markdown parser sees it.
                    candidates.append(.init(line: start..<end, id: id, alt: alt,
                        proofURL: "https://basstok-inline.invalid/" + token, token: token))
                }
            }
            if end == source.endIndex { break }
            start = source.index(after: end)
        }
        guard !candidates.isEmpty else { return ordinary() }

        // Let Foundation establish the actual block/inline context. Giving
        // image alts a harmless nonempty prefix in this *proof-only* copy
        // also exposes empty images (including a second image in a paragraph).
        // Changing only the final exact destination identifies the sole image
        // even when earlier images have the same original URL.
        let proofSource = replacingLines(in: source, candidates: candidates) { candidate in
            "![" + candidate.alt + "](" + candidate.proofURL + ")"
        }.replacingOccurrences(of: "![", with: "![Photo ")
        guard let proof = try? AttributedString(markdown: proofSource,
            options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .throwError),
            baseURL: baseURL) else { return ordinary() }
        let byURL = Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($0.element.proofURL, $0.offset) })
        var paragraphs: [Int: ParagraphProof] = [:]
        for run in proof.runs {
            guard let intent = run.presentationIntent, intent.components.count == 1,
                  let paragraph = intent.components.first, paragraph.kind == .paragraph else { continue }
            var evidence = paragraphs[paragraph.identity] ?? ParagraphProof()
            if let url = run.imageURL, let index = byURL[url.absoluteString] {
                if let previous = evidence.candidate, previous != index { evidence.invalid = true }
                else { evidence.candidate = index }
            } else if run.imageURL != nil || !proof[run.range].characters.isEmpty {
                evidence.invalid = true
            }
            paragraphs[paragraph.identity] = evidence
        }
        let accepted = Set(paragraphs.values.compactMap { $0.invalid ? nil : $0.candidate })
        let positioned = candidates.enumerated().compactMap { accepted.contains($0.offset) ? $0.element : nil }
        guard !positioned.isEmpty else { return ordinary() }

        // Parse the complete body once with positions in place of the sole
        // image paragraphs. References and multi-run formatting across the
        // photos retain the ordinary global Markdown parse.
        let text = ordinaryText(newsMarkdown(replacingLines(in: source, candidates: positioned) { $0.token }, baseURL: baseURL))
        var parts: [Part] = [], used = Set<String>(), cursor = text.startIndex
        func appendText(_ range: Range<AttributedString.Index>) {
            let chunk = AttributedString(text[range])
            if chunk.characters.contains(where: { !$0.isWhitespace }) { parts.append(.markdown(chunk)) }
        }
        for candidate in positioned {
            guard let marker = text[cursor..<text.endIndex].range(of: candidate.token, options: .literal)
            else { return ordinary() }
            appendText(cursor..<marker.lowerBound)
            if used.insert(candidate.id).inserted {
                let description = String(memberMarkdown(candidate.alt, baseURL: nil).characters)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                parts.append(.photo(.init(reference: .init(id: candidate.id),
                                          description: description.isEmpty ? nil : description)))
            }
            cursor = marker.upperBound
        }
        appendText(cursor..<text.endIndex)
        return .init(ordinaryReferences: references.filter { !used.contains($0.id) }, parts: parts)
    }
}

// News displays ordinary Markdown links as before, and offers native inline
// playback/reading for explicit direct media URLs. Never send a Basstok
// authorization header to a linked external host.
struct NewsMarkdownBody: View {
    struct Media: Hashable {
        let url: URL
        let label: String
        let kind: NewsMediaLink.Kind
    }

    let source: String
    let baseURL: URL?
    var mediaLinks: [NewsMediaLink]? = nil
    var ownedAssetIDs: Set<String> = []
    var storyParts: [StoryArticlePhotoLayout.Part]? = nil
    var fillsArticleWidth = false
    var textIdentifier: String? = nil

    fileprivate static func safeURL(_ value: URL) -> URL? {
        let url = value.absoluteURL
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    private static func isOwnedAsset(_ url: URL, baseURL: URL?, ids: Set<String>) -> Bool {
        guard !ids.isEmpty, let baseURL,
              url.scheme?.lowercased() == baseURL.scheme?.lowercased(),
              url.host?.lowercased() == baseURL.host?.lowercased(),
              (url.port ?? 443) == (baseURL.port ?? 443) else { return false }
        if url.path == "/asset",
           let items = URLComponents(url: url, resolvingAgainstBaseURL: true)?.queryItems {
            let matching = items.filter { $0.name == "id" }
            guard matching.count == 1, let id = matching.first?.value else { return false }
            return ids.contains(id)
        }
        return ids.contains { url.path == "/api/v1/assets/" + $0 }
    }

    static func mediaLinks(in text: AttributedString, baseURL: URL? = nil,
                           hints: [NewsMediaLink]? = nil, ownedAssetIDs: Set<String> = []) -> [Media] {
        var kinds: [URL: NewsMediaLink.Kind] = [:]
        for hint in hints ?? [] {
            if let candidate = URL(string: hint.url, relativeTo: baseURL), let url = safeURL(candidate),
               kinds[url] == nil { kinds[url] = hint.kind }
        }
        var links: [(URL, String)] = []
        var previous: URL?
        for run in text.runs {
            guard let link = run.link, let url = safeURL(link) else {
                previous = nil
                continue
            }
            let label = String(text[run.range].characters)
            if previous == url, let last = links.indices.last { links[last].1 += label }
            else { links.append((url, label)) }
            previous = url
        }
        var seen = Set<URL>()
        return links.compactMap { url, label in
            guard seen.insert(url).inserted, !isOwnedAsset(url, baseURL: baseURL, ids: ownedAssetIDs),
                  let kind = kinds[url] else { return nil }
            return Media(url: url, label: label, kind: kind)
        }
    }

    // Split the already-parsed attributed text, not the Markdown source:
    // reference links and multi-run link labels retain their original parsing.
    private func paragraphs(_ text: AttributedString) -> [AttributedString] {
        let characters = text.characters
        var start = characters.startIndex
        var index = start
        var result: [AttributedString] = []
        while index < characters.endIndex {
            let next = characters.index(after: index)
            if characters[index].isNewline, next < characters.endIndex, characters[next].isNewline {
                result.append(AttributedString(text[start..<index]))
                start = characters.index(after: next)
                index = start
            } else { index = next }
        }
        if start < characters.endIndex { result.append(AttributedString(text[start..<characters.endIndex])) }
        return result
    }

    private enum Block {
        case markdown(AttributedString, [Media], heading: Int?)
        case photo(StoryArticlePhotoLayout.Photo)
    }

    // Ordinary paragraphs retain their existing single native Text where
    // possible. Only a proved heading becomes its own semantic heading view.
    private func headingChunks(_ text: AttributedString) -> [(AttributedString, Int?)] {
        var result: [(AttributedString, Int?)] = []
        var start = text.startIndex, current: NewsHeading?
        func append(to end: AttributedString.Index) {
            let value = AttributedString(text[start..<end])
            if value.characters.contains(where: { !$0.isWhitespace }) { result.append((value, current?.level)) }
        }
        for run in text.runs {
            let heading = NewsHeading(run.presentationIntent)
            if heading != current {
                append(to: run.range.lowerBound)
                start = run.range.lowerBound; current = heading
            }
        }
        append(to: text.endIndex)
        return result
    }

    private func blocks(_ parts: [StoryArticlePhotoLayout.Part]) -> [Block] {
        var seen = Set<URL>(), result: [Block] = []
        for part in parts {
            switch part {
            case let .photo(photo):
                result.append(.photo(photo))
            case let .markdown(text):
                for (chunk, heading) in headingChunks(text) {
                    let links = Self.mediaLinks(in: chunk, baseURL: baseURL, hints: mediaLinks, ownedAssetIDs: ownedAssetIDs)
                    if heading != nil {
                        result.append(.markdown(chunk, links.filter { seen.insert($0.url).inserted }, heading: heading))
                    } else if !links.contains(where: { !seen.contains($0.url) }) {
                        result.append(.markdown(chunk, [], heading: nil))
                    } else {
                        for paragraph in paragraphs(chunk) {
                            let media = Self.mediaLinks(in: paragraph, baseURL: baseURL, hints: mediaLinks,
                                ownedAssetIDs: ownedAssetIDs).filter { seen.insert($0.url).inserted }
                            result.append(.markdown(paragraph, media, heading: nil))
                        }
                    }
                }
            }
        }
        return result
    }

    @ViewBuilder private func markdownView(_ text: AttributedString, heading: Int?, identifier: String?) -> some View {
        if let identifier {
            CommunityPostBody(text: text, headingLevel: heading).accessibilityIdentifier(identifier)
                .padding(.horizontal, fillsArticleWidth ? 16 : 0)
        } else {
            CommunityPostBody(text: text, headingLevel: heading).padding(.horizontal, fillsArticleWidth ? 16 : 0)
        }
    }

    var body: some View {
        let parts = storyParts ?? [.markdown(newsMarkdown(source, baseURL: baseURL))]
        let blocks = blocks(parts)
        if blocks.count == 1, case let .markdown(text, media, heading) = blocks[0], media.isEmpty {
            markdownView(text, heading: heading, identifier: textIdentifier)
        } else {
            let firstText = blocks.firstIndex { block in
                if case .markdown = block { return true }
                return false
            }
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    switch block {
                    case let .markdown(text, media, heading):
                        markdownView(text, heading: heading, identifier: index == firstText ? textIdentifier : nil)
                        ForEach(media, id: \.self) { link in
                            NewsInlineLinkedMedia(url: link.url, label: link.label, kind: link.kind)
                                .padding(.horizontal, fillsArticleWidth ? 16 : 0)
                        }
                    case let .photo(photo):
                        ContentAttachments(references: [photo.reference], fillsArticleWidth: fillsArticleWidth,
                            requiresImage: true, imageDescription: photo.description)
                    }
                }
            }
        }
    }
}

// One existing Story attachment owner serves the full reader and expanded
// article. The canonical references are never reordered or mutated; only
// the positioned images are removed from their ordinary presentation group.
struct StoryArticleMedia: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var ownerAccountID
    @Environment(\.contentReadContext) private var readContext
    let story: Story
    var fillsArticleWidth = false
    var attachmentsFirst = true
    var linkedMedia = true
    var textIdentifier: String? = nil

    var body: some View {
        let baseURL = readContext.origin(membership: state.connection?.baseURL)
        let layout = StoryArticlePhotoLayout.make(source: story.body, references: story.assets, baseURL: baseURL) { id in
            state.assetMetadata(id, ownerAccountID: ownerAccountID, readContext: readContext).map {
                $0.size > 0 && $0.mediaType.hasPrefix("image/")
            }
        }
        // The primary Asset already belongs to the authored prose. Multiple
        // remaining illustrations are secondary, not another leading cover.
        // Preserve their root order and ordinary typed attachment behavior.
        let compactRemainder = layout.ordinaryReferences.count > 1 &&
            story.assets.first.map { !layout.ordinaryReferences.contains($0) } == true
        VStack(alignment: .leading, spacing: 16) {
            if attachmentsFirst, !compactRemainder, !layout.ordinaryReferences.isEmpty {
                ContentAttachments(references: layout.ordinaryReferences, fillsArticleWidth: fillsArticleWidth)
            }
            NewsMarkdownBody(source: story.body, baseURL: baseURL, mediaLinks: linkedMedia ? story.mediaLinks : nil,
                ownedAssetIDs: Set(story.assets.map(\.id)), storyParts: layout.parts,
                fillsArticleWidth: fillsArticleWidth, textIdentifier: textIdentifier)
            if (!attachmentsFirst || compactRemainder), !layout.ordinaryReferences.isEmpty {
                ContentAttachments(references: layout.ordinaryReferences, fillsArticleWidth: fillsArticleWidth,
                    compactPhotoGallery: compactRemainder)
            }
        }
    }
}

private struct NewsInlineLinkedMedia: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let url: URL
    let label: String
    let kind: NewsMediaLink.Kind
    @State private var opened = false
    @State private var loading = false
    @State private var document: PDFDocument?
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let document {
                NewsInlinePDF(document: document)
                    .frame(height: 440)
                    .accessibilityIdentifier("news-inline-pdf")
            } else if let player {
                VideoPlayer(player: player)
                    .accessibilityIdentifier("news-inline-player")
                    .aspectRatio(kind == .audio ? 4 : 16.0 / 9.0, contentMode: .fit)
            } else if !opened {
                Button {
                    opened = true
                } label: {
                    SwiftUI.Label(label, systemImage: kind == .pdf ? "doc.richtext" : kind == .audio ? "waveform" : "play.rectangle")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("news-inline-media-open")
            } else if loading {
                ProgressView()
            } else {
                Link(label, destination: url).accessibilityIdentifier("news-inline-media-fallback")
            }
        }
        .task(id: opened) {
            guard opened else { return }
            if kind == .pdf {
                loading = true
                defer { loading = false }
                // User-initiated and bounded; no shared cookie/credential store.
                let configuration = URLSessionConfiguration.ephemeral
                configuration.httpShouldSetCookies = false
                configuration.httpCookieStorage = nil
                configuration.urlCredentialStorage = nil
                configuration.timeoutIntervalForResource = 30
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                do {
                    let (bytes, response) = try await session.bytes(from: url)
                    let maximum = 32 * 1024 * 1024
                    guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                          let finalURL = http.url, NewsMarkdownBody.safeURL(finalURL) != nil,
                          http.mimeType?.lowercased() == "application/pdf",
                          response.expectedContentLength <= Int64(maximum) else { return }
                    var data = Data()
                    for try await byte in bytes {
                        guard !Task.isCancelled, data.count < maximum else { return }
                        data.append(byte)
                    }
                    guard !Task.isCancelled, opened else { return }
                    document = PDFDocument(data: data)
                } catch { }
            } else {
                guard !Task.isCancelled else { return }
                player = AVPlayer(url: url)
            }
        }
        .onChange(of: state.presentationPublicationFence()) { _, _ in close() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { player?.pause() } }
        .onDisappear { close() }
    }

    private func close() {
        player?.pause()
        player = nil
        document = nil
        opened = false
    }
}

private struct NewsInlinePDF: UIViewRepresentable {
    let document: PDFDocument
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        if view.document !== document { view.document = document }
    }
}


func messageSharingText(_ message: Message, baseURL: URL?) -> String? {
    guard message.deletedAt == nil, message.fax == nil else { return nil }
    let text = message.sip?.text ?? message.sms?.text
        ?? String(memberMarkdown(message.body, baseURL: baseURL).characters)
    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
}

// — a compact destination label,
// not a generated or persisted Content title.
func contentHeading(title: String, body: String) -> String {
    if !title.isEmpty { return title }
    let source = body.split(whereSeparator: \.isNewline)
        .lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .first { !$0.isEmpty } ?? ""
    let plain = (try? AttributedString(markdown: source,
        options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full))) ?? AttributedString(source)
    let line = String(plain.characters).trimmingCharacters(in: .whitespacesAndNewlines)
    if line.isEmpty { return localized("Shared attachment") }
    return String(line.prefix(96)) + (line.count > 96 ? "…" : "")
}

struct AudienceName: View {
    let name: String
    let color: Color

    var body: some View {
        HStack {
            Text(name).foregroundStyle(.primary)
            Spacer()
            Circle().fill(color).frame(width: 10, height: 10)
                .accessibilityHidden(true)
        }
    }
}

// Color is a stable presentation cue,
// never authority; names remain readable without color discrimination.
func topicColor(_ id: String) -> Color {
    let hash = id.utf8.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
    return [Color.blue, .purple, .green, .orange, .pink, .teal, .indigo, .red][Int(hash % 8)]
}

struct TopicPill: View {
    let label: Label
    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(topicColor(label.id)).frame(width: 9, height: 9).accessibilityHidden(true)
            Text(label.name).foregroundStyle(.primary)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.background, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.3), lineWidth: 1))
    }
}

struct ContentTopics: View {
    @Environment(AppState.self) private var state
    let references: [CanonicalReference]
    var expands = true
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pills }
            VStack(alignment: .trailing, spacing: 8) { pills }
        }
        .frame(maxWidth: expands ? .infinity : nil, alignment: .trailing)
    }
    private var pills: some View {
        ForEach(references, id: \.id) { reference in
            if let label = state.labels.first(where: { $0.id == reference.id }) { TopicPill(label: label) }
        }
    }
}


enum AvatarPalette {
    // Identity chooses a quiet pastel fill, never a person's appearance.
    static let colors: [Color] = [
        Color(red: 0.85, green: 0.89, blue: 0.95),
        Color(red: 0.86, green: 0.92, blue: 0.89),
        Color(red: 0.88, green: 0.87, blue: 0.95),
        Color(red: 0.93, green: 0.87, blue: 0.91),
        Color(red: 0.92, green: 0.88, blue: 0.82),
        Color(red: 0.95, green: 0.87, blue: 0.83),
        Color(red: 0.87, green: 0.92, blue: 0.84),
        Color(red: 0.94, green: 0.87, blue: 0.89)
    ]
    static let initials = Color(red: 0.30, green: 0.34, blue: 0.40)

    static func hash(for identity: String) -> UInt64 {
        identity.utf8.reduce(UInt64(14_695_981_039_346_656_037)) {
            ($0 ^ UInt64($1)) &* 1_099_511_628_211
        }
    }

    static func index(for identity: String) -> Int { Int(hash(for: identity) % UInt64(colors.count)) }

    static func color(for identity: String) -> Color { colors[index(for: identity)] }
}

enum AvatarLayout {
    static let listSize: CGFloat = 44
}

// One immutable release catalogue for every
// Account, loaded once per process; these values describe fictional artwork.
enum PortraitNameCatalogue {
    enum Pool: String, Decodable, Sendable { case androgynous, feminine, masculine }
    static let notice = """
    Names data from Onomaverse (https://onomaverse.com/datasets), licensed CC BY 4.0.
    https://creativecommons.org/licenses/by/4.0/
    Basstok derives cosmetic artwork cues from version 2026.10 using case/diacritic folding and an 85% dominance threshold, with conflicting spellings and ambiguous names using androgynous artwork. This threshold is a cosmetic heuristic, not calibrated accuracy.
    """
    private static let names: [String: Pool] = {
        guard let url = Bundle.main.url(forResource: "PortraitNameCues", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let supplied = try? JSONDecoder().decode([String: Pool].self, from: data) else { return [:] }
        var names: [String: Pool] = [:]
        names.reserveCapacity(supplied.count)
        for (name, pool) in supplied {
            let key = folded(name)
            if let previous = names[key], previous != pool { names[key] = .androgynous }
            else { names[key] = pool }
        }
        return names
    }()
    private static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }
    static func pool(for cue: String) -> Pool { names[folded(cue)] ?? .androgynous }
}


// Illustration is opt-in decoration: people use the portrait pool and
// communities use the existing forum pool. Neither creates a canonical image.
enum AvatarFallback {
    case initials, illustrated, forum
}

enum AvatarShape: Shape {
    case circle, roundedSquare

    func path(in rect: CGRect) -> Path {
        switch self {
        case .circle: Circle().path(in: rect)
        case .roundedSquare:
            RoundedRectangle(cornerRadius: min(rect.width, rect.height) * 0.22,
                style: .continuous).path(in: rect)
        }
    }
}

// One rendering rule for list, detail and edit avatars. The caller's typed
// resource owner supplies an authorized image; this view never loads data.
struct AvatarView: View {
    let name: String
    let identity: String
    var size: CGFloat = AvatarLayout.listSize
    var shape: AvatarShape = .circle
    var image: CGImage? = nil
    var imageContentMode: ContentMode = .fill
    var fallback: AvatarFallback = .initials
    var portraitName: String? = nil

    nonisolated static func initials(for name: String) -> String {
        String(name.split(whereSeparator: \.isWhitespace)
            .compactMap { $0.first?.isLetter == true ? $0.first : nil }
            .prefix(2)).uppercased()
    }


    // These are artwork pools, not gender
    // classifications. Only the supplied name is consulted; unknown/ambiguous
    // names and handles keep androgynous art. Canonical photos are never assigned here.
    nonisolated static func portraitResource(for identity: String, name: String) -> String {
        let androgynous = [1, 2, 3, 4, 5, 10, 11, 12, 19, 20, 21, 22]
        var pool = androgynous
        if name.utf8.count <= 512 {
            var supplied = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if supplied.hasPrefix("@") { supplied.removeFirst() }
            // Literal first names and simple name-led handles only. Never pull
            // a cue from an email address, URL, arbitrary substring or photo.
            let allowed = supplied.allSatisfy {
                $0.isLetter || $0.isNumber || $0.isWhitespace || "._-'’".contains($0)
            }
            if allowed, let first = supplied.split(whereSeparator: {
                $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-"
            }).first {
                let letters = first.prefix(while: \.isLetter)
                if !letters.isEmpty, first.dropFirst(letters.count).allSatisfy(\.isNumber) {
                    switch PortraitNameCatalogue.pool(for: String(letters)) {
                    case .feminine:
                        pool = [6, 8, 13, 14, 15, 23, 24, 25, 26]
                    case .masculine:
                        pool = [7, 9, 16, 17, 18, 27, 28, 29, 30]
                    case .androgynous: break
                    }
                }
            }
        }
        let number = pool[Int(AvatarPalette.hash(for: identity) % UInt64(pool.count))]
        return String(format: "MemberPortrait%03d", number)
    }

    var body: some View {
        let initials = Self.initials(for: name)
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: imageContentMode)
            } else if fallback == .forum {
                // Community decoration reuses the existing eight forum images.
                let number = Int(AvatarPalette.hash(for: identity) % 8) + 1
                Image("ForumIllustration00\(number)").resizable().aspectRatio(contentMode: .fill)
            } else if fallback == .illustrated, !identity.isEmpty {
                Image(Self.portraitResource(for: identity, name: portraitName ?? name))
                    .resizable().aspectRatio(contentMode: .fill)
            } else if !initials.isEmpty {
                Text(verbatim: initials)
            } else {
                Image(systemName: "person.fill")
            }
        }
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(AvatarPalette.initials)
            .frame(width: size, height: size)
            .background {
                // Supplied image pixels remain authoritative at every size.
                if image == nil { shape.fill(AvatarPalette.color(for: identity)) }
            }
            .clipShape(shape)
            .accessibilityHidden(true)
    }
}

// Only callers holding the closed official Basstok source use this mark.
// Reuse the approved app icon and the ordinary avatar renderer; a display name
// never selects brand identity or changes the represented author's authority.
struct BasstokBrandAvatar: View {
    var size: CGFloat = AvatarLayout.listSize
    var shape: AvatarShape = .roundedSquare
    private static let mark = UIImage(named: "BasstokBrand")?.cgImage

    var body: some View {
        AvatarView(name: "Basstok", identity: "official-basstok", size: size,
            shape: shape, image: Self.mark,
            imageContentMode: .fit)
    }
}

// Supplied presentation only. Saved records and My Card keep their own image
// loaders, privacy rules and actions while sharing one native header/field layout.
struct ContactCardIdentity<Avatar: View, Actions: View>: View {
    let name: String
    let identifier: String
    var subtitle: String? = nil
    @ViewBuilder let avatar: () -> Avatar
    @ViewBuilder let actions: () -> Actions
    @ScaledMetric(relativeTo: .title2) private var nameSize: CGFloat = 24
    @ScaledMetric(relativeTo: .subheadline) private var subtitleSize: CGFloat = 13

    var body: some View {
        Section {
            VStack(spacing: 16) {
                avatar().accessibilityIdentifier(identifier + "-avatar")
                VStack(spacing: 5) {
                    Text(verbatim: name).font(.system(size: min(50, nameSize), weight: .bold))
                        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier(identifier + "-name")
                    if let subtitle, !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(verbatim: subtitle).font(.system(size: min(42, subtitleSize))).fixedSize(horizontal: false, vertical: true)
                    }
                }.multilineTextAlignment(.center)
                actions()
            }.frame(maxWidth: .infinity).padding(.horizontal, 24).padding(.top, 32).padding(.bottom, 20)
                .listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
        }.modifier(ContactIdentitySectionMargins())
    }
}

private struct ContactIdentitySectionMargins: ViewModifier {
    @ViewBuilder func body(content: Self.Content) -> some View {
        if #available(iOS 26.0, *) { content.listSectionMargins(.all, 0) }
        else { content }
    }
}

struct ContactCardValue: View {
    let label: String
    let value: String
    var accented = false
    var symbol: String? = nil
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                if !label.isEmpty { Text(verbatim: label).font(.subheadline) }
                let text = Text(verbatim: value).font(.body).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if accented { text.foregroundStyle(.tint) }
                else { text }
            }
            Spacer(minLength: 0)
            if let symbol { Image(systemName: symbol).foregroundStyle(.tint).accessibilityHidden(true) }
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .contain)
    }
}

struct MemberAvatar: View {
    @Environment(AppState.self) private var state
    @Environment(\.displayScale) private var displayScale
    let name: String
    var memberID: String? = nil
    var size: CGFloat = 36
    var fallback: AvatarFallback = .initials
    private var displayName: String {
        guard let memberID, memberID == state.member?.id else { return name }
        return state.ownProfileName
    }
    private var maximumPixels: Int { Int(min(1024, max(160, size * displayScale))) }
    private var taskIdentity: String {
        let connected = state.currentMemberIdentity.flatMap { current in
            memberID.map { identifier in
                state.memberConnectionStatus(with: .init(accountID: current.accountID, memberID: identifier))
                    .connection?.status == .accepted
            }
        } ?? false
        return "\(state.sessionAuthorizationContextID):\(state.personalPresentation.revision):\(memberID ?? ""):\(state.member?.avatar?.id ?? ""):\(connected):\(maximumPixels)"
    }

    private var displayedPhoto: CGImage? {
        guard let memberID else { return nil }
        return state.cachedMemberAvatar(id: memberID, maximumPixels: 1)
    }

    private var fallbackIdentity: String {
        guard let memberID, let current = state.currentMemberIdentity else { return "" }
        return "member:" + current.accountID + ":" + memberID
    }

    var body: some View {
        AvatarView(name: displayName, identity: fallback == .illustrated ? fallbackIdentity : (memberID ?? name),
            size: size, image: displayedPhoto, fallback: fallback)
        .task(id: taskIdentity) {
            guard let memberID else { return }
            _ = await state.memberAvatarImage(id: memberID, maximumPixels: maximumPixels)
        }
    }
}


struct EmailContactPhotoFence: Equatable {
    let scope: PersonalPresentation.Scope
    let authorization: UUID
    let contactsRevision: UInt64
    let mailboxRevision: UInt64
    let active: Bool

    @MainActor init(_ state: AppState, phase: ScenePhase) {
        scope = state.personalPresentationScope
        authorization = state.sessionAuthorizationContextID
        contactsRevision = state.privateContacts.revision
        mailboxRevision = state.personalPresentation.mailbox.mailboxAccessRevision
        active = phase == .active && state.privateContacts.canRead
    }
}

// A screen owns only its visible address selection and a bounded same-session
// result cache. Scrolling does not repeat a resolved (including empty) lookup.
@MainActor @Observable
final class EmailContactPhotoWindowState {
    var visible: [UUID: String] = [:]
    private(set) var fence: EmailContactPhotoFence?
    private var serverRevision: UInt64?
    private var refreshed: UUID?
    private var resolved: Set<String> = []
    private var photos: [String: SavedContactEmailPhoto] = [:]

    var addresses: [String] { Set(visible.values).sorted() }
    func register(_ id: UUID, address: String?) {
        if let address { visible[id] = address } else { visible.removeValue(forKey: id) }
    }
    func reset(_ fence: EmailContactPhotoFence? = nil) {
        self.fence = fence; serverRevision = nil; refreshed = nil; resolved = []; photos = [:]
    }
    func photo(_ address: String?, fence: EmailContactPhotoFence) -> SavedContactEmailPhoto? {
        guard self.fence == fence, fence.active, let address else { return nil }
        return photos[address]
    }
    func lookup(_ requested: [String], state: AppState, fence: EmailContactPhotoFence, refresh: UUID?) async {
        guard fence.active else { reset(); return }
        if self.fence != fence || refreshed != refresh { reset(fence); refreshed = refresh }
        guard !Task.isCancelled else { return }
        let current = Set(requested)
        if resolved.count > 128 {
            resolved.formIntersection(current)
            photos = photos.filter { current.contains($0.key) }
        }
        var missing = requested.filter { !resolved.contains($0) }
        var restarted = false
        while !missing.isEmpty {
            let batch = Array(missing.prefix(20))
            missing.removeFirst(batch.count)
            do {
                let value = try await state.privateContacts.savedContactEmailPhotos(batch)
                guard !Task.isCancelled, self.fence == fence, addresses == requested else { return }
                if let serverRevision, serverRevision != value.revision {
                    // Different canonical books cannot contribute to one current view.
                    reset(fence); refreshed = refresh
                    guard !restarted else { return }
                    restarted = true
                    missing = requested.filter { !batch.contains($0) }
                }
                serverRevision = value.revision
                resolved.formUnion(batch)
                for item in value.items { photos[item.address] = item }
            } catch {
                guard !Task.isCancelled, self.fence == fence else { return }
                if let failure = error as? BasstokAPIError,
                   failure.isDefinitivePresentationClosure || failure.status == 409 { reset() }
                return
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var emailContactPhotoWindow: EmailContactPhotoWindowState? = nil
}

struct EmailContactPhotoWindow: ViewModifier {
    let refresh: UUID?
    init(refresh: UUID? = nil) { self.refresh = refresh }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var phase
    @State private var window = EmailContactPhotoWindowState()
    private struct Read: Equatable {
        let addresses: [String]
        let fence: EmailContactPhotoFence
        let refresh: UUID?
    }
    func body(content: Content) -> some View {
        let read = Read(addresses: window.addresses, fence: .init(state, phase: phase), refresh: refresh)
        content
            .environment(\.emailContactPhotoWindow, window)
            .task(id: read) {
                await Task.yield()
                guard !Task.isCancelled, read.addresses == window.addresses,
                      read.fence == EmailContactPhotoFence(state, phase: phase) else { return }
                await window.lookup(read.addresses, state: state, fence: read.fence, refresh: read.refresh)
            }
            .onDisappear { window.reset() }
    }
}

struct EmailAvatar: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.emailContactPhotoWindow) private var contactWindow
    @Environment(\.scenePhase) private var phase
    @State private var registration = UUID()
    let name: String
    let address: String
    let brandAssetID: String?
    var contactAddress: String? = nil
    var size: CGFloat = AvatarLayout.listSize
    private var identity: String { "\(state.sessionAuthorizationContextID):\(state.personalPresentation.revision):\(assetOwnerAccountID ?? ""):\(brandAssetID ?? "")" }
    private var fence: EmailContactPhotoFence { .init(state, phase: phase) }
    private var selected: SavedContactEmailPhoto? {
        guard assetOwnerAccountID == state.currentMemberIdentity?.accountID else { return nil }
        return contactWindow?.photo(contactAddress, fence: fence)
    }
    private var contactPhoto: CGImage? {
        guard let selected, let owner = state.currentMemberIdentity else { return nil }
        return state.privateContacts.cachedSavedContactAvatar(selected.reference(owner: owner), photo: selected.photo)
    }
    private var brandPhoto: CGImage? {
        brandAssetID.flatMap { state.cachedEmailBrandImage(id: $0, ownerAccountID: assetOwnerAccountID) }
    }

    var body: some View {
        let contact = contactPhoto
        AvatarView(name: name, identity: address.lowercased(), size: size, shape: .roundedSquare,
            image: contact ?? brandPhoto, imageContentMode: contact == nil ? .fit : .fill)
        .onAppear { contactWindow?.register(registration, address: contactAddress) }
        .onChange(of: contactAddress) { contactWindow?.register(registration, address: contactAddress) }
        .onDisappear { contactWindow?.register(registration, address: nil) }
        .task(id: selected) {
            guard let selected, let owner = state.currentMemberIdentity else { return }
            await state.privateContacts.loadSavedContactAvatar(selected.reference(owner: owner), photo: selected.photo, maximumPixels: 160, quiet: true)
        }
        .task(id: identity) {
            guard let brandAssetID else { return }
            _ = await state.emailBrandImage(id: brandAssetID, ownerAccountID: assetOwnerAccountID)
        }
    }
}

struct CommunityBackButton: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Button { Task { await state.leaveCommunity() } } label: {
            SwiftUI.Label(localized("News"), systemImage: "chevron.backward")
        }
        .accessibilityIdentifier("leave-community")
    }
}

struct AccountButton: View {
    @Environment(AppState.self) private var state
    var showsPhoto = true

    var body: some View {
        Button {
            state.cancelActivityPushNavigation()
            state.showsAccount = true
        } label: {
            Group {
                if !showsPhoto {
                    Image(systemName: "ellipsis.circle").font(.title3)
                } else if let member = state.member {
                    MemberAvatar(name: member.displayName, memberID: member.id, size: 30)
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.title3)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityHidden(true)
        }
        .accessibilityLabel(localized(state.isCommunityContext ? "Community details" : "Settings"))
        .accessibilityIdentifier("account-button")
    }
}

struct DestinationBackButton: View {
    @Environment(AppState.self) private var state
    let destination: AppTab
    let title: String

    var body: some View {
        Button {
            state.cancelActivityPushNavigation()
            state.selectedTab = destination
        } label: {
            SwiftUI.Label(title, systemImage: "chevron.backward")
        }.accessibilityIdentifier("secondary-back")
    }
}

struct MemberProfileButton: View {
    let name: String
    let memberID: String?
    var size: CGFloat = 36
    var showsName = false

    var body: some View {
        NavigationLink {
            if let memberID { MemberProfileView(memberID: memberID, embedded: true) }
        } label: {
            HStack(spacing: 12) {
                MemberAvatar(name: name, memberID: memberID, size: size)
                if showsName { Text(name) }
            }
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
            .buttonStyle(.borderless)
            .disabled(memberID == nil)
            .accessibilityLabel(localized("View {0}’s profile", name))
            .accessibilityIdentifier("profile-\(memberID ?? "")")
    }
}



struct OwnProfileContactRails: Equatable {
    let email: String?
    let phone: String?
    let fax: String?

    init(email: ManagedEmailState?, number: AccountPhoneNumber?, owner: MemberIdentity) {
        self.email = email?.mailboxID == owner.memberID && email?.canReceive == true ? email?.address : nil
        let assigned = number?.state == .assigned
        phone = assigned && number?.calls == .ready ? number?.number : nil
        fax = assigned && number?.receivingFaxes == .ready ? number?.number : nil
    }
}

// Capture the displayed contact and current
// session synchronously; only the explicit Message action creates a Chat.
extension AppState {
    func memberCallOpening(memberID: String, scope: PersonalPresentation.Scope?, media: CallMedia) -> CallOpening? {
        guard scope == personalPresentationScope, let current = currentMemberIdentity,
              let accountID = connection?.accountID else { return nil }
        let peer = MemberIdentity(accountID: accountID, memberID: memberID)
        guard peer != current, memberConnectionStatus(with: peer).connection?.status == .accepted else { return nil }
        let invitation = CallInvitation(participants: [current, peer])
        guard invitation.isValid(for: media) else { return nil }
        return callOpening(.start(invitation: invitation, media: media))
    }
}


struct MemberProfileView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let memberID: String
    var embedded = false
    @State private var member: Member?
    @State private var failed = false
    @State private var busy = false
    @State private var actionFailed = false
    @State private var chatDestination: ChatDestination?
    @State private var chatRequestID = UUID().uuidString.lowercased()
    @State private var chatRequestedAt = Date()
    @State private var commentsSelected = false
    @State private var lastActivity: MemberLastActivity.Recency?
    @State private var ownContact: MemberContact?
    @State private var contactRails: OwnProfileContactRails?
    @State private var profileScope: PersonalPresentation.Scope?

    private var isOwnProfile: Bool {
        state.isAuthenticated && profileScope == state.personalPresentationScope &&
            memberID == state.member?.id && member?.id == memberID
    }

    private var connected: Bool {
        guard let accountID = state.connection?.accountID else { return false }
        return state.memberConnectionStatus(with: .init(accountID: accountID, memberID: memberID))
            .connection?.status == .accepted
    }

    private var profileContent: some View {
        ScrollView {
            if let member, profileScope == state.personalPresentationScope {
                VStack(spacing: 20) {
                    ZStack {
                        MemberAvatar(name: isOwnProfile ? state.ownProfileName : member.displayName, memberID: member.id, size: 144)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(localized("Profile image"))
                    .accessibilityAddTraits(.isImage)
                    .accessibilityIdentifier("member-profile-avatar")
                    Text(isOwnProfile ? state.ownProfileName : member.displayName).font(.largeTitle.bold())
                        .accessibilityIdentifier("profile-display-name")
                    if isOwnProfile {
                        if state.ownProfileName != state.ownIdentityLabel {
                            Text(state.ownIdentityLabel).foregroundStyle(.secondary)
                                .accessibilityIdentifier("profile-own-identity")
                        }
                        ownContactRails
                    } else {
                        Text("@\(member.handle)").foregroundStyle(Color.primary.opacity(0.72))
                            .accessibilityIdentifier("profile-public-handle")
                    }
                    if state.isAuthenticated && member.id != state.member?.id {
                        if connected {
                            SwiftUI.Label(localized("Connected"), systemImage: "checkmark.circle")
                                .font(.subheadline).foregroundStyle(.secondary)
                            if let lastActivity {
                                Text(lastActivity.label).font(.subheadline).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("profile-last-activity")
                            }
                        }
                        HStack(alignment: .top, spacing: 12) { contactActions }
                        .buttonStyle(.plain)
                        .disabled(busy)
                        if actionFailed {
                            Text(localized("Couldn’t open this chat. Try again."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if let description = member.description {
                        Text(memberMarkdown(description, baseURL: state.connection?.baseURL))
                            .font(.body).multilineTextAlignment(.center)
                    }
                    if let attribution = member.attribution {
                        Text(localized("Created via {0}", attribution)).font(.footnote).foregroundStyle(.secondary)
                    }
                    if state.isCommunityContext {
                        Picker(localized("Profile"), selection: $commentsSelected) {
                            Text(localized("Posts")).tag(false)
                            Text(localized("Comments")).tag(true)
                        }.pickerStyle(.segmented).accessibilityIdentifier("profile-activity-tabs")
                        MemberActivityView(memberID: memberID, commentsSelected: commentsSelected)
                            .id("\(state.sessionAuthorizationContextID)-\(commentsSelected)")
                    }
                }.padding(28).frame(maxWidth: 520).frame(maxWidth: .infinity)
            } else if failed {
                ContentUnavailableView(localized("Profile unavailable"), systemImage: "person.crop.circle.badge.exclamationmark", description: Text(localized("Check your access and try again.")))
                Button(localized("Try again")) { Task { await load() } }
            } else { ProgressView(localized("Loading profile…")) }
        }
        .navigationTitle(localized("Profile")).navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $chatDestination) { ChatDetailView(destination: $0) }
        .navigationDestination(for: StoryDestination.self) { ContentDetailView(destination: $0) }
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Close"), systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
    }

    var body: some View {
        Group {
            if embedded { profileContent }
            else { NavigationStack { profileContent } }
        }
        .task(id: state.personalPresentationScope) { await load() }
        .task(id: "\(state.sessionAuthorizationContextID)-\(state.managedEmailRevision)-\(member?.id ?? "")") {
            ownContact = nil
            contactRails = nil
            guard let member, member.id == state.member?.id, state.isAuthenticated,
                  !state.isCommunityContext else { return }
            let scope = state.personalPresentationScope
            let contact = try? await state.memberContact()
            guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
            let email = try? await state.managedEmail()
            guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
            let number = try? await state.accountPhoneNumber()
            guard !Task.isCancelled, scope == state.personalPresentationScope,
                  let owner = state.currentMemberIdentity, member.id == owner.memberID else { return }
            ownContact = contact
            contactRails = OwnProfileContactRails(email: email, number: number, owner: owner)
        }
        .task(id: "\(state.sessionAuthorizationContextID)-\(scenePhase == .active)-\(connected)") {
            await loadLastActivity()
        }
        .onDisappear { lastActivity = nil }
        .onChange(of: state.sessionAuthorizationContextID) { _, _ in dismiss() }
    }

    @ViewBuilder private var ownContactRails: some View {
        if let contactRails {
            VStack(spacing: 12) {
                if let address = contactRails.email {
                    Text(verbatim: address).textSelection(.enabled).accessibilityIdentifier("profile-contact-email")
                        .accessibilityLabel(localized("Email address")).accessibilityValue(address)
                }
                if let number = contactRails.phone ?? contactRails.fax {
                    HStack(spacing: 8) {
                        if contactRails.phone != nil { Image(systemName: "phone").accessibilityLabel(localized("Phone")) }
                        if contactRails.fax != nil { Image(systemName: "faxmachine").accessibilityLabel(localized("Fax")) }
                        PhoneNumberText(number: number).textSelection(.enabled)
                    }.accessibilityIdentifier("profile-contact-number")
                }
                if let contact = ownContact, contact.member == state.currentMemberIdentity, let url = contact.contactURL {
                    ShareLink(item: url, subject: Text(verbatim: contact.displayName)) {
                        SwiftUI.Label(localized("Share contact"), systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("share-basstok-contact")
                }
            }.font(.subheadline).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var contactActions: some View {
        Button { contact() } label: {
            contactActionLabel(localized("Message"), systemImage: "bubble.left")
        }
            .accessibilityIdentifier("profile-message")
        if connected {
            Button { contact(media: .audio) } label: {
                contactActionLabel(localized("Audio"), systemImage: "phone")
            }
                .accessibilityLabel(localized("Audio call")).accessibilityIdentifier("profile-audio-call")
            Button { contact(media: .video) } label: {
                contactActionLabel(localized("Video"), systemImage: "video")
            }
                .accessibilityLabel(localized("Video call")).accessibilityIdentifier("profile-video-call")
        }
    }

    private func contactActionLabel(_ title: String, systemImage: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage).font(.title2)
                .frame(width: 62, height: 62).background(.quaternary, in: Circle())
                .accessibilityHidden(true)
            Text(title).font(.caption).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.accentColor).frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }

    private func contact(media: CallMedia? = nil) {
        guard !busy else { return }
        actionFailed = false
        if let media {
            guard connected, let opening = state.memberCallOpening(memberID: memberID,
                scope: profileScope, media: media) else { actionFailed = true; return }
            busy = true
            Task {
                defer { busy = false }
                await state.presentCall(opening)
            }
            return
        }
        busy = true
        Task {
            defer { busy = false }
            guard let chat = await state.createChat(id: chatRequestID, createdAt: chatRequestedAt,
                                                   participantIDs: [memberID], title: nil),
                  !Task.isCancelled else { actionFailed = true; return }
            chatDestination = ChatDestination(chatID: chat.id, messageID: nil)
        }
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        let scope = state.personalPresentationScope
        member = nil
        ownContact = nil
        contactRails = nil
        profileScope = nil
        lastActivity = nil
        commentsSelected = false
        failed = false
        chatDestination = nil
        if state.isAuthenticated, let current = state.member, current.id == memberID {
            member = current
            profileScope = scope
            return
        }
        do {
            let value = try await state.memberProfile(memberID)
            guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
            guard value.id == memberID else { throw BasstokTransportError.invalidResponse }
            member = value
            profileScope = scope
            if state.isAuthenticated && value.id != state.member?.id {
                _ = try? await state.connectionWithMember(value.id)
            }
        }
        catch is CancellationError {}
        catch { if !Task.isCancelled { failed = true } }
    }

    private func loadLastActivity() async {
        lastActivity = nil
        guard scenePhase == .active, connected else { return }
        let context = state.sessionAuthorizationContextID
        do {
            let value = try await state.memberLastActivity(memberID)
            guard !Task.isCancelled, context == state.sessionAuthorizationContextID, connected else { return }
            lastActivity = value.lastActivity
        } catch { lastActivity = nil }
    }
}

private struct MemberActivityView: View {
    @Environment(AppState.self) private var state
    let memberID: String
    let commentsSelected: Bool
    @State private var posts: [StorySummary] = []
    @State private var selectedPost: StoryDestination?
    @State private var comments: [AuthoredReply] = []
    @State private var offset: UInt64 = 0
    @State private var nextOffset: UInt64?
    @State private var loading = true
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if loading { ProgressView(localized("Loading…")) }
            else if failed {
                Text(localized("Check your access and try again."))
                Button(localized("Try again")) { attempt += 1 }
                    .accessibilityIdentifier("profile-activity-retry")
            } else {
                ForEach(posts) { post in
                    ContentRow(content: post, identifier: "profile-post-\(post.id)") {
                        selectedPost = StoryDestination(contentID: post.id, commentID: nil)
                    }
                }
                ForEach(comments.indices, id: \.self) { index in
                    let item = comments[index]
                    NavigationLink(value: StoryDestination(contentID: item.contentID, commentID: item.comment.id)) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.contentTitle.isEmpty ? localized("Comments") : item.contentTitle).font(.headline)
                            AuthorLine(name: state.displayName(for: item.comment.authorship),
                                       date: item.comment.createdAt?.basstokDate, attribution: item.comment.attribution)
                            CommentBody(comment: item.comment, canModerate: state.member?.systemLabels.contains {
                                $0 == .moderator || $0 == .manager
                            } == true)
                        }
                    }.buttonStyle(.plain).accessibilityIdentifier("profile-comment-\(item.contentID)-\(item.comment.id)")
                }
                if posts.isEmpty && comments.isEmpty && nextOffset == nil {
                    Text(commentsSelected ? localized("No comments yet") : localized("No posts yet"))
                }
                if let nextOffset {
                    Button(localized("Next")) { offset = nextOffset; attempt += 1 }
                }
            }
        }
        .navigationDestination(item: $selectedPost) { ContentDetailView(destination: $0) }
        .task(id: attempt) {
            loading = true
            failed = false
            posts = []
            comments = []
            nextOffset = nil
            do {
                if commentsSelected {
                    let page = try await state.memberComments(memberID, offset: offset)
                    try Task.checkCancellation()
                    comments = page.items
                    nextOffset = page.nextOffset
                } else {
                    let page = try await state.memberPosts(memberID, offset: offset)
                    try Task.checkCancellation()
                    posts = page.items
                    nextOffset = page.nextOffset
                }
                loading = false
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
                loading = false
            }
        }
    }
}

struct AuthorLine: View {
    let name: String
    let date: Date?
    var prefix: String?
    var attribution: String?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                nameAndDate.fixedSize(horizontal: true, vertical: false)
                executionAttribution.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 3) {
                nameAndDate
                executionAttribution
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.leading)
        .accessibilityElement(children: .combine)
    }

    private var nameAndDate: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(byline).fontWeight(.medium).foregroundStyle(.primary)
            if let date { Text(date.basstokRelativeText).font(.caption) }
        }
    }

    @ViewBuilder private var executionAttribution: some View {
        if let attribution { Text(localized("via {0}", attribution)).font(.caption) }
    }

    private var byline: String {
        if let prefix {
            return "\(prefix) \(name)"
        } else {
            return name
        }
    }
}

struct PendingMark: View {
    var failed = false

    var body: some View {
        SwiftUI.Label(
            failed ? localized("Not Sent") : localized("Waiting to Send"),
            systemImage: failed ? "exclamationmark.circle" : "clock"
        )
            .font(.caption)
            .foregroundStyle(failed ? Color.red : Color.primary.opacity(0.72))
            .accessibilityIdentifier("pending-mutation")
    }
}

extension EnvironmentValues {
    @Entry var contentReadContext: StoryReadContext = .membership
    @Entry var assetOwnerAccountID: String? = nil
    @Entry var assetMessageSource: MessageAssetSource? = nil
}

struct AssetReadIdentity: Equatable {
    let publication: AppState.PresentationPublicationFence
    let locator: AssetLocator?
    var invalidation: UInt64 = 0
    var revision = 0
}

// Use literal supplied text, not Markdown;
// SwiftUI exposes the source and license as separate inline links.
struct NewsPhotoCreditCaption: View {
    let credit: PhotoCredit

    var body: some View {
        Text(attribution)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("news-photo-credit")
    }

    private var attribution: AttributedString {
        var result = AttributedString(localized("Photo credit") + ": ")
        func appendLink(_ label: String, _ url: String?) {
            var segment = AttributedString(label)
            if let url, let link = PhotoCredit.link(url) {
                segment.link = link
                segment.underlineStyle = .single
            }
            result += segment
        }
        appendLink(credit.creators.joined(separator: ", "), credit.sourceURL)
        result += AttributedString(" · ")
        appendLink(credit.license, credit.licenseURL)
        for detail in [credit.modifications, credit.notice, credit.context].compactMap({ $0 }) {
            result += AttributedString(" · " + detail)
        }
        return result
    }
}

// Content keeps its canonical attachment order and exact read context. Photos
// share the native page control; other attachment types keep their own controls.
struct ContentAttachments: View {
    let references: [CanonicalReference]
    var fillsArticleWidth = false
    var compactPhotoGallery = false
    var requiresImage = false
    var imageDescription: String? = nil
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var ownerAccountID
    @Environment(\.contentReadContext) private var readContext
    @State private var photoIndex = 0
    @State private var compactMetadataFinished: [AssetReadIdentity]?

    private var compactMetadataIdentity: [AssetReadIdentity] {
        references.map {
            .init(publication: state.presentationPublicationFence(),
                locator: state.assetKey($0.id, ownerAccountID: ownerAccountID, readContext: readContext),
                invalidation: state.assetReadRevision)
        }
    }

    var body: some View {
        let known = references.compactMap { state.assetMetadata($0.id, ownerAccountID: ownerAccountID, readContext: readContext) }
        let images = known.filter { $0.mediaType.hasPrefix("image/") }
        let groupsPhotos = !requiresImage && images.count > 1 && images.count == references.count
        let metadataIdentity = compactPhotoGallery ? compactMetadataIdentity : []
        let resolvingCompact = compactPhotoGallery && known.count == images.count && known.count < references.count &&
            compactMetadataFinished != metadataIdentity
        VStack(alignment: .leading, spacing: 12) {
            if resolvingCompact {
                // Hold one compact slot while the normal authorized metadata
                // reads prove types. Do not momentarily stack the four photos
                // or claim an unknown Asset is an image. Failed/mixed results
                // fall through to the existing ordinary attachment controls.
                ProgressView().frame(maxWidth: .infinity).frame(height: 320)
                    .task(id: metadataIdentity) {
                        for reference in references {
                            guard !Task.isCancelled, compactMetadataIdentity == metadataIdentity else { return }
                            if state.assetMetadata(reference.id, ownerAccountID: ownerAccountID, readContext: readContext) == nil {
                                await state.loadAsset(id: reference.id, ownerAccountID: ownerAccountID, readContext: readContext)
                            }
                        }
                        if !Task.isCancelled, compactMetadataIdentity == metadataIdentity { compactMetadataFinished = metadataIdentity }
                    }
            } else if groupsPhotos {
                let pages = TabView(selection: $photoIndex) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, asset in
                        AttachmentLabel(reference: .init(id: asset.id), metadata: asset, photoGallery: images,
                            imageFillsArticleWidth: fillsArticleWidth && !compactPhotoGallery, showsPreviewPhotoCredit: true)
                            // Reserve room for the native page index below a tall
                            // illustration, without cropping or sizing by the current page.
                            .padding(.bottom, compactPhotoGallery ? 32 : 0)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .always))
                Group {
                    if fillsArticleWidth && !compactPhotoGallery {
                        pages.aspectRatio(photoAspectRatio(images), contentMode: .fit)
                    } else {
                        pages.frame(height: 320)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(localized("Photos"))
                .accessibilityIdentifier("content-photo-gallery")
                .accessibilityValue(localized("Photo {0} of {1}", photoIndex + 1, images.count))
                if images.indices.contains(photoIndex),
                   let credit = images[photoIndex].photoCredit {
                    NewsPhotoCreditCaption(credit: credit)
                        .padding(.horizontal, fillsArticleWidth ? 16 : 0)
                }
            } else {
                ForEach(references, id: \.id) {
                    AttachmentLabel(reference: $0, imageFillsArticleWidth: fillsArticleWidth && !compactPhotoGallery,
                        showsPhotoCredit: true, showsPreviewPhotoCredit: true, inlinePDF: fillsArticleWidth,
                        requiresImage: requiresImage, imageDescription: imageDescription)
                }
            }
        }
        .onChange(of: images.map(\.id)) {
            if !images.indices.contains(photoIndex) { photoIndex = 0 }
        }
    }

    private func photoAspectRatio(_ images: [Asset]) -> CGFloat {
        guard images.indices.contains(photoIndex),
              let data = state.assetPayload(images[photoIndex].id, ownerAccountID: ownerAccountID, readContext: readContext),
              let image = attachmentThumbnail(data) else { return 1 }
        return CGFloat(image.width) / CGFloat(image.height)
    }
}

struct AttachmentLabel: View {
    let reference: CanonicalReference
    var autoPlayVideo = false
    var metadata: Asset? = nil
    var audioMessageIsOutgoing: Bool? = nil
    var photoGallery: [Asset] = []
    var imageFillsArticleWidth = false
    var showsPhotoCredit = false
    var showsPreviewPhotoCredit = false
    var inlinePDF = false
    var requiresImage = false
    var imageDescription: String? = nil

    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.assetMessageSource) private var assetMessageSource
    @Environment(\.contentReadContext) private var contentReadContext
    @State private var opensDocument = false

    private var asset: Asset? {
        metadata ?? state.assetMetadata(reference.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext)
    }

    private var readIdentity: AssetReadIdentity {
        .init(publication: state.presentationPublicationFence(),
              locator: state.assetKey(reference.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext), invalidation: state.assetReadRevision)
    }

    var body: some View {

        ZStack(alignment: .leading) {
            // Metadata can be cold without a generic Attachment placeholder.
            // The stable host still starts the authorized read on first entry.
            Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            if let asset, asset.mediaType.hasPrefix("image/"), !requiresImage || asset.size > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Button { opensDocument = true } label: {
                        ImageAttachmentView(asset: asset, fillsArticleWidth: imageFillsArticleWidth,
                            description: imageDescription)
                    }
                        .buttonStyle(.plain)
                        .accessibilityLabel(localized("Open {0}", imageDescription ?? asset.name))
                        .accessibilityIdentifier("attachment-\(reference.id)")
                    if showsPhotoCredit, let credit = asset.photoCredit {
                        NewsPhotoCreditCaption(credit: credit)
                            .padding(.horizontal, imageFillsArticleWidth ? 16 : 0)
                    }
                }
            } else if !requiresImage, let asset,
               asset.mediaType == "text/vcard" {
                ContactAttachmentView(asset: asset)
                    .accessibilityIdentifier("attachment-\(reference.id)")
            } else if !requiresImage, let asset,
               asset.mediaType.hasPrefix("audio/") || asset.mediaType.hasPrefix("video/") {
                MediaAssetView(asset: asset, autoPlayVideo: autoPlayVideo, audioMessageIsOutgoing: audioMessageIsOutgoing)
                    .accessibilityIdentifier("attachment-\(reference.id)")
            } else if !requiresImage, let asset, inlinePDF, asset.mediaType == "application/pdf" {
                NewsInlineAssetPDF(asset: asset) { opensDocument = true }
                    .accessibilityIdentifier("attachment-\(reference.id)")
            } else if !requiresImage, let asset {
                Button { opensDocument = true } label: { SwiftUI.Label(
                    asset.name,
                    systemImage: "doc"
                )
                    .font(.subheadline)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityIdentifier("attachment-\(reference.id)")
            } else if requiresImage, let imageDescription {
                Text(verbatim: imageDescription).font(.body).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, imageFillsArticleWidth ? 16 : 0)
            }
        }
        .task(id: readIdentity) {
            if metadata == nil {
                await state.loadAsset(id: reference.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext)
            }
        }
        .sheet(isPresented: $opensDocument) {
            if let asset, !requiresImage || (asset.size > 0 && asset.mediaType.hasPrefix("image/")) {
                AssetDocumentPreview(asset: asset, photoGallery: photoGallery, showsPhotoCredit: showsPreviewPhotoCredit)
            }
        }
    }
}

private struct AssetDocumentPreview: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.assetMessageSource) private var assetMessageSource
    @Environment(\.contentReadContext) private var contentReadContext
    @Environment(\.dismiss) private var dismiss
    let asset: Asset
    var photoGallery: [Asset] = []
    var showsPhotoCredit = false
    @State private var directory: URL?
    @State private var files: [URL] = []
    @State private var previewIndex = 0
    @State private var loading = true
    @State private var revision = 0

    private var previewAssets: [Asset] {
        // Larger groups retain the ordinary individual viewer. Do not grow a
        // temporary download beyond the existing 32 MiB Asset payload budget.
        guard (2...32).contains(photoGallery.count), photoGallery.contains(where: { $0.id == asset.id }),
              photoGallery.allSatisfy({ $0.mediaType.hasPrefix("image/") && $0.size <= 8 * 1024 * 1024 }),
              photoGallery.reduce(UInt64(0), { $0 + $1.size }) <= 32 * 1024 * 1024 else { return [asset] }
        return photoGallery
    }
    private var file: URL? { files.indices.contains(previewIndex) ? files[previewIndex] : nil }
    private var currentAsset: Asset {
        previewAssets.indices.contains(previewIndex) ? previewAssets[previewIndex] : asset
    }

    private var readIdentity: AssetReadIdentity {
        .init(publication: state.presentationPublicationFence(),
              locator: state.assetKey(asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext), revision: revision)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let file {
                    if asset.mediaType == "application/pdf" { NativePDFPreview(url: file) }
                    else {
                        NativeDocumentPreview(url: file, gallery: files, initialIndex: previewIndex,
                            selectionChanged: { previewIndex = $0 })
                    }
                }
                else if loading {
                    SwiftUI.Label(asset.name, systemImage: "doc.richtext")
                        .font(.title3).foregroundStyle(.secondary).padding()
                }
                else {
                    ContentUnavailableView {
                        SwiftUI.Label(localized("Attachment unavailable"), systemImage: "doc")
                    } actions: {
                        Button(localized("Try again")) { revision &+= 1 }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if showsPhotoCredit, file != nil, currentAsset.mediaType.hasPrefix("image/"),
                   let credit = state.assetMetadata(currentAsset.id, ownerAccountID: assetOwnerAccountID,
                       messageSource: assetMessageSource, readContext: contentReadContext)?.photoCredit {
                    NewsPhotoCreditCaption(credit: credit)
                        .padding()
                        .background(.regularMaterial)
                }
            }
            .navigationTitle(currentAsset.name).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(localized("Close")) { dismiss() } }
                if let file {
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: file).accessibilityIdentifier("attachment-share")
                    }
                }
            }
        }
        .task(id: readIdentity) {
            let identity = readIdentity
            loading = true
            defer { if identity == readIdentity { loading = false } }
            clear()
            let fence = identity.publication
            guard asset.size <= 8 * 1024 * 1024 else { return }
            let assets = previewAssets
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var published = false
            defer { if !published { try? FileManager.default.removeItem(at: temporary) } }
            do {
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                var prepared: [URL] = []
                for (index, item) in assets.enumerated() {
                    guard await state.loadAsset(id: item.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext, includePayload: true),
                          !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence),
                          let data = state.assetPayload(item.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext),
                          data.count <= 8 * 1024 * 1024 else { return }
                    let name = String(item.name.filter { character in
                        character.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) } &&
                            character != "/" && character != ":" && character != "\\"
                    }.prefix(200))
                    // Equal customer filenames still retain separate Asset files.
                    let folder = assets.count == 1 ? temporary : temporary.appendingPathComponent(String(index), isDirectory: true)
                    if assets.count > 1 { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                    var filename = name.isEmpty || name == "." || name == ".." ? "Attachment" : name
                    if item.mediaType.hasPrefix("image/"), let type = UTType(mimeType: item.mediaType),
                       let suffix = type.preferredFilenameExtension,
                       UTType(filenameExtension: (filename as NSString).pathExtension)?.conforms(to: type) != true {
                        filename += "." + suffix
                    }
                    let url = folder.appendingPathComponent(filename)
                    try data.write(to: url, options: [.atomic, .completeFileProtection])
                    prepared.append(url)
                }
                guard !Task.isCancelled, identity == readIdentity, state.canPublishPresentation(fence),
                      assets.allSatisfy({ item in
                          state.assetMetadata(item.id, ownerAccountID: assetOwnerAccountID,
                              messageSource: assetMessageSource, readContext: contentReadContext) == item
                      }) else { return }
                directory = temporary
                previewIndex = assets.firstIndex(where: { $0.id == asset.id }) ?? 0
                files = prepared
                published = true
            } catch { }
        }
        .onDisappear { clear() }
        .onChange(of: assetOwnerAccountID) { clear(); dismiss() }
        .onChange(of: contentReadContext) { clear(); dismiss() }
        .onChange(of: assetMessageSource) { clear(); dismiss() }
        .onChange(of: previewAssets.map {
            state.assetMetadata($0.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext)
        }) { _, metadata in
            if metadata.contains(where: { $0 == nil }) { clear(); dismiss() }
        }
        .onChange(of: state.sessionAuthorizationContextID) { clear(); dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clear(); dismiss() } }
    }

    private func clear() {
        files = []; previewIndex = 0
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }
}

// Use the existing authorized Asset payload cache; never construct a public
// link or borrow the authority of the containing Story to fetch bytes.
private struct NewsInlineAssetPDF: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var ownerAccountID
    @Environment(\.contentReadContext) private var readContext
    let asset: Asset
    let openDocument: () -> Void
    @State private var opened = false
    @State private var document: PDFDocument?

    var body: some View {
        Group {
            if let document {
                NewsInlinePDF(document: document).frame(height: 440)
            } else {
                Button {
                    if opened || asset.size > 8 * 1024 * 1024 { openDocument() }
                    else { opened = true }
                } label: {
                    SwiftUI.Label(asset.name, systemImage: "doc.richtext")
                }
                .buttonStyle(.bordered)
            }
        }
        .task(id: opened) {
            guard opened else { return }
            let fence = state.presentationPublicationFence()
            let loaded = await state.loadAsset(id: asset.id, ownerAccountID: ownerAccountID,
                readContext: readContext, includePayload: true)
            guard loaded, !Task.isCancelled, state.canPublishPresentation(fence),
                  let data = state.assetPayload(asset.id, ownerAccountID: ownerAccountID,
                    readContext: readContext) else { return }
            document = PDFDocument(data: data)
        }
        .onChange(of: state.presentationPublicationFence()) { _, _ in clear() }
        .onChange(of: state.assetReadRevision) { _, _ in clear() }
        .onDisappear { clear() }
    }

    private func clear() {
        document = nil
        opened = false
    }
}

private struct NativePDFPreview: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = PDFDocument(url: url)
        view.autoScales = true
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct NativeDocumentPreview: UIViewControllerRepresentable {
    let url: URL
    var gallery: [URL] = []
    var initialIndex = 0
    var selectionChanged: (@MainActor @Sendable (Int) -> Void)? = nil
    func makeCoordinator() -> Coordinator { Coordinator(urls: gallery.isEmpty ? [url] : gallery) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.currentPreviewItemIndex = initialIndex
        if let selectionChanged, gallery.count > 1 {
            context.coordinator.observation = controller.observe(\.currentPreviewItemIndex, options: [.new]) { _, change in
                guard let index = change.newValue else { return }
                // Quick Look owns swiping; update only the surrounding native
                // title and Share action after its current item changes.
                DispatchQueue.main.async { selectionChanged(index) }
            }
        }
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let urls: [URL]
        var observation: NSKeyValueObservation?
        init(urls: [URL]) { self.urls = urls }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { urls[index] as NSURL }
    }
}

struct AttachmentDraftPreview: View {
    let attachment: UploadAttachment
    var editingText = false
    private var maximumThumbnailHeight: CGFloat { editingText ? 96 : 160 }
    var edit: (() -> Void)? = nil
    @State private var previewURL: URL?
    @State private var documentThumbnail: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let documentThumbnail {
                Image(uiImage: documentThumbnail).resizable().scaledToFit().frame(maxHeight: maximumThumbnailHeight)
                    .accessibilityLabel(attachment.name)
            }
            if let data = attachment.data, attachment.mediaType.hasPrefix("image/"),
               let thumbnail = attachmentThumbnail(data, maximumPixelSize: 480) {
                Image(thumbnail, scale: 1, label: Text(attachment.name))
                    .resizable().scaledToFit().frame(maxHeight: maximumThumbnailHeight)
            }
            if let url = attachment.fileURL {
                Button { previewURL = url } label: {
                    SwiftUI.Label(attachment.name, systemImage: "doc.viewfinder")
                        .font(.subheadline).lineLimit(2)
                }
            } else {
                Text(verbatim: attachment.name).font(.caption).lineLimit(2)
            }
            if let edit, attachment.mediaType.hasPrefix("image/") || attachment.mediaType.hasPrefix("video/") {
                Button(localized("Edit"), systemImage: "pencil", action: edit)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("attachment-edit")
            }
        }
        .quickLookPreview($previewURL)
        .task(id: attachment.id) {
            documentThumbnail = nil
            if attachment.mediaType == "application/pdf", let url = attachment.fileURL,
               let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 20 * 1024 * 1024 {
                documentThumbnail = PDFDocument(url: url)?.page(at: 0)?.thumbnail(of: CGSize(width: 240, height: 180), for: .cropBox)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attachment-draft-preview")
    }
}

// Decode only a bounded thumbnail, including for a small compressed image with
// very large pixel dimensions. The authorized payload stays owned by AppState.
func attachmentThumbnail(_ data: Data, maximumPixelSize: Int = 1200) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary)
}

private struct ImageAttachmentView: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.assetMessageSource) private var assetMessageSource
    @Environment(\.contentReadContext) private var contentReadContext
    @Environment(\.storyMediaSummary) private var storySummary
    let asset: Asset
    var fillsArticleWidth = false
    var description: String? = nil

    private var readIdentity: AssetReadIdentity {
        .init(publication: state.presentationPublicationFence(),
              locator: state.assetKey(asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext), invalidation: state.assetReadRevision)
    }

    private var storyPoster: CGImage? {
        guard assetMessageSource == nil, let summary = storySummary, let media = summary.leadMedia,
              media.asset.id == asset.id, let source = contentReadContext.publicSource?.connection ?? state.connection,
              assetOwnerAccountID == nil || assetOwnerAccountID == source.accountID else { return nil }
        return state.postMediaPreview(media, contentID: summary.id, source: source, readContext: contentReadContext)
    }

    var body: some View {
        let data = state.assetPayload(asset.id, ownerAccountID: assetOwnerAccountID,
            messageSource: assetMessageSource, readContext: contentReadContext)
        Group {
            if let thumbnail = data.flatMap({ attachmentThumbnail($0) }) ?? storyPoster {
                Image(thumbnail, scale: 1, label: Text(description ?? asset.name))
                    .resizable()
                    .scaledToFit()
                    // The article's
                    // readable column supplies width; the full photo supplies
                    // height, including portrait photos taller than the feed.
                    .frame(maxWidth: fillsArticleWidth ? .infinity : 560,
                           maxHeight: fillsArticleWidth ? nil : 320)
                    .clipShape(RoundedRectangle(cornerRadius: fillsArticleWidth ? 0 : 12))
                    .accessibilityIdentifier("image-\(asset.id)")
            } else if data != nil {
                SwiftUI.Label(localized("Image unavailable"), systemImage: "photo")
            } else {
                Button(localized("Load {0}", asset.name), systemImage: "photo") {
                    Task { await state.loadAsset(id: asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext, includePayload: true) }
                }
                .frame(minHeight: 44)
            }
        }
        .task(id: readIdentity) { await state.loadAsset(id: asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext, includePayload: true) }
    }
}

extension View {
    func readableColumn() -> some View {
        frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}


final class AudioAttachmentFile: Sendable {
    static let maximumBytes = 8 * 1024 * 1024
    static let maximumDuration: TimeInterval = 10 * 60
    enum JoinFailure: LocalizedError {
        case changedFrameCount(expected: AVAudioFramePosition, actual: AVAudioFramePosition)
        var errorDescription: String? { BasstokTransportError.mediaCaptureFailed.localizedDescription }
    }
    let url: URL
    private let directory: URL

    init(in parent: URL) throws {
        directory = parent.appendingPathComponent("basstok-audio-\(UUID().uuidString)", isDirectory: true)
        url = directory.appendingPathComponent("Recording.m4a")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
    }

    func byteCount() throws -> Int {
        // Remeasure each admission; URL resource values can otherwise be cached.
        var current = url
        current.removeAllCachedResourceValues()
        let values = try current.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= Self.maximumBytes else {
            throw BasstokTransportError.payloadTooLarge
        }
        return size
    }

    @discardableResult func validate() throws -> TimeInterval {
        _ = try byteCount()
        let audio = try AVAudioFile(forReading: url)
        let rate = audio.fileFormat.sampleRate
        guard rate.isFinite, rate > 0, audio.length > 0,
              audio.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC,
              Double(audio.length) / rate <= Self.maximumDuration else {
            throw BasstokTransportError.mediaCaptureFailed
        }
        return Double(audio.length) / rate
    }

    // Finalized immutable inputs only. Stream their complete decoded frames to
    // native AAC at the capture bitrate; codec loss never permits omitted frames.
    @MainActor static func join(_ prefix: AudioAttachmentFile, _ tail: AudioAttachmentFile,
                               in directory: URL, syntheticDiagnostics: Bool = false) async throws -> AudioAttachmentFile {
        try Task.checkCancellation()
        guard prefix.url != tail.url else { throw BasstokTransportError.mediaCaptureFailed }
        let output = try AudioAttachmentFile(in: directory)
        var published = false
        defer { if !published { output.discard() } }
        do {
            // Only Sendable file owners cross into this one owned task. Native
            // handles stay here, including their finalization on cancellation.
            let streaming = Task.detached { [prefix, tail, output] in
                try Task.checkCancellation()
                let frames = try autoreleasepool { () throws -> AVAudioFramePosition in
                    let duration = try prefix.validate() + tail.validate()
                    guard duration <= maximumDuration,
                          try prefix.byteCount() + tail.byteCount() <= maximumBytes else {
                        throw BasstokTransportError.payloadTooLarge
                    }
                    let writer = try AVAudioFile(forWriting: output.url, settings: [
                        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue],
                        commonFormat: .pcmFormatFloat32, interleaved: false)
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 4096) else {
                        throw BasstokTransportError.mediaCaptureFailed
                    }
                    let maximumFrames = AVAudioFramePosition(maximumDuration * 44_100)
                    var frames: AVAudioFramePosition = 0
                    for file in [prefix, tail] {
                        try autoreleasepool {
                            try Task.checkCancellation()
                            let source = try AVAudioFile(forReading: file.url, commonFormat: .pcmFormatFloat32,
                                                         interleaved: false)
                            guard source.fileFormat.sampleRate == 44_100, source.fileFormat.channelCount == 1 else {
                                throw BasstokTransportError.mediaCaptureFailed
                            }
                            let length = source.length
                            guard length > 0, length <= maximumFrames - frames else {
                                throw BasstokTransportError.payloadTooLarge
                            }
                            var read: AVAudioFramePosition = 0
                            while read < length {
                                try autoreleasepool {
                                    try Task.checkCancellation()
                                    let count = AVAudioFrameCount(min(4096, length - read))
                                    try source.read(into: buffer, frameCount: count)
                                    guard buffer.frameLength == count else {
                                        throw JoinFailure.changedFrameCount(expected: length, actual: read + Int64(buffer.frameLength))
                                    }
                                    try Task.checkCancellation()
                                    try writer.write(from: buffer)
                                    read += Int64(count)
                                }
                            }
                            frames += length
                        }
                    }
                    return frames
                }
                // The writer has closed and its autorelease pool has drained.
                // Only now inspect the finalized M4A and recheck both inputs.
                try Task.checkCancellation()
                try autoreleasepool {
                    try FileManager.default.setAttributes([.posixPermissions: 0o600,
                        .protectionKey: FileProtectionType.complete], ofItemAtPath: output.url.path)
                    try output.validate()
                    let joined = try AVAudioFile(forReading: output.url)
                    guard joined.fileFormat.sampleRate == 44_100, joined.fileFormat.channelCount == 1 else {
                        throw BasstokTransportError.mediaCaptureFailed
                    }
                    guard joined.length == frames else { throw JoinFailure.changedFrameCount(expected: frames, actual: joined.length) }
                    guard try prefix.byteCount() + tail.byteCount() <= maximumBytes,
                          try prefix.validate() + tail.validate() <= maximumDuration else {
                        throw BasstokTransportError.payloadTooLarge
                    }
                }
                try Task.checkCancellation()
            }
            let deadline = Task {
                try await Task.sleep(for: .seconds(30))
                streaming.cancel()
            }
            defer { deadline.cancel() }
            do {
                // Await even on cancellation: deletion must not race an open
                // native writer or a partial output still being finalized.
                try await withTaskCancellationHandler { try await streaming.value } onCancel: { streaming.cancel() }
            } catch {
                if !Task.isCancelled, streaming.isCancelled { throw BasstokTransportError.mediaCaptureFailed }
                throw error
            }
            try Task.checkCancellation()
            published = true
            return output
        } catch {
            throw error
        }
    }

    @discardableResult func discard() -> Bool {
        do { try FileManager.default.removeItem(at: directory); return true }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return true }
        catch { return false }
    }
    deinit { discard() }
}

// Native delegates may arrive off the main actor. Only an immutable callback is
// transferred; resource access and exact-operation admission stay on MainActor.
final class AudioAttachmentCompletion: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate, @unchecked Sendable {
    nonisolated let completed: @MainActor @Sendable (Bool) -> Void
    nonisolated init(_ completed: @escaping @MainActor @Sendable (Bool) -> Void) { self.completed = completed }
    @discardableResult nonisolated func deliver(_ success: Bool) -> Task<Void, Never> {
        Task { @MainActor [completed] in completed(success) }
    }
    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        deliver(flag)
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        deliver(false)
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        deliver(flag)
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        deliver(false)
    }
}

// The capture owner uses the native recorder directly in production. A pure
// DEBUG device must not initialize a second native writer for its synthetic AAC.
@MainActor protocol AudioAttachmentRecordingDevice: AnyObject {
    var delegate: (any AVAudioRecorderDelegate)? { get set }
    var isRecording: Bool { get }
    var currentTime: TimeInterval { get }
    func stop()
    func updateMeters()
    func averagePower(forChannel channelNumber: Int) -> Float
}

extension AVAudioRecorder: AudioAttachmentRecordingDevice {}

// Per-attempt admission only, never a media owner or native-handle container.
// Cancellation before enter prevents startup; after enter, the existing media
// transition must await native return and exact cleanup before handing off.
final class AudioAttachmentStart: Sendable {
    let id = UUID()
    enum Completion { case pending, finished(Bool) }
    @MainActor private(set) var completion = Completion.pending
    @MainActor func completed(_ success: Bool) {
        if case .pending = completion { completion = .finished(success) }
    }
    private enum Admission { case waiting, entered, cancelled }
    nonisolated private let admission = Mutex(Admission.waiting)
    nonisolated func cancel() { admission.withLock { $0 = .cancelled } }
    nonisolated func enter() throws {
        try admission.withLock {
            guard case .waiting = $0 else { throw CancellationError() }
            $0 = .entered
        }
    }
    nonisolated var isCancelled: Bool {
        admission.withLock { if case .cancelled = $0 { true } else { false } }
    }
    nonisolated func checkCancellation() throws {
        if isCancelled { throw CancellationError() }
    }
}


@MainActor @Observable
final class AudioAttachmentRecorder {

    private struct Opening {
        let id = UUID()
        let scope: AttachmentStagingScope
        let isCurrent: @MainActor () -> Bool
    }
    private enum Pieces {
        case one(AudioAttachmentFile)
        case two(AudioAttachmentFile, AudioAttachmentFile)
        var files: [AudioAttachmentFile] {
            switch self { case .one(let file): [file]; case .two(let prefix, let tail): [prefix, tail] }
        }
        var single: AudioAttachmentFile? { if case .one(let file) = self { file } else { nil } }
        func validate() throws -> TimeInterval {
            let duration = try files.reduce(0) { try $0 + $1.validate() }
            let bytes = try files.reduce(0) { try $0 + $1.byteCount() }
            guard duration <= AudioAttachmentFile.maximumDuration, bytes <= AudioAttachmentFile.maximumBytes else {
                throw BasstokTransportError.payloadTooLarge
            }
            return duration
        }
    }
    private struct Review {
        let id = UUID()
        let opening: Opening
        let pieces: Pieces
        var continuationAllowed = true
    }
    private struct Recording {
        let opening: Opening
        let prefix: AudioAttachmentFile?
        let file: AudioAttachmentFile
        let offset: TimeInterval
        let token: UUID
        let device: any AudioAttachmentRecordingDevice
        let completion: AudioAttachmentCompletion
    }
    private enum Phase {
        case idle, closed
        case permission(Opening)
        case startingRecording(Opening, AudioAttachmentFile?, AudioAttachmentStart)
        case recording(Recording)
        case review(Review)
        case joining(Review, UUID, Task<AudioAttachmentFile, any Error>)
        case preparingPreview(Review, AudioAttachmentStart)
        case playing(Review, UUID, AVAudioPlayer, AudioAttachmentCompletion)
        case staging(Opening, AudioAttachmentFile, UUID)
    }
    private var phase: Phase = .idle
    @ObservationIgnored private var audioIntent = UUID()
    private(set) var failure: String?
    private(set) var elapsed: TimeInterval = 0
    private(set) var previewPosition: TimeInterval = 0
    private(set) var levels: [Float] = []
    // At most ten minutes of the existing 100ms meter. The sent bubble can
    // represent the whole clip before native assembly/decoding finishes.
    private var recordedLevels: [Float] = []
    @ObservationIgnored private var monitoring: Task<Void, Never>?
    @ObservationIgnored private let ownership: MediaOwnership
    @ObservationIgnored private var lease: MediaOwnership.Lease?
    @ObservationIgnored private var interruption: NSObjectProtocol?
    @ObservationIgnored private let permission: @MainActor () async -> Bool
    @ObservationIgnored private let activate: @MainActor (Bool) async throws -> Void
    @ObservationIgnored private let activatePlayback: @MainActor () async throws -> Void
    @ObservationIgnored private let deactivate: @MainActor () async throws -> Void
    @ObservationIgnored private let startRecorder: @MainActor (URL, TimeInterval, AudioAttachmentStart, AudioAttachmentCompletion) async throws -> any AudioAttachmentRecordingDevice
    @ObservationIgnored private let startPlayer: @MainActor (URL, AudioAttachmentStart, AudioAttachmentCompletion) async throws -> AVAudioPlayer
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private let joinFiles: @MainActor (AudioAttachmentFile, AudioAttachmentFile, URL) async throws -> AudioAttachmentFile

    init(ownership: MediaOwnership = .shared, directory: URL = FileManager.default.temporaryDirectory,
         permission: @escaping @MainActor () async -> Bool = { await AVAudioApplication.requestRecordPermission() },
         activate: @escaping @MainActor (Bool) async throws -> Void = { recording in
             let session = AVAudioSession.sharedInstance()
             do {
                 if recording { try session.setCategory(.playAndRecord, mode: .spokenAudio,
                     options: [.defaultToSpeaker, .allowBluetoothHFP]) }
                 else { try session.setCategory(.playback, mode: .spokenAudio) }
             }
             if #available(iOS 27, *) {
                 guard try await session.activate(options: []) else { throw BasstokTransportError.mediaCaptureFailed }
             } else {
                 try session.setActive(true)
             }
         }, activatePlayback: @escaping @MainActor () async throws -> Void = {
             let session = AVAudioSession.sharedInstance()
             do {
                 try session.setCategory(.playback, mode: .spokenAudio)
             }
             if #available(iOS 27, *) {
                 guard try await session.activate(options: []) else { throw BasstokTransportError.mediaCaptureFailed }
             } else {
                 try session.setActive(true)
             }
         }, deactivate: @escaping @MainActor () async throws -> Void = {
             let session = AVAudioSession.sharedInstance()
             if #available(iOS 27, *) {
                 guard try await session.deactivate(options: .notifyOthersOnDeactivation) else {
                     throw BasstokTransportError.mediaCaptureFailed
                 }
             } else {
                 try session.setActive(false, options: .notifyOthersOnDeactivation)
             }
         }, startRecorder: @escaping @MainActor (URL, TimeInterval, AudioAttachmentStart, AudioAttachmentCompletion) async throws -> any AudioAttachmentRecordingDevice = {
             try await AudioAttachmentRecorder.startNativeRecorder(url: $0, duration: $1, request: $2, completion: $3)
         }, startPlayer: @escaping @MainActor (URL, AudioAttachmentStart, AudioAttachmentCompletion) async throws -> AVAudioPlayer = {
             try await AudioAttachmentRecorder.startNativePlayer(url: $0, request: $1, completion: $2)
         },
         joinFiles: @escaping @MainActor (AudioAttachmentFile, AudioAttachmentFile, URL) async throws -> AudioAttachmentFile = {
             try await AudioAttachmentFile.join($0, $1, in: $2)
         }) {
        self.ownership = ownership; self.directory = directory; self.permission = permission
        self.activate = activate; self.activatePlayback = activatePlayback; self.deactivate = deactivate
        self.startRecorder = startRecorder; self.startPlayer = startPlayer; self.joinFiles = joinFiles
        // Supported on the deployment target (iOS18+) and iOS26. Never resume on
        // an interruption-ended/recommendation notification.
        interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
                guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      value == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.interruptForCall() }
            }
    }

    var canStart: Bool { if case .idle = phase { true } else { false } }
    var isRecording: Bool {
        if case .recording(let capture) = phase { capture.device.isRecording } else { false }
    }
    var isPlaying: Bool {
        if case .playing(_, _, let player, _) = phase { player.isPlaying } else { false }
    }
    var hasReview: Bool { if case .review = phase { true } else { false } }
    var isReviewing: Bool {
        switch phase {
        case .review, .joining, .preparingPreview, .playing, .staging: true
        default: false
        }
    }
    var messageWaveform: AudioMessageWaveform {
        .recording(duration: elapsed, levels: recordedLevels)
    }
    var previewProgress: Double { elapsed > 0 ? min(1, max(0, previewPosition / elapsed)) : 0 }
    var isPreparing: Bool {
        switch phase { case .permission, .startingRecording, .joining, .preparingPreview, .staging: true; default: false }
    }
    var canContinue: Bool {
        guard case .review(let review) = phase, review.continuationAllowed else { return false }
        return review.opening.isCurrent() && elapsed < AudioAttachmentFile.maximumDuration
    }
    var reviewURL: URL? {
        switch phase {
        case .review(let review), .preparingPreview(let review, _), .playing(let review, _, _, _):
            review.pieces.single?.url // Two inputs are not a playable/stageable complete clip yet.
        default: nil
        }
    }

    func start(scope: AttachmentStagingScope, isCurrent: @escaping @MainActor () -> Bool) async throws {
        guard case .idle = phase, isCurrent(), !Task.isCancelled else { throw CancellationError() }
        let opening = Opening(scope: scope, isCurrent: isCurrent)
        failure = nil; elapsed = 0; previewPosition = 0; levels = []; recordedLevels = []
        do { lease = try ownership.acquireLocalAudio { [weak self] in self?.interruptForCall() } }
        catch { failure = error.localizedDescription; throw error }
        phase = .permission(opening)
        let allowed = await permission()
        guard case .permission(let current) = phase, current.id == opening.id else { throw CancellationError() }
        do {
            try Task.checkCancellation()
            guard opening.isCurrent(), let lease, lease == ownership.owner else { throw CancellationError() }
            guard allowed else { throw BasstokTransportError.mediaPermissionDenied }
            try await beginRecording(opening, prefix: nil, lease: lease) {
                if case .permission(let current) = self.phase { current.id == opening.id } else { false }
            }
        } catch {
            if case .permission(let current) = phase, current.id == opening.id {
                cancelResources(close: false)
                if !(error is CancellationError), failure == nil { failure = error.localizedDescription }
            }
            throw error
        }
    }

    // Both native surfaces close the AAC container before offering local review.
    // Continue always opens a fresh owned file; a finalized file is never reopened for recording.
    func pause() { stop() }

    func resume() async throws {
        try requireAvailableAudio()
        guard canContinue else { throw CancellationError() }
        let generation = ownership.generation, intent = audioIntent
        let review = try await preparedReview()
        let prefix = try currentFile(for: review)
        guard generation == ownership.generation, intent == audioIntent, canContinue else { throw CancellationError() }
        failure = nil
        var requestLease: MediaOwnership.Lease?
        do {
            let acquired = try ownership.acquireLocalAudio { [weak self] in self?.interruptForCall() }
            requestLease = acquired
            lease = acquired
            try await beginRecording(review.opening, prefix: prefix, lease: acquired) {
                if case .review(let current) = self.phase { current.id == review.id } else { false }
            }
        } catch {
            // A stale attempt cannot clean up a successor's activation or files.
            if case .review(let current) = phase, current.id == review.id,
               audioIntent == intent, lease == requestLease {
                releaseAudio()
                if !review.opening.isCurrent() { cancel() }
                if !(error is CancellationError) { failure = error.localizedDescription }
            }
            throw error
        }
    }

    private func requireAvailableAudio() throws {
        guard case .review(let review) = phase else { throw CancellationError() }
        guard review.opening.isCurrent(), !Task.isCancelled else { cancel(); throw CancellationError() }
        if let owner = ownership.owner {
            let error = owner.kind == .localAudio ? MediaOwnership.LocalAudioError.recordingInProgress
                : MediaOwnership.LocalAudioError.callInProgress
            failure = error.localizedDescription
            throw error
        }
    }

    // Native handles are created and started in a disconnected region. Only the
    // completed handle crosses back; no UI phase or factory aliases it in flight.
    @concurrent nonisolated static func startNativeRecorder(url: URL, duration: TimeInterval,
        request: AudioAttachmentStart, completion: AudioAttachmentCompletion) async throws -> sending AVAudioRecorder {
        try request.checkCancellation()
        let native: AVAudioRecorder
        do {
            native = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue])
        }
        do {
            native.delegate = completion; native.isMeteringEnabled = true
            try request.enter()
            do {
                guard native.record(forDuration: duration), native.isRecording else { throw BasstokTransportError.mediaCaptureFailed }
            }
            try request.checkCancellation()
        } catch {
            native.delegate = nil
            native.stop()
            throw error
        }
        return native
    }

    @concurrent nonisolated static func startNativePlayer(url: URL, request: AudioAttachmentStart,
        completion: AudioAttachmentCompletion) async throws -> sending AVAudioPlayer {
        try request.checkCancellation()
        let native: AVAudioPlayer
        do {
            native = try AVAudioPlayer(contentsOf: url)
        }
        do {
            native.delegate = completion
            try request.enter()
            do {
                guard native.play() else { throw BasstokTransportError.mediaCaptureFailed }
            }
            try request.checkCancellation()
        } catch {
            native.delegate = nil
            native.stop()
            throw error
        }
        return native
    }

    private func beginRecording(_ opening: Opening, prefix: AudioAttachmentFile?, lease acquired: MediaOwnership.Lease,
                                admitted: () -> Bool) async throws {
        guard admitted(), opening.isCurrent(), ownership.owner == acquired, !Task.isCancelled else { throw CancellationError() }
        let offset = try prefix?.validate() ?? 0
        let remaining = AudioAttachmentFile.maximumDuration - offset
        guard remaining > 0 else { throw BasstokTransportError.payloadTooLarge }
        let file = try AudioAttachmentFile(in: directory)
        let request = AudioAttachmentStart(), token = request.id
        let completion = AudioAttachmentCompletion { [weak self] success in
            if case .startingRecording(_, _, let current) = self?.phase, current === request {
                request.completed(success)
            } else { self?.finishRecording(token, success: success) }
        }
        phase = .startingRecording(opening, prefix, request)
        // Even true-close cannot delete inputs while native startup owns them.
        defer {
            if !retains(file) { discard(file) }
            if let prefix, !retains(prefix) { discard(prefix) }
        }
        do {
            try await withTaskCancellationHandler {
                try await activateAudio(acquired, recording: true) { [self] in
                    try request.checkCancellation()
                    guard case .startingRecording(_, _, let current) = phase, current === request,
                          opening.isCurrent(), ownership.owner == acquired else { throw CancellationError() }
                    let native = try await startRecorder(file.url, remaining, request, completion)
                    var published = false
                    defer {
                        if !published {
                            native.delegate = nil
                            native.stop()
                        }
                    }
                    try request.checkCancellation()
                    guard case .startingRecording(_, _, let current) = phase, current === request,
                          opening.isCurrent(), ownership.owner == acquired else { throw CancellationError() }
                    if case .finished(false) = request.completion { throw BasstokTransportError.mediaCaptureFailed }
                    try FileManager.default.setAttributes([.posixPermissions: 0o600,
                        .protectionKey: FileProtectionType.complete], ofItemAtPath: file.url.path)
                    phase = .recording(Recording(opening: opening, prefix: prefix, file: file, offset: offset,
                        token: token, device: native, completion: completion))
                    published = true
                    elapsed = offset
                    previewPosition = 0
                    monitor(token, remaining: remaining)
                }
            } onCancel: { request.cancel() }
            if case .finished(let success) = request.completion { finishRecording(token, success: success) }
        } catch {
            if case .recording(let current) = phase, current.token == token {
                let priorFailure = failure
                finishRecording(token, success: false)
                if error is CancellationError { failure = priorFailure }
            } else if case .startingRecording(_, _, let current) = phase, current === request {
                phase = prefix.map { .review(Review(opening: opening, pieces: .one($0))) } ?? .idle
                releaseAudio()
                if !opening.isCurrent() { cancel() }
                if !(error is CancellationError) { failure = error.localizedDescription }
            }
            throw error
        }
    }

    func stop() {
        switch phase {
        case .permission: cancelResources(close: false)
        case .startingRecording(let opening, let prefix, let request):
            request.cancel()
            phase = prefix.map { .review(Review(opening: opening, pieces: .one($0))) } ?? .idle
            releaseAudio()
            if !opening.isCurrent() { cancel() }
        case .recording(let capture): finishRecording(capture.token, success: true)
        case .review(let review):
            guard review.opening.isCurrent() else { cancel(); return }
            do { elapsed = try review.pieces.validate() }
            catch { failure = error.localizedDescription } // Retain sources for deliberate cancellation/recovery.
        default: break
        }
    }

    private func finishRecording(_ token: UUID, success: Bool, relinquishing: Bool = false) {
        guard case .recording(let capture) = phase, capture.token == token else { return }
        phase = .idle // Native stop/delegate reentrancy no longer owns this capture.
        monitoring?.cancel(); monitoring = nil
        capture.device.delegate = nil
        capture.device.stop()
        releaseAudio(deactivateSession: !relinquishing)
        guard capture.opening.isCurrent() else {
            discard(capture.file); if let prefix = capture.prefix { discard(prefix) }
            phase = .closed; return
        }
        let pieces: Pieces = capture.prefix.map { .two($0, capture.file) } ?? .one(capture.file)
        do {
            guard success else { throw BasstokTransportError.mediaCaptureFailed }
            elapsed = try pieces.validate()
            phase = .review(Review(opening: capture.opening, pieces: pieces, continuationAllowed: !relinquishing))
        } catch {
            // A failed tail must never erase the previously completed prefix.
            discard(capture.file)
            if let prefix = capture.prefix {
                elapsed = (try? prefix.validate()) ?? capture.offset
                phase = .review(Review(opening: capture.opening, pieces: .one(prefix), continuationAllowed: !relinquishing))
            }
            failure = error.localizedDescription
        }
    }

    private func updateMeter(_ capture: Recording) {
        let recorder = capture.device, time = recorder.currentTime
        if time.isFinite, time >= 0 { elapsed = capture.offset + time }
        guard recorder.isRecording else { return }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        guard power.isFinite else { return }
        levels.append(min(1, max(0, pow(10, power / 20))))
        if recordedLevels.count < 6000 { recordedLevels.append(levels.last ?? 0) }
        if levels.count > 48 { levels.removeFirst(levels.count - 48) }
    }

    private func monitor(_ token: UUID, remaining: TimeInterval) {
        monitoring?.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(remaining))
        monitoring = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(until: min(deadline, .now.advanced(by: .milliseconds(100))), clock: .continuous) }
                catch { return }
                guard let self else { return }
                switch phase {
                case .recording(let capture) where capture.token == token:
                    guard capture.opening.isCurrent() else { cancel(); return }
                    updateMeter(capture)
                    do {
                        let bytes = try capture.file.byteCount() + (capture.prefix?.byteCount() ?? 0)
                        guard bytes <= AudioAttachmentFile.maximumBytes else { throw BasstokTransportError.payloadTooLarge }
                    } catch { finishRecording(token, success: false); failure = error.localizedDescription; return }
                    if ContinuousClock.now >= deadline || elapsed >= AudioAttachmentFile.maximumDuration {
                        finishRecording(token, success: true); return
                    }
                    if !capture.device.isRecording { finishRecording(token, success: false); return }
                case .playing(let review, let current, let player, _) where current == token:
                    guard review.opening.isCurrent() else { cancel(); return }
                    updatePreviewPosition(player)
                    if !player.isPlaying || ContinuousClock.now >= deadline { return }
                default: return
                }
            }
        }
    }

    private func updatePreviewPosition(_ player: AVAudioPlayer) {
        let time = player.currentTime
        previewPosition = time.isFinite ? min(elapsed, max(0, time)) : 0
    }

    private func preparedReview() async throws -> Review {
        guard case .review(let review) = phase else { throw CancellationError() }
        guard review.opening.isCurrent(), !Task.isCancelled else { cancel(); throw CancellationError() }
        do { elapsed = try review.pieces.validate() }
        catch { failure = error.localizedDescription; throw error }
        guard case .two(let prefix, let tail) = review.pieces else { return review }
        let token = UUID()
        let join = joinFiles, directory = directory
        // The native job retains only its inputs, never the workspace or lease.
        // Close cancels export; inputs live until the native I/O unwinds.
        let job = Task { try await join(prefix, tail, directory) }
        phase = .joining(review, token, job)
        var output: AudioAttachmentFile?
        do {
            let joined = try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            output = joined
            let duration = try joined.validate()
            try Task.checkCancellation()
            guard case .joining(let currentReview, let current, _) = phase, current == token,
                  review.opening.isCurrent(), !job.isCancelled else { throw CancellationError() }
            elapsed = duration
            var replacement = Review(opening: review.opening, pieces: .one(joined), continuationAllowed: currentReview.continuationAllowed)
            phase = .review(replacement) // Publish first, discard only superseded inputs.
            let removedPrefix = discard(prefix), removedTail = discard(tail)
            if !removedPrefix || !removedTail {
                replacement.continuationAllowed = false // No more capture while file cleanup is unconfirmed.
                phase = .review(replacement)
            }
            return replacement
        } catch {
            if let output { discard(output) }
            if case .joining(let interruptedReview, let current, _) = phase, current == token {
                if review.opening.isCurrent(), !Task.isCancelled { phase = .review(interruptedReview) }
                else { phase = .closed }
                if !(error is CancellationError) { failure = error.localizedDescription }
            }
            for file in review.pieces.files where !retains(file) { discard(file) }
            throw error
        }
    }

    private func currentFile(for review: Review) throws -> AudioAttachmentFile {
        guard case .review(let current) = phase, current.id == review.id else { throw CancellationError() }
        guard review.opening.isCurrent(), !Task.isCancelled else { cancel(); throw CancellationError() }
        guard let file = review.pieces.single else { throw CancellationError() }
        return file
    }

    func play() async throws {
        try requireAvailableAudio()
        let generation = ownership.generation, intent = audioIntent
        let review = try await preparedReview()
        let file = try currentFile(for: review)
        guard generation == ownership.generation, intent == audioIntent else { throw CancellationError() }
        failure = nil
        let request = AudioAttachmentStart(), token = request.id
        var requestLease: MediaOwnership.Lease?
        // A pending native reader retains the file even after true-close.
        defer { if !retains(file) { discard(file) } }
        do {
            try file.validate()
            let acquired = try ownership.acquireLocalAudio { [weak self] in self?.interruptForCall() }
            requestLease = acquired
            lease = acquired
            let completion = AudioAttachmentCompletion { [weak self] success in
                if case .preparingPreview(_, let current) = self?.phase, current === request {
                    request.completed(success)
                } else { self?.finishPlayback(token, success: success) }
            }
            phase = .preparingPreview(review, request)
            try await withTaskCancellationHandler {
                try await activateAudio(acquired, recording: false) { [self] in
                    try request.checkCancellation()
                    guard case .preparingPreview(_, let current) = phase, current === request,
                          review.opening.isCurrent(), ownership.owner == acquired else { throw CancellationError() }
                    let player = try await startPlayer(file.url, request, completion)
                    var published = false
                    defer {
                        if !published {
                            player.delegate = nil
                            player.stop()
                        }
                    }
                    try request.checkCancellation()
                    guard case .preparingPreview(_, let current) = phase, current === request,
                          review.opening.isCurrent(), ownership.owner == acquired else { throw CancellationError() }
                    if case .finished(false) = request.completion { throw BasstokTransportError.mediaCaptureFailed }
                    phase = .playing(review, token, player, completion)
                    published = true
                    updatePreviewPosition(player)
                    monitor(token, remaining: elapsed)
                }
            } onCancel: { request.cancel() }
            if case .finished(let success) = request.completion { finishPlayback(token, success: success) }
        } catch {
            let mayReportFailure: Bool
            switch phase {
            case .preparingPreview(let currentReview, let current) where current === request:
                mayReportFailure = !request.isCancelled && review.opening.isCurrent()
                request.cancel()
                phase = .review(currentReview) // Native return/stop has completed, including failure.
                releaseAudio()
                if !review.opening.isCurrent() { cancel() }
            case .playing(_, let current, _, _) where current == token:
                mayReportFailure = review.opening.isCurrent()
                finishPlayback(token, success: true)
            case .review(let current) where current.id == review.id && requestLease == nil:
                mayReportFailure = review.opening.isCurrent()
            default: mayReportFailure = false
            }
            if mayReportFailure, !(error is CancellationError) { failure = error.localizedDescription }
            throw error
        }
    }

    func stopPreview() {
        switch phase {
        case .preparingPreview(_, let request): finishPlayback(request.id, success: true)
        case .playing(_, let token, _, _): finishPlayback(token, success: true)
        default: break
        }
    }

    private func finishPlayback(_ token: UUID, success: Bool, relinquishing: Bool = false) {
        let review: Review
        switch phase {
        case .preparingPreview(let current, let request) where token == request.id:
            request.cancel()
            review = current
            // Keep this phase pending until actual return. A subsequent Close
            // must not delete the file while the native reader still owns it.
        case .playing(let current, let id, let player, _) where token == id:
            review = current
            phase = .review(review)
            player.delegate = nil
            player.stop()
        default: return
        }
        monitoring?.cancel(); monitoring = nil
        previewPosition = 0
        releaseAudio(deactivateSession: !relinquishing)
        if !review.opening.isCurrent() { cancel() }
        else if !success { failure = localized("Couldn’t play the local recording.") }
    }

    func interruptForCall() {
        audioIntent = UUID() // Also fence native interruptions without a MediaOwnership transition.
        switch phase {
        case .permission:
            phase = .idle; releaseAudio(deactivateSession: false)
        case .startingRecording(let opening, let prefix, let request):
            request.cancel()
            phase = prefix.map { .review(Review(opening: opening, pieces: .one($0), continuationAllowed: false)) } ?? .idle
            releaseAudio(deactivateSession: false)
            if !opening.isCurrent() { cancel() }
        case .recording(let capture):
            finishRecording(capture.token, success: true, relinquishing: true)
        case .preparingPreview(var review, let request):
            review.continuationAllowed = false
            phase = .preparingPreview(review, request)
            finishPlayback(request.id, success: true, relinquishing: true)
        case .playing(let review, let token, _, _):
            finishPlayback(token, success: true, relinquishing: true)
            if case .review = phase {
                phase = .review(Review(opening: review.opening, pieces: review.pieces, continuationAllowed: false))
            }
        case .joining(var review, let token, let job):
            // File preparation remains useful; only the pending media action is invalidated.
            review.continuationAllowed = false; phase = .joining(review, token, job)
            if !review.opening.isCurrent() { cancel() }
        case .review(let review):
            phase = .review(Review(opening: review.opening, pieces: review.pieces, continuationAllowed: false))
            releaseAudio(deactivateSession: false)
            stop()
        default: return
        }
        if failure == nil { failure = hasReview ? localized("Audio stopped. Review it before sending.")
            : localized("Recording stopped. Start again when you’re ready.") }
    }

    // Explicit caller action only. Limits/delegates/interruption never stage or send.
    func messagePreview(id: String) -> (attachment: UploadAttachment, waveform: AudioMessageWaveform)? {
        stop()
        guard case .review(let review) = phase, review.opening.isCurrent(), elapsed > 0 else { return nil }
        let attachment: UploadAttachment
        if let file = review.pieces.single {
            attachment = UploadAttachment(id: id, name: localized("Audio recording.m4a"), mediaType: "audio/mp4", fileURL: file.url)
        } else {
            // The whole known shape is available, but two unjoined pieces are
            // not yet one playable clip. Never offer just its prefix as audio.
            attachment = UploadAttachment(id: id, name: localized("Audio recording.m4a"), mediaType: "audio/mp4", data: Data())
        }
        return (attachment, messageWaveform)
    }

    func stage(state: AppState, id: String = StableIdentity.uuid(), retainingReview: Bool = false) async -> UploadAttachment? {
        stop()
        let review: Review, file: AudioAttachmentFile
        do { review = try await preparedReview(); file = try currentFile(for: review) }
        catch { return nil }
        let opening = review.opening, token = UUID()
        phase = .staging(opening, file, token)
        let staged = await state.prepareFileAttachment(file.url, scope: opening.scope, name: localized("Audio recording.m4a"), id: id)
        guard case let .staging(current, _, request) = phase, current.id == opening.id, request == token,
              opening.isCurrent(), !Task.isCancelled else {
            if let staged { await state.discardStagedAttachment(staged, scope: opening.scope) }
            if case .staging(_, _, let currentToken) = phase, currentToken == token { cancel() }
            discard(file)
            return nil
        }
        guard let staged else { phase = .review(review); return nil }
        // A Chat's explicit finish can draw its bubble before durable outbox
        // admission. Keep the original review until that admission succeeds.
        if retainingReview { phase = .review(review); return staged }
        guard file.discard() else {
            failure = localized("Couldn’t remove the local recording.")
            await state.discardStagedAttachment(staged, scope: opening.scope)
            if case .staging(_, _, let current) = phase, current == token,
               opening.isCurrent(), !Task.isCancelled { phase = .review(review) }
            else { discard(file) }
            return nil
        }
        phase = .closed
        return staged
    }

    func cancel() { cancelResources(close: true) }

    private func cancelResources(close: Bool) {
        let previous = phase
        phase = close ? .closed : .idle
        monitoring?.cancel(); monitoring = nil
        previewPosition = 0
        switch previous {
        case .startingRecording(_, _, let request), .preparingPreview(_, let request):
            request.cancel() // The awaiting operation stops native I/O before discarding its inputs.
        case .recording(let capture):
            capture.device.delegate = nil
            capture.device.stop()
            discard(capture.file)
            if let prefix = capture.prefix { discard(prefix) }
        case let .playing(review, _, player, _):
            player.delegate = nil
            player.stop()
            for file in review.pieces.files { discard(file) }
        case .review(let review): for file in review.pieces.files { discard(file) }
        case .joining(_, _, let job): job.cancel() // Awaiting job cleans inputs after native I/O ends.
        case .staging: break // Suspended copy keeps its input until it finishes.
        default: break
        }
        releaseAudio()
    }

    private func retains(_ file: AudioAttachmentFile) -> Bool {
        switch phase {
        case .startingRecording(_, let prefix, _): prefix === file
        case .recording(let capture): capture.file === file || capture.prefix === file
        case .review(let review), .joining(let review, _, _), .preparingPreview(let review, _), .playing(let review, _, _, _):
            review.pieces.files.contains { $0 === file }
        case .staging(_, let stagedFile, _): stagedFile === file
        default: false
        }
    }

    @discardableResult private func discard(_ file: AudioAttachmentFile) -> Bool {
        let removed = file.discard()
        if !removed { failure = localized("Couldn’t remove the local recording.") }
        return removed
    }

    private func activateAudio(_ acquired: MediaOwnership.Lease, recording: Bool,
                               start: @escaping @MainActor () async throws -> Void) async throws {
        let operation: @MainActor () async throws -> Void = { [activate, activatePlayback] in
            if recording { try await activate(true) }
            else { try await activatePlayback() }
            // Session activation and native device entry share one retained
            // transition. Successors cannot configure between these operations.
            try await start()
        }
        try await ownership.activateLocalAudio(for: acquired, activate: operation, deactivate: deactivate) { [weak self] in
            guard let self, lease == nil || lease == acquired else { return }
            failure = localized("Couldn’t finish local audio cleanup.")
        }
    }

    private func releaseAudio(deactivateSession: Bool = true) {
        guard let released = lease else { return }
        lease = nil // Native cleanup can reenter; this recorder has already retired its lease.
        ownership.releaseLocalAudio(released, deactivateSession: deactivateSession)
    }

    isolated deinit {
        if let interruption { NotificationCenter.default.removeObserver(interruption) }
        cancelResources(close: true)
    }
}

enum AttachmentCapture: String, Identifiable {
    case audio, video, photo
    var id: String { rawValue }
}

struct AudioAttachmentButton: View {
    @Binding var capture: AttachmentCapture?

    var body: some View {
        Button(localized("Record Audio"), systemImage: "mic") { capture = .audio }
            .accessibilityIdentifier("record-audio")
    }
}

// Pins capture, review and staging to the opening source. Files and other
// attachment consumers use the same admission without borrowing Chat authority.
struct AudioAttachmentAdmission: Equatable {
    let scope: AttachmentStagingScope
    let fence: AppState.PresentationPublicationFence
    let context: ChatEditingBuffers.Context?

    @MainActor init?(state: AppState, scope: AttachmentStagingScope) {
        let fence = state.presentationPublicationFence()
        guard state.canStageAttachment(in: scope, admittedUnder: fence) else { return nil }
        self.scope = scope; self.fence = fence
        if case .chat(let chatID) = scope {
            guard state.isLiveChat(chatID), let member = state.currentMemberIdentity else { return nil }
            context = state.personalPresentation.chatEditingBuffers.context(
                scope: state.personalPresentationScope, member: member, chatID: chatID)
        } else { context = nil }
    }
    @MainActor func isCurrent(in state: AppState) -> Bool { self == Self(state: state, scope: scope) }
}

private struct AudioAttachmentSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var recorder = AudioAttachmentRecorder()
    @State private var operation: Task<Void, Never>?
    @State private var admission: AudioAttachmentAdmission?
    let scope: AttachmentStagingScope
    let captured: (UploadAttachment) -> Void
    var sendOnCapture = false

    private var currentAdmission: AudioAttachmentAdmission? { .init(state: state, scope: scope) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Text(recorder.isRecording ? localized("Recording…") : localized("Audio recording"))
                    .font(.title2).padding(.top)
                if recorder.isRecording {
                    Button(localized("Stop recording"), systemImage: "stop.circle.fill") { recorder.stop() }
                        .tint(.red).accessibilityIdentifier("audio-recording-control")
                } else if recorder.hasReview || recorder.isPlaying {
                    Button(recorder.isPlaying ? localized("Stop preview") : localized("Play recording"),
                           systemImage: recorder.isPlaying ? "stop.fill" : "play.fill") {
                        if recorder.isPlaying { recorder.stopPreview() }
                        else { Task { do { try await recorder.play() } catch { } } }
                    }.accessibilityIdentifier("audio-recording-preview")
                    Button(localized(sendOnCapture ? "Send recording" : "Add recording"),
                           systemImage: sendOnCapture ? "arrow.up.circle.fill" : "checkmark") { finish() }
                        .accessibilityIdentifier("audio-recording-finish")
                } else if recorder.isPreparing {
                    ProgressView()
                } else {
                    Button(localized("Record Audio"), systemImage: "mic", action: start)
                        .accessibilityIdentifier("audio-recording-control")
                }
                if let failure = recorder.failure {
                    Text(verbatim: failure).foregroundStyle(.secondary)
                        .accessibilityIdentifier("audio-recording-error")
                }
            }
            .buttonStyle(.bordered).controlSize(.large)
            .disabled(currentAdmission == nil)
            .padding()
            .navigationTitle(localized("Audio"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Close"), systemImage: "xmark") { close(); dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .presentationDetents([.medium])
        .onChange(of: currentAdmission) { _, current in
            if let admission, current != admission { close(); dismiss() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { recorder.interruptForCall() }
        }
        .onDisappear { close() }
    }

    private func start() {
        guard let opening = currentAdmission, operation == nil else { return }
        admission = opening
        operation = Task {
            defer { operation = nil }
            do { try await recorder.start(scope: scope, isCurrent: { [weak state] in
                state.map { opening.isCurrent(in: $0) } ?? false
            }) } catch { } // The recorder owns truthful local failure presentation.
        }
    }

    private func finish() {
        guard let admission, admission.isCurrent(in: state), operation == nil else { return }
        recorder.stopPreview()
        operation = Task {
            defer { operation = nil }
            guard let attachment = await recorder.stage(state: state) else { return }
            guard !Task.isCancelled, admission.isCurrent(in: state) else {
                await state.discardStagedAttachment(attachment, scope: scope, quarantineConnection: admission.fence.connection)
                return
            }
            captured(attachment)
            dismiss()
        }
    }

    private func close() { operation?.cancel(); recorder.cancel() }
}

struct CameraMovieButton: View {
    @Binding var capture: AttachmentCapture?
    private var available: Bool {
        return UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    var body: some View {
        Button {
            capture = .video
        } label: {
            SwiftUI.Label(localized("Camera"), systemImage: "camera")
        }
        .disabled(!available)
        .accessibilityHint(
            UIImagePickerController.isSourceTypeAvailable(.camera)
                ? localized("Opens the system camera")
                : localized("Camera is unavailable on this device")
        )
        .accessibilityIdentifier("record-video")
    }
}

// The durable composer presents the sheet, never a transient Menu item.
struct AttachmentCaptureSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var fence: AppState.PresentationPublicationFence?
    @State private var operation: Task<Void, Never>?
    let kind: AttachmentCapture
    let scope: AttachmentStagingScope
    var startsWithPhoto = false
    let captured: (UploadAttachment) -> Void
    var sendOnCapture = false

    var body: some View {
        let admitted = fence ?? state.presentationPublicationFence()
        switch kind {
        case .audio:
            AudioAttachmentSheet(scope: scope, captured: captured, sendOnCapture: sendOnCapture)
        case .video, .photo:
            CameraMoviePicker(photoOnly: kind == .photo, startsWithPhoto: startsWithPhoto, dismissOnCompletion: false,
                publicationFence: admitted, capturedPhoto: { data in receive(.photo(data), fence: admitted) }) { url in
                defer { try? FileManager.default.removeItem(at: url) }
                do { receive(.video(try MediaEditingFile(copying: url)), fence: admitted) }
                catch { state.reportMediaFailure(error); dismiss() }
            }.ignoresSafeArea()
            .onAppear { if fence == nil { fence = admitted } }
            .onDisappear { operation?.cancel() }
        }
    }

    private func receive(_ media: EditedMedia, fence: AppState.PresentationPublicationFence) {
        guard operation == nil, state.canPublishPresentation(fence) else { return }
        operation = Task {
            if let attachment = await editedMediaAttachment(media, state: state, scope: scope, fence: fence) { captured(attachment) }
            dismiss()
        }
    }
}

func capturedMP4Movie(from source: URL) async throws -> URL {
    try Task.checkCancellation()
    let output = FileManager.default.temporaryDirectory
        .appendingPathComponent("basstok-\(UUID().uuidString).mp4")
    guard let exporter = AVAssetExportSession(
        asset: AVURLAsset(url: source),
        presetName: AVAssetExportPresetPassthrough
    ) else { throw BasstokTransportError.mediaCaptureFailed }
    do {
        try await exporter.export(to: output, as: .mp4)
        try Task.checkCancellation()
        return output
    } catch {
        try? FileManager.default.removeItem(at: output)
        throw error
    }
}

struct CameraMoviePicker: View {
    var photoOnly = false
    var startsWithPhoto = false
    var maximumDuration: TimeInterval = 10 * 60
    var videoQuality: UIImagePickerController.QualityType = .typeHigh
    var captureFailed: ((Error) -> Void)? = nil
    var photoPurpose: PhotoEditingPurpose = .attachment
    var dismissOnCompletion = true
    var publicationFence: AppState.PresentationPublicationFence? = nil
    let capturedPhoto: (Data) -> Void
    let captured: (URL) -> Void
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var fence: AppState.PresentationPublicationFence?
    @State private var request: MediaEditingRequest?
    @State private var finished = false

    var body: some View {
        let admitted = fence ?? publicationFence ?? state.presentationPublicationFence()
        Group {
            if let request {
                MediaEditingView(content: request.content, completion: finish)
            } else {
                CameraSourcePicker(photoOnly: photoOnly, startsWithPhoto: startsWithPhoto,
                    maximumDuration: maximumDuration, videoQuality: videoQuality,
                    fixture: editingFixture, completion: receive)
            }
        }
        .onAppear {
            guard fence == nil else { return }
            fence = admitted
        }

        .onChange(of: state.personalPresentationScope) { finished = true; request = nil; dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { finished = true; request = nil; dismiss() }
        }
        .onDisappear { finished = true; request = nil }
    }

    private var editingFixture: String? {
        return nil
    }

    private func receive(_ result: Result<CameraSource?, Error>) {
        defer {
            if case .success(.some(.video(let url))) = result { try? FileManager.default.removeItem(at: url) }
        }
        guard !finished, let fence, state.canPublishPresentation(fence) else { return }
        do {
            guard let source = try result.get() else { finished = true; dismiss(); return }
            switch source {
            case .photo(let image):
                if photoPurpose == .avatar {
                    request = MediaEditingRequest(content: .photo(try EditedPhoto.prepare(image, purpose: .attachment), .avatar))
                } else {
                    finish(.success(.photo(try EditedPhoto.encode(image, purpose: .attachment))))
                }
            case .video(let url):
                guard photoPurpose == .attachment else { throw BasstokTransportError.mediaCaptureFailed }
                let file = try MediaEditingFile(copying: url)
                // Native Retake/Use already confirmed acquisition. The existing
                // receiving owner normalizes and validates the video before staging.
                finish(.success(.video(file)))
            }
        } catch { finish(.failure(error)) }
    }

    private func finish(_ result: Result<EditedMedia?, Error>) {
        guard !finished, let fence, state.canPublishPresentation(fence), state.isAuthenticated,
              !state.accountPresentationUnavailable else { dismiss(); return }
        finished = true
        // Keep the exact native review/editor mounted while the captured
        // owner's staging completes. No intermediate app-owned screen is needed.
        // Retire this presentation before the receiver switches its original
        // workspace from acquisition to the unsent recipient/draft view.
        if dismissOnCompletion { dismiss() }
        do {
            if let media = try result.get() {
                switch media {
                case .photo(let data): capturedPhoto(data)
                case .video(let file): captured(try file.exportedCopy())
                }
            } else { dismiss(); return }
        } catch {
            if let captureFailed { captureFailed(error) } else { state.reportMediaFailure(error) }
            dismiss(); return
        }
    }
}

private enum CameraSource {
    case photo(UIImage), video(URL)
}

private struct CameraSourcePicker: UIViewControllerRepresentable {
    let photoOnly: Bool
    let startsWithPhoto: Bool
    let maximumDuration: TimeInterval
    let videoQuality: UIImagePickerController.QualityType
    var fixture: String? = nil
    let completion: (Result<CameraSource?, Error>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.mediaTypes = photoOnly ? [UTType.image.identifier] : [UTType.image.identifier, UTType.movie.identifier]
        controller.cameraCaptureMode = photoOnly || startsWithPhoto ? .photo : .video
        controller.videoQuality = videoQuality
        controller.videoExportPreset = AVAssetExportPreset1280x720
        controller.videoMaximumDuration = maximumDuration
        controller.delegate = context.coordinator
        controller.allowsEditing = false
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        (controller as? UIImagePickerController)?.delegate = nil
        coordinator.finished = true
    }


    @MainActor
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraSourcePicker
        var finished = false

        init(parent: CameraSourcePicker) { self.parent = parent }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            guard !finished else { return }; finished = true
            parent.completion(.success(nil))
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            guard !finished else { return }; finished = true
            if let url = info[.mediaURL] as? URL { parent.completion(.success(.video(url))) }
            else if let image = info[.originalImage] as? UIImage { parent.completion(.success(.photo(image))) }
            else { parent.completion(.failure(BasstokTransportError.mediaCaptureFailed)) }
        }
    }
}

@Observable @MainActor
final class AssetPlaybackController {
    let player: AVPlayer
    private let loader: AssetResourceLoader?
    @ObservationIgnored private var localAudioIsCurrent: (@MainActor () -> Bool)?
    private(set) var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    private(set) var isMuted = false
    private(set) var duration: Double?
    private(set) var elapsed: Double = 0
    private(set) var failed = false
    private(set) var reachedEnd = false
    private(set) var videoAspectRatio: CGFloat?
    var isPresentedFullScreen = false
    var repeatsVideo = false
    private(set) var waveform: AudioMessageWaveform?
    private(set) var waveformUnavailable = false
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    @ObservationIgnored private var timeObserver: Any?
    private var stopped = false

    var isPlayingOrWaiting: Bool { !failed && timeControlStatus != .paused }
    var progress: Double { duration.map { min(1, max(0, elapsed / $0)) } ?? 0 }
    var timeLabel: String {
        guard let duration else { return "—:——" }
        let seconds = Int(min(Double(Int.max / 2), (elapsed > 0 && !reachedEnd ? elapsed : duration).rounded(.down)))
        return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    init(
        api: BasstokAPI,
        asset: Asset,
        ownerAccountID: String? = nil,
        messageSource: MessageAssetSource? = nil,
        authorizationContextID: UUID = UUID(),
        isCurrentSession: @escaping @Sendable () async -> Bool = { true },
        onFailure: @escaping @Sendable (BasstokAPIError) -> Void
    ) {
        let loader = AssetResourceLoader(
            api: api,
            asset: asset,
            ownerAccountID: ownerAccountID,
            messageSource: messageSource,
            isCurrentSession: isCurrentSession,
            onFailure: onFailure
        )
        self.loader = loader
        let source = loader.makeAsset(authorizationContextID: authorizationContextID)
        player = AVPlayer(playerItem: AVPlayerItem(asset: source))
        observePlayback()
    }

    // Playback borrows the existing editor/outbox's prepared file; it never
    // adopts it, creates another copy or reads an unpublished canonical Asset.
    init?(localAudioURL url: URL, waveform: AudioMessageWaveform?, isCurrent: @escaping @MainActor () -> Bool) {
        guard isCurrent(), url.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let bytes = attributes[.size] as? NSNumber, bytes.intValue > 0,
              bytes.intValue <= AudioMessageWaveform.maximumBytes else { return nil }
        loader = nil
        localAudioIsCurrent = isCurrent
        player = AVPlayer(url: url)
        seedWaveform(waveform)
        observePlayback()
    }

    func seedWaveform(_ value: AudioMessageWaveform?) {
        guard !stopped, let value else { return }
        if waveform == nil, !value.peaks.isEmpty { waveform = value }
        if duration == nil { duration = value.duration }
    }

    // Read the container's duration without a player, observers or PCM analysis.
    // The same exact source authorization and bounded native range loader apply.
    static func audioDuration(api: BasstokAPI, asset: Asset, messageSource: MessageAssetSource,
        authorizationContextID: UUID, isCurrentSession: @escaping @Sendable () async -> Bool,
        onFailure: @escaping @Sendable (BasstokAPIError) -> Void) async throws -> Double {
        guard asset.mediaType.hasPrefix("audio/"), asset.size > 0,
              asset.size <= UInt64(AudioMessageWaveform.maximumBytes) else { throw BasstokTransportError.payloadTooLarge }
        let loader = AssetResourceLoader(api: api, asset: asset, messageSource: messageSource,
            previewOnly: true, isCurrentSession: isCurrentSession, onFailure: onFailure)
        defer { loader.cancelAll() }
        let source = loader.makeAsset(authorizationContextID: authorizationContextID)
        let cancel: @MainActor @Sendable () -> Void = { source.cancelLoading(); loader.cancelAll() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            guard await isCurrentSession() else { throw CancellationError() }
            let duration = try await source.load(.duration).seconds
            try Task.checkCancellation()
            guard await isCurrentSession() else { throw CancellationError() }
            guard duration.isFinite, duration > 0, duration <= AudioMessageWaveform.maximumDuration else {
                throw BasstokTransportError.invalidResponse
            }
            return duration
        } onCancel: { Task { @MainActor in cancel() } }
    }

    // Posters reuse the authorized range loader without allocating another player.
    static func posterImage(api: BasstokAPI, asset: Asset, ownerAccountID: String,
        authorizationContextID: UUID, isCurrentSession: @escaping @Sendable () async -> Bool,
        onFailure: @escaping @Sendable (BasstokAPIError) -> Void) async throws -> CGImage? {
        let loader = AssetResourceLoader(api: api, asset: asset, ownerAccountID: ownerAccountID,
            previewOnly: true, isCurrentSession: isCurrentSession, onFailure: onFailure)
        defer { loader.cancelAll() }
        let source = loader.makeAsset(authorizationContextID: authorizationContextID)
        let generator = AVAssetImageGenerator(asset: source)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let cancel: @MainActor @Sendable () -> Void = { generator.cancelAllCGImageGeneration() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            // Keep the non-Sendable generator on this actor. The public
            // callback API returns only a bounded, immutable CGImage.
            let image: CGImage? = try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImageAsynchronously(for: .zero) { image, _, error in
                    if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? BasstokTransportError.invalidResponse) }
                }
            }
            try Task.checkCancellation()
            return image
        } onCancel: { Task { @MainActor in cancel() } }
    }

    private func observePlayback() {
        observations.append(player.observe(\.isMuted, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updatePlayback() }
        })
        observations.append(player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.updatePlayback() }
        })
        if let item = player.currentItem {
            observations.append(item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updatePlayback() }
            })
            observations.append(item.observe(\.duration, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updatePlayback() }
            })
            observations.append(item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.updatePlayback() }
            })
            notifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.reachedEnd = true
                    if self.repeatsVideo {
                        self.player.seek(to: .zero)
                        self.player.play()
                    } else { self.player.pause() }
                    self.updatePlayback()
                }
            })
            notifications.append(NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                object: item, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.failed = true
                    self.player.pause()
                    self.updatePlayback()
                }
            })
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updatePlayback() }
        }
    }

    private func updatePlayback() {
        guard !stopped else { return }
        timeControlStatus = player.timeControlStatus
        isMuted = player.isMuted
        if player.status == .failed || player.currentItem?.status == .failed { failed = true }
        if let value = player.currentItem?.duration.seconds, value.isFinite, value > 0 { duration = value }
        if let size = player.currentItem?.presentationSize, size.width.isFinite, size.height.isFinite,
           size.width > 0, size.height > 0 { videoAspectRatio = size.width / size.height }
        let value = player.currentTime().seconds
        elapsed = value.isFinite ? max(0, value) : 0
    }

    // Timeline edits reuse only an explicitly opened player. The local file
    // retains its existing editor/outbox owner; remote reads retain their loader.
    func seekAudio(to time: Double) {
        if localAudioIsCurrent?() == false { stop(); return }
        guard !stopped, !failed, time.isFinite else { return }
        let position = min(duration ?? AudioMessageWaveform.maximumDuration, max(0, time))
        reachedEnd = false
        elapsed = position
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
            toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggleAudio() {
        if localAudioIsCurrent?() == false { stop(); return }
        guard !stopped, !failed else { return }
        if player.timeControlStatus != .paused { player.pause() }
        else {
            if reachedEnd { player.seek(to: .zero); reachedEnd = false }
            player.play()
        }
    }

    func prepareWaveform() async {
        guard !stopped, waveform == nil, !waveformUnavailable, let loader else { return }
        do {
            let bytes = try await loader.audioMessageBytes()
            let decoding = Task.detached(priority: .utility) { try AudioMessageWaveform.decode(bytes) }
            let value = try await withTaskCancellationHandler { try await decoding.value } onCancel: { decoding.cancel() }
            try Task.checkCancellation()
            guard await loader.currentSession(), !stopped, !Task.isCancelled else { return }
            seedWaveform(value)
        } catch is CancellationError {
        } catch {
            guard !stopped, !Task.isCancelled else { return }
            waveformUnavailable = true
        }
    }

    func clearWaveform() { waveform = nil }

    func stop() {
        guard !stopped else { return }
        stopped = true
        isPresentedFullScreen = false
        observations.removeAll()
        for token in notifications { NotificationCenter.default.removeObserver(token) }
        notifications.removeAll()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loader?.cancelAll()
        waveform = nil
        timeControlStatus = .paused
    }

    isolated deinit { stop() }
}

private final class AssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.basstok.asset-playback")
    private let api: BasstokAPI
    private let asset: Asset
    private let ownerAccountID: String?
    private let messageSource: MessageAssetSource?
    private let isCurrentSession: @Sendable () async -> Bool
    private let onFailure: @Sendable (BasstokAPIError) -> Void
    private let lock = NSLock()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private let previewOnly: Bool
    private var previewBytes = 0
    private var previewRequests = 0

    init(
        api: BasstokAPI,
        asset: Asset,
        ownerAccountID: String? = nil,
        messageSource: MessageAssetSource? = nil,
        previewOnly: Bool = false,
        isCurrentSession: @escaping @Sendable () async -> Bool = { true },
        onFailure: @escaping @Sendable (BasstokAPIError) -> Void
    ) {
        self.api = api
        self.asset = asset
        self.ownerAccountID = ownerAccountID
        self.messageSource = messageSource
        self.previewOnly = previewOnly
        self.isCurrentSession = isCurrentSession
        self.onFailure = onFailure
    }

    func makeAsset(authorizationContextID: UUID) -> AVURLAsset {
        var components = URLComponents()
        components.scheme = "basstok-asset"
        components.host = "play"
        components.path = "/\(asset.id)"
        components.queryItems = [URLQueryItem(name: "authorization", value: authorizationContextID.uuidString)] +
            ((messageSource?.chatID.ownerAccountID ?? ownerAccountID).map { [URLQueryItem(name: "owner_account_id", value: $0)] } ?? [])
        if let source = messageSource {
            components.queryItems?.append(contentsOf: [URLQueryItem(name: "chat_id", value: source.chatID.chatID),
                URLQueryItem(name: "message_id", value: source.messageID)])
        }
        let source = AVURLAsset(url: components.url!)
        source.resourceLoader.setDelegate(self, queue: queue)
        return source
    }

    func currentSession() async -> Bool { await isCurrentSession() }

    func audioMessageBytes() async throws -> Data {
        try Task.checkCancellation()
        guard asset.mediaType.hasPrefix("audio/"), asset.size > 0,
              asset.size <= UInt64(AudioMessageWaveform.maximumBytes) else { throw BasstokTransportError.payloadTooLarge }
        guard await isCurrentSession() else { throw CancellationError() }
        do {
            let bytes = try await api.asset(id: asset.id, ownerAccountID: ownerAccountID, messageSource: messageSource,
                maximumResponseBytes: AudioMessageWaveform.maximumBytes).0
            try Task.checkCancellation()
            guard await isCurrentSession() else { throw CancellationError() }
            guard UInt64(bytes.count) == asset.size else { throw BasstokTransportError.invalidResponse }
            return bytes
        } catch {
            if let error = error as? BasstokAPIError { onFailure(error) }
            throw error
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        let identifier = ObjectIdentifier(request)
        lock.lock()
        let task = Task { [api, asset, ownerAccountID, messageSource, isCurrentSession, onFailure] in
            defer { self.removeTask(identifier) }
            do {
                try Task.checkCancellation()
                guard await isCurrentSession() else { throw CancellationError() }
                if let information = request.contentInformationRequest {
                    information.contentType = UTType(mimeType: asset.mediaType)?.identifier
                    information.contentLength = Int64(asset.size)
                    information.isByteRangeAccessSupported = true
                }
                guard let dataRequest = request.dataRequest else {
                    request.finishLoading()
                    return
                }
                var offset = UInt64(max(dataRequest.currentOffset, dataRequest.requestedOffset))
                let requestedEnd = dataRequest.requestsAllDataToEndOfResource
                    ? asset.size
                    : min(
                        asset.size,
                        UInt64(dataRequest.requestedOffset) + UInt64(dataRequest.requestedLength)
                    )
                while offset < requestedEnd {
                    try Task.checkCancellation()
                    guard await isCurrentSession() else { throw CancellationError() }
                    let length = Int(min(1_048_576, requestedEnd - offset))
                    guard self.admitPreviewRange(length) else { throw BasstokTransportError.payloadTooLarge }
                    let bytes = try await api.assetRange(
                        id: asset.id, ownerAccountID: ownerAccountID, messageSource: messageSource, offset: offset, length: length
                    )
                    guard !bytes.isEmpty else { break }
                    guard await isCurrentSession() else { throw CancellationError() }
                    dataRequest.respond(with: bytes)
                    offset += UInt64(bytes.count)
                    if bytes.count < length { break }
                }
                request.finishLoading()
            } catch is CancellationError {
                request.finishLoading(with: URLError(.cancelled))
            } catch {
                if let apiError = error as? BasstokAPIError { onFailure(apiError) }
                request.finishLoading(with: error)
            }
        }
        tasks[identifier] = task
        lock.unlock()
        return true
    }

    private func admitPreviewRange(_ bytes: Int) -> Bool {
        guard previewOnly else { return true }
        lock.lock()
        defer { lock.unlock() }
        guard previewRequests < 16, bytes <= 8 * 1024 * 1024 - previewBytes else { return false }
        previewRequests += 1
        previewBytes += bytes
        return true
    }

    func cancelAll() {
        lock.lock()
        let active = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in active { task.cancel() }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel request: AVAssetResourceLoadingRequest
    ) {
        let identifier = ObjectIdentifier(request)
        lock.lock()
        let task = tasks.removeValue(forKey: identifier)
        lock.unlock()
        task?.cancel()
    }

    private func removeTask(_ identifier: ObjectIdentifier) {
        lock.lock()
        tasks.removeValue(forKey: identifier)
        lock.unlock()
    }
}

struct NativeVideoPreview: UIViewControllerRepresentable {
    let playback: AssetPlaybackController
    var showsControls = true
    func makeUIViewController(context: Context) -> Controller {
        Controller(playback: playback, showsControls: showsControls)
    }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(playback: playback, showsControls: showsControls)
    }

    // UIKit owns the inline child and its native full-screen transition. Keep
    // the same player/resource loader alive when the covering presentation
    // sends disappearance callbacks to SwiftUI (including on iOS 18).
    final class Controller: UIViewController, @MainActor AVPlayerViewControllerDelegate {
        let video = AVPlayerViewController()
        private var playback: AssetPlaybackController

        init(playback: AssetPlaybackController, showsControls: Bool) {
            self.playback = playback
            super.init(nibName: nil, bundle: nil)
            video.delegate = self
            video.updatesNowPlayingInfoCenter = false
            video.allowsPictureInPicturePlayback = false
            update(playback: playback, showsControls: showsControls)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidLoad() {
            super.viewDidLoad()
            addChild(video)
            view.addSubview(video.view)
            video.view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                video.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                video.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                video.view.topAnchor.constraint(equalTo: view.topAnchor),
                video.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            ])
            video.didMove(toParent: self)
        }

        func update(playback: AssetPlaybackController, showsControls: Bool) {
            self.playback = playback
            if video.player !== playback.player { video.player = playback.player }
            if video.showsPlaybackControls != showsControls { video.showsPlaybackControls = showsControls }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            playback.isPresentedFullScreen = true
            coordinator.animate(alongsideTransition: nil) { [self] context in
                if context.isCancelled { playback.isPresentedFullScreen = false }
            }
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: UIViewControllerTransitionCoordinator) {
            coordinator.animate(alongsideTransition: nil) { [self] context in
                if !context.isCancelled { playback.isPresentedFullScreen = false }
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var storyMediaSummary: StorySummary? = nil
}

private struct MediaAssetView: View {
    @Environment(AppState.self) private var state
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.assetMessageSource) private var assetMessageSource
    @Environment(\.contentReadContext) private var contentReadContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.postVideoMaximumHeight) private var maximumVideoHeight
    @Environment(\.storyMediaSummary) private var storySummary
    let asset: Asset
    var autoPlayVideo = false
    var audioMessageIsOutgoing: Bool? = nil
    @State private var controller: AssetPlaybackController?
    @State private var playbackIdentity: AssetReadIdentity?
    @State private var visible = false
    @State private var playedOnce = false
    @State private var preparationFailed = false
    @State private var revision = 0

    private var readIdentity: AssetReadIdentity {
        .init(publication: state.presentationPublicationFence(),
              locator: state.assetKey(asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext), revision: revision)
    }

    private var poster: CGImage? {
        guard asset.mediaType.hasPrefix("video/"), let summary = storySummary,
              let media = summary.leadMedia, media.asset.id == asset.id,
              let source = contentReadContext.publicSource?.connection ?? state.connection else { return nil }
        return state.postMediaPreview(media, contentID: summary.id, source: source, readContext: contentReadContext)
    }

    private var videoAspectRatio: CGFloat {
        if let ratio = controller?.videoAspectRatio { return ratio }
        if let poster, poster.height > 0 { return CGFloat(poster.width) / CGFloat(poster.height) }
        return 1
    }

    var body: some View {
        Group {
            if let outgoing = audioMessageIsOutgoing,
               asset.mediaType.hasPrefix("audio/"),
               asset.size <= UInt64(AudioMessageWaveform.maximumBytes) {
                VStack(alignment: .leading, spacing: 4) {
                    AudioMessagePlayback(controller: controller, outgoing: outgoing, unavailable: preparationFailed)
                    if preparationFailed || controller?.failed == true {
                        Button(localized("Try again")) { controller?.stop(); controller = nil; revision &+= 1 }
                            .accessibilityIdentifier("media-retry-\(asset.id)")
                    }
                }
            } else if let controller {
                if asset.mediaType.hasPrefix("video/"), controller.failed {
                    unavailableMedia
                } else if asset.mediaType.hasPrefix("video/") {
                    ZStack {
                        if let poster { Image(decorative: poster, scale: 1).resizable().scaledToFit() }
                        if controller.videoAspectRatio != nil || poster == nil { NativeVideoPreview(playback: controller) }
                    }
                        .aspectRatio(videoAspectRatio, contentMode: .fit)
                        .frame(maxHeight: maximumVideoHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    HStack(spacing: 12) {
                        Button {
                            controller.toggleAudio()
                        } label: {
                            Image(systemName: controller.isPlayingOrWaiting ? "pause.fill" : "play.fill")
                                .frame(width: 44, height: 44)
                                .background(.thinMaterial, in: Circle())
                        }
                        .accessibilityLabel(controller.isPlayingOrWaiting ? localized("Pause audio") : localized("Play audio"))
                        .disabled(controller.failed)
                        SwiftUI.Label(asset.name, systemImage: "waveform")
                            .lineLimit(2)
                        if controller.failed { Text(localized("Audio unavailable")).font(.caption) }
                        else if controller.duration != nil { Text(controller.timeLabel).font(.caption.monospacedDigit()) }
                        Spacer()
                    }
                    .padding(10)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            } else if preparationFailed {
                unavailableMedia
            } else {
                ZStack {
                    if let poster { Image(decorative: poster, scale: 1).resizable().scaledToFit() }
                    else {
                        Rectangle().fill(.quaternary)
                        Image(systemName: asset.mediaType.hasPrefix("video/") ? "video" : "waveform").foregroundStyle(.secondary)
                    }
                }
                .aspectRatio(asset.mediaType.hasPrefix("video/") ? videoAspectRatio : 6, contentMode: .fit)
                .frame(maxHeight: maximumVideoHeight)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(asset.name)
            }
        }
        .task(id: readIdentity) {
            let identity = readIdentity
            guard controller == nil || playbackIdentity != identity else { return }
            controller?.stop()
            controller = nil
            preparationFailed = false
            do {
                let prepared = try await state.playbackController(for: asset, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext)
                guard !Task.isCancelled, identity == readIdentity else { prepared.stop(); return }
                controller = prepared
                playbackIdentity = identity
                playVideoIfVisible()
            } catch {
                guard !Task.isCancelled, identity == readIdentity else { return }
                preparationFailed = true
            }
        }
        .onScrollVisibilityChange(threshold: 0.8) { visible = $0; playVideoIfVisible() }
        .onChange(of: scenePhase) { playVideoIfVisible() }
        .onChange(of: assetOwnerAccountID) { controller?.stop(); controller = nil }
        .onChange(of: contentReadContext) { controller?.stop(); controller = nil }
        .onChange(of: assetMessageSource) { controller?.stop(); controller = nil }
        .onChange(of: state.sessionAuthorizationContextID) { controller?.stop(); controller = nil }
        .onChange(of: state.personalPresentationScope) { controller?.stop(); controller = nil }
        .onChange(of: state.accountPresentationUnavailable) {
            if state.accountPresentationUnavailable { controller?.stop(); controller = nil }
        }
        .onChange(of: readIdentity) {
            if playbackIdentity != readIdentity { controller?.stop(); controller = nil }
        }
        .onChange(of: MediaOwnership.shared.generation) {
            if asset.mediaType.hasPrefix("video/"), MediaOwnership.shared.owner != nil { controller?.player.pause() }
        }
        .onChange(of: state.assetMetadata(asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource, readContext: contentReadContext)) { _, metadata in
            if metadata == nil { controller?.stop(); controller = nil }
        }
        .onDisappear {
            visible = false
            if controller?.isPresentedFullScreen != true { controller?.stop(); controller = nil }
        }
    }

    private var unavailableMedia: some View {
        VStack(spacing: 12) {
            SwiftUI.Label(localized(asset.mediaType.hasPrefix("video/") ? "Video unavailable" : "Audio unavailable"),
                systemImage: asset.mediaType.hasPrefix("video/") ? "video.slash" : "waveform")
            Button(localized("Try again")) { controller?.stop(); controller = nil; revision &+= 1 }
                .accessibilityIdentifier("media-retry-\(asset.id)")
        }
        .frame(maxWidth: .infinity).padding()
    }

    private func playVideoIfVisible() {
        guard scenePhase == .active else { controller?.player.pause(); return }
        guard controller?.isPresentedFullScreen != true else { return }
        guard visible else { controller?.player.pause(); return }
        guard autoPlayVideo, !playedOnce, !reduceMotion,
              asset.mediaType.hasPrefix("video/"), let controller else { return }
        playedOnce = true
        controller.player.isMuted = true
        controller.player.play()
    }
}


// Presentation only. Each caller retains its exact typed filing operation.
enum NativeFilingPresentation {
    case archive, returnTo(String), move, labels, delete, deletePermanently

    var title: String {
        switch self {
        case .archive: localized("Archive")
        case .returnTo(let destination): localized("Move to {0}", destination)
        case .move: localized("Move")
        case .labels: localized("Labels")
        case .delete: localized("Delete")
        case .deletePermanently: localized("Delete Permanently")
        }
    }
    var symbol: String {
        switch self {
        case .archive: "archivebox"
        case .returnTo: "tray.and.arrow.up"
        case .move: "folder"
        case .labels: "tag"
        case .delete, .deletePermanently: "trash"
        }
    }
    var tint: Color {
        switch self {
        case .archive, .returnTo: .green
        case .delete, .deletePermanently: .red
        case .move, .labels: .accentColor
        }
    }
}


// Keep the action's name visible. Only measured progress adds presentation;
// ordinary internal work does not replace the control with another stage.
struct InlineActionProgressLabel: View {
    let title: String
    let isRunning: Bool
    let fractionCompleted: Double?

    init(_ title: String, isRunning: Bool, fractionCompleted: Double? = nil) {
        self.title = title
        self.isRunning = isRunning
        self.fractionCompleted = fractionCompleted
    }

    private var fraction: Double? {
        fractionCompleted.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
    }

    var body: some View {
        HStack {
            Text(title)
            if isRunning, let fraction {
                ProgressView(value: fraction).frame(width: 44).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isRunning ? fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? localized("In progress") : "")
    }
}
