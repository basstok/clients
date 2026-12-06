import Foundation
import Observation
import SwiftUI
import UIKit

// A new external
// Conversation is distinct from an existing reply and from a Basstok Chat.
struct XenForoConversationCreationRequest: Encodable, Sendable {
    let generation: String
    let url: String
    let source_name: String
}
struct XenForoConversationCreationAvailability: Decodable, Equatable, Sendable {
    let url: String
    let source_name: String
    let title_limit: Int
    let maximum_recipients: Int
    var attachment_upload: XenForoAttachmentUploadAvailability? = nil
    private enum Keys: String, CodingKey { case url, source_name, title_limit, maximum_recipients, attachment_upload }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        guard Set(raw.allKeys.map(\.stringValue)).subtracting(["attachment_upload"]) == ["url", "source_name", "title_limit", "maximum_recipients"] else {
            throw BasstokTransportError.invalidResponse
        }
        let fields = try decoder.container(keyedBy: Keys.self)
        url = try fields.decode(String.self, forKey: .url)
        source_name = try fields.decode(String.self, forKey: .source_name)
        title_limit = try fields.decode(Int.self, forKey: .title_limit)
        maximum_recipients = try fields.decode(Int.self, forKey: .maximum_recipients)
        attachment_upload = try fields.decodeIfPresent(XenForoAttachmentUploadAvailability.self, forKey: .attachment_upload)
        guard URL(string: url)?.scheme == "https", !source_name.isEmpty, source_name.utf8.count <= 256,
              (1...1024).contains(title_limit), maximum_recipients == 16 else { throw BasstokTransportError.invalidResponse }
    }
}
struct XenForoConversationCreationInput: Encodable, Sendable {
    let generation: String
    let url: String
    let source_name: String
    let recipients: [String]
    let title: String
    let text: String
    var attachments: [WebsiteOutgoingAttachment]? = nil
    let consent_version = "website-server-conversation-creation-1"
}
enum WebsiteConversationCreationStatus: Decodable, Equatable, Sendable {
    case notSent(XenForoReplyFailure)
    case confirmed(XenForoConversationID, url: String)
    case unconfirmed
    private enum Keys: String, CodingKey { case state, failure, conversation, url }
    init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: WebsiteReplyKey.self)
        let keys = Set(raw.allKeys.map(\.stringValue))
        let fields = try decoder.container(keyedBy: Keys.self)
        switch try fields.decode(String.self, forKey: .state) {
        case "not_sent" where keys == ["state", "failure"]:
            self = .notSent(try fields.decode(XenForoReplyFailure.self, forKey: .failure))
        case "unconfirmed" where keys == ["state"]: self = .unconfirmed
        case "confirmed" where keys == ["state", "conversation", "url"]:
            let child = try fields.nestedContainer(keyedBy: WebsiteReplyKey.self, forKey: .conversation)
            guard Set(child.allKeys.map(\.stringValue)) == ["value"], let key = WebsiteReplyKey(stringValue: "value") else {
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
enum WebsiteConversationCreationPhase: Equatable {
    case editing, sending, notSent(XenForoReplyFailure), unconfirmed(reviewed: Bool), unavailable
    case confirmed(XenForoConversationID, url: String)
    var canEdit: Bool { switch self { case .editing, .notSent: true; default: false } }
}

@MainActor @Observable
final class WebsiteConversationCreationOwner {
    let id = UUID()
    private weak var reader: WebsiteReaderOwner?
    let link: LinkedWebsite
    let context: WebsiteReaderContext
    let indexURL: String
    private(set) var availability: XenForoConversationCreationAvailability
    private(set) var to = ""
    private(set) var title = ""
    private(set) var text = ""
    private(set) var attachments: [UploadAttachment] = []
    private(set) var editTooLong = false
    private(set) var phase: WebsiteConversationCreationPhase = .editing
    private(set) var retired = false
    private var operation: Task<Void, Never>?

    init(reader: WebsiteReaderOwner, context: WebsiteReaderContext, availability: XenForoConversationCreationAvailability) {
        self.reader = reader; link = reader.link; self.context = context
        self.availability = availability; indexURL = availability.url
    }
    func isCurrent(in state: AppState) -> Bool {
        !retired && reader?.retired == false && reader?.context == context && reader?.link == link &&
            context.permitsPublication(in: state) && link.hasSavedWebsiteSession
    }
    func retire() {
        retired = true; operation?.cancel(); operation = nil
        to = ""; title = ""; text = ""; attachments = []; phase = .unavailable
    }
    func refresh(_ value: XenForoConversationCreationAvailability) {
        guard !retired, value.url == indexURL, value.source_name == link.source_name else { return }
        availability = value
        if phase == .unavailable { phase = .editing }
    }
    func editTo(_ value: String) {
        guard phase.canEdit, !retired else { return }
        guard value.utf8.count <= 8192, !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            editTooLong = true; return
        }
        to = value; editTooLong = false; phase = .editing
    }
    func editTitle(_ value: String) {
        guard phase.canEdit, !retired else { return }
        guard value.utf8.count <= 1024, value.utf16.count <= availability.title_limit,
              !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { editTooLong = true; return }
        title = value; editTooLong = false; phase = .editing
    }
    func editText(_ value: String) {
        guard phase.canEdit, !retired else { return }
        guard value.utf8.count <= 16384 else { editTooLong = true; return }
        text = value; editTooLong = false; phase = .editing
    }
    func receiveAttachment(_ attachment: UploadAttachment, replacing original: UploadAttachment? = nil) -> Bool {
        guard phase.canEdit, !retired, let upload = availability.attachment_upload else { return false }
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
    var recipients: [String] { to.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } }
    var canSend: Bool {
        let names = recipients
        return phase.canEdit && !editTooLong && !names.isEmpty && names.count <= availability.maximum_recipients &&
            Set(names).count == names.count && names.allSatisfy { !$0.isEmpty && $0.utf8.count <= 256 } &&
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty) &&
            (attachments.isEmpty || availability.attachment_upload?.admits(attachments) == true)
    }
    func send(in state: AppState) {
        guard canSend, isCurrent(in: state), operation == nil else { return }
        let input = XenForoConversationCreationInput(generation: link.generation, url: indexURL,
            source_name: availability.source_name, recipients: recipients, title: title, text: text,
            attachments: attachments.isEmpty ? nil : attachments.map(WebsiteOutgoingAttachment.init))
        phase = .sending
        operation = Task { [weak self] in
            guard let self else { return }
            let result: WebsiteConversationCreationPhase
            do {
                let response = try await state.withWebsiteReaderSession(admittedUnder: context) { api in
                    try await api.createWebsiteConversation(link, input: input)
                }
                switch response {
                case .notSent(let failure):
                    result = failure == .unsupported ? .unavailable : .notSent(failure)
                case .confirmed(let conversation, let url): result = .confirmed(conversation, url: url)
                case .unconfirmed: result = .unconfirmed(reviewed: false)
                }
            } catch { result = .unconfirmed(reviewed: false) }
            guard !Task.isCancelled, isCurrent(in: state), phase == .sending else { return }
            operation = nil; phase = result
            if result == .unavailable { availability.attachment_upload = nil }
            if case .confirmed = result { to = ""; title = ""; text = ""; attachments = [] }
        }
    }
    func reviewed(on page: WebsiteReaderPage, in state: AppState) {
        guard case .unconfirmed = phase, isCurrent(in: state), page.state == .ready, page.kind == .conversationIndex,
              page.url == indexURL, page.source_name == link.source_name else { return }
        phase = .unconfirmed(reviewed: true)
    }
    func editAsNewMessage() {
        guard phase == .unconfirmed(reviewed: true), !retired else { return }
        phase = .editing
    }
    isolated deinit { operation?.cancel() }
}

struct WebsiteConversationCreationView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Bindable var owner: WebsiteConversationCreationOwner
    let checkIndex: (String) -> Void
    let sent: (XenForoConversationID, String) -> Void
    @State private var attachmentSelection = WebsiteAttachmentSelection()
    @State private var editAgain = false
    @FocusState private var writing: Bool

    var body: some View {
        ScrollView {
            if owner.isCurrent(in: state) {
                VStack(alignment: .leading, spacing: 0) {
                    PostDestinationFields {
                        TextField(localized("Username"), text: Binding(get: { owner.to }, set: owner.editTo))
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .disabled(!owner.phase.canEdit).accessibilityIdentifier("website-new-message-to")
                    } sender: {
                        Text("\(owner.link.source_name ?? "") · \(owner.link.name)")
                            .accessibilityIdentifier("website-new-message-from")
                    }
                    HStack(alignment: .firstTextBaseline) {
                        Text(localized("Subject:")).foregroundStyle(.secondary)
                        TextField(localized("Subject"), text: Binding(get: { owner.title }, set: owner.editTitle))
                            .disabled(!owner.phase.canEdit).accessibilityIdentifier("website-new-message-subject")
                    }.padding(.vertical, 12)
                    Divider()
                    PostTextInput(text: Binding(get: { owner.text }, set: owner.editText), focused: $writing,
                        editable: owner.phase.canEdit, accessibilityID: "website-new-message-text", reservesWritingSpace: owner.attachments.isEmpty)
                        .padding(.vertical, 12)
                    WebsiteAttachmentDraftRows(attachments: owner.attachments, selection: attachmentSelection,
                        editable: owner.phase.canEdit, isCurrent: { owner.isCurrent(in: state) && owner.phase.canEdit },
                        remove: owner.removeAttachment)
                    if owner.editTooLong {
                        Text(localized("That change is too long. Your previous text was kept.")).font(.footnote).foregroundStyle(.red)
                    }
                    outcome.padding(.vertical, 12)
                }.padding(.horizontal).readableColumn()
            }
        }
        .modifier(WebsiteAttachmentSelectionModifier(selection: attachmentSelection, identity: owner.id,
            isCurrent: { owner.isCurrent(in: state) && owner.phase.canEdit }, receive: { file, original in
                owner.receiveAttachment(file, replacing: original)
            }))
        .modifier(MediaEditingWorkspace())
        .scrollDismissesKeyboard(.interactively)
        .toolbar(.hidden, for: .tabBar)
        .navigationTitle(localized("New Message")).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(localized("Done")) {
                    writing = false
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }.accessibilityIdentifier("dismiss-keyboard")
            }
            ToolbarItemGroup(placement: .bottomBar) {
                if let upload = owner.availability.attachment_upload {
                    WebsiteAttachmentMenu(selection: attachmentSelection,
                        enabled: owner.phase.canEdit && owner.attachments.count < upload.maximum_count, symbol: "paperclip")
                    Spacer()
                }
            }
            ToolbarItem(placement: .cancellationAction) {
                Button(localized(owner.phase == .sending ? "Close" : "Cancel")) { dismiss() }
                    .accessibilityIdentifier("website-new-message-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Send")) { writing = false; owner.send(in: state) }
                    .fontWeight(.semibold).keyboardShortcut(.return, modifiers: .command)
                    .disabled(!owner.canSend || !owner.isCurrent(in: state) || attachmentSelection.busy)
                    .accessibilityLabel(localized("Send to {0} on {1} as {2}", owner.to, owner.link.name, owner.link.source_name ?? ""))
                    .accessibilityIdentifier("website-new-message-send")
            }
        }
        .onChange(of: owner.phase) { publishConfirmed() }
        .onChange(of: owner.retired) { if owner.retired { dismiss() } }
        .task { publishConfirmed() }
        .alert(localized("Send a new message?"), isPresented: $editAgain) {
            Button(localized("Cancel"), role: .cancel) {}
            Button(localized("Edit message")) { owner.editAsNewMessage() }
        } message: { Text(localized("The earlier message may already be sent. Continue only after checking.")) }
    }
    @ViewBuilder private var outcome: some View {
        switch owner.phase {
        case .sending: ProgressView(localized("Sending…"))
        case .unavailable:
            Text(localized("New messages aren’t available here. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-new-message-unavailable")
        case .notSent(let failure):
            Text(localized(failure == .source_rejected ? "The website did not accept this message. Check the recipients and message." :
                "The message could not be sent. Your text is still here."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-new-message-not-sent")
        case .unconfirmed(let reviewed):
            Text(localized("Sending couldn’t be confirmed. Your message may already be on the website. Check before sending again."))
                .foregroundStyle(.secondary).accessibilityIdentifier("website-new-message-unconfirmed")
            Button(localized("Check messages")) { checkIndex(owner.indexURL); dismiss() }
                .accessibilityIdentifier("website-new-message-check")
            if reviewed {
                Button(localized("Edit as a new message")) { editAgain = true }.accessibilityIdentifier("website-new-message-edit-again")
            }
        default: EmptyView()
        }
    }
    private func publishConfirmed() {
        guard owner.isCurrent(in: state), case .confirmed(let conversation, let url) = owner.phase else { return }
        sent(conversation, url); dismiss()
    }
}

extension WebsiteReaderOwner {
    func canCreateConversation(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        !retired && source == link && context?.permitsPublication(in: state) == true && link.hasSavedWebsiteSession &&
            page.state == .ready && page.kind == .conversationIndex && page.source_name == link.source_name &&
            availableConversationCreation?.url == page.url && availableConversationCreation?.source_name == link.source_name &&
            (conversationCreation == nil || conversationCreation?.retired == true || conversationCreation?.indexURL == page.url)
    }
    func beginConversationCreation(on page: WebsiteReaderPage, from source: LinkedWebsite, in state: AppState) -> Bool {
        guard canCreateConversation(on: page, from: source, in: state), let context, let availableConversationCreation else { return false }
        if conversationCreation?.retired == true { conversationCreation = nil }
        if conversationCreation == nil {
            conversationCreation = WebsiteConversationCreationOwner(reader: self, context: context, availability: availableConversationCreation)
        } else { conversationCreation?.refresh(availableConversationCreation) }
        return true
    }
}
