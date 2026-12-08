import CoreGraphics
import Foundation
import Observation
import SwiftUI

struct MessageReadScope: Equatable, Sendable {
    let publication: AppState.PresentationPublicationFence
    let blockedMembers: [MemberIdentity]

    @MainActor init(state: AppState) {
        publication = state.presentationPublicationFence()
        blockedMembers = state.memberSafety?.blockedMembers ?? []
    }
}


@MainActor @Observable
final class MemberConnectionPresentation {
    enum Status: Equatable {
        case unknown
        case absent
        case present(MemberConnection)

        var connection: MemberConnection? {
            if case let .present(value) = self { return value }
            return nil
        }
    }

    static let maximumInventoryCount = 100_000
    private static let maximumEntries = maximumInventoryCount + 1_000
    private struct Entry {
        let status: Status
        let read: UInt64
    }

    private var entries: [MemberIdentity: Entry] = [:]
    private var inventoryRead: UInt64 = 0
    private var hasCompleteInventory = false
    @ObservationIgnored private var nextRead: UInt64 = 0
    private var mutations: [MemberIdentity: UUID] = [:]

    func isUpdating(_ peer: MemberIdentity) -> Bool { mutations[peer] != nil }

    func beginMutation(for peer: MemberIdentity) -> UUID? {
        guard mutations[peer] == nil else { return nil }
        let id = UUID()
        mutations[peer] = id
        return id
    }

    func endMutation(_ id: UUID, for peer: MemberIdentity) {
        if mutations[peer] == id { mutations[peer] = nil }
    }

    func beginRead() -> UInt64 {
        nextRead &+= 1
        return nextRead
    }

    func clear() {
        entries.removeAll()
        inventoryRead = beginRead()
        hasCompleteInventory = false
        mutations.removeAll()
    }

    func status(for peer: MemberIdentity) -> Status {
        entries[peer]?.status ?? (hasCompleteInventory ? .absent : .unknown)
    }

    func replaceInventory(_ inventory: [MemberIdentity: MemberConnection], read: UInt64) {
        guard read >= inventoryRead else { return }
        // Keep exact facts from reads or mutations that began after this scan.
        let newer = entries.filter { $0.value.read > read }
        var replacement = inventory.mapValues { Entry(status: .present($0), read: read) }
        replacement.merge(newer) { _, exact in exact }
        guard replacement.count <= Self.maximumEntries else { return }
        entries = replacement
        inventoryRead = read
        hasCompleteInventory = true
    }

    func replacePeer(_ peer: MemberIdentity, status: Status, read: UInt64) {
        guard read >= inventoryRead, read >= (entries[peer]?.read ?? 0) else { return }
        if entries[peer] == nil && entries.count >= Self.maximumEntries { return }
        entries[peer] = Entry(status: status, read: read)
    }
}


@MainActor @Observable
final class AssetReadCache {
    struct Entry {
        let metadata: Asset
        fileprivate let charge: Int
        fileprivate(set) var payload: Data?
    }

    nonisolated static let maximumEntries = 256
    nonisolated static let maximumMetadataBytes = 512 * 1024
    nonisolated static let maximumPayloadBytes = 32 * 1024 * 1024
    private(set) var entries: [AssetLocator: Entry] = [:]
    @ObservationIgnored private(set) var metadataBytes = 0
    @ObservationIgnored private(set) var payloadBytes = 0
    @ObservationIgnored private var order: [AssetLocator] = []
    private let previews: StoryMediaPreviews

    init(previews: StoryMediaPreviews) { self.previews = previews }

    @discardableResult
    func store(_ metadata: Asset, for key: AssetLocator) -> Bool {
        if entries[key]?.metadata != metadata {
            if entries[key] != nil { remove(key) }
            let strings = [key.ownerAccountID, key.assetID, key.messageSource?.chatID.ownerAccountID ?? "",
                key.messageSource?.chatID.chatID ?? "", key.messageSource?.messageID ?? ""]
            let charge = metadata.residentMetadataBytes + 2 * MemoryLayout<AssetLocator>.stride +
                strings.reduce(0) { $0 + $1.utf8.count }
            guard charge <= Self.maximumMetadataBytes else { previews.removeImage(key); return false }
            entries[key] = Entry(metadata: metadata, charge: charge)
            metadataBytes += charge
        }
        order.removeAll { $0 == key }
        order.append(key)
        while entries.count > Self.maximumEntries || metadataBytes > Self.maximumMetadataBytes {
            guard let oldest = order.first else { break }
            remove(oldest)
        }
        return true
    }

    @discardableResult
    func store(_ payload: Data, for key: AssetLocator) -> Bool {
        guard let entry = entries[key], payload.count <= Self.maximumPayloadBytes else { return false }
        payloadBytes += payload.count - (entry.payload?.count ?? 0)
        entries[key]?.payload = payload
        for oldest in order {
            guard payloadBytes > Self.maximumPayloadBytes else { break }
            if let count = entries[oldest]?.payload?.count {
                payloadBytes -= count
                entries[oldest]?.payload = nil
            }
        }
        return entries[key]?.payload != nil
    }

    func remove(_ key: AssetLocator) {
        if let old = entries.removeValue(forKey: key) {
            metadataBytes -= old.charge
            payloadBytes -= old.payload?.count ?? 0
            order.removeAll { $0 == key }
        }
        previews.removeImage(key)
    }

    func clear() {
        entries = [:]
        order = []
        metadataBytes = 0
        payloadBytes = 0
    }
}


@MainActor @Observable
final class StoryMediaPreviews {
    struct Key: Equatable {
        let asset: AssetLocator
        let origin: URL
        let storyID: String
    }

    private struct Preview {
        let key: Key
        let image: CGImage
        let checkedAt: ContinuousClock.Instant
        var bytes: Int { image.bytesPerRow * image.height }
    }

    private struct Read {
        let id: UUID
        var invalidated = false
    }

    // A full page of 20 square 640 px previews fits at four bytes per pixel.
    // Narrower photos and compact rows can share the same space.
    static let maximumBytes = 32 * 1024 * 1024
    private var previews: [AssetLocator: Preview] = [:]
    @ObservationIgnored private var recency: [AssetLocator] = []
    @ObservationIgnored private var reads: [AssetLocator: Read] = [:]
    @ObservationIgnored private var waiting: [UUID: AsyncStream<Void>.Continuation] = [:]

    func image(for key: Key) -> CGImage? {
        guard let preview = previews[key.asset], preview.key == key else { return nil }
        return preview.image
    }

    func store(_ image: CGImage, for key: Key) {
        guard image.height > 0, image.bytesPerRow <= Self.maximumBytes / image.height else { return }
        let entry = Preview(key: key, image: image, checkedAt: .now)
        removeImage(key.asset)
        var bytes = previews.values.reduce(entry.bytes) { $0 + $1.bytes }
        for old in recency {
            guard bytes > Self.maximumBytes else { break }
            bytes -= previews[old]?.bytes ?? 0
            removeImage(old)
        }
        previews[key.asset] = entry
        recency.append(key.asset)
    }

    func beginRead(_ key: Key, whileCurrent isCurrent: () -> Bool) async -> UUID? {
        while !Task.isCancelled, isCurrent() {
            if let preview = previews[key.asset], preview.key == key,
               preview.checkedAt.duration(to: .now) < .seconds(60) {
                recency.removeAll { $0 == key.asset }
                recency.append(key.asset)
                return nil
            }
            if reads[key.asset] == nil, reads.count < 4 {
                let id = UUID()
                reads[key.asset] = Read(id: id)
                return id
            }
            // A mounted row waits for capacity instead of abandoning its
            // image. Cancellation ends the wait without scheduling a request.
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            waiting[id] = continuation
            defer { waiting[id] = nil }
            var ready = stream.makeAsyncIterator()
            _ = await ready.next()
        }
        return nil
    }

    func isReading(_ asset: AssetLocator, _ id: UUID) -> Bool {
        reads[asset]?.id == id && reads[asset]?.invalidated == false
    }

    func finishRead(_ asset: AssetLocator, _ id: UUID) {
        guard reads[asset]?.id == id else { return }
        reads[asset] = nil
        for continuation in waiting.values { continuation.finish() }
    }

    func removeImage(_ asset: AssetLocator) {
        previews[asset] = nil
        recency.removeAll { $0 == asset }
    }

    func invalidateRead(_ asset: AssetLocator) {
        reads[asset]?.invalidated = true
    }

    func clear() {
        previews.removeAll()
        recency.removeAll()
        for asset in Array(reads.keys) { reads[asset]?.invalidated = true }
        for continuation in waiting.values { continuation.finish() }
    }
}

@MainActor @Observable
final class PersonalPresentation {
    // The ordinary personal Inbox outlives the native navigation destination.
    let messagesInbox = MessagesFilingPresentation()
    let privateMessageInbox = PrivateMessagingInbox()

    func privateDraft(for row: PrivateMessagingInboxRow, in state: AppState) -> Binding<String> {
        privateDraft(conversationID: row.id, in: state)
    }

    func privateDraft(for room: PrivateMessagingRoomLocator, in state: AppState) -> Binding<String> {
        privateDraft(conversationID: "room/" + room.accountID + "/" + room.roomID, in: state)
    }

    private func privateDraft(conversationID: String, in state: AppState) -> Binding<String> {
        let scope = state.personalPresentationScope
        guard let member = state.currentMemberIdentity else { return .constant("") }
        let context = chatEditingBuffers.privateContext(scope: scope, member: member, conversationID: conversationID)
        return Binding(get: {
            guard scope.matchesAccountRead(state.personalPresentationScope) else { return "" }
            return self.chatEditingBuffers.privateText(for: context)
        }, set: { text in
            guard scope.matchesAccountRead(state.personalPresentationScope) else { return }
            self.chatEditingBuffers.storePrivate(text, for: context)
        })
    }
    let callHistory = CallHistoryPresentation()
    let privateContacts: PrivateContactBook
    let memberConnections = MemberConnectionPresentation()
    let storyMediaPreviews = StoryMediaPreviews()

    let mailbox: MailboxPresentation

    init(vault: SessionVault, pendingAssets: PendingAssetStore) {
        privateContacts = PrivateContactBook(vault: vault)
        mailbox = MailboxPresentation(pendingAssets: pendingAssets)
    }

    struct Scope: Equatable, Sendable {
        let read: MessageReadScope
        let revision: UInt64


        // Account metadata changes do not retire retained reads for this
        // Account. Authorization and privacy changes still do.
        func matchesAccountRead(_ other: Scope) -> Bool {
            let expected = read.publication, current = other.read.publication
            return revision == other.revision && read.blockedMembers == other.read.blockedMembers &&
                expected.generation == current.generation &&
                expected.sessionAuthorizationContextID == current.sessionAuthorizationContextID &&
                expected.connection?.baseURL == current.connection?.baseURL &&
                expected.connection?.accountID == current.connection?.accountID
        }
    }

    enum AvatarOwner: Hashable {
        case account(String)
        case member(String)
        case savedContact(SavedContactReference)
        case emailBrand(AssetLocator)
    }

    struct NativePresentationSession: Equatable {
        let origin: URL
        let owner: MemberIdentity
        let credentialDigest: Data
    }

    private struct Avatar {
        var scope: Scope
        let owner: AvatarOwner
        let assetID: String
        let maximumPixels: Int
        let image: CGImage
        var nativeSession: NativePresentationSession?
        var bytes: Int { image.bytesPerRow * image.height }

        var isNative: Bool {
            switch owner {
            case .account, .member: true
            case .savedContact, .emailBrand: false
            }
        }

        func sameAccount(as current: Scope) -> Bool {
            !isNative || (scope.read.publication.connection?.baseURL == current.read.publication.connection?.baseURL &&
                scope.read.publication.connection?.accountID == current.read.publication.connection?.accountID)
        }

        func matches(_ current: Scope) -> Bool {
            switch owner {
            case .account, .member, .savedContact: scope.matchesAccountRead(current)
            case .emailBrand: scope == current
            }
        }
    }

    private(set) var revision: UInt64 = 0
    private var planSnapshot: (scope: Scope, value: AccountPlan)?
    private var usageSnapshot: (scope: Scope, value: AccountUsage)?
    private var callerIDSnapshot: (scope: Scope, owner: MemberIdentity, value: PhoneCallerIDSelection)?
    private(set) var callerIDRevision: UInt64 = 0
    private(set) var changingCallerID = false

    func callerIDSelection(scope: Scope, owner: MemberIdentity) -> PhoneCallerIDSelection? {
        guard scope.revision == revision, let snapshot = callerIDSnapshot,
              snapshot.scope.matchesAccountRead(scope), snapshot.owner == owner else { return nil }
        return snapshot.value
    }

    func beginCallerIDOperation(changing: Bool = false) -> UInt64? {
        guard !changingCallerID else { return nil }
        callerIDRevision &+= 1
        changingCallerID = changing
        return callerIDRevision
    }

    func finishCallerIDChange(_ operation: UInt64) {
        if callerIDRevision == operation { changingCallerID = false }
    }

    func storeCallerIDSelection(_ value: PhoneCallerIDSelection, scope: Scope,
                                owner: MemberIdentity, operation: UInt64) {
        guard scope.revision == revision, operation == callerIDRevision else { return }
        callerIDSnapshot = (scope, owner, value)
    }

    func discardCallerIDSelection() {
        callerIDRevision &+= 1
        changingCallerID = false
        callerIDSnapshot = nil
    }

    func accountPlan(scope: Scope) -> AccountPlan? {
        guard scope.revision == revision, planSnapshot?.scope == scope else { return nil }
        return planSnapshot?.value
    }
    func storeAccountPlan(_ value: AccountPlan, scope: Scope) {
        guard scope.revision == revision else { return }
        planSnapshot = (scope, value)
    }
    func discardAccountPlan() { planSnapshot = nil }
    func accountUsage(scope: Scope) -> AccountUsage? {
        guard scope.revision == revision, usageSnapshot?.scope == scope else { return nil }
        return usageSnapshot?.value
    }
    func storeAccountUsage(_ value: AccountUsage, scope: Scope) {
        guard scope.revision == revision else { return }
        usageSnapshot = (scope, value)
    }
    func discardAccountUsage() { usageSnapshot = nil }

    private var senders: (scope: Scope, numbers: [String])?
    private var faxSenders: (scope: Scope, numbers: [String])?
    private var phoneNumber: (scope: Scope, value: AccountPhoneNumber)?

    // One owner's bounded read facts, without verification challenges or mutation inputs.
    struct MyCardFacts {
        var mobile: MemberPhone.Verified?
        var email: ManagedEmailState?
        var contact: MemberContact?
    }
    private var myCardSnapshot: (scope: Scope, value: MyCardFacts)?
    private(set) var myCardRevision: UInt64 = 0
    func myCardChanged() { myCardRevision &+= 1 }
    private var avatars: [Avatar] = []
    private var nativeImageNavigation: UUID?
    let chatEditingBuffers = ChatEditingBuffers()
    // One selected native reply, owned and invalidated with existing editing state.
    var communityReplyEditing: AppState.CommunityReplyEditing?
    var communityReplyDiscarded: ((AppState.CommunityReplyEditing) -> Void)?
    var incomingShareWillClear: (() -> Void)?
    static let maximumAvatarBytes = 8 * 1024 * 1024
    static let maximumAvatars = 16
    var avatarBytes: Int { avatars.reduce(0) { $0 + $1.bytes } }
    var avatarCount: Int { avatars.count }

    func senderNumbers(scope: Scope, fax: Bool = false) -> [String]? {
        let snapshot = fax ? faxSenders : senders
        guard scope.revision == revision, snapshot?.scope == scope else { return nil }
        return snapshot?.numbers
    }

    func storeSenderNumbers(_ numbers: [String], scope: Scope, fax: Bool = false) {
        guard scope.revision == revision, numbers.count <= 8,
              numbers.allSatisfy(PhoneCall.validNumber) else { return }
        if fax { faxSenders = (scope, numbers) }
        else { senders = (scope, numbers) }
    }

    func assignedPhoneNumber(scope: Scope) -> AccountPhoneNumber? {
        guard scope.revision == revision, phoneNumber?.scope == scope else { return nil }
        return phoneNumber?.value
    }

    func storeAssignedPhoneNumber(_ value: AccountPhoneNumber, scope: Scope) {
        guard scope.revision == revision else { return }
        phoneNumber = (scope, value)
    }

    func myCardFacts(scope: Scope) -> MyCardFacts {
        guard scope.revision == revision, myCardSnapshot?.scope == scope else { return MyCardFacts() }
        return myCardSnapshot?.value ?? MyCardFacts()
    }

    func storeMyCardMobile(_ value: MemberPhone.Verified?, scope: Scope) {
        guard scope.revision == revision else { return }
        var facts = myCardFacts(scope: scope); facts.mobile = value
        myCardSnapshot = (scope, facts)
    }

    func storeMyCardEmail(_ value: ManagedEmailState, scope: Scope) {
        guard scope.revision == revision else { return }
        var facts = myCardFacts(scope: scope); facts.email = value
        myCardSnapshot = (scope, facts)
    }

    func storeMyCardContact(_ value: MemberContact, scope: Scope) {
        guard scope.revision == revision else { return }
        var facts = myCardFacts(scope: scope); facts.contact = value
        myCardSnapshot = (scope, facts)
    }

    func discardMyCard() {
        myCardChanged()
        myCardSnapshot = nil
        phoneNumber = nil
    }

    func avatar(owner: AvatarOwner, assetID: String? = nil, maximumPixels: Int, scope: Scope) -> CGImage? {
        guard scope.revision == revision else { return nil }
        return avatars.last {
            $0.matches(scope) && $0.owner == owner && (assetID == nil || $0.assetID == assetID) &&
                $0.maximumPixels >= maximumPixels
        }?.image
    }

    func discardAvatar(_ owner: AvatarOwner, retaining assetID: String? = nil, scope: Scope? = nil) {
        avatars.removeAll { entry in
            entry.owner == owner && entry.assetID != assetID && (scope.map { entry.sameAccount(as: $0) } ?? true)
        }
    }

    func storeAvatar(_ image: CGImage, owner: AvatarOwner, assetID: String, maximumPixels: Int, scope: Scope) {
        guard scope.revision == revision, (1...1024).contains(maximumPixels),
              image.width <= maximumPixels, image.height <= maximumPixels,
              image.bytesPerRow <= Self.maximumAvatarBytes / max(1, image.height) else { return }
        avatars.removeAll {
            $0.owner == owner && $0.sameAccount(as: scope) &&
                (!$0.matches(scope) || $0.assetID != assetID || $0.maximumPixels <= maximumPixels)
        }
        let entry = Avatar(scope: scope, owner: owner, assetID: assetID,
            maximumPixels: maximumPixels, image: image, nativeSession: nil)
        while !avatars.isEmpty && (avatars.count >= Self.maximumAvatars ||
            avatarBytes + entry.bytes > Self.maximumAvatarBytes) { avatars.removeFirst() }
        avatars.append(entry)
    }


    // Dormant pixels stay in this same sixteen-entry/eight-MiB cache. They are
    // unavailable to the next Account until its saved membership is revalidated.
    func beginNativeImageNavigation(_ attempt: UUID, session: NativePresentationSession, scope: Scope) {
        guard scope.revision == revision, scope.read.publication.connection?.baseURL == session.origin,
              scope.read.publication.connection?.accountID == session.owner.accountID else { return }
        nativeImageNavigation = attempt
        for index in avatars.indices where avatars[index].isNative && avatars[index].matches(scope) {
            avatars[index].nativeSession = session
        }
    }

    func finishNativeImageNavigation(_ attempt: UUID, session: NativePresentationSession?, scope: Scope,
                                    pictureID: String? = nil, memberAvatarID: String? = nil) {
        guard nativeImageNavigation == attempt else { return }
        nativeImageNavigation = nil
        guard let session, scope.revision == revision,
              scope.read.publication.connection?.baseURL == session.origin,
              scope.read.publication.connection?.accountID == session.owner.accountID else { avatars.removeAll(); return }
        avatars = avatars.compactMap { saved in
            var entry = saved
            guard let previous = entry.nativeSession else { return entry }
            guard previous.origin == session.origin, previous.owner.accountID == session.owner.accountID else { return entry }
            guard previous == session, entry.scope.read.blockedMembers == scope.read.blockedMembers else { return nil }
            switch entry.owner {
            case .account:
                guard entry.assetID == pictureID else { return nil }
            case .member(let id) where id == session.owner.memberID:
                guard entry.assetID == memberAvatarID else { return nil }
            default: break
            }
            entry.scope = scope
            return entry
        }
    }

    func clearForAccountSelection(_ attempt: UUID?) {
        clear(retainingNativeImages: attempt != nil && nativeImageNavigation == attempt)
    }

    func discardCommunityReply() {
        guard let draft = communityReplyEditing else { return }
        communityReplyEditing = nil
        communityReplyDiscarded?(draft)
    }

    func clear() {
        clear(retainingNativeImages: false)
    }

    private func clear(retainingNativeImages: Bool) {
        messagesInbox.clear()
        privateMessageInbox.reset()
        callHistory.clear()
        storyMediaPreviews.clear()
        incomingShareWillClear?()
        discardCommunityReply()
        revision &+= 1
        mailbox.clear()
        chatEditingBuffers.clear()
        planSnapshot = nil; usageSnapshot = nil
        discardCallerIDSelection()
        senders = nil
        faxSenders = nil
        phoneNumber = nil
        myCardSnapshot = nil
        avatars.removeAll { !retainingNativeImages || $0.nativeSession == nil }
        if !retainingNativeImages { nativeImageNavigation = nil }
        privateContacts.clear()
        memberConnections.clear()
    }
}
