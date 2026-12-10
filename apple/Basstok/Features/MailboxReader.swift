import Observation
import SwiftUI

// The Email workspace retains one owner's bounded reads and in-flight sends across navigation.
@MainActor @Observable
final class MailboxPresentation {
    @ObservationIgnored private weak var state: AppState?
    private let pendingAssets: PendingAssetStore
    private(set) var pendingMailboxEmails: [PendingMailboxEmail] = []
    @ObservationIgnored private var mailboxEmailTasks: [String: (generation: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var admittedPersonalEmailTask: (fence: AppState.PresentationPublicationFence, task: Task<Void, Error>)?

    private(set) var emailRevision: UInt64 = 0
    private(set) var mailboxAccessRevision: UInt64 = 0
    private var missingMailboxScope: PersonalPresentation.Scope?
    private var mailboxSnapshot: (scope: PersonalPresentation.Scope, mailbox: Mailbox, page: MailboxSummaryPage)?
    // The Mail workspace reuses its bounded, owner-fenced read before rendering.
    let inbox = MailboxEmailRead()
    struct MailboxAccounts {
        let mailbox: Mailbox
        var managed: ManagedEmailState?
        var receiving: MailboxReceiving?
        var sending: EmailSending?
    }
    private var mailboxAccountSnapshot: (scope: PersonalPresentation.Scope, value: MailboxAccounts)?
    private var scheduledMailboxSnapshot: (scope: PersonalPresentation.Scope, revision: UInt64, values: [ScheduledBatch])?

    init(pendingAssets: PendingAssetStore) { self.pendingAssets = pendingAssets }

    func bind(to state: AppState) { self.state = state }

    func mailboxInbox(scope: PersonalPresentation.Scope) -> (mailbox: Mailbox, page: MailboxSummaryPage)? {
        guard scope == state?.personalPresentationScope, mailboxSnapshot?.scope == scope, let mailboxSnapshot else { return nil }
        return (mailboxSnapshot.mailbox, mailboxSnapshot.page)
    }

    func storeMailboxInbox(_ page: MailboxSummaryPage, mailbox: Mailbox, scope: PersonalPresentation.Scope) {
        guard scope == state?.personalPresentationScope, page.items.count <= 1000,
              page.items.reduce(0, { $0 + $1.snippet.utf8.count + $1.subject.utf8.count }) <= 8 * 1024 * 1024,
              page.items.allSatisfy({ $0.isValid(in: mailbox) }) else { return }
        mailboxSnapshot = (scope, mailbox, page)
    }

    func discardMailbox() { mailboxSnapshot = nil; emailRevision &+= 1 }

    // One bounded read presentation;
    // browser attempts, passwords and mutation inputs never enter this slot.
    func mailboxAccounts(scope: PersonalPresentation.Scope) -> MailboxAccounts? {
        guard scope == state?.personalPresentationScope, mailboxAccountSnapshot?.scope == scope else { return nil }
        return mailboxAccountSnapshot?.value
    }

    func storeMailboxAccounts(mailbox: Mailbox, scope: PersonalPresentation.Scope, managed: ManagedEmailState? = nil,
                             receiving: MailboxReceiving? = nil, sending: EmailSending? = nil) {
        guard scope == state?.personalPresentationScope, receiving.map(\.isValid) ?? true,
              sending.map({ $0.senders.count <= 16 && ($0.setup?.isValid ?? true) }) ?? true else { return }
        var value = mailboxAccounts(scope: scope).flatMap { $0.mailbox.locator == mailbox.locator && $0.mailbox.owner == mailbox.owner ? $0 : nil }
            ?? MailboxAccounts(mailbox: mailbox)
        if let managed { value.managed = managed }
        if let receiving {
            value.receiving = .init(canManage: receiving.canManage, connection: receiving.connection,
                setup: receiving.setup ?? value.receiving?.setup, googleAvailable: receiving.googleAvailable,
                microsoftAvailable: receiving.microsoftAvailable)
        }
        if let sending {
            value.sending = .init(canManage: sending.canManage, senders: sending.senders,
                defaultSender: sending.defaultSender, setup: sending.setup ?? value.sending?.setup)
        }
        mailboxAccountSnapshot = (scope, value)
    }

    func discardMailboxAccounts() { mailboxAccountSnapshot = nil }

    func closeMailbox() {
        mailboxAccessRevision &+= 1
        clear()
    }

    func clear() {
        missingMailboxScope = nil
        mailboxSnapshot = nil
        inbox.clear()
        mailboxAccountSnapshot = nil
        scheduledMailboxSnapshot = nil
        clearPendingMailboxEmails()
    }

    func scheduledMailboxEmails(currentRevision: Bool = false) -> [ScheduledBatch]? {
        guard let state, state.isAuthenticated, !state.accountPresentationUnavailable,
              let snapshot = scheduledMailboxSnapshot, snapshot.scope == state.personalPresentationScope,
              !currentRevision || snapshot.revision == emailRevision else { return nil }
        return snapshot.values
    }
    func beginAdmittedSetup(admittedUnder fence: AppState.PresentationPublicationFence) -> Task<Void, Error> {
        if let current = admittedPersonalEmailTask, current.fence == fence { return current.task }
        cancelAdmittedSetup()
        // Authorization transitions own this admitted setup across the Phone gate's dismissal.
        let task = Task<Void, Error> { [weak state = self.state] in
            guard let state, !Task.isCancelled, state.canPublishPresentation(fence),
                  state.isAuthenticated, !state.isCommunityContext else { throw CancellationError() }
            _ = try await state.managedEmail(setup: true)
        }
        admittedPersonalEmailTask = (fence, task)
        return task
    }

    func cancelAdmittedSetup() {
        admittedPersonalEmailTask?.task.cancel()
        admittedPersonalEmailTask = nil
    }


    func protonConnect(mailbox: Mailbox, action: ProtonConnectAction) async throws -> ProtonConnectStatus {
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) { try await $0.protonConnect(action) }
        if case .completed = value.phase { discardMailbox() }
        return value
    }

    func protonConnectReceipt(mailbox: Mailbox, snapshotID: String) async throws -> ProtonPublicationReceipt {
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) { try await $0.protonConnectReceipt(snapshotID: snapshotID) }
        discardMailbox()
        return value
    }

    func mailboxReceiving(mailbox: Mailbox, action: MailboxReceivingAction = .load) async throws -> MailboxReceiving {
        guard let state else { throw CancellationError() }
        let scope = state.personalPresentationScope
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) { try await $0.mailboxReceiving(action) }
        if case .load = action {} else { discardMailbox() }
        storeMailboxAccounts(mailbox: mailbox, scope: scope, receiving: value)
        return value
    }

    func mailboxSending(mailbox: Mailbox, action: EmailSendingAction = .load, retryManagedSetup: Bool = false) async throws -> EmailSending {
        guard let state else { throw CancellationError() }
        let revision = mailboxAccessRevision
        let fence = state.presentationPublicationFence()
        // Account presentation can refresh during setup without changing the
        // admitted principal. Match its authorization fence, not that metadata.
        let setupResult: Result<Void, Error>?
        if let setup = admittedPersonalEmailTask, state.canPublishPresentation(setup.fence) {
            setupResult = await setup.task.result
        } else { setupResult = nil }
        try Task.checkCancellation()
        guard state.canPublishPresentation(fence), revision == mailboxAccessRevision else { throw CancellationError() }
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) { try await $0.mailboxSending(action: action) }
        if case .load = action, !value.senders.contains(where: \.canSend) {
            // Read current sending identities first: a failed automatic managed
            // route cannot replace or obstruct an available external sender.
            if retryManagedSetup, value.canManage, !state.isCommunityContext, state.verifiedPhoneNumber != nil {
                _ = try await state.managedEmail(setup: true)
                try Task.checkCancellation()
                guard state.canPublishPresentation(fence), revision == mailboxAccessRevision else { throw CancellationError() }
                return try await mailboxSending(mailbox: mailbox)
            }
            if case let .failure(error)? = setupResult { throw error }
        }
        storeMailboxAccounts(mailbox: mailbox, scope: state.personalPresentationScope, sending: value)
        return value
    }

    func queueMailboxEmail(mailbox: Mailbox, id: String, input: MailboxSendInput,
                           from: String, attachments: [UploadAttachment] = [], undoSeconds: Double = 15) throws {
        guard let state else { throw CancellationError() }
        pendingMailboxEmails.removeAll { $0.isFinished }
        guard state.isAuthenticated, !state.accountPresentationUnavailable, mailbox.owner == state.currentMemberIdentity,
              mailboxEmailTasks.count < 8, !pendingMailboxEmails.contains(where: { $0.id == id }),
              (0...15).contains(undoSeconds), input.isValid, input.assetIDs.count + attachments.count <= 4,
              Set(attachments.map(\.id)).count == attachments.count,
              UUID(uuidString: id)?.uuidString.lowercased() == id else { throw BasstokTransportError.invalidResponse }
        let now = Date()
        var pending = PendingMailboxEmail(id: id, mailbox: mailbox, input: input, from: from,
            createdAt: now, undoUntil: now.addingTimeInterval(undoSeconds), attachments: attachments)
        pending.status = .sending
        pendingMailboxEmails.append(pending)
        state.transferStagedAttachments(attachments, scope: .mailbox(mailbox.locator))
        dispatchPendingMailboxEmail(pending, delay: undoSeconds)
    }

    func undoMailboxEmail(_ id: String) async -> PendingMailboxEmail? {
        guard let state else { return nil }
        guard let item = pendingMailboxEmails.first(where: { $0.id == id }), item.mailbox.owner == state.currentMemberIdentity,
              item.status == .rejected || (item.status == .waiting && item.undoUntil > Date()) else { return nil }
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        do {
            if item.status != .rejected {
                let cancelled = try await withMailboxOperation(owner: item.mailbox.owner, fencesReads: false) { api in
                    try await api.cancelSchedule(id: id)
                    return try await api.scheduledBatch(id: id)
                }
                guard cancelled.cancelledAt != nil, cancelled.completedAt == nil,
                      cancelled.attempts == 0, cancelled.results.isEmpty else {
                    if let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) { pendingMailboxEmails[index].status = .needsCheck }
                    return nil
                }
            }
            guard scope == state.personalPresentationScope, pendingMailboxEmails.contains(where: { $0.id == id }) else { return nil }
            mailboxEmailTasks.removeValue(forKey: id)?.task.cancel()
            pendingMailboxEmails.removeAll { $0.id == id }
            if item.submitted != nil { _ = await pendingAssets.remove(item.attachments) }
            else { state.transferStagedAttachments(item.attachments, scope: .mailbox(item.mailbox.locator)) }
            guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { return nil }
            return item
        } catch { return nil }
    }

    @discardableResult
    func checkPendingMailboxEmail(_ id: String) -> Task<Void, Never>? {
        guard let state else { return nil }
        guard mailboxEmailTasks[id] == nil, mailboxEmailTasks.count < 8,
              let item = pendingMailboxEmails.first(where: { $0.id == id }),
              item.canCheckResult, item.mailbox.owner == state.currentMemberIdentity,
              item.status == .needsCheck || item.status == .waiting else { return nil }
        return trackPendingEmailTask(id) {
            try await self.readPendingMailboxEmailResult(item)
        }
    }

    // Inspection never prepares/uploads or creates/retries a schedule.
    func readPendingMailboxEmailResult(_ item: PendingMailboxEmail) async throws -> PendingMailboxEmail {
        guard item.canCheckResult else { throw BasstokTransportError.invalidResponse }
        let scheduled = try await withMailboxOperation(owner: item.mailbox.owner, fencesReads: false) {
            try await $0.scheduledBatch(id: item.id)
        }
        return try await pendingMailboxEmailResult(item, scheduled: scheduled)
    }

    private func confirmedMailboxSchedule(_ scheduled: ScheduledBatch, matching item: PendingMailboxEmail) throws -> PendingMailboxEmail {
        guard let prepared = item.submitted, let due = item.scheduleAt else { throw BasstokTransportError.invalidResponse }
        let confirmed = try scheduled.pendingMailboxEmail(mailbox: item.mailbox, from: item.from)
        guard confirmed.id == item.id, confirmed.input == prepared,
              abs(confirmed.undoUntil.timeIntervalSince(due)) < 1 else { throw BasstokTransportError.invalidResponse }
        return confirmed
    }

    private func pendingMailboxEmailResult(_ item: PendingMailboxEmail, scheduled: ScheduledBatch) async throws -> PendingMailboxEmail {
        guard let state else { throw CancellationError() }
        try Task.checkCancellation()
        let scope = state.personalPresentationScope
        let confirmed = try confirmedMailboxSchedule(scheduled, matching: item)
        var checked = item
        checked.undoUntil = confirmed.undoUntil; checked.status = confirmed.status
        if scheduled.completedAt == nil && scheduled.cancelledAt == nil && scheduled.results.isEmpty {
            if confirmed.undoUntil <= Date() { checked.status = .needsCheck }
            return checked
        }
        guard let result = scheduled.results.first, (200..<300).contains(result.status),
              let emailID = result.resourceID, let sequence = result.emailSequence, sequence > 0 else {
            let rejected = scheduled.results.first.map { [400, 404, 409, 413, 415, 422].contains($0.status) } ?? false
            checked.status = rejected ? .rejected : .needsCheck
            return checked
        }
        let locator = EmailLocator(mailbox: item.mailbox.locator, emailID: emailID, sequence: sequence)
        let value = try await mailboxEmail(locator, mailbox: item.mailbox)
        try Task.checkCancellation()
        guard scope == state.personalPresentationScope, let prepared = item.submitted,
              let sent = value.email.outgoing, sent.connectionID == prepared.connectionID,
              sent.recipients == mailboxOptionalRecipients(prepared.recipient), sent.ccRecipients == mailboxOptionalRecipients(prepared.cc),
              sent.bccRecipients == mailboxOptionalRecipients(prepared.bcc),
              sent.replyToAddresses == mailboxOptionalRecipients(prepared.replyToAddresses), value.email.subject == prepared.subject else {
            throw BasstokTransportError.invalidResponse
        }
        checked.destination = locator
        checked.status = sent.status == .accepted ? .sent(value) : sent.status == .failed ? .rejected : .needsCheck
        return checked
    }

    @discardableResult
    func loadScheduledMailboxEmails() async throws -> [ScheduledBatch] {
        guard let state, let owner = state.currentMemberIdentity else { throw CancellationError() }
        let scope = state.personalPresentationScope
        let values = try await withMailboxOperation(owner: owner) { try await $0.ownedSchedules(pendingOnly: true).filter(\.isMailboxEmail) }
        scheduledMailboxSnapshot = (scope, emailRevision, values)
        return values
    }

    func cancelScheduledMailboxEmail(_ id: String) async throws {
        guard let state, scheduledMailboxEmails()?.contains(where: { $0.id == id }) == true else { throw CancellationError() }
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        try await state.cancelScheduledSend(id: id)
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { throw CancellationError() }
        scheduledMailboxSnapshot?.values.removeAll { $0.id == id }
    }

    func refreshPendingMailboxEmails() async throws {
        guard let state else { throw CancellationError() }
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        let mailbox = try await loadMailbox()
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { throw CancellationError() }
        let schedules = try await loadScheduledMailboxEmails()
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision, !Task.isCancelled else { throw CancellationError() }
        let active = schedules.filter { $0.completedAt == nil && $0.cancelledAt == nil }
        var known = Set(pendingMailboxEmails.map(\.id))
        for scheduled in active {
            let pending = try scheduled.pendingMailboxEmail(mailbox: mailbox, from: "")
            if known.insert(pending.id).inserted { pendingMailboxEmails.append(pending) }
        }
        let terminal = Set(schedules.filter { $0.completedAt != nil || $0.cancelledAt != nil }.map(\.id))
        let removed = terminal.filter { mailboxEmailTasks[$0] == nil }
        let attachments = pendingMailboxEmails.filter { removed.contains($0.id) }.flatMap(\.attachments)
        pendingMailboxEmails.removeAll { removed.contains($0.id) }
        if !attachments.isEmpty { _ = await pendingAssets.remove(attachments) }
    }

    private func clearPendingMailboxEmails() {
        for entry in mailboxEmailTasks.values { entry.task.cancel() }
        mailboxEmailTasks.removeAll()
        let attachments = pendingMailboxEmails.flatMap(\.attachments)
        pendingMailboxEmails = []
        if !attachments.isEmpty { Task { _ = await pendingAssets.remove(attachments) } }
    }

    private func prepareMailboxInput(_ input: MailboxSendInput, attachments: [UploadAttachment], mailbox: Mailbox,
                                     allowIncompleteDraft: Bool = false) async throws -> MailboxSendInput {
        guard let state else { throw CancellationError() }
        guard (allowIncompleteDraft || input.isValid), input.assetIDs.count + attachments.count <= 4,
              Set(attachments.map(\.id)).count == attachments.count else { throw BasstokTransportError.invalidResponse }
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        var bytes = 0
        for attachment in attachments {
            let size = try attachment.data?.count ?? attachment.fileURL?.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size > 0, size <= 8 * 1024 * 1024 - bytes else { throw BasstokTransportError.invalidResponse }
            bytes += size
        }
        return try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) { api in
            var prepared = input
            for attachment in attachments {
                try Task.checkCancellation()
                guard scope == state.personalPresentationScope, access == self.mailboxAccessRevision else { throw CancellationError() }
                let asset: Asset
                if let fileURL = attachment.fileURL {
                    asset = try await api.uploadFileAsset(id: attachment.id, name: attachment.name, mediaType: attachment.mediaType,
                        fileURL: fileURL, mailboxID: mailbox.id, attachToParent: false)
                } else if let data = attachment.data {
                    asset = try await api.uploadMailboxAsset(id: attachment.id, name: attachment.name, mediaType: attachment.mediaType,
                        data: data, mailbox: mailbox)
                } else { throw BasstokTransportError.invalidResponse }
                prepared.assetIDs.append(asset.id)
            }
            return prepared
        }
    }

    func prepareMailboxDraft(_ input: MailboxDraftInput, attachments: [UploadAttachment], mailbox: Mailbox) async throws -> MailboxDraftInput {
        let transport = MailboxSendInput(connectionID: input.connectionID, recipient: input.recipient, subject: input.subject,
            body: input.body, bodyFormat: .markdown, replyTo: input.replyTo, assetIDs: input.assetIDs,
            cc: input.cc, bcc: input.bcc, replyToAddresses: input.replyToAddresses)
        let prepared = try await prepareMailboxInput(transport, attachments: attachments, mailbox: mailbox, allowIncompleteDraft: true)
        var result = input
        result.assetIDs = prepared.assetIDs
        return result
    }

    func saveMailboxDraft(mailbox: Mailbox, saved: Email?, creationID: String, input: MailboxDraftInput) async throws -> Email {
        guard let state else { throw CancellationError() }
        let fence = state.presentationPublicationFence()
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) {
            try await $0.saveMailboxDraft(mailbox: mailbox, saved: saved, creationID: creationID, input: input) { @MainActor in
                guard state.canPublishPresentation(fence), scope == state.personalPresentationScope,
                      access == self.mailboxAccessRevision, state.isAuthenticated, !state.accountPresentationUnavailable,
                      mailbox.owner == state.currentMemberIdentity else { throw CancellationError() }
            }
        }
        discardMailbox()
        return value
    }

    func discardMailboxDraft(mailbox: Mailbox, saved: Email) async throws {
        try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) {
            try await $0.discardMailboxDraft(mailbox: mailbox, saved: saved)
        }
        discardMailbox()
    }

    func inspectMailboxDraft(mailbox: Mailbox, saved: Email) async throws -> MailboxEmailPresentation {
        try await withMailboxOperation(owner: mailbox.owner) {
            try await $0.inspectMailboxDraft(mailbox: mailbox, saved: saved)
        }
    }

    func reopenMailboxDraft(mailbox: Mailbox, saved: Email) async throws -> MailboxEmailPresentation {
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) {
            try await $0.reopenMailboxDraft(mailbox: mailbox, saved: saved)
        }
        discardMailbox()
        return value
    }

    func reloadMailboxDraft(mailbox: Mailbox, email: MailboxEmailReply) async throws -> Email {
        try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) {
            try await $0.mailboxEmail(.init(mailbox: mailbox.locator, emailID: email.emailID, sequence: email.sequence), mailbox: mailbox).email
        }
    }

    func scheduleMailboxEmail(mailbox: Mailbox, id: String, input: MailboxSendInput,
                               attachments: [UploadAttachment], sendAt: Date) async throws -> ScheduledBatch {
        guard let state else { throw CancellationError() }
        let scope = state.personalPresentationScope, access = mailboxAccessRevision
        let prepared = try await prepareMailboxInput(input, attachments: attachments, mailbox: mailbox)
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { throw CancellationError() }
        let value = try await withMailboxOperation(owner: mailbox.owner, fencesReads: false) {
            try await $0.scheduleMailboxEmail(mailbox: mailbox, id: id, input: prepared, sendAt: sendAt)
        }
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { throw CancellationError() }
        await state.discardStagedAttachments(attachments, scope: .mailbox(mailbox.locator))
        guard scope == state.personalPresentationScope, access == mailboxAccessRevision else { throw CancellationError() }
        return value
    }

    @discardableResult
    private func trackPendingEmailTask(_ id: String,
        operation: @escaping @MainActor () async throws -> PendingMailboxEmail?) -> Task<Void, Never>? {
        guard let state else { return nil }
        let scope = state.personalPresentationScope
        let generation = UUID()
        func current() -> Bool {
            !Task.isCancelled && scope == state.personalPresentationScope && mailboxEmailTasks[id]?.generation == generation
        }
        let task = Task {
            defer { if mailboxEmailTasks[id]?.generation == generation { mailboxEmailTasks.removeValue(forKey: id) } }
            guard current() else { return }
            do {
                guard let checked = try await operation(), current(),
                      let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) else { return }
                pendingMailboxEmails[index] = checked
                if checked.isFinished { _ = await pendingAssets.remove(checked.attachments) }
                if current() { discardMailbox() }
            } catch is CancellationError {} catch {
                guard current(),
                      let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) else { return }
                pendingMailboxEmails[index].status = .needsCheck
            }
        }
        mailboxEmailTasks[id] = (generation, task)
        return task
    }

    private func dispatchPendingMailboxEmail(_ item: PendingMailboxEmail, delay: Double) {
        let id = item.id
        trackPendingEmailTask(id) { [self] in
            let prepared = try await prepareMailboxInput(item.input, attachments: item.attachments, mailbox: item.mailbox)
            try Task.checkCancellation()
            guard let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) else { return nil }
            let due = Date().addingTimeInterval(max(1, delay))
            pendingMailboxEmails[index].submitted = prepared
            pendingMailboxEmails[index].scheduleAt = due
            let expected = pendingMailboxEmails[index]
            var scheduled: ScheduledBatch
            do {
                scheduled = try await withMailboxOperation(owner: item.mailbox.owner, fencesReads: false) {
                    try await $0.scheduleMailboxEmail(mailbox: item.mailbox, id: id, input: prepared, sendAt: due)
                }
            } catch let error as BasstokAPIError where error.status == 400 || error.status == 422 {
                if !Task.isCancelled, let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) {
                    pendingMailboxEmails[index].status = .rejected
                }
                return nil
            }
            let confirmed = try confirmedMailboxSchedule(scheduled, matching: expected)
            guard let index = pendingMailboxEmails.firstIndex(where: { $0.id == id }) else { return nil }
            pendingMailboxEmails[index].undoUntil = confirmed.undoUntil
            pendingMailboxEmails[index].status = confirmed.status
            guard due.timeIntervalSinceNow <= 15 else { return nil }
            try await Task.sleep(for: .seconds(max(0, due.timeIntervalSinceNow) + 0.1))
            for _ in 0..<6 {
                scheduled = try await withMailboxOperation(owner: item.mailbox.owner, fencesReads: false) {
                    try await $0.scheduledBatch(id: id)
                }
                if scheduled.completedAt != nil || scheduled.cancelledAt != nil { break }
                try await Task.sleep(for: .seconds(1))
            }
            return try await pendingMailboxEmailResult(expected, scheduled: scheduled)
        }
    }

    var cachedInbox: (mailbox: Mailbox, page: MailboxSummaryPage)? {
        guard let state, state.isAuthenticated, !state.accountPresentationUnavailable else { return nil }
        return mailboxInbox(scope: state.personalPresentationScope)
    }


    var needsMailboxSetup: Bool {
        guard let state, state.isAuthenticated, !state.phoneVerificationRequired,
              !state.accountPresentationUnavailable, state.currentMemberIdentity != nil else { return false }
        return missingMailboxScope == state.personalPresentationScope
    }

    func loadMailbox() async throws -> Mailbox {
        guard let state, let owner = state.currentMemberIdentity else { throw CancellationError() }
        let fence = state.presentationPublicationFence()
        let scope = state.personalPresentationScope
        let revision = mailboxAccessRevision
        if let setup = admittedPersonalEmailTask, state.canPublishPresentation(setup.fence) {
            // Route setup can fail after the Mailbox was created. Read its real
            // owner below; mailboxSending retains the actual readiness failure.
            _ = await setup.task.result
        }
        try Task.checkCancellation()
        guard state.canPublishPresentation(fence), scope == state.personalPresentationScope,
              revision == mailboxAccessRevision else { throw CancellationError() }
        let value = try await withMailboxOperation(owner: owner, resource: .metadata) { try await $0.mailbox(owner: owner) }
        storeLoadedMailbox(value, scope: scope)
        return value
    }

    func createMailbox() async throws {
        guard let state, let owner = state.currentMemberIdentity, needsMailboxSetup else { throw CancellationError() }
        let scope = state.personalPresentationScope
        let value = try await withMailboxOperation(owner: owner, fencesReads: false) { api in
            guard self.needsMailboxSetup else { throw CancellationError() }
            return try await api.mailbox(owner: owner, create: true)
        }
        storeLoadedMailbox(value, scope: scope)
    }

    private func storeLoadedMailbox(_ value: Mailbox, scope: PersonalPresentation.Scope) {
        guard scope == state?.personalPresentationScope else { return }
        if missingMailboxScope == scope {
            missingMailboxScope = nil
            // Fence metadata reads that could still return the earlier 404.
            discardMailbox()
        }
        storeMailboxAccounts(mailbox: value, scope: scope)
    }

    func mailboxEmails(_ mailbox: Mailbox, query: MailboxEmailQuery = .init(),
                       before: UInt64? = nil, limit: Int = 50) async throws -> MailboxEmailPage {
        try await withMailboxOperation(owner: mailbox.owner) {
            try await $0.mailboxEmails(mailbox: mailbox, query: query, before: before, limit: limit)
        }
    }

    func mailboxSummaries(_ mailbox: Mailbox, query: MailboxEmailQuery,
                          before: UInt64? = nil, limit: Int = 50) async throws -> MailboxSummaryPage {
        try await withMailboxOperation(owner: mailbox.owner) {
            try await $0.mailboxSummaries(mailbox: mailbox, query: query, before: before, limit: limit)
        }
    }

    func mailboxEmail(_ locator: EmailLocator, mailbox: Mailbox) async throws -> MailboxEmailPresentation {
        try await withMailboxOperation(owner: mailbox.owner, resource: .email) { try await $0.mailboxEmail(locator, mailbox: mailbox) }
    }

    func mailboxEmailUnsubscribe(_ locator: EmailLocator, mailbox: Mailbox,
                                 confirming offer: EmailUnsubscribeView? = nil) async throws -> EmailUnsubscribeView {
        try await withMailboxOperation(owner: mailbox.owner, resource: .email, fencesReads: false) {
            try await $0.mailboxEmailUnsubscribe(locator, mailbox: mailbox, confirming: offer)
        }
    }

    func deleteMailboxEmail(_ locator: EmailLocator, mailbox: Mailbox) async throws {
        guard let state else { throw CancellationError() }
        guard locator.mailbox == mailbox.locator, mailbox.owner == state.currentMemberIdentity else { throw CancellationError() }
        let scope = state.personalPresentationScope
        defer { if scope == state.personalPresentationScope { discardMailbox() } }
        try await withMailboxOperation(owner: mailbox.owner, resource: .email, fencesReads: false) {
            try await $0.deleteMailboxEmail(id: locator.emailID, sequence: locator.sequence)
        }
        let removed = pendingMailboxEmails.filter { pending in
            guard pending.mailbox.locator == locator.mailbox else { return false }
            if pending.destination == locator { return true }
            if case let .sent(value) = pending.status {
                return value.email.id == locator.emailID && value.email.sequence == locator.sequence
            }
            return false
        }.map(\.id)
        for id in removed { mailboxEmailTasks.removeValue(forKey: id)?.task.cancel() }
        pendingMailboxEmails.removeAll { removed.contains($0.id) }
    }

    func changeMailboxEmail(_ locator: EmailLocator, mailbox: Mailbox,
                           change: MailboxEmailChange) async throws -> MailboxEmailPresentation {
        guard let state else { throw CancellationError() }
        guard mailbox.owner == state.currentMemberIdentity else { throw CancellationError() }
        discardMailbox()
        let value = try await withMailboxOperation(owner: mailbox.owner, resource: .email, fencesReads: false) {
            try await $0.changeMailboxEmail(locator, mailbox: mailbox, change: change)
        }
        discardMailbox()
        return value
    }

    private enum OperationResource { case mailbox, metadata, email }

    private func withMailboxOperation<Value: Sendable>(owner: MemberIdentity,
        resource: OperationResource = .mailbox, fencesReads: Bool = true,
        operation: @MainActor @Sendable (BasstokAPI) async throws -> Value) async throws -> Value {
        guard let state, owner == state.currentMemberIdentity else { throw CancellationError() }
        try Task.checkCancellation()
        let fence = state.presentationPublicationFence()
        let scope = state.personalPresentationScope
        let access = mailboxAccessRevision
        let revision = emailRevision
        do {
            let value = try await state.withCurrentMemberSession(admittedUnder: fence) { captured in
                guard scope == state.personalPresentationScope, access == self.mailboxAccessRevision,
                      owner == state.currentMemberIdentity else { throw CancellationError() }
                return try await operation(captured)
            }
            guard scope == state.personalPresentationScope, access == mailboxAccessRevision, owner == state.currentMemberIdentity,
                  !fencesReads || revision == emailRevision else { throw CancellationError() }
            return value
        } catch {
            // The exact Email may
            // have been erased while the remaining Mailbox stays available.
            guard scope == state.personalPresentationScope, access == mailboxAccessRevision,
                  owner == state.currentMemberIdentity else { throw CancellationError() }
            if let failure = error as? BasstokAPIError, failure.isDefinitivePresentationClosure,
               !(resource == .email && failure.status == 404) {
                if resource == .metadata, failure.status == 404, failure.code == "not_found" {
                    guard revision == emailRevision else { throw CancellationError() }
                    if missingMailboxScope != scope {
                        closeMailbox()
                        missingMailboxScope = scope
                    }
                } else {
                    closeMailbox()
                }
            }
            throw error
        }
    }

}


@MainActor @Observable
final class MailboxEmailRead {
    private(set) var mailbox: Mailbox?
    private(set) var items: [MailboxSummary] = []
    private(set) var details: [MailboxEmailPresentation] = []
    private(set) var nextBefore: UInt64?
    private(set) var scope: PersonalPresentation.Scope?
    private(set) var query = MailboxEmailQuery()
    private(set) var loaded = false
    private(set) var busy = false
    private(set) var failed = false
    private(set) var capacityReached = false
    var labels: [Label] = []
    private var accessRevision: UInt64 = 0
    private var generation = UUID()
    private var inventory: (revision: UInt64, empty: Bool)?
    private var emptyReads: (revision: UInt64, queries: [MailboxEmailQuery])?
    private var filingID: UUID?

    struct FilingProjection {
        fileprivate let id: UUID
        fileprivate let scope: PersonalPresentation.Scope
        fileprivate let query: MailboxEmailQuery
        fileprivate let items: [MailboxSummary]
    }

    // Navigation consumes the retained inventory, never a newly starting GET.
    func prefersInbox(in state: AppState) -> Bool {
        guard state.isAuthenticated, !state.accountPresentationUnavailable else { return false }
        if state.personalPresentation.mailbox.pendingMailboxEmails.contains(where: { $0.mailbox.owner == state.currentMemberIdentity && !$0.isFinished }) { return true }
        guard canPresent(in: state) else { return true }
        return inventory?.empty != true
    }

    private func matches(_ item: MailboxSummary) -> Bool {
        let organization = item.organization
        return (query.folder == nil || organization.folder == query.folder) &&
            (query.read == nil || organization.read == query.read) &&
            (query.starred == nil || organization.starred == query.starred) &&
            (query.labelID.map { organization.labelIDs.contains($0) } ?? true)
    }

    func project(_ changes: [(MailboxSummary, MailboxEmailChange)], state: AppState) -> FilingProjection? {
        guard canPresent(in: state), filingID == nil, !changes.isEmpty,
              changes.allSatisfy({ items.contains($0.0) && !$0.0.isDraft }), let scope else { return nil }
        suspendReads()
        let projection = FilingProjection(id: UUID(), scope: scope, query: query, items: items)
        filingID = projection.id
        for (item, change) in changes {
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { continue }
            let previous = item.organization
            var folder = previous.folder, read = previous.read, starred = previous.starred, labelIDs = previous.labelIDs
            switch change {
            case .folder(let value): folder = value
            case .read(let value): read = value
            case .star(let value): starred = value
            case .labels(let value): labelIDs = value
            }
            items[index].organization = .init(folder: folder, read: read, starred: starred, labelIDs: labelIDs)
        }
        items.removeAll { !matches($0) }
        return projection
    }

    // Restore only unconfirmed changes. Earlier successful items in a bulk
    // action keep their actual server result if a later mutation fails.
    func finish(_ projection: FilingProjection, confirmed: [MailboxEmailPresentation],
                unavailable: EmailLocator? = nil, state: AppState) {
        guard filingID == projection.id else { return }
        filingID = nil
        guard projection.scope == state.personalPresentationScope,
              canPresent(in: state), query == projection.query else { return }
        items = projection.items.map { original in
            var row = original
            if let value = confirmed.first(where: { $0.id == row.id && $0.email.sequence == row.sequence }) {
                row.organization = value.email.organization
            }
            return row
        }.filter { item in matches(item) && !(mailbox.map { item.locator(in: $0) == unavailable } ?? false) }
        if query == MailboxEmailQuery(), let mailbox {
            state.personalPresentation.mailbox.storeMailboxInbox(.init(items: items, nextBefore: nextBefore), mailbox: mailbox, scope: projection.scope)
        }
    }

    func suspendReads() { generation = UUID(); busy = false }

    func clear(failed: Bool = false) {
        suspendReads()
        mailbox = nil; items = []; details = []; nextBefore = nil; scope = nil
        loaded = false; capacityReached = false; self.failed = failed
        labels = []; filingID = nil
        inventory = nil; emptyReads = nil
    }

    private func current(_ state: AppState, generation: UUID) -> Bool {
        self.generation == generation && state.isAuthenticated && !state.phoneVerificationRequired &&
            !state.accountPresentationUnavailable && scope == state.personalPresentationScope &&
            accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision
    }

    func canPresent(in state: AppState) -> Bool {
        current(state, generation: generation) &&
            mailbox?.owner == state.currentMemberIdentity
    }

    // This is a current read fact, never an
    // onboarding flag. Inbox emptiness alone says nothing about other folders.
    func hasEmptyInventory(in state: AppState) -> Bool {
        canPresent(in: state) && inventory?.revision == state.personalPresentation.mailbox.emailRevision && inventory?.empty == true
    }

    // Reuse the existing current
    // revision facts across navigation without making a folder prove global
    // emptiness. Only bounded query identities are retained, never Email copies.
    func hasEmptyRead(for query: MailboxEmailQuery, in state: AppState) -> Bool {
        canPresent(in: state) && emptyReads?.revision == state.personalPresentation.mailbox.emailRevision &&
            emptyReads?.queries.contains(query) == true
    }

    // Ordinary Email inventory cannot
    // prove Send Later empty. Reuse the pending-send owner's successful read.
    func hasPendingScheduledRead(in state: AppState) -> Bool {
        canPresent(in: state) && state.personalPresentation.mailbox.scheduledMailboxEmails(currentRevision: true)?
            .contains { $0.completedAt == nil && $0.cancelledAt == nil } == true
    }

    func hasEmptyScheduledRead(in state: AppState) -> Bool {
        let mailbox = state.personalPresentation.mailbox
        return canPresent(in: state) && mailbox.scheduledMailboxEmails(currentRevision: true)?
            .allSatisfy { $0.completedAt != nil || $0.cancelledAt != nil } == true &&
            mailbox.pendingMailboxEmails.allSatisfy(\.isFinished)
    }

    private func readPage<Row>(_ state: AppState, before: UInt64?, generation: UUID,
                               fetch: (UInt64?) async throws -> MailboxPage<Row>) async throws -> MailboxPage<Row> {
        var before = before
        var emptyPages = 0
        while true {
            let page = try await fetch(before)
            try Task.checkCancellation()
            guard current(state, generation: generation) else { throw CancellationError() }
            emptyPages += 1
            guard page.items.isEmpty, let next = page.nextBefore, emptyPages < 8 else { return page }
            before = next
        }
    }

    @discardableResult
    func load(_ state: AppState, query: MailboxEmailQuery, mailbox provided: Mailbox? = nil, more: Bool = false,
              explicitlyRequested: Bool = true) async -> Bool {
        guard !Task.isCancelled, filingID == nil else { return false }
        guard state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable,
              state.currentMemberIdentity != nil else { clear(); return false }
        let scope = state.personalPresentationScope
        let revision = state.personalPresentation.mailbox.emailRevision
        var inventory = canPresent(in: state) ? self.inventory : nil
        if self.scope != scope || accessRevision != state.personalPresentation.mailbox.mailboxAccessRevision {
            clear()
        } else if self.query != query {
            // Changing the visible collection replaces its rows, not the same
            // owner's successful folder, inventory or scheduled-send reads.
            suspendReads()
            items = []; details = []; nextBefore = nil; loaded = false; capacityReached = false; failed = false
        }
        if emptyReads?.revision != revision { emptyReads = nil }
        if !loaded {
            if query == MailboxEmailQuery(), let cached = state.personalPresentation.mailbox.cachedInbox {
                mailbox = cached.mailbox; items = cached.page.items; nextBefore = cached.page.nextBefore; loaded = true
            }
        }
        let generation = UUID()
        self.generation = generation
        self.scope = scope; self.query = query
        accessRevision = state.personalPresentation.mailbox.mailboxAccessRevision
        busy = true; failed = false
        defer { if self.generation == generation { busy = false } }
        do {
            let mailbox: Mailbox
            if let provided { mailbox = provided }
            else { mailbox = try await state.personalPresentation.mailbox.loadMailbox() }
            guard mailbox.owner == state.currentMemberIdentity else { throw BasstokTransportError.invalidResponse }
            let before = more ? nextBefore : nil
            if query.threadID != nil {
                let page = try await readPage(state, before: before, generation: generation) {
                    try await state.personalPresentation.mailbox.mailboxEmails(mailbox, query: query, before: $0)
                }
                let combined = more ? details + page.items.filter { value in !details.contains { $0.id == value.id } } : page.items
                guard combined.count <= 1000,
                      combined.reduce(0, { $0 + $1.email.body.utf8.count + $1.email.subject.utf8.count }) <= 32 * 1024 * 1024 else {
                    capacityReached = true
                    return false
                }
                self.mailbox = mailbox; details = combined; nextBefore = page.nextBefore; loaded = true; capacityReached = false
                return true
            }
            let page = try await readPage(state, before: before, generation: generation) {
                try await state.personalPresentation.mailbox.mailboxSummaries(mailbox, query: query, before: $0)
            }
            let combined = more ? items + page.items.filter { value in !items.contains { $0.id == value.id } } : page.items
            guard combined.count <= 1000,
                  combined.reduce(0, { $0 + $1.snippet.utf8.count + $1.subject.utf8.count }) <= 32 * 1024 * 1024 else {
                capacityReached = true
                self.inventory = nil; emptyReads?.queries.removeAll { $0 == query }
                return false
            }
            if !combined.isEmpty { inventory = (revision, false) }
            else if query == MailboxEmailQuery(folder: nil), page.nextBefore == nil { inventory = (revision, true) }
            else if inventory?.empty != true || inventory?.revision != revision,
                    query == MailboxEmailQuery(), page.nextBefore == nil {
                // A later empty Inbox invalidates a remembered nonempty fact.
                // Deleted history can leave empty pages: follow their bounded
                // continuation just as the ordinary Inbox does. Only a terminal
                // unfiltered result proves wholly empty; one Email disproves it.
                do {
                    let all = try await readPage(state, before: nil, generation: generation) {
                        try await state.personalPresentation.mailbox.mailboxSummaries(mailbox, query: .init(folder: nil), before: $0, limit: 1)
                    }
                    if !all.items.isEmpty { inventory = (revision, false) }
                    else if all.nextBefore == nil { inventory = (revision, true) }
                } catch {
                    guard !(error is CancellationError), !Task.isCancelled, current(state, generation: generation) else { return false }
                    if (error as? BasstokAPIError).map({ [401, 403, 404, 421].contains($0.status) }) == true { throw error }
                    // Optional setup presentation cannot turn an unknown
                    // inventory into an empty mailbox or hide a valid Inbox.
                }
            }
            guard current(state, generation: generation), !Task.isCancelled else { return false }
            self.mailbox = mailbox; items = combined; nextBefore = page.nextBefore; loaded = true; capacityReached = false
            self.inventory = state.personalPresentation.mailbox.emailRevision == revision ? inventory : nil
            if state.personalPresentation.mailbox.emailRevision == revision {
                var queries = emptyReads?.queries ?? []
                queries.removeAll { $0 == query }
                if query.query.isEmpty, query.read == nil, query.threadID == nil,
                   combined.isEmpty, page.nextBefore == nil {
                    queries.append(query)
                }
                emptyReads = (revision, Array(queries.suffix(64)))
            }
            if query == MailboxEmailQuery() {
                state.personalPresentation.mailbox.storeMailboxInbox(.init(items: items, nextBefore: nextBefore), mailbox: mailbox, scope: scope)
            }
            return true
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, self.generation == generation, scope == state.personalPresentationScope else { return false }
            if accessRevision != state.personalPresentation.mailbox.mailboxAccessRevision ||
                (error as? BasstokAPIError).map({ [401, 403, 404, 421].contains($0.status) }) == true {
                clear(failed: true)
                return false
            }
            failed = shouldPresentReadRefreshFailure(error, hasSavedData: loaded, explicitlyRequested: explicitlyRequested)
            if failed { emptyReads?.queries.removeAll { $0 == query } }
            return false
        }
    }

    func replace(_ value: MailboxEmailPresentation) {
        if let index = details.firstIndex(where: { $0.id == value.id }) { details[index] = value }
    }
}

struct MailboxThreadView: View {
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let revision: UInt64
    }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let destination: EmailLocator
    var exact = false
    let showsColumns: Bool
    let closeReader: (() -> Void)?
    let newEmail: ((Mailbox) -> Void)?
    var onDeleted: ([EmailLocator]) -> Void = { _ in }
    @State private var model = MailboxEmailRead()
    @State private var failed = false
    @State private var marking: [String: UUID] = [:]
    @State private var readTasks: [String: Task<Void, Never>] = [:]
    @State private var anchor: MailboxEmailPresentation?
    @State private var loadGeneration = UUID()
    @State private var deletion: MailboxDeletionSelection?
    @State private var filingTask: Task<Void, Never>?
    @State private var composing = false
    private struct MoveSelection: Identifiable {
        let id = UUID()
        let email: Email
        let mailbox: Mailbox
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let accessRevision: UInt64
    }
    @State private var movingSelection: MoveSelection?

    // Exact readers act on their requested Email; an ordinary thread acts on
    // its latest Email. Earlier expanded Emails keep their own reply actions.
    private var actionEmail: Email? {
        exact ? emails.first { $0.id == destination.emailID } : emails.last
    }

    init(destination: EmailLocator, exact: Bool = false, showsColumns: Bool = false, closeReader: (() -> Void)? = nil,
         newEmail: ((Mailbox) -> Void)? = nil,
         onDeleted: @escaping ([EmailLocator]) -> Void = { _ in }) {
        self.destination = destination; self.exact = exact; self.onDeleted = onDeleted
        self.showsColumns = showsColumns
        self.closeReader = closeReader
        self.newEmail = newEmail
    }

    private var emails: [Email] {
        guard model.canPresent(in: state) else { return [] }
        var items = model.details
        if exact, let anchor, anchor.threadID == model.query.threadID, !items.contains(where: { $0.id == anchor.id }) { items.append(anchor) }
        return items.map(\.email).sorted { $0.sequence < $1.sequence }
    }
    private var heading: String {
        var title = emails.last?.subject ?? ""
        for _ in 0..<16 {
            let prefix = ["re:", "fw:", "fwd:"].first { title.lowercased().hasPrefix($0) }
            guard let prefix else { break }
            title = String(title.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return title.isEmpty ? localized("No subject") : title
    }

    @State private var shareFailure: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    if let shareFailure { Text(shareFailure).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16).accessibilityIdentifier("email-share-error") }
                    if (failed || model.failed) && emails.isEmpty {
                        ContentUnavailableView {
                            SwiftUI.Label(localized("Email unavailable"), systemImage: "envelope.badge")
                        } actions: { Button(localized("Try again")) { Task { await load() } } }
                    }
                    if let mailbox = model.mailbox, model.canPresent(in: state) {
                        if model.nextBefore != nil {
                            Button(localized("Load earlier email")) {
                                Task { await model.load(state, query: model.query, mailbox: mailbox, more: true) }
                            }.disabled(model.busy || model.capacityReached).accessibilityIdentifier("email-load-earlier")
                        }
                        if emails.count > 1 {
                            Text(verbatim: heading).font(.title3.bold()).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 16).padding(.vertical, 12).accessibilityIdentifier("email-thread-subject")
                        }
                        ForEach(emails) { email in
                            MailboxEmailRow(message: email, mailbox: mailbox,
                                initiallyExpanded: email.id == (exact ? destination.emailID : emails.last?.id),
                                isLatest: email.id == emails.last?.id,
                                subjectHeading: emails.count == 1 ? heading : nil,
                                replyAll: (model.details.first { $0.id == email.id } ?? anchor)?.replyAll,
                                onTrash: { moveToTrash($0, mailbox: mailbox) },
                                onDelete: { deletion = MailboxDeletionSelection(mailbox: mailbox, emails: [$0], state: state) },
                                onBodyVisibilityChange: { visible in
                                    if visible { markRead(email, mailbox: mailbox) }
                                    else { readTasks[email.id]?.cancel() }
                                })
                            .id(email.id)
                        }

                    }
                    if !emails.isEmpty, failed || model.failed {
                        Button(localized("Try again")) { Task { await load() } }
                            .font(.footnote).accessibilityIdentifier("email-reader-retry")
                    }
                    if model.capacityReached { Text(localized("Use Search to find earlier email.")).font(.footnote).foregroundStyle(.secondary) }
                }.padding(.bottom, 16)
            }
            .background(.background)
            .modifier(EmailContactPhotoWindow())
            .defaultScrollAnchor(.top, for: .initialOffset)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar(showsColumns ? .automatic : .hidden, for: .tabBar)
            .toolbar {
                if let mailbox = model.mailbox, model.canPresent(in: state) {
                    ToolbarItem(placement: .topBarTrailing) {
                        MailboxShareButton(emails: emails, mailbox: mailbox,
                            individualEmail: emails.first(where: { $0.id == destination.emailID }) ?? emails.last,
                            onFailure: { shareFailure = $0 })
                        .accessibilityLabel(localized("Share email")).accessibilityIdentifier("email-share")
                    }
                    if let email = actionEmail, email.savedDraft == nil {
                        ToolbarItemGroup(placement: showsColumns ? .topBarTrailing : .bottomBar) {
                            Button {
                                if email.organization.folder == .trash {
                                    deletion = MailboxDeletionSelection(mailbox: mailbox, emails: [email], state: state)
                                } else { moveToTrash(email, mailbox: mailbox) }
                            } label: {
                                SwiftUI.Label(localized(email.organization.folder == .trash ? "Delete Permanently" : "Trash"), systemImage: "trash")
                            }
                            .tint(.primary).accessibilityIdentifier("email-reader-trash")
                            .disabled(filingTask != nil)
                            Button {
                                movingSelection = MoveSelection(email: email, mailbox: mailbox,
                                    scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
                                    accessRevision: state.personalPresentation.mailbox.mailboxAccessRevision)
                            } label: { SwiftUI.Label(localized("Move Message"), systemImage: "folder") }
                            .tint(.primary).accessibilityIdentifier("email-reader-move")
                            .disabled(filingTask != nil)
                            MailboxReplyActions(mailbox: mailbox, email: email,
                                replyAll: (model.details.first { $0.id == email.id } ?? anchor)?.replyAll,
                                onTrash: { moveToTrash($0, mailbox: mailbox) },
                                onDelete: { deletion = MailboxDeletionSelection(mailbox: mailbox, emails: [$0], state: state) },
                                onFilingFailure: { if $0 { shareFailure = localized("Couldn’t update this email") } },
                                toolbar: true)
                                .tint(.primary).accessibilityIdentifier("email-reader-reply")
                            if !showsColumns { Spacer() }
                            Button(localized("New Email"), systemImage: "square.and.pencil") {
                                if let newEmail { newEmail(mailbox) } else { composing = true }
                            }
                                .tint(.primary).accessibilityIdentifier("email-reader-compose")
                        }
                    }
                }
            }
            .sheet(isPresented: $composing) {
                if let mailbox = model.mailbox, model.canPresent(in: state) {
                    NavigationStack { MailboxEmailComposer(mailbox: mailbox) }
                }
            }
            .sheet(item: $movingSelection) { captured in
                MailboxMovePicker(displays: [MailboxEmailDisplay(email: captured.email)], ownerAccountID: captured.mailbox.owner.accountID,
                    onCancel: { movingSelection = nil }) { folder in
                    movingSelection = nil
                    guard captured.scope == state.personalPresentationScope,
                          captured.authorization == state.sessionAuthorizationContextID,
                          captured.accessRevision == state.personalPresentation.mailbox.mailboxAccessRevision,
                          captured.mailbox.locator == destination.mailbox else { return }
                    move(captured.email, mailbox: captured.mailbox, to: folder)
                }
            }
            .environment(\.assetOwnerAccountID, destination.mailbox.accountID)
            .task(id: ReadIdentity(scope: state.personalPresentationScope, revision: state.personalPresentation.mailbox.emailRevision)) {
                await load(explicitlyRequested: false)
                guard exact, model.canPresent(in: state), !Task.isCancelled else { return }
                proxy.scrollTo(destination.emailID, anchor: .top)
            }
            .modifier(MailboxDeleteConfirmation(selection: $deletion) { confirmed, unconfirmed in
                onDeleted(confirmed)
                if unconfirmed { shareFailure = localized("Deletion wasn’t confirmed. Refresh email before trying again.") }
                if confirmed.contains(where: { $0.emailID == destination.emailID }) { close() }
                else { Task { await load() } }
            })
            .onDisappear { loadGeneration = UUID(); model.suspendReads(); cancelReads(); filingTask?.cancel() }
            .onChange(of: state.personalPresentationScope) { clearReadPresentation() }
            .onChange(of: state.sessionAuthorizationContextID) { movingSelection = nil; composing = false }
            .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clearReadPresentation(); failed = true }
            .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { clearReadPresentation() } }
        }
    }

    private func close() {
        if let closeReader { closeReader() } else { dismiss() }
    }

    private func clearReadPresentation() {
        loadGeneration = UUID(); model.clear(); anchor = nil; cancelReads()
        movingSelection = nil; composing = false; deletion = nil; filingTask?.cancel()
    }

    private func load(explicitlyRequested: Bool = true) async {
        let generation = UUID(); loadGeneration = generation
        let scope = state.personalPresentationScope
        let access = state.personalPresentation.mailbox.mailboxAccessRevision
        failed = false
        do {
            let mailbox = try await state.personalPresentation.mailbox.loadMailbox()
            guard mailbox.locator == destination.mailbox else { throw BasstokTransportError.invalidResponse }
            let point = try await state.personalPresentation.mailbox.mailboxEmail(destination, mailbox: mailbox)
            guard scope == state.personalPresentationScope, access == state.personalPresentation.mailbox.mailboxAccessRevision,
                  loadGeneration == generation, !Task.isCancelled else { return }
            let replaced = await model.load(state, query: .init(folder: nil, threadID: point.threadID), mailbox: mailbox,
                explicitlyRequested: explicitlyRequested)
            guard replaced, model.canPresent(in: state), loadGeneration == generation, !Task.isCancelled else { return }
            anchor = point
        } catch {
            guard scope == state.personalPresentationScope, loadGeneration == generation, !Task.isCancelled else { return }
            if access != state.personalPresentation.mailbox.mailboxAccessRevision ||
                (error as? BasstokAPIError).map({ [401, 403, 404, 421].contains($0.status) }) == true {
                clearReadPresentation(); failed = true
            } else {
                failed = shouldPresentReadRefreshFailure(error, hasSavedData: model.loaded && model.canPresent(in: state),
                    explicitlyRequested: explicitlyRequested)
            }
        }
    }
    private func markRead(_ email: Email, mailbox: Mailbox) {
        guard scenePhase == .active, !email.organization.read, marking[email.id] == nil, model.canPresent(in: state) else { return }
        let scope = state.personalPresentationScope
        let job = UUID()
        marking[email.id] = job
        readTasks[email.id] = Task {
            defer {
                if marking[email.id] == job { marking[email.id] = nil; readTasks[email.id] = nil }
            }
            do {
                try Task.checkCancellation()
                guard scope == state.personalPresentationScope, scenePhase == .active else { return }
                let value = try await state.personalPresentation.mailbox.changeMailboxEmail(email.locator(in: mailbox), mailbox: mailbox, change: .read(true))
                guard scope == state.personalPresentationScope else { return }
                model.replace(value)
                if anchor?.id == value.id { anchor = value }
                await state.refreshNotificationUnreadCounts()
            } catch {}
        }
    }
    private func moveToTrash(_ email: Email, mailbox: Mailbox) {
        move(email, mailbox: mailbox, to: .trash)
    }
    private func move(_ email: Email, mailbox: Mailbox, to folder: EmailFolder) {
        guard filingTask == nil, email.organization.folder != folder, email.savedDraft == nil,
              model.canPresent(in: state), mailbox.locator == destination.mailbox else { return }
        let scope = state.personalPresentationScope, authorization = state.sessionAuthorizationContextID
        let access = state.personalPresentation.mailbox.mailboxAccessRevision
        filingTask = Task {
            defer { filingTask = nil }
            do {
                _ = try await state.personalPresentation.mailbox.changeMailboxEmail(email.locator(in: mailbox), mailbox: mailbox, change: .folder(folder))
                guard scope == state.personalPresentationScope, authorization == state.sessionAuthorizationContextID,
                      access == state.personalPresentation.mailbox.mailboxAccessRevision, !Task.isCancelled else { return }
                close()
            } catch {
                if scope == state.personalPresentationScope, authorization == state.sessionAuthorizationContextID,
                   access == state.personalPresentation.mailbox.mailboxAccessRevision, !Task.isCancelled {
                    shareFailure = localized("Couldn’t update this email")
                }
            }
        }
    }
    private func cancelReads() {
        for task in readTasks.values { task.cancel() }
        readTasks = [:]; marking = [:]
    }
}

// Shared native confirmation for list selection and an exact Email in the reader.
struct MailboxDeleteConfirmation: ViewModifier {
    @Environment(AppState.self) private var state
    @Binding var selection: MailboxDeletionSelection?
    var onFinish: ([EmailLocator], Bool) -> Void
    @State private var busy = false
    @State private var operation: Task<Void, Never>?

    func body(content: Self.Content) -> some View {
        let captured = selection
        content
            .disabled(busy)
            .confirmationDialog(localized("Delete email permanently?"), isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }), titleVisibility: .visible) {
                if let captured {
                    Button(localized("Delete Permanently"), role: .destructive) { erase(captured) }
                        .accessibilityIdentifier("email-delete-permanently-confirm")
                }
                Button(localized("Cancel"), role: .cancel) { selection = nil }
            } message: {
                Text(localized("This permanently removes the selected email from this Basstok mailbox. Copies elsewhere are unchanged."))
            }
            .onChange(of: state.personalPresentationScope) { cancel() }
            .onChange(of: state.sessionAuthorizationContextID) { cancel() }
            .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { cancel() }
            .onDisappear { cancel() }
    }
    private func cancel() { selection = nil; operation?.cancel(); operation = nil }
    private func erase(_ captured: MailboxDeletionSelection) {
        guard !busy, captured.isCurrent(in: state) else { selection = nil; return }
        selection = nil; busy = true
        operation = Task {
            defer { busy = false; operation = nil }
            var confirmed: [EmailLocator] = []
            do {
                for email in captured.emails {
                    try Task.checkCancellation()
                    guard captured.isCurrent(in: state) else { return }
                    try await state.personalPresentation.mailbox.deleteMailboxEmail(email, mailbox: captured.mailbox)
                    guard captured.isCurrent(in: state) else { return }
                    confirmed.append(email)
                }
                onFinish(confirmed, false)
            } catch {
                if captured.isCurrent(in: state), !Task.isCancelled { onFinish(confirmed, true) }
            }
        }
    }
}


struct MailboxReplyActions: View {
    @Environment(AppState.self) private var state
    let mailbox: Mailbox
    let email: Email
    var thread = false
    var replyAll: MailboxReplyTargets? = nil
    var onTrash: ((Email) -> Void)? = nil
    var onDelete: ((Email) -> Void)? = nil
    var onFilingFailure: (Bool) -> Void = { _ in }
    var toolbar = false

    var body: some View {
        Menu {
            NavigationLink {
                MailboxEmailComposer(mailbox: mailbox, reply: email)
            } label: { SwiftUI.Label(localized("Reply"), systemImage: "arrowshape.turn.up.left") }
                .accessibilityIdentifier(thread ? "email-thread-reply" : "email-reply-" + email.id)
            if let replyAll {
                NavigationLink {
                    MailboxEmailComposer(mailbox: mailbox, reply: email, replyAll: replyAll)
                } label: { SwiftUI.Label(localized("Reply All"), systemImage: "arrowshape.turn.up.left.2") }
                    .accessibilityIdentifier("email-reply-all-" + email.id)
            }
            NavigationLink {
                MailboxEmailComposer(mailbox: mailbox, initialDraft: MailboxEmailDraft.forwarding(email))
            } label: { SwiftUI.Label(localized("Forward"), systemImage: "arrowshape.turn.up.right") }
                .accessibilityIdentifier(thread ? "email-thread-forward" : "email-forward-" + email.id)
            Divider()
            MailboxStarButton(message: email, mailbox: mailbox, onFailure: onFilingFailure)
            if email.savedDraft == nil, onTrash != nil || onDelete != nil {
                Divider()
                if email.organization.folder == .trash, let onDelete {
                    Button(NativeFilingPresentation.deletePermanently.title, systemImage: NativeFilingPresentation.deletePermanently.symbol, role: .destructive) { onDelete(email) }
                        .tint(NativeFilingPresentation.deletePermanently.tint).accessibilityIdentifier("email-reader-delete-" + email.id)
                } else if email.organization.folder != .trash, let onTrash {
                    Button(NativeFilingPresentation.delete.title, systemImage: NativeFilingPresentation.delete.symbol, role: .destructive) { onTrash(email) }
                        .tint(NativeFilingPresentation.delete.tint).accessibilityIdentifier("email-reader-trash-" + email.id)
                }
            }
        } label: {
            SwiftUI.Label(localized("Reply or forward"), systemImage: "arrowshape.turn.up.left")
                .labelStyle(.iconOnly)
                .frame(minWidth: toolbar ? nil : 44, minHeight: toolbar ? nil : 44)
        }
        .accessibilityIdentifier("email-actions-" + email.id)
        .disabled(!state.isAuthenticated || state.accountPresentationUnavailable || mailbox.owner != state.currentMemberIdentity)
    }
}


struct MailboxEmailRow: View {
    let message: Email
    let mailbox: Mailbox
    var initiallyExpanded = true
    var isLatest = false
    var subjectHeading: String? = nil
    var replyAll: MailboxReplyTargets? = nil
    var onTrash: ((Email) -> Void)? = nil
    var onDelete: ((Email) -> Void)? = nil
    var onBodyVisibilityChange: (Bool) -> Void = { _ in }
    @State private var filingFailed = false

    var body: some View {
        MailboxEmailContent(display: MailboxEmailDisplay(email: message), ownerAccountID: mailbox.owner.accountID,
            initiallyExpanded: initiallyExpanded, isLatest: isLatest, subjectHeading: subjectHeading,
            filingFailure: filingFailed ? localized("Couldn’t update this email") : nil,
            onBodyVisibilityChange: onBodyVisibilityChange) {
            MailboxReplyActions(mailbox: mailbox, email: message, thread: isLatest, replyAll: replyAll,
                onTrash: onTrash, onDelete: onDelete, onFilingFailure: { filingFailed = $0 })
        } notice: {
            if let outgoing = message.outgoing, outgoing.status != .accepted {
                Text(outgoing.status.text).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                    .accessibilityIdentifier("email-outgoing-status-" + message.id)
            }
            if let historical = message.historical {
                Text(historical.presentation).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
                    .accessibilityIdentifier("email-historical-source-" + message.id)
            }
            if message.received != nil {
                MailboxUnsubscribeButton(mailbox: mailbox, email: message).padding(.horizontal, 16)
            }
        } attachments: {
            ForEach(message.assets, id: \.id) { FaxEmailAttachment(reference: $0, email: message, mailbox: mailbox) }
        }
    }
}

// The ordinary reader owns disclosure and rich body layout for both recorded
// Email and accepted sends. Actions and attachments retain their actual owners.
struct MailboxEmailContent<Actions: View, Notice: View, Attachments: View>: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let display: MailboxEmailDisplay
    let ownerAccountID: String
    var initiallyExpanded = true
    var isLatest = false
    var subjectHeading: String? = nil
    var filingFailure: String? = nil
    var onBodyVisibilityChange: (Bool) -> Void = { _ in }
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let notice: () -> Notice
    @ViewBuilder let attachments: () -> Attachments
    private enum BodyDisclosure { case automatic, expanded, collapsed }
    @State private var bodyDisclosure = BodyDisclosure.automatic
    @State private var showsAddressDetails = false
    @State private var showsFullBody = false
    @State private var showsQuotedText = false

    private var presentation: EmailBodyPresentation { EmailBodyPresentation(display.body) }
    private var bodyText: String { presentation.current }
    private var longBody: Bool { bodyText.count > 240 || bodyText.filter({ $0 == "\n" }).count > 6 }
    private var showsBody: Bool {
        switch bodyDisclosure { case .automatic: initiallyExpanded; case .expanded: true; case .collapsed: false }
    }

    private var senderMetadataLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline))
    }

    // Apple Mail: compact sender/recipient disclosure, then subject and body.
    // Each Email keeps its exact reply menu alongside the reader's bottom
    // toolbar. The reader hides root tabs; there are no inline Reply panels.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                EmailAvatar(name: display.counterpart, address: display.showsRecipient ? display.recipient : EmailAddressPresentation(display.sender).address,
                    brandAssetID: display.brandAssetID, contactAddress: display.contactPhotoAddress)
                    .environment(\.assetOwnerAccountID, ownerAccountID)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Button { bodyDisclosure = showsBody ? .collapsed : .expanded } label: {
                        senderMetadataLayout {
                            Text(verbatim: display.counterpart).font(.body.weight(.semibold)).foregroundStyle(.primary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("email-counterpart-" + display.accessibilityKey)
                            Text(display.date.basstokRelativeText).font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
                                .accessibilityIdentifier("email-relative-date-" + display.accessibilityKey)
                        }.frame(minHeight: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("email-toggle-message-" + display.accessibilityKey)
                    .accessibilityValue(localized(showsBody ? "Expanded" : "Collapsed"))
                    if showsBody {
                        Button { showsAddressDetails.toggle() } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: display.recipientLine)
                                    .lineLimit(showsAddressDetails || dynamicTypeSize.isAccessibilitySize ? nil : 1)
                                if showsAddressDetails {
                                    Spacer(minLength: 8)
                                    Text(localized("Hide")).foregroundStyle(.tint).fixedSize()
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold)).fixedSize()
                                        .accessibilityHidden(true)
                                }
                            }.font(.subheadline).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .accessibilityLabel(localized(showsAddressDetails ? "Hide email details" : "Show email details"))
                            .accessibilityIdentifier("email-address-details-" + display.accessibilityKey)
                            .accessibilityValue(localized(showsAddressDetails ? "Expanded" : "Collapsed"))
                    } else {
                        Text(verbatim: display.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                actions()
            }.padding(.horizontal, 16).padding(.vertical, 12)
            if let filingFailure {
                Text(filingFailure).font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).accessibilityIdentifier("email-filing-error-" + display.accessibilityKey)
            }
            if showsBody {
                if showsAddressDetails { addressDetails }
                notice()
                if let subjectHeading {
                    Text(verbatim: subjectHeading).font(.title3.bold())
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 12)
                        .overlay(alignment: .top) { Divider().padding(.horizontal, 16) }
                        .accessibilityIdentifier("email-thread-subject")
                }
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(bodyContent(bodyText)).textSelection(.enabled)
                            .lineLimit(!longBody || showsFullBody || dynamicTypeSize.isAccessibilitySize ? nil : 12)
                        if longBody, !dynamicTypeSize.isAccessibilitySize {
                            Button(localized(showsFullBody ? "Show less" : "Show entire message")) { showsFullBody.toggle() }
                                .font(.footnote).accessibilityIdentifier("email-expand-body-" + display.accessibilityKey)
                        }
                        if let quoted = presentation.quoted {
                            DisclosureGroup(isExpanded: $showsQuotedText) {
                                Text(bodyContent(quoted)).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            } label: {
                                Text(localized("Quoted text")).font(.footnote).frame(minHeight: 44)
                            }.accessibilityIdentifier("email-quoted-text-" + display.accessibilityKey)
                        }
                    }
                    .accessibilityIdentifier("email-body-" + display.accessibilityKey)
                    .onScrollVisibilityChange(threshold: 0.5) { visible in onBodyVisibilityChange(visible) }
                    .onDisappear { onBodyVisibilityChange(false) }
                    // Received files retain their own file controls and native preview;
                    // neither the document nor its filename becomes authored body text.
                    attachments()
                }.frame(maxWidth: .infinity, alignment: .leading).padding(16).font(.body)
            }
            if !isLatest { Divider().padding(.leading, 16) }
        }.frame(maxWidth: .infinity, alignment: .leading).background(.background)
            .accessibilityElement(children: .contain).accessibilityIdentifier("email-message-" + display.accessibilityKey)
    }

    private func bodyContent(_ text: String) -> AttributedString {
        display.bodyFormat == .markdown ? memberMarkdown(text, baseURL: state.connection?.baseURL) : AttributedString(text)
    }

    // Folder is the exact email's current
    // filing, not the search/list destination from which this reader opened.
    private var addressDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: localized("From: {0}", display.sender)).accessibilityIdentifier("email-sender-" + display.accessibilityKey)
            Text(verbatim: localized("To: {0}", display.recipient)).accessibilityIdentifier("email-recipient-" + display.accessibilityKey)
            if let cc = display.cc, !cc.isEmpty {
                Text(verbatim: localized("Cc: {0}", cc)).accessibilityIdentifier("email-cc-" + display.accessibilityKey)
            }
            if display.cc == "" {
                Text(localized("Cc header could not be displayed.")).accessibilityIdentifier("email-cc-unsupported-" + display.accessibilityKey)
            }
            if !display.bcc.isEmpty {
                Text(verbatim: localized("Bcc: {0}", display.bcc)).accessibilityIdentifier("email-bcc-" + display.accessibilityKey)
            }
            if !display.replyToAddresses.isEmpty {
                Text(verbatim: localized("Reply-To: {0}", display.replyToAddresses.joined(separator: ", ")))
                    .accessibilityIdentifier("email-reply-to-" + display.accessibilityKey)
            }
            if display.unusableReplyTo {
                Text(localized("Reply-To could not be used. Choose a recipient when replying."))
                    .accessibilityIdentifier("email-reply-to-unsupported-" + display.accessibilityKey)
            }
            Text(display.date, format: .dateTime.year().month().day().hour().minute())
                .accessibilityIdentifier("email-full-date-" + display.accessibilityKey)
            Text(verbatim: localized("Mailbox: {0}", display.folder.title))
                .accessibilityIdentifier("email-folder-" + display.accessibilityKey)
            Text(localized("Remote images aren’t loaded automatically."))
                .accessibilityIdentifier("email-privacy-" + display.accessibilityKey)
        }.font(.subheadline).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 12)
    }
}


private struct MailboxUnsubscribeButton: View {
    @Environment(AppState.self) private var state
    let mailbox: Mailbox
    let email: Email
    @State private var offer: EmailUnsubscribeView?
    @State private var confirming = false
    @State private var busy = false
    @State private var uncertain = false
    @State private var operation: Task<Void, Never>?

    private var allowed: Bool {
        state.isAuthenticated && !state.accountPresentationUnavailable && mailbox.owner == state.currentMemberIdentity
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if allowed {
                if busy {
                    HStack { ProgressView(); Text(localized("Requesting unsubscribe…")) }
                        .accessibilityIdentifier("email-unsubscribe-progress")
                } else if let attempt = offer?.attempt {
                    Text(attempt.status.text).accessibilityIdentifier("email-unsubscribe-result")
                } else if uncertain {
                    Text(localized("Request not confirmed. It may have reached the sender and will not be retried."))
                        .accessibilityIdentifier("email-unsubscribe-result")
                } else if offer?.available == true {
                    if confirming {
                        Text(localized("Ask {0} to stop this list email. This does not block the sender or move this email to Spam.", offer?.host ?? ""))
                            .accessibilityIdentifier("email-unsubscribe-review")
                        HStack {
                            Button(localized("Unsubscribe")) { request() }.accessibilityIdentifier("email-unsubscribe-confirm")
                            Button(localized("Cancel"), role: .cancel) { confirming = false }.accessibilityIdentifier("email-unsubscribe-cancel")
                        }.buttonStyle(.borderless).frame(minHeight: 44)
                    } else {
                        Button(localized("Unsubscribe")) { confirming = true }
                            .buttonStyle(.borderless).foregroundStyle(.tint)
                            .frame(minHeight: 44).accessibilityIdentifier("email-unsubscribe-" + email.id)
                    }
                }
            }
        }
        .font(.footnote).foregroundStyle(.secondary)
        .task(id: state.personalPresentationScope) { await load() }
        .onChange(of: state.personalPresentation.mailbox.mailboxAccessRevision) { clear() }
        .onChange(of: state.personalPresentationScope) { clear() }
        .onDisappear { clear() }
    }

    private func load() async {
        let scope = state.personalPresentationScope
        let revision = state.personalPresentation.mailbox.mailboxAccessRevision
        guard allowed else { return }
        do {
            let value = try await state.personalPresentation.mailbox.mailboxEmailUnsubscribe(email.locator(in: mailbox), mailbox: mailbox)
            guard allowed, scope == state.personalPresentationScope, revision == state.personalPresentation.mailbox.mailboxAccessRevision, !Task.isCancelled,
                  value.sourceSHA256 == email.received?.rawSHA256 else { return }
            offer = value
        } catch {}
    }

    private func request() {
        guard allowed, let offer, offer.available, !busy else { return }
        let scope = state.personalPresentationScope
        let revision = state.personalPresentation.mailbox.mailboxAccessRevision
        busy = true
        operation = Task {
            defer { if scope == state.personalPresentationScope { busy = false; operation = nil } }
            do {
                let result = try await state.personalPresentation.mailbox.mailboxEmailUnsubscribe(email.locator(in: mailbox), mailbox: mailbox, confirming: offer)
                guard allowed, scope == state.personalPresentationScope, revision == state.personalPresentation.mailbox.mailboxAccessRevision, !Task.isCancelled else { return }
                self.offer = result
            } catch {
                guard allowed, scope == state.personalPresentationScope, revision == state.personalPresentation.mailbox.mailboxAccessRevision, !Task.isCancelled else { return }
                uncertain = true
                self.offer = nil
                await load()
            }
        }
    }

    private func clear() {
        operation?.cancel(); operation = nil; busy = false; offer = nil; confirming = false; uncertain = false
    }
}


private struct MailboxStarButton: View {
    @Environment(AppState.self) private var state
    let message: Email
    let mailbox: Mailbox
    var onFailure: (Bool) -> Void
    @State private var accepted: Bool?
    @State private var busy = false
    @State private var failed = false

    private var starred: Bool { accepted ?? message.organization.starred }

    var body: some View {
        Button {
            let value = !starred
            let scope = state.personalPresentationScope
            busy = true
            Task {
                defer { busy = false }
                do {
                    guard scope == state.personalPresentationScope, !Task.isCancelled else { return }
                    _ = try await state.personalPresentation.mailbox.changeMailboxEmail(message.locator(in: mailbox), mailbox: mailbox, change: .star(value))
                    guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
                    accepted = value
                } catch {
                    if !Task.isCancelled, scope == state.personalPresentationScope { failed = true }
                }
            }
        } label: {
            SwiftUI.Label(localized(starred ? "Unstar email" : "Star email"), systemImage: starred ? "star.fill" : "star")
        }
        .buttonStyle(.plain)
        .disabled(busy || mailbox.owner != state.currentMemberIdentity || state.accountPresentationUnavailable || !state.isAuthenticated)
        .accessibilityLabel(localized(starred ? "Unstar email" : "Star email"))
        .accessibilityValue(localized(starred ? "Starred" : "Not starred"))
        .accessibilityIdentifier("email-star-" + message.id)
        .onChange(of: accepted) { _, value in if value != nil { failed = false } }
        .onChange(of: message.organization.starred) { accepted = nil }
        .onChange(of: state.sessionAuthorizationContextID) { accepted = nil; failed = false }
        .onChange(of: failed) { _, value in onFailure(value) }
    }
}

