import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct MailboxComposeEntry: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    var recipient = ""
    var initialDraft: MailboxEmailDraft? = nil
    @State private var mailbox: Mailbox?
    @State private var accessRevision: UInt64?
    @State private var scope: PersonalPresentation.Scope?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Group {
                if let target = knownMailbox {
                    MailboxEmailComposer(mailbox: target, recipient: recipient, initialDraft: initialDraft)
                } else { draftPresentation }
            }
            .task(id: state.personalPresentationScope) { await load() }
            .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { mailbox = nil; scope = nil; dismiss() }
            .toolbar {
                if knownMailbox == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Close"), systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                    }
                }
            }
        }
    }
    private var draftPresentation: some View {
        List {
            Section {
                if failed {
                    Text(localized("Email unavailable")).foregroundStyle(.secondary)
                    Button(localized("Try again")) { Task { await load() } }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(localized("To:")).foregroundStyle(.secondary)
                    Text(verbatim: initialDraft?.recipient ?? recipient).frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(localized("Cc/Bcc, From:")).foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(localized("Subject:")).foregroundStyle(.secondary)
                    Text(verbatim: initialDraft?.subject ?? "").frame(maxWidth: .infinity, alignment: .leading)
                }
                Text(verbatim: initialDraft?.body ?? "")
                    .frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
            }
        }
        .listStyle(.plain)
        .navigationTitle(Text(verbatim: initialDraft?.subject.nilIfEmpty ?? localized("New Email")))
        .navigationBarTitleDisplayMode(.large)
    }
    private var knownMailbox: Mailbox? {
        guard state.isAuthenticated, !state.accountPresentationUnavailable else { return nil }
        let value = scope == state.personalPresentationScope && accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision ? mailbox : nil
        let known = value ?? state.personalPresentation.mailbox.mailboxAccounts(scope: state.personalPresentationScope)?.mailbox ?? state.personalPresentation.mailbox.cachedInbox?.mailbox
        return known?.owner == state.currentMemberIdentity ? known : nil
    }
    private func load() async {
        let scope = state.personalPresentationScope
        let revision = state.personalPresentation.mailbox.mailboxAccessRevision
        if let known = knownMailbox { mailbox = known; self.scope = scope; accessRevision = revision }
        else { mailbox = nil }
        failed = false
        do {
            let value = try await state.personalPresentation.mailbox.loadMailbox()
            guard scope == state.personalPresentationScope, revision == state.personalPresentation.mailbox.mailboxAccessRevision,
                  !Task.isCancelled else { return }
            mailbox = value; self.scope = scope; accessRevision = revision
        } catch { if scope == state.personalPresentationScope, !Task.isCancelled { failed = true } }
    }
}

struct MailboxScheduledSendsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        List {
            if let schedules = visibleSchedules {
                ForEach(schedules) { schedule in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: schedule.requests.first?.request.mailboxEmail?.subject ?? "").font(.headline)
                        Text(verbatim: schedule.requests.first?.request.mailboxEmail?.recipientSummary ?? "").font(.subheadline).foregroundStyle(.secondary)
                        if schedule.pausedAt != nil { Text(localized("Paused")).font(.footnote) }
                        else if let date = schedule.sendAt { Text(date, format: .dateTime.weekday().month().day().hour().minute()).font(.footnote) }
                        Button(localized("Cancel send"), role: .destructive) { cancel(schedule) }
                            .disabled(busy).accessibilityIdentifier("email-schedule-cancel-" + schedule.id)
                    }
                }
            }
            if failed { Button(localized("Try again")) { Task { await load() } } }
        }
        .listStyle(.plain)
        .navigationTitle(localized("Send Later"))
        .task(id: state.personalPresentationScope) { await load() }
        .refreshable { await load() }
        .onChange(of: state.personalPresentationScope) { dismiss() }
    }
    private var visibleSchedules: [ScheduledBatch]? {
        state.personalPresentation.mailbox.scheduledMailboxEmails()?
            .filter { $0.completedAt == nil && $0.cancelledAt == nil }
            .sorted { ($0.sendAt ?? .distantPast) < ($1.sendAt ?? .distantPast) }
    }
    private func load() async {
        let scope = state.personalPresentationScope
        busy = true; failed = false
        defer { busy = false }
        do { try await state.personalPresentation.mailbox.loadScheduledMailboxEmails() }
        catch { if scope == state.personalPresentationScope, !Task.isCancelled { failed = true } }
    }
    private func cancel(_ scheduled: ScheduledBatch) {
        let scope = state.personalPresentationScope
        busy = true
        Task {
            defer { busy = false }
            do {
                guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                try await state.personalPresentation.mailbox.cancelScheduledMailboxEmail(scheduled.id)
            } catch { if scope == state.personalPresentationScope { failed = true } }
        }
    }
}

struct PendingMailboxReadingView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let email: PendingMailboxEmail
    var closeReader: (() -> Void)? = nil
    let restore: (PendingMailboxEmail) -> Void

    private var pending: PendingMailboxEmail? {
        state.personalPresentation.mailbox.pendingMailboxEmails.first { $0.id == email.id }
    }


    var body: some View {
        ScrollView {
            let current = pending ?? email
            if case let .sent(message) = current.status {
                MailboxEmailRow(message: message.email, mailbox: email.mailbox, isLatest: true,
                    subjectHeading: MailboxEmailDisplay(email: message.email).heading, replyAll: message.replyAll)
            } else {
                let display = MailboxEmailDisplay(pending: current)
                MailboxEmailContent(display: display, ownerAccountID: email.mailbox.owner.accountID,
                    isLatest: true, subjectHeading: display.heading) {
                    EmptyView()
                } notice: {
                    if current.status == .rejected {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(localized("Email was not sent")).foregroundStyle(.secondary)
                            Button(localized("Edit email")) { Task { await undo() } }
                        }.padding(.horizontal, 16).accessibilityIdentifier("email-send-result")
                    } else if current.status == .needsCheck {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(localized("Sending not confirmed")).foregroundStyle(.secondary)
                            if current.canCheckResult {
                                Button(localized("Check send result")) { state.personalPresentation.mailbox.checkPendingMailboxEmail(email.id) }
                            }
                        }.padding(.horizontal, 16).accessibilityIdentifier("email-send-result")
                    }
                } attachments: {
                    ForEach(current.input.assetIDs, id: \.self) { AttachmentLabel(reference: CanonicalReference(id: $0)) }
                    ForEach(current.attachments) { AttachmentDraftPreview(attachment: $0) }
                }
            }
        }
        .background(.background)
        .environment(\.assetOwnerAccountID, email.mailbox.owner.accountID)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let pending, pending.status == .waiting, pending.undoUntil > Date() {
                    Button(localized("Undo Send")) { Task { await undo() } }
                        .accessibilityIdentifier("email-undo-send")
                }
            }
        }
        .onChange(of: state.sessionAuthorizationContextID) { close() }
        .onChange(of: state.personalPresentationScope) { close() }
        .onChange(of: state.personalPresentation.mailbox.pendingMailboxEmails.map(\.id)) { if pending == nil { close() } }
    }

    private func close() {
        if let closeReader { closeReader() } else { dismiss() }
    }

    private func undo() async {
        guard let restored = await state.personalPresentation.mailbox.undoMailboxEmail(email.id) else { return }
        close()
        restore(restored)
    }
}



struct MailboxEmailComposer: View {
    @Environment(AppState.self) private var state
    let mailbox: Mailbox
    var reply: Email? = nil
    var recipient = ""
    var initialDraft: MailboxEmailDraft? = nil
    var initialConnectionID = ""
    var replyAll: MailboxReplyTargets? = nil
    var existingDraft: Email? = nil

    var body: some View {
        MailboxEmailComposerWorkspace(state: state, mailbox: mailbox, reply: reply, recipient: recipient,
            initialDraft: initialDraft, initialConnectionID: initialConnectionID, replyAll: replyAll, existingDraft: existingDraft)
    }
    static func senderAllowsSendAction(mailbox: Mailbox, currentOwner: MemberIdentity?, savedEmail: Email?,
                                      selectedConnectionID: String, sending: EmailSending?, submitted: MailboxSendInput?,
                                      requiresExplicitSelection: Bool = false) -> Bool {
        MailboxEmailComposerWorkspace.senderAllowsSendAction(mailbox: mailbox, currentOwner: currentOwner,
            savedEmail: savedEmail, selectedConnectionID: selectedConnectionID, sending: sending, submitted: submitted,
            requiresExplicitSelection: requiresExplicitSelection)
    }
}

private struct MailboxEmailComposerWorkspace: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let mailbox: Mailbox
    var reply: Email? = nil
    var recipient = ""
    var initialDraft: MailboxEmailDraft? = nil
    var initialConnectionID = ""
    var replyAll: MailboxReplyTargets? = nil
    var existingDraft: Email? = nil
    @State private var sendResultPending = false
    @State private var checkedEmail: EmailLocator?
    @State private var draft = MailboxEmailDraft()
    @State private var sending: EmailSending?
    @State private var sendingCurrent = false
    @State private var readingSending = false
    @State private var senderSelection = MailboxSenderSelection()
    @State private var busy = false
    @State private var failure: String?
    @State private var operation: Task<Void, Never>?
    @State private var context: UUID?
    @State private var scope: PersonalPresentation.Scope?
    @State private var accessRevision: UInt64?
    @State private var connectsEmail = false
    @State private var needsSendingSetup = false
    @State private var discardsDraft = false
    @State private var initialized = false
    @State private var picksAttachment = false
    @State private var scanning = false
    @State private var photoEditing = MediaLibraryEditing()
    @State private var capture: AttachmentCapture?
    @State private var composerActive = true
    @State private var recipientWasReviewed = false
    @State private var showsSendLater = false
    @State private var scheduledSendAt: Date?
    private enum AddressField { case to, cc, bcc, replyTo }
    @State private var focusedAddress: AddressField?
    @State private var bodyIsFocused = false
    @State private var showsCopyFields = false
    @State private var showsReplyTo = false
    @State private var showsReplyDetails = false
    @State private var showsOriginalEmail = false
    @State private var linkEditing: RichEmailLinkEdit?
    @State private var editorFailure: String?
    @State private var savedEmail: Email?
    @State private var draftCreationID = UUID().uuidString.lowercased()
    @State private var savedInput: MailboxDraftInput?
    @State private var pendingSave: MailboxDraftInput?
    @State private var pendingAttachments: [UploadAttachment] = []
    @State private var pendingAssetCount = 0
    @State private var draftSaveFailed = false
    @State private var reloadsDraft = false
    @State private var draftLoaded = true
    @State private var savingDraft = false
    @State private var autosave: Task<Void, Never>?

    init(state: AppState, mailbox: Mailbox, reply: Email?, recipient: String, initialDraft: MailboxEmailDraft?,
         initialConnectionID: String, replyAll: MailboxReplyTargets?, existingDraft: Email?) {
        self.mailbox = mailbox; self.reply = reply; self.recipient = recipient; self.initialDraft = initialDraft
        self.initialConnectionID = initialConnectionID; self.replyAll = replyAll; self.existingDraft = existingDraft
        let scope = state.personalPresentationScope
        let known = state.personalPresentation.mailbox.mailboxAccounts(scope: scope).flatMap { $0.mailbox.locator == mailbox.locator ? $0.sending : nil }
        var draft = initialDraft ?? MailboxEmailDraft()
        var selection = MailboxSenderSelection()
        if let saved = existingDraft?.savedDraft, let email = existingDraft {
            draft = .init(recipient: saved.recipient, subject: email.subject, body: email.body, replyTo: saved.replyTo,
                forwardedAssets: email.assets, cc: saved.cc, bcc: saved.bcc, replyToAddresses: saved.replyToAddresses)
            selection.restore(saved.connectionID)
        } else {
            if let submitted = initialDraft?.submitted { selection.restore(submitted.connectionID) }
            else if !initialConnectionID.isEmpty { selection.restore(initialConnectionID) }
            if initialDraft == nil {
                if let reply { draft.reply(to: reply, all: replyAll) }
                else { draft.recipient = recipient }
            }
            if let known { selection.resolve(from: known, reply: reply) }
        }
        _draft = State(initialValue: draft)
        _senderSelection = State(initialValue: selection)
        _sending = State(initialValue: known)
        _savedEmail = State(initialValue: existingDraft)
        _draftCreationID = State(initialValue: existingDraft?.savedDraft?.creationID ?? UUID().uuidString.lowercased())
        _draftLoaded = State(initialValue: existingDraft == nil && initialDraft?.savedReference == nil)
        _showsReplyTo = State(initialValue: !draft.replyToAddresses.isEmpty)
        _showsCopyFields = State(initialValue: !draft.cc.isEmpty || !draft.bcc.isEmpty || !draft.replyToAddresses.isEmpty)
        _showsReplyDetails = State(initialValue: reply != nil && draft.recipient.isEmpty)
        _context = State(initialValue: state.sessionAuthorizationContextID)
        _scope = State(initialValue: scope)
        _accessRevision = State(initialValue: state.personalPresentation.mailbox.mailboxAccessRevision)
    }


    var body: some View {
        Group {
            if showsSendLater {
                MailboxSendLaterForm(canSchedule: !sendDisabled, cancel: { showsSendLater = false }) { date in
                    showsSendLater = false
                    schedule(at: date)
                }
            } else if reloadsDraft {
                reloadReview
            } else {
                draftForm
                    .opacity(linkEditing == nil ? 1 : 0)
                    .allowsHitTesting(linkEditing == nil)
                    .accessibilityHidden(linkEditing != nil)
                    .overlay {
                        if let linkEditing {
                            RichEmailLinkEditor(request: linkEditing) { self.linkEditing = nil }
                                .id(linkEditing.id)
                        }
                    }
            }
        }
        .navigationTitle(Text(verbatim: workspaceTitle))
        .navigationBarTitleDisplayMode(showsSendLater || reloadsDraft || linkEditing != nil ? .inline : .large)
        .navigationBarBackButtonHidden()
        .toolbar {
            if reloadsDraft {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Keep writing")) {
                        reloadsDraft = false; queueDraftSave()
                    }.disabled(busy || savingDraft).accessibilityIdentifier("email-draft-keep-writing")
                }
            } else if !showsSendLater && linkEditing == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        autosave?.cancel()
                        if !draftIsFrozen && draft.hasText && draftLoaded { discardsDraft = true }
                        else { dismiss() }
                    } label: {
                        if draftIsFrozen { Text(localized("Done")) }
                        else { Image(systemName: "xmark") }
                    }
                    .accessibilityLabel(localized(draftIsFrozen ? "Done" : "Close"))
                    .tint(.primary)
                    .disabled(busy || savingDraft)
                        .accessibilityIdentifier("email-compose-close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { send() } label: {
                        if draft.submitted == nil { Image(systemName: "arrow.up") }
                        else { Text(localized("Retry send")) }
                    }
                    .buttonStyle(.borderedProminent).buttonBorderShape(draft.submitted == nil ? .circle : .capsule)
                    .accessibilityLabel(localized(draft.submitted == nil ? "Send email" : "Retry send"))
                    .accessibilityIdentifier("email-compose-send")
                    .disabled(sendDisabled)
                    .contextMenu {
                        if !sendDisabled && draft.submitted == nil {
                            ForEach(EmailSendLaterTime.suggestions(after: Date()), id: \.self) { date in
                                Button(date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().hour().minute())) {
                                    schedule(at: date)
                                }
                            }
                            Button(localized("Send Later…")) { showsSendLater = true }
                                .accessibilityIdentifier("email-send-later-custom")
                        }
                    }
                }
            }
        }
        .confirmationDialog("", isPresented: $discardsDraft, titleVisibility: .hidden) {
            Button(localized("Delete Draft"), role: .destructive) { discardDraft() }
                .disabled(busy || savingDraft || !current || draftIsFrozen)
                .accessibilityIdentifier("email-draft-discard")
            Button(localized("Save Draft")) { saveAndCloseDraft() }
                .disabled(busy || savingDraft || !current || draftIsFrozen)
                .accessibilityIdentifier("email-draft-save-and-close")
            Button(localized("Cancel"), role: .cancel) { queueDraftSave() }
                .accessibilityIdentifier("email-draft-keep-writing")
        }
        .onChange(of: discardsDraft) { _, presented in
            if !presented { queueDraftSave() }
        }
        .interactiveDismissDisabled((!draftIsFrozen && draft.hasText) || busy || savingDraft)
        .navigationDestination(isPresented: $connectsEmail) { MailboxImportView(embedded: true) }
        .navigationDestination(item: $checkedEmail) { MailboxThreadView(destination: $0, exact: true) }
        .sheet(item: $capture) { kind in
            AttachmentCaptureSheet(kind: kind, scope: .mailbox(mailbox.locator)) { attachment in
                guard current, draft.attachments.count + draft.forwardedAssets.count < 4 else {
                    Task { await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)) }
                    return
                }
                draft.attachments.append(attachment)
            }
        }
        .sheet(isPresented: $scanning) {
            DocumentScanView(isCurrent: { scanning && current && !state.accountPresentationUnavailable && draft.submitted == nil }) { result in
                scanning = false
                switch result {
                case .success(let file):
                    guard let file else { return }
                    let fence = state.presentationPublicationFence()
                    Task {
                        defer { file.discard() }
                        guard current, let attachment = await state.prepareFileAttachment(file.url, scope: .mailbox(mailbox.locator)) else { return }
                        guard current, draft.submitted == nil, draft.attachments.count + draft.forwardedAssets.count < 4,
                              state.canStageAttachment(in: .mailbox(mailbox.locator), admittedUnder: fence) else {
                            await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)); return
                        }
                        draft.attachments.append(attachment)
                    }
                case .failure(let error): failure = error.localizedDescription
                }
            }
        }
        .modifier(AttachmentMediaEditor(editor: photoEditing, scope: .mailbox(mailbox.locator)) { attachment, original in
            receiveMediaAttachment(attachment, replacing: original)
        })
        .fileImporter(isPresented: $picksAttachment, allowedContentTypes: [.item]) { result in
            guard case let .success(url) = result, draft.attachments.count + draft.forwardedAssets.count < 4 else { return }
            if photoEditing.selectFile(url, state: state) { return }
            Task {
                guard let attachment = await state.prepareFileAttachment(url, scope: .mailbox(mailbox.locator)) else { return }
                guard current, draft.attachments.count + draft.forwardedAssets.count < 4 else {
                    await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator))
                    return
                }
                draft.attachments.append(attachment)
            }
        }
        .onAppear { composerActive = true; queueDraftSave() }
        .task {
            context = state.sessionAuthorizationContextID
            scope = state.personalPresentationScope
            accessRevision = state.personalPresentation.mailbox.mailboxAccessRevision
            if !initialized {
                initialized = true
                if let email = existingDraft {
                    savedEmail = email; draftCreationID = email.savedDraft?.creationID ?? draftCreationID; draftLoaded = false
                    do {
                        let restored = try await state.personalPresentation.mailbox.reloadMailboxDraft(mailbox: mailbox, email: .init(emailID: email.id, sequence: email.sequence))
                        guard current else { return }; restoreDraft(restored)
                    } catch { failure = localized("Couldn’t reload this draft. Your edits have not been saved."); draftSaveFailed = true }
                }
                else if let source = initialDraft?.savedReference {
                    draftLoaded = false
                    do {
                        let value = try await state.personalPresentation.mailbox.mailboxEmail(.init(mailbox: mailbox.locator, emailID: source.emailID, sequence: source.sequence), mailbox: mailbox)
                        guard current else { return }
                        restoreDraft(value.email)
                    } catch { failure = localized("Couldn’t reload this draft. Your edits have not been saved."); draftSaveFailed = true }
                }
            }
            load()
        }
        .onChange(of: state.sessionAuthorizationContextID) { clear() }
        .onChange(of: state.personalPresentationScope) { clear() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clear() }
        .onChange(of: state.managedEmailRevision) { if current && !busy { load() } }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { scanning = false } }
        .onChange(of: focusedAddress) { previous, current in
            if current != nil { bodyIsFocused = false }
            if previous != nil, previous != current { recipientWasReviewed = true }
        }
        .onChange(of: bodyIsFocused) { _, focused in
            if focused { focusedAddress = nil }
        }
        .onChange(of: draft.body) { editorFailure = nil }
        .onChange(of: draftInput) { queueDraftSave() }
        .onChange(of: draft.attachments.map(\.id)) { queueDraftSave() }
        .onChange(of: mediaEditingActive) { _, active in
            if active, !savingDraft { autosave?.cancel() }
            else if !active { queueDraftSave() }
        }
        .onDisappear {
            composerActive = false; bodyIsFocused = false
            operation?.cancel()
            autosave?.cancel()
        }
        .modifier(MediaEditingWorkspace())
    }

    private var workspaceTitle: String {
        if linkEditing != nil { return localized("Link") }
        if showsSendLater { return localized("Send Later") }
        if reloadsDraft { return localized("Reload Draft?") }
        if !draft.subject.isEmpty { return draft.subject }
        return localized(reply != nil || draft.replyTo != nil ? "Reply" : "New Email")
    }

    private var draftForm: some View {
        List {
            Section {
                if let failure { Text(failure).foregroundStyle(.red).accessibilityIdentifier("email-compose-status") }
                if let editorFailure { Text(editorFailure).foregroundStyle(.secondary).accessibilityIdentifier("email-editor-error") }
                if sending?.canManage == false { Text(localized("Email sending is unavailable.")) }
                if reply != nil {
                    DisclosureGroup(isExpanded: $showsReplyDetails) {
                        addressingFields
                    } label: {
                        if showsReplyDetails {
                            Text(localized("Details")).foregroundStyle(.secondary)
                                .accessibilityIdentifier("email-reply-details")
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(localized("To"))
                                    Text(verbatim: draft.recipient)
                                        .lineLimit(1).minimumScaleFactor(0.75)
                                        .accessibilityIdentifier("email-reply-recipient")
                                }
                                if !draft.cc.isEmpty { Text(verbatim: localized("Cc: {0}", draft.cc)).lineLimit(1) }
                                if !draft.bcc.isEmpty { Text(verbatim: localized("Bcc: {0}", draft.bcc)).lineLimit(1) }
                                Text(verbatim: draft.subject).lineLimit(1)
                            }
                            .font(.subheadline).foregroundStyle(.secondary)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("email-reply-details")
                        }
                    }
                    .listRowBackground(Color.clear)
                    if !showsReplyDetails { collapsedSenderField }
                } else {
                    addressingFields
                }
                let fence = state.presentationPublicationFence()
                let creationID = draftCreationID
                RichEmailEditor(text: $draft.body, focus: $bodyIsFocused, attachmentMenu: nativeAttachmentMenu,
                    attachmentEnabled: canAddAttachment, isCurrent: {
                    current && draftLoaded && !draftIsFrozen && draft.submitted == nil &&
                        draftCreationID == creationID && state.canPublishPresentation(fence)
                }, onEditLink: { linkEditing = $0 }, onFailure: { editorFailure = $0 })
                    .frame(minHeight: 180)
                    .listRowSeparator(.visible, edges: .top)
                    .listRowSeparator(.hidden, edges: .bottom)
                ForEach(draft.forwardedAssets, id: \.id) { asset in
                    HStack {
                        VStack(alignment: .leading, spacing: 8) {
                            AttachmentLabel(reference: asset)
                            if let metadata = state.assetMetadata(asset.id),
                               metadata.mediaType.hasPrefix("image/") || metadata.mediaType.hasPrefix("video/") {
                                Button(localized("Edit"), systemImage: "pencil") { editMedia(.asset(metadata)) }
                                    .buttonStyle(.borderless)
                                    .disabled(savingDraft || pendingSave != nil)
                                    .accessibilityIdentifier("attachment-edit")
                            }
                        }
                        Spacer()
                        Button(localized("Remove attachment"), systemImage: "xmark.circle") {
                            draft.forwardedAssets.removeAll { $0.id == asset.id }
                        }.labelStyle(.iconOnly)
                    }
                }
                ForEach(draft.attachments) { attachment in
                    HStack {
                        AttachmentDraftPreview(attachment: attachment) { editMedia(.attachment(attachment)) }
                            .disabled(savingDraft || pendingSave != nil)
                        Spacer()
                        Button(localized("Remove attachment"), systemImage: "xmark.circle") {
                            draft.attachments.removeAll { $0.id == attachment.id }
                            Task { await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)) }
                        }.labelStyle(.iconOnly)
                    }
                }
                if draft.attachments.count + draft.forwardedAssets.count > 4 {
                    Text(localized("Keep up to four attachments.")).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .disabled(busy || !draftLoaded || draftIsFrozen || draft.submitted != nil)
            if let reply {
                Section {
                    DisclosureGroup(isExpanded: $showsOriginalEmail) {
                        Text(memberMarkdown(reply.body, baseURL: state.connection?.baseURL))
                            .font(.body).foregroundStyle(.primary).textSelection(.enabled)
                            .accessibilityIdentifier("email-compose-original-body")
                    } label: {
                        Text(localized("Original email")).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("email-compose-original")
                    }
                    .listRowBackground(Color.clear)
                }
            }
            Section {
                if draftSaveFailed {
                    Button(localized("Try saving draft")) { Task { _ = await saveDraft() } }.disabled(savingDraft || busy)
                    if savedEmail != nil || initialDraft?.savedReference != nil { Button(localized("Reload saved draft")) { reloadsDraft = true }.disabled(savingDraft || busy) }
                }
                if draftIsFrozen {
                    if sendResultPending {
                        Text(localized("No confirmed send result is recorded yet. Checking does not send email."))
                            .foregroundStyle(.secondary).accessibilityIdentifier("email-draft-send-still-pending")
                    } else {
                        Text(localized("This email is waiting to send or its result hasn’t been confirmed. Cancel any scheduled send before returning to Drafts."))
                    }
                    Button(localized("Check send result")) { checkDraftResult() }.disabled(busy)
                        .accessibilityIdentifier("email-draft-check-result")
                    Button(localized("Return to Drafts if not sent")) { recoverDraft() }.disabled(busy)
                }
                if failure != nil || needsSendingSetup || draft.submitted != nil {
                    Button(localized("Refresh sending status")) { load(retrySetup: true) }.disabled(busy)
                }
            }
            if sending?.canManage == true && draft.submitted == nil && needsSendingSetup && !usesBasstokEmail {
                Section {
                    if selected?.canSend != true {
                        Text(localized("Choose an email address or add an email account. Your draft stays here."))
                            .accessibilityIdentifier("email-sending-setup")
                        Button(localized("Add Email Account")) { connectsEmail = true }.disabled(busy)
                            .accessibilityIdentifier("email-compose-connect")
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(.background)
        .accessibilityIdentifier("email-compose-form")
        .scrollDismissesKeyboard(.interactively)
    }

    private var reloadReview: some View {
        Form {
            Section {
                Text(localized("Replace unsaved changes with the saved draft?"))
                Button(localized("Reload saved draft"), role: .destructive) {
                    reloadsDraft = false; reloadDraft()
                }.accessibilityIdentifier("email-draft-reload-confirm")
            }
        }
        .disabled(busy || savingDraft)
        .accessibilityIdentifier("email-draft-reload-review")
    }

    private var addressLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
    }

    private enum AttachmentChoice: CaseIterable, Hashable {
        case photos, camera, scan, file
        var title: String {
            switch self {
            case .photos: "Photos"
            case .camera: "Take Photo"
            case .scan: "Scan Documents"
            case .file: "Choose File"
            }
        }
        var symbol: String {
            switch self {
            case .photos: "photo.on.rectangle"
            case .camera: "camera"
            case .scan: "doc.text.viewfinder"
            case .file: "doc"
            }
        }
        @MainActor var available: Bool {
            switch self {
            case .camera: UIImagePickerController.isSourceTypeAvailable(.camera)
            case .scan: DocumentScanView.isSupported
            case .photos, .file: true
            }
        }
    }
    private var canAddAttachment: Bool {
        current && draftLoaded && !draftIsFrozen && draft.submitted == nil && !busy &&
            draft.attachments.count + draft.forwardedAssets.count < 4
    }
    private func chooseAttachment(_ choice: AttachmentChoice) {
        guard canAddAttachment, choice.available else { return }
        bodyIsFocused = false
        focusedAddress = nil
        switch choice {
        case .photos: photoEditing.choose(state: state)
        case .camera: capture = .photo
        case .scan: scanning = true
        case .file: picksAttachment = true
        }
    }
    // The writing keyboard owns the attachment menu for this draft.
    private var nativeAttachmentMenu: UIMenu {
        UIMenu(children: AttachmentChoice.allCases.map { choice in
            UIAction(title: localized(choice.title), image: UIImage(systemName: choice.symbol),
                attributes: choice.available ? [] : .disabled) { _ in
                self.chooseAttachment(choice)
            }
        })
    }

    private var collapsedSenderField: some View {
        Button {
            withAnimation(reduceMotion ? nil : .default) {
                showsCopyFields = true
                if reply != nil { showsReplyDetails = true }
            }
        } label: {
            Text(verbatim: localized("Cc/Bcc, From: {0}", selected?.address ?? localized(selectedConnectionID.isEmpty ? "Choose address" : "Unavailable address")))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.body).foregroundStyle(.secondary)
        .accessibilityIdentifier("email-compose-expand-addresses")
    }

    private var senderField: some View {
        addressLayout {
            Text(localized("From:")).foregroundStyle(.secondary)
                .accessibilityIdentifier("email-compose-from-label")
            senderChoice
            Menu {
                Button(localized(showsReplyTo ? "Hide Reply-To" : "Reply-To")) { showsReplyTo.toggle() }
                    .accessibilityIdentifier("email-compose-toggle-reply-to")
            } label: { Image(systemName: "ellipsis") }
                .buttonStyle(.borderless)
                .accessibilityLabel(localized("More address options"))
                .accessibilityIdentifier("email-compose-address-options")
        }
        .font(.body)
    }

    @ViewBuilder private var senderChoice: some View {
        if let choices = sending?.senders, !choices.isEmpty, draft.submitted == nil {
            // A menu label owns its leading alignment; a standalone SwiftUI
            // Picker in a List aligns its selected value to the trailing edge.
            Menu {
                Picker(localized("From"), selection: Binding(get: { selectedConnectionID }, set: {
                    guard current else { return }
                    senderSelection.choose($0, from: sending)
                })) {
                    if selected == nil { Text(localized("Choose address")).tag("") }
                    if selected == nil && !selectedConnectionID.isEmpty {
                        Text(localized("Unavailable address")).tag(selectedConnectionID)
                    }
                    ForEach(choices, id: \.connectionID) { choice in
                        Text(verbatim: choice.address).tag(choice.connectionID)
                            .disabled(!choice.canSend)
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: selected?.address ?? localized(selectedConnectionID.isEmpty ? "Choose address" : "Unavailable address"))
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("email-compose-from")
        } else if let selected {
            Text(verbatim: selected.address).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(localized("Email address: {0}", selected.address))
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("email-compose-from")
        } else if sending?.canManage == true && !usesBasstokEmail {
            Button(localized("Choose your email address")) { connectsEmail = true }
                .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityIdentifier("email-compose-from")
        } else {
            Text(localized("Choose address")).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var addressingFields: some View {
        addressLayout {
            Text(localized("To:")).foregroundStyle(.secondary)
                .accessibilityIdentifier("email-compose-to-label")
            EmailRecipientField(recipient: $draft.recipient, isEditing: addressEditing(.to))
            .accessibilityIdentifier("email-compose-to")
        }.font(.body)
            .contentShape(Rectangle()).onTapGesture { focusedAddress = .to }
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
        if showsCopyFields || (reply != nil && showsReplyDetails) || !draft.cc.isEmpty || !draft.bcc.isEmpty {
            addressRow("Cc", text: $draft.cc, role: .cc, identifier: "email-compose-cc")
            addressRow("Bcc", text: $draft.bcc, role: .bcc, identifier: "email-compose-bcc")
            senderField
            if showsReplyTo {
                addressRow("Reply-To", text: $draft.replyToAddresses, role: .replyTo, identifier: "email-compose-reply-to")
            }
        } else {
            collapsedSenderField
        }
        if recipientWasReviewed, ![draft.recipient, draft.cc, draft.bcc, draft.replyToAddresses].allSatisfy(\.isEmpty), !draft.hasValidAddressing {
            Text(localized("Enter up to 20 distinct recipients across To, Cc and Bcc, and valid Reply-To addresses.")).font(.footnote).foregroundStyle(.red)
                .listRowBackground(Color.clear).accessibilityIdentifier("email-recipient-error")
        }
        addressLayout {
            Text(localized("Subject:")).foregroundStyle(.secondary)
                .accessibilityIdentifier("email-compose-subject-label")
            TextField("", text: $draft.subject)
                .simultaneousGesture(TapGesture().onEnded { focusedAddress = nil })
                .accessibilityLabel(localized("Subject")).accessibilityIdentifier("email-compose-subject")
        }.font(.body)
    }

    private func addressEditing(_ role: AddressField) -> Binding<Bool> {
        Binding(get: { focusedAddress == role }, set: { active in
            if active { focusedAddress = role }
            else if focusedAddress == role { focusedAddress = nil }
        })
    }

    private func addressRow(_ label: String, text: Binding<String>, role: AddressField, identifier: String) -> some View {
        addressLayout {
            Text(verbatim: localized(label) + ":").foregroundStyle(.secondary)
            EmailRecipientField(recipient: text, isEditing: addressEditing(role), label: label, identifier: identifier)
        }.font(.body).contentShape(Rectangle()).onTapGesture { focusedAddress = role }
            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
    }

    private var current: Bool { composerActive && context == state.sessionAuthorizationContextID && state.isAuthenticated && mailbox.owner == state.currentMemberIdentity && !state.accountPresentationUnavailable && scope == state.personalPresentationScope && accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision }
    private var sendDisabled: Bool {
        !current || !sendingCurrent || !selectedSenderAllowsSend || busy || savingDraft || !draftLoaded || draftIsFrozen || (draft.submitted == nil && (!draft.hasValidAddressing ||
            (draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draft.attachments.isEmpty && draft.forwardedAssets.isEmpty) ||
            draft.attachments.count + draft.forwardedAssets.count > 4 ||
            draft.body.utf8.count > 16384 || draft.subject.utf8.count > 512))
    }
    private var selectedSenderAllowsSend: Bool {
        Self.senderAllowsSendAction(mailbox: mailbox, currentOwner: state.currentMemberIdentity, savedEmail: savedEmail,
            selectedConnectionID: selectedConnectionID, sending: sending, submitted: draft.submitted,
            requiresExplicitSelection: reply != nil || draft.replyTo != nil || sending?.defaultSender == .unavailable)
    }

    static func senderAllowsSendAction(mailbox: Mailbox, currentOwner: MemberIdentity?, savedEmail: Email?,
                                      selectedConnectionID: String, sending: EmailSending?, submitted: MailboxSendInput?,
                                      requiresExplicitSelection: Bool = false) -> Bool {
        guard mailbox.owner == currentOwner else { return false }
        if let savedEmail, savedEmail.mailboxID != mailbox.id { return false }
        if submitted != nil { return true } // Preserve the exact already-submitted retry.
        guard let sending, sending.canManage else { return false }
        // With no saved From choice, Send still reveals setup. An unavailable
        // saved choice instead requires an explicit current From selection.
        guard !selectedConnectionID.isEmpty else {
            return !requiresExplicitSelection && (savedEmail?.savedDraft?.connectionID.isEmpty ?? true)
        }
        return sending.senders.contains { $0.connectionID == selectedConnectionID && $0.canSend }
    }
    private var selected: EmailSending.Sender? { sending?.senders.first { $0.connectionID == selectedConnectionID } }
    private var selectedConnectionID: String { senderSelection.connectionID }
    private var usesBasstokEmail: Bool {
        selected?.method == .basstok
    }
    private func clear() {
        autosave?.cancel(); savedEmail = nil; savedInput = nil; pendingSave = nil; pendingAttachments = []; draftSaveFailed = false
        sendResultPending = false; checkedEmail = nil
        sending = nil; failure = nil; close()
    }
    private func close() {
        operation?.cancel(); scanning = false
        let attachments = draft.attachments
        draft = MailboxEmailDraft()
        Task { await state.discardStagedAttachments(attachments, scope: .mailbox(mailbox.locator)) }
        dismiss()
    }
    private func load(retrySetup: Bool = false) {
        guard current, !busy, !readingSending else { return }
        readingSending = true; failure = nil; sendingCurrent = false
        operation = Task {
            defer { readingSending = false }
            do {
                let value = try await state.personalPresentation.mailbox.mailboxSending(mailbox: mailbox,
                    retryManagedSetup: retrySetup && senderSelection.needsInitialChoice && draft.submitted == nil)
                guard current, !Task.isCancelled else { return }
                sending = value; sendingCurrent = true
                if draft.submitted == nil {
                    senderSelection.resolve(from: value, reply: reply)
                }
            } catch {
                guard current, !Task.isCancelled else { return }
                if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { sending = nil }
                sendingCurrent = false
                failure = (error as? BasstokAPIError)?.localizedDescription ?? localized("Couldn’t read sending settings. Refresh before trying again.")
            }
        }
    }
    private func send() {
        guard current, !busy, selectedSenderAllowsSend else { return }
        if let scheduledSendAt { schedule(at: scheduledSendAt); return }
        if draft.submitted == nil && selected?.canSend != true {
            if usesBasstokEmail {
                failure = localized("Email is temporarily unavailable. Your draft stays here.")
                return
            }
            guard sending?.canManage == true else { return }
            needsSendingSetup = true
            return
        }
        busy = true
        Task {
            defer { busy = false }
            guard await saveDraft(), current, let savedEmail, let saved = savedEmail.savedDraft else { return }
            var input = draft.prepare(connectionID: selectedConnectionID)
            input.draft = .init(emailID: savedEmail.id, sequence: savedEmail.sequence, revision: saved.revision, creationID: saved.creationID)
            do {
                try state.personalPresentation.mailbox.queueMailboxEmail(mailbox: mailbox, id: draft.requestID, input: input, from: selected?.address ?? "")
                draft = MailboxEmailDraft(); dismiss()
            } catch {
                draft.rejected()
                failure = localized("Couldn’t queue this email. Your saved draft remains in Drafts.")
            }
        }
    }

    private func schedule(at date: Date) {
        guard current, !sendDisabled else { return }
        let date = scheduledSendAt ?? date
        scheduledSendAt = date
        busy = true; failure = nil
        operation = Task {
            defer { busy = false }
            do {
                guard await saveDraft(), current, let savedEmail, let saved = savedEmail.savedDraft else { return }
                var input = draft.prepare(connectionID: selectedConnectionID)
                input.draft = .init(emailID: savedEmail.id, sequence: savedEmail.sequence, revision: saved.revision, creationID: saved.creationID)
                _ = try await state.personalPresentation.mailbox.scheduleMailboxEmail(mailbox: mailbox, id: draft.requestID,
                    input: input, attachments: [], sendAt: date)
                guard current, !Task.isCancelled else { return }
                draft = MailboxEmailDraft()
                dismiss()
            } catch {
                guard current, !Task.isCancelled else { return }
                failure = localized("Couldn’t confirm scheduled email. Check its status before sending again.")
            }
        }
    }

    private var draftInput: MailboxDraftInput {
        .init(connectionID: selectedConnectionID, recipient: draft.recipient, subject: draft.subject,
            body: draft.body, replyTo: draft.replyTo, assetIDs: draft.forwardedAssets.map(\.id),
            cc: draft.cc, bcc: draft.bcc, replyToAddresses: draft.replyToAddresses)
    }

    private var draftIsSaved: Bool { savedEmail?.savedDraft?.stage == .editing && savedInput == draftInput && draft.attachments.isEmpty }
    private var draftIsFrozen: Bool { savedEmail?.savedDraft?.stage == .submitting || savedEmail?.savedDraft?.stage == .scheduled }

    private func restoreDraft(_ email: Email) {
        guard let saved = email.savedDraft else { return }
        guard saved.stage == .editing || saved.stage == .submitting || saved.stage == .scheduled else { dismiss(); return }
        sendResultPending = false
        draftLoaded = true
        savedEmail = email; draftCreationID = saved.creationID; senderSelection.restore(saved.connectionID)
        draft = .init(recipient: saved.recipient, subject: email.subject, body: email.body, replyTo: saved.replyTo, forwardedAssets: email.assets,
            cc: saved.cc, bcc: saved.bcc, replyToAddresses: saved.replyToAddresses)
        showsReplyTo = !saved.replyToAddresses.isEmpty
        showsCopyFields = !saved.cc.isEmpty || !saved.bcc.isEmpty || showsReplyTo
        savedInput = draftInput
    }

    private var mediaEditingActive: Bool { photoEditing.request != nil || photoEditing.operation != nil }

    private func containsMedia(_ original: MediaEditingRequest.Original) -> Bool {
        switch original {
        case .attachment(let attachment): draft.attachments.contains(attachment)
        case .asset(let asset):
            draft.forwardedAssets.contains(where: { $0.id == asset.id }) &&
                (state.assetMetadata(asset.id).map { $0 == asset } ?? true)
        }
    }

    private func editMedia(_ original: MediaEditingRequest.Original) {
        guard current, !busy, !savingDraft, pendingSave == nil, !draftIsFrozen,
              draft.submitted == nil, containsMedia(original) else { return }
        // This only cancels a queued delay. An admitted save owns its existing
        // pendingSave reconciliation and makes Edit unavailable above.
        autosave?.cancel()
        let creation = draftCreationID
        let fence = state.presentationPublicationFence()
        let valid: @MainActor @Sendable () -> Bool = {
            current && draftCreationID == creation && state.canPublishPresentation(fence) &&
                !busy && !savingDraft && pendingSave == nil && !draftIsFrozen &&
                draft.submitted == nil && containsMedia(original)
        }
        switch original {
        case .attachment(let attachment): photoEditing.edit(attachment, state: state, isCurrent: valid)
        case .asset(let asset): photoEditing.edit(asset, state: state, isCurrent: valid)
        }
        if !mediaEditingActive { queueDraftSave() }
    }

    private func receiveMediaAttachment(_ attachment: UploadAttachment, replacing original: MediaEditingRequest.Original?) {
        guard current, draft.submitted == nil, !draftIsFrozen,
              original != nil || draft.attachments.count + draft.forwardedAssets.count < 4 else {
            Task { await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)) }; return
        }
        if let original {
            guard !savingDraft, pendingSave == nil, containsMedia(original) else {
                Task { await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)) }; return
            }
            switch original {
            case .attachment(let previous):
                guard let index = draft.attachments.firstIndex(of: previous) else {
                    Task { await state.discardStagedAttachment(attachment, scope: .mailbox(mailbox.locator)) }; return
                }
                draft.attachments[index] = attachment
                Task { await state.discardStagedAttachment(previous, scope: .mailbox(mailbox.locator)) }
            case .asset(let previous):
                draft.forwardedAssets.removeAll { $0.id == previous.id }
                draft.attachments.append(attachment)
            }
        } else { draft.attachments.append(attachment) }
    }

    private func queueDraftSave() {
        guard current, initialized, draftLoaded, !savingDraft, !draftSaveFailed, !draftIsFrozen, !mediaEditingActive else { return }
        autosave?.cancel()
        autosave = Task {
            do { try await Task.sleep(for: .milliseconds(700)); try Task.checkCancellation() }
            catch { return }
            _ = await saveDraft()
        }
    }

    private func saveDraft() async -> Bool {
        guard current, draftLoaded, !savingDraft, !mediaEditingActive else { return false }
        if savedInput == draftInput && draft.attachments.isEmpty && pendingSave == nil { return savedEmail != nil }
        guard draft.hasText || savedEmail != nil else { return true }
        savingDraft = true
        defer { savingDraft = false }
        do {
            if let pendingSave {
                let value = try await state.personalPresentation.mailbox.saveMailboxDraft(mailbox: mailbox, saved: savedEmail, creationID: draftCreationID, input: pendingSave)
                guard current else { return false }
                savedEmail = value; savedInput = pendingSave; self.pendingSave = nil
                applyDraftAttachments(value, attachments: pendingAttachments, existingCount: pendingAssetCount)
                await state.discardStagedAttachments(pendingAttachments, scope: .mailbox(mailbox.locator))
                pendingAttachments = []
                guard current else { return false }
                if savedInput == draftInput && draft.attachments.isEmpty { draftSaveFailed = false; failure = nil; return true }
            }
            let input = draftInput
            let attachments = draft.attachments
            let prepared = try await state.personalPresentation.mailbox.prepareMailboxDraft(input, attachments: attachments, mailbox: mailbox)
            guard current else { return false }
            pendingSave = prepared
            pendingAttachments = attachments; pendingAssetCount = input.assetIDs.count
            let value = try await state.personalPresentation.mailbox.saveMailboxDraft(mailbox: mailbox, saved: savedEmail, creationID: draftCreationID, input: prepared)
            guard current else { return false }
            savedEmail = value; savedInput = prepared; pendingSave = nil
            applyDraftAttachments(value, attachments: attachments, existingCount: input.assetIDs.count)
            pendingAttachments = []
            await state.discardStagedAttachments(attachments, scope: .mailbox(mailbox.locator))
            guard current else { return false }
            failure = nil
            draftSaveFailed = false
            if savedInput != draftInput || !draft.attachments.isEmpty {
                Task { await Task.yield(); queueDraftSave() }
                return false
            }
            return true
        } catch {
            guard current else { return false }
            draftSaveFailed = true
            failure = localized("Couldn’t confirm this draft was saved. Keep this screen open and try saving again; a changed draft must be reloaded.")
            return false
        }
    }

    private func saveAndCloseDraft() {
        guard current, !busy, !savingDraft, !draftIsFrozen else { return }
        busy = true
        Task {
            defer { busy = false }
            if await saveDraft(), current { dismiss() }
        }
    }

    private func discardDraft() {
        guard current, !busy, !savingDraft, !draftIsFrozen else { return }
        autosave?.cancel(); busy = true
        Task {
            defer { busy = false }
            if pendingSave != nil { guard await saveDraft() else { return } }
            do {
                if let savedEmail { try await state.personalPresentation.mailbox.discardMailboxDraft(mailbox: mailbox, saved: savedEmail) }
                guard current else { return }
                close()
            } catch { guard current else { return }; failure = localized("Couldn’t discard this draft. Reload its current state before trying again.") }
        }
    }

    private func applyDraftAttachments(_ value: Email, attachments: [UploadAttachment], existingCount: Int) {
        for (index, attachment) in attachments.enumerated() where draft.attachments.contains(where: { $0.id == attachment.id }) {
            draft.attachments.removeAll { $0.id == attachment.id }
            let asset = value.assets[existingCount + index]
            if !draft.forwardedAssets.contains(asset) { draft.forwardedAssets.append(asset) }
        }
    }

    private func reloadDraft() {
        let reference = savedEmail.map { MailboxEmailReply(emailID: $0.id, sequence: $0.sequence) } ??
            initialDraft?.savedReference.map { MailboxEmailReply(emailID: $0.emailID, sequence: $0.sequence) }
        guard current, !busy, let reference else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let value = try await state.personalPresentation.mailbox.reloadMailboxDraft(mailbox: mailbox, email: reference)
                guard current else { return }
                let attachments = draft.attachments
                pendingSave = nil; pendingAttachments = []; draftSaveFailed = false
                restoreDraft(value); failure = nil
                await state.discardStagedAttachments(attachments, scope: .mailbox(mailbox.locator))
            } catch { guard current else { return }; failure = localized("Couldn’t reload this draft. Keep your unsaved changes and try again.") }
        }
    }

    private func checkDraftResult() {
        guard current, !busy, draftIsFrozen, let savedEmail else { return }
        busy = true
        operation?.cancel()
        operation = Task {
            defer { busy = false }
            do {
                let value = try await state.personalPresentation.mailbox.inspectMailboxDraft(mailbox: mailbox, saved: savedEmail)
                guard current else { return }
                if value.email.savedDraft != nil {
                    restoreDraft(value.email); failure = nil
                    sendResultPending = draftIsFrozen
                } else {
                    failure = nil; sendResultPending = false
                    checkedEmail = value.email.locator(in: mailbox)
                }
            } catch {
                guard current else { return }
                failure = localized("Couldn’t check the original send result. This check did not submit email.")
            }
        }
    }

    private func recoverDraft() {
        guard current, !busy, let savedEmail else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let value = try await state.personalPresentation.mailbox.reopenMailboxDraft(mailbox: mailbox, saved: savedEmail)
                guard current else { return }
                if value.email.savedDraft?.stage == .editing { restoreDraft(value.email); failure = nil }
                else { dismiss() }
            } catch { guard current else { return }; failure = localized("Couldn’t confirm the original send result. No second email was submitted.") }
        }
    }
}


private struct MailboxSendLaterForm: View {
    @State private var date = EmailSendLaterTime.suggestions(after: Date()).last ?? Date().addingTimeInterval(3600)
    let canSchedule: Bool
    let cancel: () -> Void
    let schedule: (Date) -> Void

    var body: some View {
        Form {
            DatePicker(localized("Send at"), selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.graphical).accessibilityIdentifier("email-schedule-date")
        }
        .accessibilityIdentifier("email-schedule-workspace")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel"), action: cancel).accessibilityIdentifier("email-schedule-cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Send Later")) { schedule(date) }
                    .disabled(!canSchedule || date <= Date()).accessibilityIdentifier("email-schedule-confirm")
            }
        }
    }
}
