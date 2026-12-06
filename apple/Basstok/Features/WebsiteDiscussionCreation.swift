import Foundation
import Observation
import SwiftUI
import UIKit

// Transient source DTOs;
// Forum, Thread and canonical Basstok Content remain different types.
struct XenForoForumID: Codable, Hashable, Sendable {
    let value: String
    init(value: String) { self.value = value }
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: DiscussionCreationKey.self)
        guard Set(fields.allKeys.map(\.stringValue)) == ["value"],
              let key = DiscussionCreationKey(stringValue: "value") else { throw BasstokTransportError.invalidResponse }
        value = try fields.decode(String.self, forKey: key)
        guard validXenForoID(value) else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoDiscussionCreationRequest: Encodable, Sendable {
    let generation: String
    let url: String
    let source_name: String
}
struct XenForoDiscussionCreationAvailability: Decodable, Equatable, Sendable {
    let forum: XenForoForumID
    let url: String
    let title: String
    let source_name: String
    let title_limit: Int
    var attachment_upload: XenForoAttachmentUploadAvailability? = nil
    private enum Keys: String, CodingKey { case forum, url, title, source_name, title_limit, attachment_upload }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: DiscussionCreationKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).subtracting(["attachment_upload"]) == ["forum", "url", "title", "source_name", "title_limit"] else {
            throw BasstokTransportError.invalidResponse
        }
        let fields = try decoder.container(keyedBy: Keys.self)
        forum = try fields.decode(XenForoForumID.self, forKey: .forum)
        url = try fields.decode(String.self, forKey: .url)
        title = try fields.decode(String.self, forKey: .title)
        source_name = try fields.decode(String.self, forKey: .source_name)
        title_limit = try fields.decode(Int.self, forKey: .title_limit)
        attachment_upload = try fields.decodeIfPresent(XenForoAttachmentUploadAvailability.self, forKey: .attachment_upload)
        guard !source_name.isEmpty, source_name.utf8.count <= 256, title.utf8.count <= 512,
              (1...1024).contains(title_limit), URL(string: url)?.scheme == "https" else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoDiscussionCreationInput: Encodable, Sendable {
    let generation: String
    let forum: XenForoForumID
    let url: String
    let source_name: String
    let title: String
    let text: String
    var attachments: [WebsiteOutgoingAttachment]? = nil
    let consent_version = "website-server-discussion-creation-1"
}
enum WebsiteDiscussionCreationStatus: Decodable, Equatable, Sendable {
    case notSent(XenForoReplyFailure)
    case confirmed(XenForoThreadID, url: String)
    case unconfirmed
    private enum Keys: String, CodingKey { case state, failure, thread, url }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: DiscussionCreationKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .state) {
        case "not_sent" where keys == ["state", "failure"]:
            self = .notSent(try fields.decode(XenForoReplyFailure.self, forKey: .failure))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        case "confirmed" where keys == ["state", "thread", "url"]:
            let child = try fields.nestedContainer(keyedBy: DiscussionCreationKey.self, forKey: .thread)
            guard Set(child.allKeys.map(\.stringValue)) == ["value"], let key = DiscussionCreationKey(stringValue: "value") else {
                throw BasstokTransportError.invalidResponse
            }
            let value = try child.decode(String.self, forKey: key)
            let url = try fields.decode(String.self, forKey: .url)
            guard validXenForoID(value), URL(string: url)?.scheme == "https" else { throw BasstokTransportError.invalidResponse }
            self = .confirmed(.init(value: value), url: url)
        default: throw BasstokTransportError.invalidResponse
        }
    }
}
private struct DiscussionCreationKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

enum WebsiteDiscussionCreationPhase: Equatable {
    case inspecting, unavailable, editing, posting, notSent(XenForoReplyFailure), unconfirmed(reviewed: Bool)
    case confirmed(XenForoThreadID, url: String)
    var canEdit: Bool {
        switch self { case .editing, .notSent: true; default: false }
    }
}

// The existing reader owns this single bounded, in-memory unsent composition.
// It captures its exact human session/link/generation once; late callbacks can
// never borrow whichever community or session happens to be displayed later.
@MainActor @Observable
final class WebsiteDiscussionCreationOwner {
    let id = UUID()
    private weak var reader: WebsiteReaderOwner?
    let link: LinkedWebsite
    let context: WebsiteReaderContext
    let forumURL: String
    private(set) var availability: XenForoDiscussionCreationAvailability?
    private(set) var title = ""
    private(set) var text = ""
    private(set) var attachments: [UploadAttachment] = []
    private(set) var editTooLong = false
    private(set) var phase: WebsiteDiscussionCreationPhase = .inspecting
    private(set) var retired = false
    private var operation: Task<Void, Never>?
    static let textLimit = 16384
    static let titleByteLimit = 1024

    init(reader: WebsiteReaderOwner, context: WebsiteReaderContext, forumURL: String) {
        self.reader = reader; self.link = reader.link; self.context = context; self.forumURL = forumURL
    }
    func isCurrent(in state: AppState) -> Bool {
        !retired && reader?.retired == false && reader?.context == context && reader?.link == link &&
            context.permitsPublication(in: state) && link.hasSavedWebsiteSession
    }
    func retire() {
        retired = true; operation?.cancel(); operation = nil
        title = ""; text = ""; attachments = []; availability = nil; phase = .unavailable
    }
    func inspect(in state: AppState) {
        guard isCurrent(in: state), operation == nil, phase == .inspecting || phase == .unavailable else { return }
        phase = .inspecting
        operation = Task { [weak self] in
            guard let self else { return }
            let result = try? await state.withWebsiteReaderSession(admittedUnder: context) { api in
                try await api.inspectWebsiteDiscussionCreation(link,
                    input: .init(generation: link.generation, url: forumURL, source_name: link.source_name ?? ""))
            }
            guard !Task.isCancelled, isCurrent(in: state), phase == .inspecting else { return }
            operation = nil
            guard let result, result.url == forumURL, result.source_name == link.source_name else {
                phase = .unavailable; return
            }
            availability = result; phase = .editing
        }
    }
    func editTitle(_ value: String) {
        guard phase.canEdit, !retired, let availability else { return }
        guard value.utf8.count <= Self.titleByteLimit, value.utf16.count <= availability.title_limit,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { editTooLong = true; return }
        title = value; editTooLong = false; phase = .editing
    }
    func editText(_ value: String) {
        guard phase.canEdit, !retired else { return }
        guard value.utf8.count <= Self.textLimit else { editTooLong = true; return }
        text = value; editTooLong = false; phase = .editing
    }
    func receiveAttachment(_ attachment: UploadAttachment, replacing original: UploadAttachment? = nil) -> Bool {
        guard phase.canEdit, !retired, let upload = availability?.attachment_upload else { return false }
        var files = attachments
        if let original {
            guard let index = files.firstIndex(of: original) else { return false }
            files[index] = attachment
        } else { files.append(attachment) }
        guard upload.admits(files) else { return false }
        attachments = files; phase = .editing
        return true
    }
    func removeAttachment(_ id: String) {
        guard phase.canEdit, !retired else { return }
        attachments.removeAll { $0.id == id }
    }
    var canPost: Bool {
        phase.canEdit && !editTooLong && availability != nil &&
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) &&
            (attachments.isEmpty || availability?.attachment_upload?.admits(attachments) == true)
    }
    func post(in state: AppState) {
        guard canPost, isCurrent(in: state), operation == nil, let availability else { return }
        let input = XenForoDiscussionCreationInput(generation: link.generation, forum: availability.forum,
            url: forumURL, source_name: availability.source_name, title: title, text: text,
            attachments: attachments.isEmpty ? nil : attachments.map(WebsiteOutgoingAttachment.init))
        phase = .posting
        operation = Task { [weak self] in
            guard let self else { return }
            let result: WebsiteDiscussionCreationPhase
            do {
                let response = try await state.withWebsiteReaderSession(admittedUnder: context) { api in
                    try await api.createWebsiteDiscussion(link, input: input)
                }
                switch response {
                case .notSent(let failure): result = .notSent(failure)
                case .confirmed(let thread, let url): result = .confirmed(thread, url: url)
                case .unconfirmed: result = .unconfirmed(reviewed: false)
                }
            } catch {
                // A lost HTTP/authorization/storage completion can follow a
                // successful source publish. It never authorizes a retry.
                result = .unconfirmed(reviewed: false)
            }
            guard !Task.isCancelled, isCurrent(in: state), phase == .posting else { return }
            operation = nil; phase = result
            if case .notSent(.unsupported) = result { self.availability?.attachment_upload = nil; phase = .unavailable }
            if case .confirmed = result { title = ""; text = ""; attachments = [] }
        }
    }
    func reviewed(on page: WebsiteReaderPage, in state: AppState) {
        guard case .unconfirmed = phase, isCurrent(in: state), page.state == .ready, page.kind == .forum,
              page.url == forumURL, page.source_name == link.source_name else { return }
        phase = .unconfirmed(reviewed: true)
    }
    func editAsNewDiscussion() {
        guard phase == .unconfirmed(reviewed: true), !retired else { return }
        phase = .editing
    }
    isolated deinit { operation?.cancel() }
}

struct WebsiteDiscussionCreationView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Bindable var owner: WebsiteDiscussionCreationOwner
    let checkForum: (String) -> Void
    let posted: (XenForoThreadID, String) -> Void
    @State private var attachmentSelection = WebsiteAttachmentSelection()
    @State private var discard = false
    @State private var editAgain = false
    @FocusState private var writing: Bool

    var body: some View {
        Group {
            if owner.isCurrent(in: state) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        PostDestinationFields {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(owner.link.name).accessibilityIdentifier("website-create-community")
                                Text(owner.availability?.title ?? "").font(.subheadline).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("website-create-forum")
                            }
                        } sender: {
                            Text(owner.link.source_name ?? "").accessibilityIdentifier("website-create-identity")
                        }
                        HStack(alignment: .firstTextBaseline) {
                            Text(localized("Title:")).foregroundStyle(.secondary)
                            TextField(localized("Title"), text: Binding(get: { owner.title }, set: { owner.editTitle($0) }))
                                .disabled(!owner.phase.canEdit).accessibilityIdentifier("website-create-title")
                        }.padding(.vertical, 12)
                        Divider()
                        PostTextInput(text: Binding(get: { owner.text }, set: { owner.editText($0) }),
                                      focused: $writing, editable: owner.phase.canEdit,
                                      accessibilityID: "website-create-text", reservesWritingSpace: owner.attachments.isEmpty)
                            .padding(.vertical, 12)
                        WebsiteAttachmentDraftRows(attachments: owner.attachments, selection: attachmentSelection,
                            editable: owner.phase.canEdit, isCurrent: { owner.isCurrent(in: state) && owner.phase.canEdit },
                            remove: owner.removeAttachment)
                        if owner.editTooLong {
                            Text(localized("That change is too long. Your previous text was kept."))
                                .font(.footnote).foregroundStyle(.red).accessibilityIdentifier("website-create-limit")
                        }
                        outcome.padding(.vertical, 12)
                    }.padding(.horizontal).readableColumn()
                }.scrollDismissesKeyboard(.interactively)
            }
        }
        .modifier(WebsiteAttachmentSelectionModifier(selection: attachmentSelection, identity: owner.id,
            isCurrent: { owner.isCurrent(in: state) && owner.phase.canEdit }, receive: { file, original in
                owner.receiveAttachment(file, replacing: original)
            }))
        .modifier(MediaEditingWorkspace())
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(localized("New post")).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(localized("Done")) {
                    writing = false
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }.accessibilityIdentifier("dismiss-keyboard")
            }
            ToolbarItem(placement: .cancellationAction) {
                Button(localized(owner.phase == .posting ? "Close" : "Cancel")) { dismiss() }
                    .accessibilityIdentifier("website-create-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Post")) { writing = false; owner.post(in: state) }
                    .fontWeight(.semibold).keyboardShortcut(.return, modifiers: .command)
                    .disabled(!owner.canPost || !owner.isCurrent(in: state) || attachmentSelection.busy)
                    .accessibilityLabel(localized("Post to {0}, {1}, as {2}", owner.link.name, owner.availability?.title ?? "", owner.link.source_name ?? ""))
                    .accessibilityIdentifier("website-create-post")
            }
            ToolbarItemGroup(placement: .bottomBar) {
                if let upload = owner.availability?.attachment_upload {
                    WebsiteAttachmentMenu(selection: attachmentSelection,
                        enabled: owner.phase.canEdit && owner.attachments.count < upload.maximum_count, symbol: "paperclip")
                    Spacer()
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(localized("Discard post"), role: .destructive) { discard = true }
                } label: { MoreActionsLabel(title: localized("Post options")) }
                .disabled(owner.phase == .posting).accessibilityIdentifier("website-create-options")
            }
        }
        .task { owner.inspect(in: state); publishConfirmed() }
        .onChange(of: owner.phase) { publishConfirmed() }
        .onChange(of: owner.retired) { if owner.retired { dismiss() } }
        .confirmationDialog(localized("Discard this post?"), isPresented: $discard, titleVisibility: .visible) {
            Button(localized("Discard post"), role: .destructive) { owner.retire(); dismiss() }
        } message: { Text(localized("This removes your unsent text here. It cannot remove anything already posted on the website.")) }
        .alert(localized("Post again?"), isPresented: $editAgain) {
            Button(localized("Cancel"), role: .cancel) {}
            Button(localized("Edit post")) { owner.editAsNewDiscussion() }
        } message: { Text(localized("The earlier post may already be on the website. Continue only after checking.")) }
    }
    @ViewBuilder private var outcome: some View {
        switch owner.phase {
        case .inspecting: ProgressView(localized("Checking posting availability…"))
        case .unavailable:
            Text(localized("Posting isn’t available here. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-create-unavailable")
            Button(localized("Try again")) { owner.inspect(in: state) }.accessibilityIdentifier("website-create-retry")
        case .posting:
            ProgressView(localized("Posting…"))
        case .notSent(let failure):
            Text(localized(failure == .source_rejected ? "The website did not accept this post. Your text is still here." :
                failure == .unsupported ? "Posting isn’t supported here. Your text is still here." :
                "The post could not be sent. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-create-not-sent")
        case .unconfirmed(let reviewed):
            Text(localized("Posting couldn’t be confirmed. Your post may already be on the website. Check before posting again."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-create-unconfirmed")
            Button(localized("Check posts")) { checkForum(owner.forumURL); dismiss() }.accessibilityIdentifier("website-create-check")
            if reviewed {
                Button(localized("Edit as a new post")) { editAgain = true }.accessibilityIdentifier("website-create-edit-again")
            }
        default: EmptyView()
        }
    }
    private func publishConfirmed() {
        guard owner.isCurrent(in: state), case .confirmed(let thread, let url) = owner.phase else { return }
        posted(thread, url); dismiss()
    }
}

extension WebsiteReaderOwner {
    func canCreateDiscussion(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        !retired && source == link && context?.permitsPublication(in: state) == true && link.hasSavedWebsiteSession &&
            page.state == .ready && page.kind == .forum && page.source_name == link.source_name &&
            websiteReaderAddress(page.url, baseURL: link.base_url) == page.url &&
            (discussionCreation == nil || discussionCreation?.retired == true || discussionCreation?.forumURL == page.url)
    }
    func beginDiscussionCreation(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        guard canCreateDiscussion(on: page, from: source, in: state), let context else { return false }
        if discussionCreation?.retired == true { discussionCreation = nil }
        if discussionCreation == nil {
            discussionCreation = WebsiteDiscussionCreationOwner(reader: self, context: context, forumURL: page.url)
        }
        return true
    }
}
