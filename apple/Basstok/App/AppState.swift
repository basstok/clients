import Foundation
import CryptoKit
import AVFoundation
import Observation
import UIKit
import UserNotifications

func shouldRequestActivityPushPermission(status: UNAuthorizationStatus, authenticated: Bool,
                                        phoneRequired: Bool, termsAccepted: Bool) -> Bool {
    status == .notDetermined && authenticated && !phoneRequired && termsAccepted
}

private extension BasstokAPIError {
    var isDefinitiveAuthenticationRejection: Bool {
        status >= 400 && status < 500 && status != 408 && !retryable
    }
}


func shouldPresentReadRefreshFailure(_ error: Error, hasSavedData: Bool,
                                     explicitlyRequested: Bool = false) -> Bool {
    if error is CancellationError || (error as? URLError)?.code == .cancelled { return false }
    guard hasSavedData, !explicitlyRequested else { return true }
    if let error = error as? BasstokAPIError {
        return !error.retryable || !(error.status == 408 || (500...599).contains(error.status))
    }
    guard let error = error as? URLError else { return true }
    switch error.code {
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
         .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
         .callIsActive, .dataNotAllowed:
        return false
    default:
        return true
    }
}

// Cross-surface semantic anchors (non-executable; see
// docs/product-decisions.md):

















enum AppTab: Hashable {
    case messages
    case phone
    case email
    case contacts
    case communities
    case home
    case communityMessages
    case activity
    case search

    var primaryDestination: AppTab {
        switch self {
        case .messages, .phone, .email, .contacts, .communities: self
        case .home, .communityMessages, .activity, .search: .communities
        }
    }
}

enum AppPhase: Equatable {
    case entry
    case connecting
    case ready
}

enum InitialAccessState: Equatable {
    case restoring, opening, phoneEntry, unavailable, ready
}

enum AuthenticationStep: Equatable {
    case idle
    case completing
}

struct AppNotice: Identifiable, Equatable {
    enum Style: Equatable {
        case information
        case offline
        case error
        case accessRevoked
        case sessionExpired
    }

    let id = UUID()
    let style: Style
    let title: String
    let message: String
    let retryable: Bool

    static func == (lhs: AppNotice, rhs: AppNotice) -> Bool {
        lhs.id == rhs.id
    }
}

struct UploadAttachment: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let mediaType: String
    let data: Data?
    let fileURL: URL?

    // Composer eligibility; Engine still admits the actual owned Asset.
    var isVisualMedia: Bool { mediaType.hasPrefix("image/") || mediaType.hasPrefix("video/") }

    init(id: String, name: String, mediaType: String, data: Data) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
        self.data = data
        fileURL = nil
    }

    init(id: String, name: String, mediaType: String, fileURL: URL) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
        data = nil
        self.fileURL = fileURL
    }

    // Only the confirmed presentation keeps this descriptor. It cannot
    // reopen a retired local file or retain an in-memory upload payload.
    fileprivate init(metadataOf attachment: UploadAttachment) {
        id = attachment.id
        name = attachment.name
        mediaType = attachment.mediaType
        data = nil
        fileURL = nil
    }
}

// Created synchronously at the user's action, before a Task can cross an
// Account/session transition. No later current-owner lookup rebinds this intent.
struct CallOpening {
    let launch: CallLaunch
    let source: MemberIdentity
    let authorizationID: UUID
    fileprivate init(launch: CallLaunch, source: MemberIdentity, authorizationID: UUID) {
        self.launch = launch; self.source = source; self.authorizationID = authorizationID
    }
}

enum AttachmentStagingScope: Hashable, Sendable {
    case contentCreation
    case messageCreation
    case content(String)
    case chat(ChatLocator)
    case mailbox(MailboxLocator)
}

actor PendingAssetStore {
    private let fileManager: FileManager
    private let directory: URL
    private let injectedRemoveItem: (@Sendable (URL) throws -> Void)?

    init(
        fileManager: FileManager = .default,
        baseDirectory: URL? = nil,
        removeItem: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.fileManager = fileManager
        injectedRemoveItem = removeItem
        let base = baseDirectory ?? fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        directory = base.appendingPathComponent("Basstok/PendingAssets", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func importFile(_ source: URL, id: String) throws -> URL {
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        let suffix = source.pathExtension.isEmpty ? "" : ".\(source.pathExtension)"
        let destination = directory.appendingPathComponent(id + suffix)
        if fileManager.fileExists(atPath: destination.path) {
            try fileManager.removeItem(at: destination)
        }
        try fileManager.copyItem(at: source, to: destination)
        return destination
    }

    func contains(_ attachments: [UploadAttachment]) -> Bool {
        attachments.allSatisfy { attachment in
            if attachment.data != nil { return attachment.fileURL == nil }
            guard let url = attachment.fileURL, url.isFileURL,
                  url.standardizedFileURL.deletingLastPathComponent() == directory.standardizedFileURL,
                  let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
            // A retained URL can cache resource values from the earlier Keep.
            // Admission needs a fresh filesystem lookup, including after unlink
            // or replacement with a symbolic link.
            return attributes[.type] as? FileAttributeType == .typeRegular
        }
    }

    func adoptCallRecording(_ source: URL, target: CallRecordingTarget, id: String) throws -> PendingCallRecording {
        let recordings = directory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("PendingCallRecordings", isDirectory: true).standardizedFileURL
        guard source.isFileURL, UUID(uuidString: id) != nil,
              source.standardizedFileURL.deletingLastPathComponent() == recordings else {
            throw BasstokTransportError.invalidResponse
        }
        let destination = directory.appendingPathComponent(id + (target.media == .video ? ".mp4" : ".m4a"))
        if fileManager.fileExists(atPath: source.path) {
            let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  !fileManager.fileExists(atPath: destination.path) else { throw BasstokTransportError.invalidResponse }
            try fileManager.moveItem(at: source, to: destination)
        }
        let values = try destination.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, UInt64(size) <= 64 * 1024 * 1024 * 1024 else {
            throw BasstokTransportError.invalidResponse
        }
        try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: destination.path)
        return PendingCallRecording(target: target,
            declaration: .init(id: id, name: target.name, mediaType: target.mediaType,
                size: UInt64(size), sha256: try BasstokAPI.sha256(fileURL: destination)), fileURL: destination)
    }

    @discardableResult
    func remove(_ attachments: [UploadAttachment]) -> Bool {
        var removed = true
        for attachment in attachments {
            if let fileURL = attachment.fileURL {
                do {
                    try removeItem(fileURL)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Already absent.
                } catch {
                    removed = false
                }
            }
        }
        return removed
    }

    @discardableResult
    func removeAll() -> Bool {
        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return true
        } catch {
            return false
        }
        var removed = true
        for entry in entries {
            do {
                try removeItem(entry)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already absent.
            } catch {
                removed = false
            }
        }
        return removed
    }

    private func removeItem(_ url: URL) throws {
        if let injectedRemoveItem {
            try injectedRemoveItem(url)
        } else {
            try fileManager.removeItem(at: url)
        }
    }

    /// Process death can occur after a file is copied but before its durable
    /// mutation or Content-draft owner is written. Preserve only exact files
    /// named by those two durable owners and remove every other staged entry.
    /// A live, authorized community-post switch can also protect the exact
    /// files of its in-memory owner without creating a persisted draft.
    @discardableResult
    func sweep(preserving attachments: [UploadAttachment]) -> Bool {
        let ownedDirectory = directory.standardizedFileURL
        var preservedPaths: Set<String> = []
        for attachment in attachments {
            guard let fileURL = attachment.fileURL else { continue }
            let standardized = fileURL.standardizedFileURL
            guard standardized.deletingLastPathComponent() == ownedDirectory else {
                return false
            }
            preservedPaths.insert(standardized.path)
        }

        let entries: [URL]
        do {
            entries = try fileManager.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            )
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return preservedPaths.isEmpty
        } catch {
            return false
        }
        var swept = true
        for entry in entries where !preservedPaths.contains(entry.standardizedFileURL.path) {
            do {
                try removeItem(entry)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already absent.
            } catch {
                swept = false
            }
        }
        return swept
    }
}

struct TypingPostThrottle {
    static let minimumInterval: TimeInterval = 2

    private var chatID: ChatLocator?
    private var lastSentAt: TimeInterval?

    mutating func shouldSend(
        chatID: ChatLocator,
        text: String,
        now: TimeInterval
    ) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if self.chatID == chatID, let lastSentAt,
           now - lastSentAt < Self.minimumInterval {
            return false
        }
        self.chatID = chatID
        lastSentAt = now
        return true
    }

    mutating func reset(chatID: ChatLocator) {
        guard self.chatID == chatID else { return }
        self.chatID = nil
        lastSentAt = nil
    }
}

@MainActor
@Observable
final class AppState {
    struct PresentationPublicationFence: Equatable, Sendable {
        let generation: UInt64
        let sessionAuthorizationContextID: UUID
        let connection: AccountConnection?
    }


    // A bounded unsent reply in the existing editing owner, never an outbox item.
    struct CommunityReplyContext: Equatable {
        let id: UUID
        let scope: PersonalPresentation.Scope
        let owner: MemberIdentity
        let destination: StoryDestination
    }
    struct CommunityReplyParent: Equatable {
        let id: String
        let authorship: Authorship
        init(_ comment: Reply) { id = comment.id; authorship = comment.authorship }
    }
    struct CommunityReplyEditing {
        let context: CommunityReplyContext
        var text = ""
        var textTooLarge = false
        var parent: CommunityReplyParent?
        var attachment: UploadAttachment?
        static let maximumTextBytes = 1024 * 1024
    }

    let communityPostComposer = CommunityPostComposer()

    var phase: AppPhase = .entry {
        didSet { if phase != oldValue { incomingSharePublisher.clear() } }
    }
    var authenticationStep: AuthenticationStep = .idle
    private(set) var hasStarted = false
    private(set) var initialAccess: InitialAccessState = .restoring
    var recoveryEntry: RecoveryEntry?
    var selectedTab: AppTab = .messages {
        didSet { if selectedTab != oldValue { pendingInitialWelcome = nil } }
    }
    // Only live initial phone creation
    // can establish this one-shot, disposable navigation request.
    private var pendingInitialWelcome: PresentationPublicationFence?
    var initialWelcomeRequest: PresentationPublicationFence? {
        guard let request = pendingInitialWelcome, canPublishPresentation(request),
              initialAccess == .ready, phase == .ready, isAuthenticated,
              !isCommunityContext, !phoneVerificationRequired, !accountPresentationUnavailable,
              !accountAddressUnavailable, !sessionCleanupInProgress, phoneEntryTermsVersion == nil,
              memberSafety?.deletionRequestedAt == nil, selectedTab == .communities else { return nil }
        return request
    }

    func finishInitialWelcome(_ request: PresentationPublicationFence) {
        if pendingInitialWelcome == request { pendingInitialWelcome = nil }
    }
    // Advance only for deliberate tab actions; exact notification routes bypass these defaults.
    var phoneNavigationRevision = 0
    var phoneReselectionRevision = 0
    var emailNavigationRevision = 0
    var messagesNavigationRevision = 0
    var contactsNavigationRevision = 0
    var postsNavigationRevision = 0
    var primaryDestinationWasReselected = false
    let personalPresentation: PersonalPresentation
    var privateContacts: PrivateContactBook { personalPresentation.privateContacts }
    let followingPresentation = MessagesFilingPresentation()
    // One disposable personal Following window, parked during native Channel visits.
    private var parkedFollowing: (session: PersonalPresentation.NativePresentationSession,
                                  blockedMembers: [MemberIdentity], rows: [MessagesRootEntry])?
    // One bounded transient reader
    // per existing MemberAccess link, shared by Account, News and Messages.
    private(set) var websiteReaders: [String: WebsiteReaderOwner] = [:]
    private var websiteConversationReaders: [MessagesXenForoConversationTarget: WebsiteReaderOwner] = [:]
    private var websiteConversationReaderOrder: [MessagesXenForoConversationTarget] = []
    private var savedConnectedWebsites: [LinkedWebsite] = []
    var connectedWebsites: [LinkedWebsite] {
        websiteConnectionsContext?.permitsRetention(in: self) == true ? savedConnectedWebsites : []
    }
    private(set) var websiteConnectionsRevision = 0
    private var websiteConnectionsContext: WebsiteReaderContext?

    func retainWebsiteReader(_ owner: WebsiteReaderOwner) {
        if let conversation = owner.conversationWorkspace {
            retainWebsiteConversationReader(owner, conversation: conversation)
            return
        }
        guard !owner.retired, owner.context?.permitsRetention(in: self) == true else { return }
        if let previous = websiteReaders[owner.link.id], previous !== owner { previous.retire() }
        guard websiteReaders[owner.link.id] != nil || websiteReaders.count < 8 else { owner.retire(); return }
        websiteReaders[owner.link.id] = owner
    }

    func retainedWebsiteReader(link: LinkedWebsite, context: WebsiteReaderContext) -> WebsiteReaderOwner {
        if let reader = websiteReaders[link.id], !reader.retired,
           reader.link == link, reader.link.base_url == link.base_url,
           reader.link.source_name == link.source_name, reader.link.read_mode == link.read_mode,
           reader.context?.permitsRetention(in: self) == true {
            reader.enter(under: context, in: self)
            return reader
        }
        let reader = WebsiteReaderOwner(link: link, admittedUnder: context)
        retainWebsiteReader(reader)
        return reader
    }

    func retainedWebsiteConversationReader(link: LinkedWebsite, context: WebsiteReaderContext,
                                            conversation: XenForoConversationID) -> WebsiteReaderOwner {
        let target = MessagesXenForoConversationTarget(link_id: link.id, generation: link.generation, conversation: conversation)
        if let reader = websiteConversationReaders[target], !reader.retired,
           reader.link.base_url == link.base_url, reader.link.source_name == link.source_name,
           reader.context?.permitsRetention(in: self) == true {
            reader.enter(under: context, in: self)
            return reader
        }
        let reader = WebsiteReaderOwner(link: link, admittedUnder: context)
        reader.conversationWorkspace = conversation
        retainWebsiteConversationReader(reader, conversation: conversation)
        return reader
    }

    private func disposableWebsiteConversation(_ reader: WebsiteReaderOwner) -> Bool {
        reader.replyPhase != .posting && reader.replyPhase != .unconfirmed(reviewed: false) &&
            reader.replyPhase != .unconfirmed(reviewed: true) &&
            (reader.replyDraft == nil || (reader.replyDraft?.text.isEmpty == true && reader.replyDraft?.attachments.isEmpty == true))
    }

    func canRetainWebsiteConversationReader(_ owner: WebsiteReaderOwner, conversation: XenForoConversationID) -> Bool {
        let target = MessagesXenForoConversationTarget(link_id: owner.link.id, generation: owner.link.generation, conversation: conversation)
        return websiteConversationReaders[target] === owner || websiteConversationReaders.count < 32 ||
            websiteConversationReaders.values.contains(where: disposableWebsiteConversation)
    }

    @discardableResult
    func retainWebsiteConversationReader(_ owner: WebsiteReaderOwner, conversation: XenForoConversationID) -> Bool {
        guard !owner.retired, owner.context?.permitsRetention(in: self) == true,
              owner.link.read_mode == .server, owner.link.hasVerifiedWebsiteIdentity else { return false }
        let target = MessagesXenForoConversationTarget(link_id: owner.link.id, generation: owner.link.generation, conversation: conversation)
        if websiteConversationReaders[target] !== owner {
            if websiteConversationReaders[target] == nil, websiteConversationReaders.count >= 32 {
                guard let oldest = websiteConversationReaderOrder.first(where: {
                    websiteConversationReaders[$0].map(disposableWebsiteConversation) == true
                }) else { return false }
                websiteConversationReaders.removeValue(forKey: oldest)?.retire()
                websiteConversationReaderOrder.removeAll { $0 == oldest }
            }
            websiteConversationReaders[target]?.retire()
            websiteConversationReaders[target] = owner
        }
        owner.conversationWorkspace = conversation
        websiteConversationReaderOrder.removeAll { $0 == target }
        websiteConversationReaderOrder.append(target)
        return true
    }

    func admitWebsiteConversationReply(_ owner: WebsiteReaderOwner, conversation: XenForoConversationID) -> Bool {
        guard owner.context?.permitsPublication(in: self) == true else { return false }
        guard retainWebsiteConversationReader(owner, conversation: conversation) else {
            notice = AppNotice(style: .error, title: localized("Finish an existing reply"),
                message: localized("Finish or discard an unsent reply before starting another. You can still read this conversation."), retryable: false)
            return false
        }
        return true
    }

    func reconcileWebsiteReaders(_ links: [LinkedWebsite]) {
        for (target, reader) in websiteConversationReaders {
            if reader.retired || reader.context?.permitsRetention(in: self) != true ||
                !links.contains(where: { $0 == reader.link && $0.base_url == reader.link.base_url &&
                    $0.source_name == reader.link.source_name && $0.read_mode == reader.link.read_mode }) {
                reader.retire(); websiteConversationReaders.removeValue(forKey: target)
            }
        }
        websiteConversationReaderOrder.removeAll { websiteConversationReaders[$0] == nil }
        for (id, reader) in websiteReaders {
            if reader.retired || reader.context?.permitsRetention(in: self) != true ||
                !links.contains(where: { $0 == reader.link && $0.base_url == reader.link.base_url &&
                    $0.source_name == reader.link.source_name && $0.read_mode == reader.link.read_mode }) {
                reader.retire(); websiteReaders.removeValue(forKey: id)
            }
        }
    }

    func refreshConnectedWebsites() async throws {
        guard LinkedWebsiteAvailability.enabled else { return }
        let context = WebsiteReaderContext(state: self)
        let revision = websiteConnectionsRevision
        let links = try await withWebsiteReaderSession(admittedUnder: context) { try await $0.linkedWebsites() }
        guard context.permitsPublication(in: self), revision == websiteConnectionsRevision else { throw CancellationError() }
        reconcileWebsiteReaders(links)
        savedConnectedWebsites = Array(links.prefix(8))
        websiteConnectionsContext = context
    }

    func websiteConnectionChanged(_ link: LinkedWebsite, removed: Bool = false) {
        guard isAuthenticated, !accountPresentationUnavailable else { return }
        if websiteConnectionsContext?.permitsRetention(in: self) != true { savedConnectedWebsites = [] }
        for (target, reader) in websiteConversationReaders where target.link_id == link.id {
            if removed || reader.link != link || reader.link.source_name != link.source_name || reader.link.read_mode != link.read_mode {
                reader.retire(); websiteConversationReaders.removeValue(forKey: target)
            }
        }
        websiteConversationReaderOrder.removeAll { websiteConversationReaders[$0] == nil }
        if removed {
            websiteReaders.removeValue(forKey: link.id)?.retire()
            savedConnectedWebsites.removeAll { $0.id == link.id }
        } else {
            savedConnectedWebsites.removeAll { $0.id == link.id }
            if savedConnectedWebsites.count < 8 { savedConnectedWebsites.append(link) }
        }
        websiteConnectionsContext = WebsiteReaderContext(state: self)
        websiteConnectionsRevision &+= 1
    }

    private func retireWebsiteConnections() {
        for reader in websiteConversationReaders.values { reader.retire() }
        websiteConversationReaders = [:]; websiteConversationReaderOrder = []
        for reader in websiteReaders.values { reader.retire() }
        websiteReaders = [:]; savedConnectedWebsites = []
        websiteConnectionsContext = nil
    }

    var connection: AccountConnection? {
        didSet {
            if authorizationIdentity(for: oldValue) != authorizationIdentity(for: connection) {
                retireWebsiteConnections()
                if connectionAttemptID.flatMap({ communityPostComposer.activeSwitch(attempt: $0) }) == nil {
                    invalidateCommunityPostEditing()
                }
                personalPresentation.clearForAccountSelection(connectionAttemptID)
            }
        }
    }
    var recentBasstoks = Array((UserDefaults.standard.stringArray(forKey: RecentBasstoks.key) ?? [])
        .filter { $0.count <= 2048 }.prefix(12))
    private(set) var accountLinks = RecentBasstoks.links(from: UserDefaults.standard.data(forKey: RecentBasstoks.linksKey))
    enum CreationDestination: String {
        case account, community, namedAccount
    }

    private(set) var creationDestination = CreationDestination(rawValue:
        UserDefaults.standard.string(forKey: RecentBasstoks.creationDestinationKey) ?? "") ?? .account

    func accountLinks(for destination: AccountDestination) -> [AccountLink] {
        accountLinks.filter { $0.destination == destination &&
            (destination == .community || $0.accountID != connection?.accountID) }
    }

    var isCommunityContext: Bool {
        guard let connection else { return false }
        return accountLinks.contains { $0.destination == .community &&
            $0.accountID == connection.accountID && $0.origin == connection.baseURL.absoluteString }
    }

    var canAddNamedAccount: Bool {
        isAuthenticated && !isCommunityContext && !phoneVerificationRequired &&
            !accountPresentationUnavailable && verifiedPhoneNumber != nil &&
            connection?.baseURL.host != "basstok.com"
    }

    // Navigation captures identity as well as address; the address can later
    // belong to another Account. connect still revalidates current access.
    private var communityReturnConnection: AccountConnection?
    private var personalReturnConnection: AccountConnection? {
        if let communityReturnConnection { return communityReturnConnection }
        guard let saved = accountLinks.first(where: { $0.destination == .account }),
              let origin = URL(string: saved.origin) else { return nil }
        return AccountConnection(baseURL: origin, accountID: saved.accountID, account: nil)
    }
    private var pushBadgeOrigin: String? {
        isCommunityContext
            ? personalReturnConnection?.baseURL.absoluteString
            : connection?.baseURL.absoluteString
    }
    var hasPersonalDestination: Bool {
        personalReturnConnection != nil
    }
    private var creationReturn: (connection: AccountConnection, destination: AccountDestination, tab: AppTab)?
    private var creationSource: (accountID: String, sessionToken: String)?
    private var communitySource: (connection: AccountConnection, token: String)?
    var groupInvitation: GroupInvitationLink?
    var showsCommunityJoin = false
    var groupInvitationsScope: PersonalPresentation.Scope?
    private(set) var joiningGroupInvitation = false
    var presentedGroupInvitation: GroupInvitationLink? {
        guard initialAccess == .ready || initialAccess == .phoneEntry,
              !showsAuthentication, !showsCreation else { return nil }
        return groupInvitation
    }

    // A launch action, not personal provisioning.
    func presentCommunityJoin() {
        guard authenticationStep == .idle, !joiningGroupInvitation, !showsCreation else { return }
        cancelActivityPushNavigation()
        showsCommunityJoin = true
    }
    var canManageGroupInvitations: Bool {
        isAuthenticated && !accountPresentationUnavailable &&
            member?.systemLabels.contains(.manager) == true && connection?.account?.membershipAdmission == .invitationRequired
    }

    func openGroupInvitation(_ url: URL) {
        do {
            let link = try GroupInvitationLink.parse(url)
            guard !joiningGroupInvitation, authenticationStep == .idle else { return }
            cancelActivityPushNavigation()
            groupInvitation = link
            showsCommunityJoin = false
        } catch {
            notice = AppNotice(style: .error, title: localized("Invitation unavailable"),
                message: localized("This invitation link isn’t valid."), retryable: false)
        }
    }


    func prepareGroupInvitation(_ link: GroupInvitationLink) async throws -> PreparedGroupInvitation {
        let scope = personalPresentationScope
        guard groupInvitation?.id == link.id else { throw CancellationError() }
        let target = try await api.discover(link.origin.absoluteString)
        try Task.checkCancellation()
        guard scope == personalPresentationScope, groupInvitation?.id == link.id else { throw CancellationError() }
        guard target.baseURL == link.origin, target.account?.membershipAdmission != .open else {
            throw BasstokTransportError.invalidResponse
        }
        let saved = try await vault.token(for: target)
        try Task.checkCancellation()
        guard scope == personalPresentationScope, groupInvitation?.id == link.id else { throw CancellationError() }
        return PreparedGroupInvitation(link: link, target: target, scope: scope,
            restoresMembership: saved != nil || (isAuthenticated && connection?.accountID == target.accountID && connection?.baseURL == target.baseURL))
    }

    func dismissGroupInvitation() {
        guard !joiningGroupInvitation else { return }
        groupInvitation = nil
        if pendingJoin?.input.invitation_token != nil { pendingJoin = nil }
    }

    func acceptGroupInvitation(_ prepared: PreparedGroupInvitation) async throws {
        guard !joiningGroupInvitation, prepared.scope == personalPresentationScope,
              groupInvitation?.id == prepared.link.id, prepared.target.baseURL == prepared.link.origin else { throw CancellationError() }
        if let pending = pendingJoin, pending.origin == prepared.target.baseURL,
           pending.input.invitation_token == prepared.link.token, connection?.accountID == prepared.target.accountID {
            joiningGroupInvitation = true
            defer { joiningGroupInvitation = false }
            await authenticate(purpose: .join)
            try Task.checkCancellation()
            guard groupInvitation?.id == prepared.link.id, connection?.baseURL == prepared.target.baseURL,
                  connection?.accountID == prepared.target.accountID else { throw CancellationError() }
            if sessionToken == pending.input.completion_token, isAuthenticated || phoneVerificationRequired {
                groupInvitation = nil; initialAccess = .ready; selectedTab = .home
            }
            return
        }
        let source = isAuthenticated ? connection.flatMap { current in sessionToken.map { (connection: current, token: $0) } } : nil
        joiningGroupInvitation = true
        defer { joiningGroupInvitation = false }
        captureCommunitySource()
        if !isCommunityContext { communityReturnConnection = isAuthenticated ? connection : nil }
        await connect(to: prepared.target.baseURL.absoluteString, destination: .community, requiredTarget: prepared.target)
        try Task.checkCancellation()
        guard groupInvitation?.id == prepared.link.id,
              connection?.baseURL == prepared.target.baseURL, connection?.accountID == prepared.target.accountID else { throw CancellationError() }
        initialAccess = .ready
        if prepared.restoresMembership || sessionToken != nil {
            groupInvitation = nil
            if !isAuthenticated && !phoneVerificationRequired { showsAuthentication = true }
            else { selectedTab = .home }
            return
        }
        let targetFence = presentationPublicationFence()
        if let source {
            guard source.connection.accountID != prepared.target.accountID,
                  try await vault.token(for: source.connection) == source.token else { throw CancellationError() }
            try Task.checkCancellation()
        }
        guard canPublishPresentation(targetFence), groupInvitation?.id == prepared.link.id, connection?.baseURL == prepared.target.baseURL,
              connection?.accountID == prepared.target.accountID, sessionToken == nil else { throw CancellationError() }
        communitySource = source
        let candidate = try StableIdentity.sessionToken()
        pendingJoin = (prepared.target.baseURL, EnrollmentRequest(completion_token: candidate,
            invitation_token: prepared.link.token))
        await authenticate(purpose: .join)
        try Task.checkCancellation()
        guard groupInvitation?.id == prepared.link.id, connection?.baseURL == prepared.target.baseURL,
              connection?.accountID == prepared.target.accountID else { throw CancellationError() }
        if sessionToken == candidate, isAuthenticated || phoneVerificationRequired { groupInvitation = nil; selectedTab = .home }
    }

    func membershipInvitations() async throws -> [MembershipInvitation] {
        guard canManageGroupInvitations else { throw CancellationError() }
        let scope = personalPresentationScope
        let result = try await performAuthenticated { try await api.membershipInvitations() }
        try Task.checkCancellation()
        guard scope == personalPresentationScope, canManageGroupInvitations else { throw CancellationError() }
        return result
    }

    func issueMembershipInvitation() async throws -> IssuedMembershipInvitation {
        guard canManageGroupInvitations, let issuer = member?.id else { throw CancellationError() }
        let scope = personalPresentationScope
        let result = try await performAuthenticated { try await api.issueMembershipInvitation() }
        try Task.checkCancellation()
        guard scope == personalPresentationScope, canManageGroupInvitations else { throw CancellationError() }
        guard result.invitation.issuedByMemberID == issuer else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func revokeMembershipInvitation(_ id: String) async throws {
        guard canManageGroupInvitations else { throw CancellationError() }
        let scope = personalPresentationScope
        try await performAuthenticated { try await api.revokeMembershipInvitation(id) }
        try Task.checkCancellation()
        guard scope == personalPresentationScope, canManageGroupInvitations else { throw CancellationError() }
    }

    private func captureCommunitySource() {
        if !isCommunityContext, isAuthenticated, verifiedPhoneNumber != nil,
           let connection, let sessionToken, connection.baseURL.host != "basstok.com" {
            communitySource = (connection, sessionToken)
        }
    }

    func refreshSavedCommunities() async {
        guard isAuthenticated, !isCommunityContext else { return }
        await reconcileCommunityLinks(admittedUnder: presentationPublicationFence())
    }

    private func reconcileCommunityLinks(admittedUnder fence: PresentationPublicationFence) async {
        guard let current = connection, canPublishPresentation(fence), isAuthenticated else { return }
        do {
            if isCommunityContext {
                guard let source = communitySource, let targetToken = sessionToken,
                      source.connection.accountID != current.accountID,
                      try await vault.token(for: source.connection) == source.token else { return }
                let sourceAPI = try await api.savedAccountSession(connection: source.connection, token: source.token)
                let saved = try await sourceAPI.saveCommunity(sourceAccountID: source.connection.accountID,
                    sourceToken: source.token, targetAccountID: current.accountID, targetToken: targetToken)
                guard canPublishPresentation(fence), saved.accountID == current.accountID,
                      saved.origin == current.baseURL.absoluteString else { return }
                communitySource = nil
            } else {
                let saved = try await withAPIAuthorization(admittedUnder: fence) { try await api.savedCommunities() }
                guard canPublishPresentation(fence) else { return }
                accountLinks = try RecentBasstoks.reconciling(saved, for: current, in: accountLinks)
                if let data = try? JSONEncoder().encode(accountLinks) {
                    UserDefaults.standard.set(data, forKey: RecentBasstoks.linksKey)
                }
            }
        } catch {
            guard !Task.isCancelled, canPublishPresentation(fence) else { return }
            if (error as? BasstokAPIError)?.isSessionExpired == true { communitySource = nil }
        }
    }

    private func rememberAccountLink(destination: AccountDestination? = nil) {
        guard let connection else { return }
        accountLinks = RecentBasstoks.remembering(connection, destination: destination,
            isAdmin: member.map { $0.systemLabels.contains(.manager) },
            pendingAdmin: memberSafety?.pendingInitialFounder, in: accountLinks)
        if let data = try? JSONEncoder().encode(accountLinks) {
            UserDefaults.standard.set(data, forKey: RecentBasstoks.linksKey)
        }
    }

    func beginCreation(destination requestedDestination: CreationDestination) async {
        guard phase != .connecting, !showsCreation else { return }
        let fence = presentationPublicationFence()
        if pendingCreationCompletion == nil,
           requestedDestination == .namedAccount || creationDestination == .namedAccount,
           let saved = try? await vault.pendingCreation(), canPublishPresentation(fence), !showsCreation,
           let origin = creationDestination == .namedAccount ? connection?.baseURL : URL(string: "https://basstok.com") {
            pendingCreationCompletion = (origin, saved)
        }
        guard canPublishPresentation(fence), phase != .connecting, !showsCreation else { return }
        let destination = pendingCreationHostname == nil ? requestedDestination : creationDestination
        if destination == .namedAccount, !canAddNamedAccount { return }
        if destination == .community { captureCommunitySource() }
        if pendingCreationHostname == nil {
            if destination != .account, isAuthenticated,
               let connection, let sessionToken, connection.baseURL.host != "basstok.com" {
                creationSource = (connection.accountID, sessionToken)
            } else { creationSource = nil }
        }
        if destination != .namedAccount, creationReturn == nil, let connection, connection.baseURL.host != "basstok.com" {
            creationReturn = (connection, isCommunityContext ? .community : .account, selectedTab)
        }
        if pendingCreationHostname == nil {
            creationDestination = destination
            UserDefaults.standard.set(destination.rawValue, forKey: RecentBasstoks.creationDestinationKey)
        }
        showsAccount = false
        // Keep the current task and its authority until the person chooses
        // Create. Hosting preparation belongs inside the existing form.
        if destination != .account {
            if !isCommunityContext { communityReturnConnection = connection }
            showsCreation = true
            return
        }
        if connection?.baseURL.host != "basstok.com" { await connect(to: "https://basstok.com") }
        showsCreation = connection?.baseURL.host == "basstok.com"
    }

    func closeCreationPresentation() async {
        guard !showsCreation, phase == .ready else { return }
        let previous = creationReturn
        creationReturn = nil
        creationSource = nil
        guard connection?.baseURL.host == "basstok.com", let previous else { return }
        await connect(to: previous.connection.baseURL.absoluteString, destination: previous.destination,
                      requiredTarget: previous.connection) { self.selectedTab = previous.tab }
    }

    func openCommunity(_ target: AccountConnection) async {
        captureCommunitySource()
        if !isCommunityContext { communityReturnConnection = isAuthenticated ? connection : nil }
        if let connection, target.baseURL == connection.baseURL, target.accountID == connection.accountID {
            rememberAccountLink(destination: .community)
            cancelActivityPushNavigation()
            selectedTab = .home
            return
        }
        await connect(to: target.baseURL.absoluteString, destination: .community, requiredTarget: target,
                      keepingCommunityPost: true, keepingNativeImages: true) {
            self.cancelActivityPushNavigation()
            self.selectedTab = .home
        }
    }


    // The explicit Join selection owns its exact target; a pending membership
    // proceeds through the existing target phone gate without a personal Account.
    func joinCommunityFromEntry(_ target: AccountConnection) async throws {
        guard target.baseURL.host?.lowercased() != "basstok.com", authenticationStep == .idle,
              !joiningGroupInvitation else { throw BasstokTransportError.invalidCommunityAddress }
        let entryFence = presentationPublicationFence()
        let savedToken = try await vault.token(for: target)
        let restoresMembership = savedToken != nil ||
            (connection?.baseURL == target.baseURL && connection?.accountID == target.accountID && sessionToken != nil)
        guard canPublishPresentation(entryFence) else { throw CancellationError() }
        await openCommunity(target)
        try Task.checkCancellation()
        guard connection?.baseURL == target.baseURL, connection?.accountID == target.accountID,
              connection?.baseURL.host?.lowercased() != "basstok.com",
              phase == .ready, !accountPresentationUnavailable else { throw CancellationError() }
        initialAccess = .ready
        if sessionToken == nil && !restoresMembership {
            guard target.account?.membershipAdmission != .invitationRequired else {
                throw BasstokAPIError(status: 403, code: "invitation_required",
                    message: localized("Use an invitation link to join."),
                    retryable: false, retryAfter: nil)
            }
            await authenticate(purpose: .join)
            try Task.checkCancellation()
            guard connection?.baseURL == target.baseURL, connection?.accountID == target.accountID else { throw CancellationError() }
            guard isAuthenticated || phoneVerificationRequired else { throw BasstokTransportError.invalidResponse }
        }
        showsCommunityJoin = false
        if !isAuthenticated && !phoneVerificationRequired { showsAuthentication = true }
        selectedTab = .home
    }

    @discardableResult
    func selectPrimaryDestination(_ destination: AppTab, reselecting: Bool = false) -> Task<Void, Never>? {
        guard destination.primaryDestination == destination else { return nil }
        primaryDestinationWasReselected = reselecting
        if destination == .phone {
            phoneNavigationRevision &+= 1
            if selectedTab.primaryDestination == .phone && (!isCommunityContext || isAuthenticated) { phoneReselectionRevision &+= 1 }
        }
        if destination == .email { emailNavigationRevision &+= 1 }
        if destination == .messages { messagesNavigationRevision &+= 1 }
        if destination == .contacts { contactsNavigationRevision &+= 1 }
        if destination == .communities {
            postsNavigationRevision &+= 1
            cancelActivityPushNavigation()
            if isCommunityContext, selectedTab.primaryDestination != .communities { selectedTab = .home }
            else if !isCommunityContext { selectedTab = .communities }
            return nil
        }
        if isCommunityContext, !(destination == .phone && isAuthenticated) {
            return Task { await returnToPersonalAccount(destination: destination) }
        } else {
            cancelActivityPushNavigation()
            selectedTab = destination
        }
        return nil
    }

    func leaveCommunity() async {
        cancelActivityPushNavigation()
        if hasPersonalDestination { await returnToPersonalAccount(destination: .communities) }
        else { selectedTab = .communities }
    }

    func returnToPersonalAccount(destination: AppTab) async {
        guard phase != .connecting else { return }
        cancelActivityPushNavigation()
        guard isCommunityContext else { selectedTab = destination; return }
        guard let target = personalReturnConnection else {
            openAccountChooser()
            return
        }
        if connection?.baseURL == target.baseURL, connection?.accountID == target.accountID {
            rememberAccountLink(destination: .account)
            selectedTab = destination
            return
        }
        await connect(to: target.baseURL.absoluteString, destination: .account,
                      requiredTarget: target, keepingCommunityPost: true,
                      keepingNativeImages: true) { self.selectedTab = destination }
    }
    var currentMemberIdentity: MemberIdentity? {
        guard let connection, let member else { return nil }
        return MemberIdentity(accountID: connection.accountID, memberID: member.id)
    }

    var member: Member? {
        didSet {
            if let previous = oldValue, let member, previous.id != member.id { invalidateCommunityPostEditing() }
            if let draft = communityPostComposer.draft, let member,
               connection?.baseURL == draft.source.baseURL, connection?.accountID == draft.owner.accountID,
               member.id != draft.owner.memberID { invalidateCommunityPostEditing() }
            if oldValue?.id != member?.id {
                retireWebsiteConnections()
                if oldValue == nil || member == nil { personalPresentation.clearForAccountSelection(connectionAttemptID) }
                else { personalPresentation.clear() }
            } else if let member, oldValue?.avatar != member.avatar {
                // A photo replacement changes only this identity's image, not
                // its mail, contact, usage or other same-owner read facts.
                personalPresentation.discardAvatar(.member(member.id), retaining: member.avatar?.id,
                    scope: personalPresentationScope)
            }
        }
    }
    private(set) var verifiedPhoneNumber: String? {
        didSet {
            if oldValue != verifiedPhoneNumber { personalPresentation.discardCallerIDSelection() }
        }
    }
    private(set) var phoneRecoveryAvailable = false
    var hasSavedAccess: Bool { phoneRecoveryAvailable || memberSafety?.hasSavedAccess == true }
    var phoneVerificationRequired = false {
        didSet {
            if phoneVerificationRequired {
                pendingInitialWelcome = nil
                personalPresentation.messagesInbox.clear()
                personalPresentation.callHistory.clear()
                personalPresentation.discardCallerIDSelection()
                incomingSharePublisher.clear()
                invalidateCommunityPostEditing()
            }
        }
    }
    var ownIdentityLabel: String {
        verifiedPhoneNumber.map(PhoneCall.displayNumber) ?? (memberSafety?.recoveryEmailVerifiedAt != nil ? memberSafety?.recoveryEmail : nil)
            ?? member.map(memberPresentationName) ?? localized("You")
    }

    var ownDisplayName: String? {
        guard let name = member?.displayName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name != "Personal" else { return nil }
        return name
    }


    // Personal is the automatic creator placeholder, not a person's name.
    // Reuse only this owner's already-read public address or actual handle.
    func memberPresentationName(_ value: Member) -> String {
        if !value.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           value.displayName != "Personal" { return value.displayName }
        if value.id == member?.id {
            if let address = personalPresentation.myCardFacts(scope: personalPresentationScope).email?.address {
                return address
            }
            if value.handle.isEmpty || value.handle == "personal" { return localized("You") }
        }
        return value.handle.isEmpty ? localized("Member") : "@" + value.handle
    }

    var ownProfileName: String { ownDisplayName ?? ownIdentityLabel }

    var ownMessageRecipient: Participant? {
        member.map { Participant(id: $0.id, displayName: selfIdentityLabel(name: ownProfileName)) }
    }

    func chatTitle(_ chat: Chat) -> String {
        chat.displayTitle(currentMember: currentMemberIdentity, currentMemberName: ownProfileName)
    }

    func isOwnVerifiedPhone(_ recipient: String) -> Bool {
        guard isAuthenticated, let verifiedPhoneNumber else { return false }
        return newMessagePhoneNumber(recipient) == verifiedPhoneNumber
    }

    var labels: [Label] = []
    var selectedLabelID: String?
    private var topicOverviewRead: (detail: TopicDetail, fence: PresentationPublicationFence)?
    var contentFeeds: [String: [StorySummary]] = [:]
    var contentNextOffsets: [String: UInt64] = [:]
    let contentDetails = StoryDetailPresentation()
    // Exact conversations opened or changed by this Member. Filing owns the lists.
    nonisolated static let maximumCachedChats = 50
    var chats: [Chat] = []
    var messages: [ChatLocator: [Message]] = [:]
    var messageWindows: [ChatLocator: ChatMessageWindowPresentation] = [:]
    private var messageWindowRequests: [ChatLocator: UUID] = [:]
    let activity = MemberActivity()
    private(set) var notificationUnreadCounts: NotificationUnreadCounts?
    private var notificationUnreadRefreshTask: Task<Void, Never>?
    let storySearch = StorySearchPresentation()
    let assetCache: AssetReadCache
    private enum MessageAudioRead {
        case available(MessageAudioPresentation)
        case unavailable
    }
    // Extend the existing disposable duration read, independently of viewport
    // cursors and Asset metadata eviction. No bytes, files or players live here.
    @ObservationIgnored private var messageAudioReads: [AssetLocator: (value: MessageAudioRead, usedAt: Date)] = [:]
    private var assetLoadRequests: [AssetLocator: (generation: UUID, readers: Int)] = [:]
    private(set) var assetReadRevision: UInt64 = 0
    var pendingMutationIDs: Set<String> = []
    var failedMutationIDs: Set<String> = []
    // The existing pending Message presentation borrows these exact handles.
    // They own no files or retries; the editor/outbox still owns that work.
    struct PendingMessageMedia {
        let attachment: UploadAttachment
        var waveform: AudioMessageWaveform? = nil
        var isPrepared = true
        var uploadedAssetID: String? = nil
    }
    private var pendingMessageMedia: [String: (fence: PresentationPublicationFence, chat: ChatLocator,
        media: [PendingMessageMedia], createdAt: Date, confirmedMessageID: String?)] = [:]
    // One ephemeral presentation fact from the existing local send operation.
    // Neither incoming own Messages nor restored outbox entries manufacture it.
    struct MessageSendTarget: Equatable {
        let submissionID: String
        let source: MessageAssetSource
    }
    private(set) var messageSendTarget: MessageSendTarget?
    private var refreshingPresentation: PresentationPublicationFence?
    var isRefreshing: Bool {
        refreshingPresentation.map(canPublishPresentation) ?? false
    }
    var notice: AppNotice?
    private var trackedAccountDeletions: Set<String> = []
    var hasAccountDeletionReceipt: Bool { !trackedAccountDeletions.isEmpty }
    var hasCurrentAccountDeletionReceipt: Bool {
        connection.map { trackedAccountDeletions.contains($0.accountID) } ?? false
    }
    private var checkingAccountDeletionStatus = false
    private var accountDeletionNoticeID: UUID?
    private var completedAccountDeletionHandle: AccountDeletionHandle?
    var showsAccount = false
    var showsAuthentication = false
    var requestedPlanContextID: UUID?
    var showsRequestedPlan: Bool {
        BasstokDistribution.includesPaidOffer && requestedPlanContextID == sessionAuthorizationContextID
    }
    var requestedChatDestination: ChatDestination?
    var requestedMessageContact: BasstokContactAddress?
    var presentedPrivateChatImport: PrivateChatImportRequest?
    var requestedEmailDestination: EmailLocator?
    var requestedPhoneDestination: PhoneNotificationTarget?
    var requestedWebsiteDestination: WebsiteNotificationRequest?
    struct PushNavigation: Equatable {
        enum Destination: Equatable, Sendable {
            case content(StoryDestination)
            case chat(ChatDestination)
            case email(EmailLocator)
            case phone(PhoneNotificationTarget)
            case website(WebsiteNotificationTarget)
        }
        let id = UUID()
        let context: UUID
        let memberID: String
        let destination: Destination
    }
    var requestedPushNavigation: PushNavigation?
    private var pushTapID = UUID()
    private var activityConnectionAttemptID: UUID?
    private struct ActivityPushResolution: Sendable {
        let account: PushAccount
        let notification: NotificationReference
        let destination: PushNavigation.Destination
    }
    private var pushLookupTask: Task<ActivityPushResolution, Error>?
    private var activityPushReads: Set<String> = []
    private var devicePushToken: String?
    private var pushRegistrationTask: Task<Void, Never>?
    private var pushRegistrationSuspended = false
    private var requestingPushPermission = false
    private struct RegisteredActivityPush: Equatable {
        let token: String
        let updatesBadge: Bool
    }
    private var registeredPush: [String: RegisteredActivityPush] = [:]
    private let activityAccounts: PushAccountStore
    private let nativeCallAccounts: PushAccountStore
    private var nativeCallDeviceToken: String?
    private var nativeCallTokenKnown = false
    private var nativeCallRegistration: Task<Void, Never>?
    private var nativeCallRegistrationAgain = false
    private var registeredNativeCalls: [String: String] = [:]
    private(set) var accountPresentationUnavailable = false
    private(set) var accountAddressUnavailable = false {
        didSet {
            if accountAddressUnavailable {
                pendingInitialWelcome = nil
                personalPresentation.messagesInbox.clear()
                personalPresentation.callHistory.clear()
                personalPresentation.discardCallerIDSelection()
                followingPresentation.clear()
                parkedFollowing = nil
            }
        }
    }
    private(set) var unavailableContentIDs: Set<String> = []
    private(set) var unavailableChatIDs: Set<ChatLocator> = []
    var pushAuthorizationDenied = false
    var memberSafety: MemberSafety? {
        didSet {
            if memberSafety?.deletionRequestedAt != nil { invalidateCommunityPostEditing() }
            if oldValue?.canUseManagedPhone != memberSafety?.canUseManagedPhone ||
                oldValue?.pendingInitialFounder != memberSafety?.pendingInitialFounder {
                personalPresentation.discardCallerIDSelection()
            }
            if let previous = oldValue, let current = memberSafety,
               previous.blockedMembers != current.blockedMembers || previous.deletionRequestedAt != current.deletionRequestedAt {
                invalidateCommunityPostEditing()
            }
            if oldValue?.blockedMembers != memberSafety?.blockedMembers ||
                oldValue?.deletionRequestedAt != memberSafety?.deletionRequestedAt {
                if oldValue == nil || memberSafety == nil { personalPresentation.clearForAccountSelection(connectionAttemptID) }
                else { personalPresentation.clear() }
            }
        }
    }
    // Disposable current-session presentation; server reads and dial admission own authority.
    private var sharedCallingPresentation: (context: UUID, value: SharedCallingState)?
    var sharedCallingState: SharedCallingState? {
        guard isAuthenticated, !accountPresentationUnavailable,
              sharedCallingPresentation?.context == sessionAuthorizationContextID else { return nil }
        return sharedCallingPresentation?.value
    }
    private var presentedMemberPrivacy: (context: UUID, owner: MemberIdentity, value: MemberPrivacy)?
    var cachedMemberPrivacy: MemberPrivacy? {
        guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable, !accountAddressUnavailable,
              let saved = presentedMemberPrivacy, saved.context == sessionAuthorizationContextID,
              saved.owner == currentMemberIdentity else { return nil }
        return saved.value
    }
    private(set) var typingChatID: ChatLocator?

    private let api: BasstokAPI
    private let vault: SessionVault
    private let incomingSharePublisher: IncomingSharePublisher
    private let snapshots: SnapshotStore
    private let outbox: MutationOutbox
    private let contentDrafts: StoryDraftOutbox
    private let pendingAssets: PendingAssetStore
    // Fences disposable authorization-scoped reads without exposing the bearer.
    private(set) var sessionAuthorizationContextID = UUID()
    private var sessionAuthorizationGeneration: UInt64 = 0
    private var sessionToken: String?
    var passkeyProvider: any PasskeyAuthorizing = PlatformPasskeys()
    var showsRecoveryEmail = false
    var showsCreation = false
    private var refreshTask: Task<Void, Never>?
    private var memberEventTask: Task<Void, Never>?
    private var callingTextSending: Set<ChatLocator> = []
    let callRuntime: CallRuntime
    let phoneRuntime: PhoneRuntime
    var foregroundPhone: ForegroundPhone? { phoneRuntime.owner }
    private var retainedPhoneActivity: Bool {
        guard let phone = foregroundPhone else { return false }
        return phone.call != nil || phone.outgoingNumber != nil || phone.message != nil || phone.cleanupFailed
    }
    private(set) var managedEmailRevision: UInt64 = 0
    var phoneSystem: SystemPhone { phoneRuntime.system }
    var phonePushRegistered: Bool { phoneRuntime.pushRegistered }
    var phonePushFailure: String? { phoneRuntime.failure }
    var phonePushRegistering: Bool { phoneRuntime.registering }
    var phonePushStatus: String {
        if phonePushRegistered { return localized("Call notifications are registered on this device.") }
        if let phonePushFailure { return phonePushFailure }
        return phoneMicrophoneAllowed
            ? localized("Device notifications could not connect. Try again.")
            : localized("Allow microphone access to receive calls.")
    }
    var phoneMicrophoneAllowed: Bool { phoneRuntime.microphoneAllowed }
    private var startupTask: Task<Void, Never>?
    private var initialAccessTask: Task<Void, Never>?
    private var typingIndicatorTask: Task<Void, Never>?
    private var typingPostTask: Task<Void, Never>?
    private var typingPostChatID: ChatLocator?
    private var typingPostGeneration: UInt = 0
    private var typingPostThrottle = TypingPostThrottle()
    private let typingIndicatorLifetime: Duration
    private var snapshotGeneration: UInt64 = 0
    private var presentationGeneration: UInt64 = 0 {
        didSet { retireWebsiteConnections() }
    }
    private var sessionCleanupInProgress = false
    private var quarantinedSnapshotMemberID: String?
    private enum StagedAttachment {
        case preparing(CommunityPostComposer.Admission?)
        case ready(UploadAttachment, CommunityPostComposer.Admission?)
        case removing(UploadAttachment, CommunityPostComposer.Admission?, UUID)

        var attachment: UploadAttachment? {
            switch self {
            case .preparing: nil
            case let .ready(attachment, _), let .removing(attachment, _, _): attachment
            }
        }
        var communityPost: CommunityPostComposer.Admission? {
            switch self {
            case let .preparing(owner), let .ready(_, owner), let .removing(_, owner, _): owner
            }
        }
        var removalID: UUID? {
            if case let .removing(_, _, operation) = self { return operation }
            return nil
        }
        var isPreparing: Bool { if case .preparing = self { return true }; return false }
    }
    private var stagedAttachments: [AttachmentStagingScope: [String: StagedAttachment]] = [:]
    var isPreparingCommunityPostAttachment: Bool {
        stagedAttachments[.contentCreation, default: [:]].values.contains { $0.isPreparing }
    }
    private var connectionAttemptID: UUID?
    private var passkeyCompletionAttemptID: UUID?
    private var pendingRecoveryCompletion: (origin: URL, proof: String, input: PasskeyCompletion)?
    private var pendingCreationCompletion: (origin: URL, input: EnrollmentRequest)?
    var pendingCreationHostname: String? { pendingCreationCompletion?.input.hostname }
    var pendingCreationPrivacy: AccountCreationPrivacy? { pendingCreationCompletion?.input.privacy }
    private var pendingAddedPasskey: (origin: URL, memberID: String, input: PasskeyCompletion)?
    private var pendingEmailSignIn: PendingEmailSignIn?
    private var emailSignInProof: String?
    private var openingEmailSignInLink = false
    private struct CustodyEmailAttempt {
        let id: UUID
        let source: AccountConnection
        let sourceOwner: MemberIdentity
        let sourceToken: String
        let sourceFence: PresentationPublicationFence
        let vaultContext: APIAuthorizationContext
        let destination: AccountConnection
        let previousToken: String?
        let client: BasstokAPI
        let proof: PendingEmailSignIn
    }
    private var startingCustodyEmailAttempt: UUID?
    private var custodyEmailAttempt: CustodyEmailAttempt?
    private var completingCustodyEmailAttempt: UUID?
    private(set) var custodyEmailLink: RecoveryEntry?
    private var pendingJoin: (origin: URL, input: EnrollmentRequest)?
    var founderEntry: RecoveryEntry?
    var activatesManager = false
    private var memberEventTaskGeneration: UInt64 = 0

    init(
        api: BasstokAPI = BasstokAPI(),
        vault: SessionVault = SessionVault(),
        snapshots: SnapshotStore = SnapshotStore(),
        outbox: MutationOutbox = MutationOutbox(),
        contentDrafts: StoryDraftOutbox = StoryDraftOutbox(),
        pendingAssets: PendingAssetStore = PendingAssetStore(),
        activityAccounts: PushAccountStore = PushAccountStore(),
        incomingSharePublisher sharePublisher: IncomingSharePublisher? = nil,
        typingIndicatorLifetime: Duration = .seconds(5),
        phoneAccounts: PushAccountStore = PushAccountStore(purpose: .phone_call),
        nativeCallAccounts: PushAccountStore = PushAccountStore(purpose: .native_call),
        phoneSystem: SystemPhone = SystemPhone(),
        phoneMicrophoneAuthorized: @escaping () -> Bool = { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
        makePhoneEndpoint: @escaping (PhoneAudioActivation) -> any ForegroundPhoneEndpoint = { PhoneEndpoint(audio: $0) }
    ) {
        self.api = api
        self.vault = vault
        let presentation = PersonalPresentation(vault: vault, pendingAssets: pendingAssets)
        personalPresentation = presentation
        assetCache = AssetReadCache(previews: presentation.storyMediaPreviews)
        self.snapshots = snapshots
        self.outbox = outbox
        self.contentDrafts = contentDrafts
        self.pendingAssets = pendingAssets
        self.activityAccounts = activityAccounts
        precondition(nativeCallAccounts.purpose == .native_call)
        self.nativeCallAccounts = nativeCallAccounts
        self.incomingSharePublisher = sharePublisher ?? IncomingSharePublisher()
        self.typingIndicatorLifetime = typingIndicatorLifetime
        callRuntime = CallRuntime(system: phoneSystem)
        phoneRuntime = PhoneRuntime(api: api, vault: vault, accounts: phoneAccounts,
            system: phoneSystem, microphoneAuthorized: phoneMicrophoneAuthorized, makeEndpoint: makePhoneEndpoint)
        phoneRuntime.expired = { [weak self] account, token, error in
            guard let self, connection?.baseURL == account.origin,
                  connection?.accountID == account.accountID, sessionToken == token else { return }
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: presentationPublicationFence())
        }
        phoneSystem.bindNative(to: self)
        privateContacts.bind(to: self)
        personalPresentation.mailbox.bind(to: self)
        personalPresentation.incomingShareWillClear = { [weak self] in self?.incomingSharePublisher.clear() }
        personalPresentation.communityReplyDiscarded = { [weak self] draft in
            guard let attachment = draft.attachment else { return }
            Task {
                await self?.discardStagedAttachment(attachment, scope: .content(draft.context.destination.contentID),
                    quarantineConnection: draft.context.scope.read.publication.connection)
            }
        }
        incomingSharePublisher.clear()
    }

    var currentContents: [StorySummary] {
        contentFeeds[currentFeedKey] ?? []
    }

    var hasLoadedCurrentContentFeed: Bool { contentFeeds[currentFeedKey] != nil }

    var selectedLabel: Label? {
        selectedLabelID.flatMap { id in labels.first { $0.id == id } }
    }

    func displayName(for authorship: Authorship) -> String {
        if let displayName = authorship.displayName, !displayName.isEmpty {
            return displayName
        }
        return localized("Community member")
    }

    var isAuthenticated: Bool { member != nil && sessionToken != nil }

    func isChatUnavailable(_ chatID: ChatLocator) -> Bool {
        unavailableChatIDs.contains(chatID)
    }

    func communityReply(_ destination: StoryDestination) -> CommunityReplyEditing? {
        guard let draft = personalPresentation.communityReplyEditing,
              isCurrentCommunityReply(draft.context), draft.context.destination == destination.contentResource,
              !draft.textTooLarge else { return nil }
        return draft
    }

    func beginCommunityReply(_ destination: StoryDestination) -> CommunityReplyEditing? {
        guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
              let owner = currentMemberIdentity, !unavailableContentIDs.contains(destination.contentID) else { return nil }
        if let draft = communityReply(destination) { return draft }
        personalPresentation.discardCommunityReply()
        let draft = CommunityReplyEditing(context: .init(id: UUID(), scope: personalPresentationScope,
            owner: owner, destination: destination.contentResource))
        personalPresentation.communityReplyEditing = draft
        return draft
    }

    func isCurrentCommunityReply(_ context: CommunityReplyContext) -> Bool {
        personalPresentation.communityReplyEditing?.context == context &&
            isCommunityReplyScopeCurrent(context)
    }

    func isCommunityReplyScopeCurrent(_ context: CommunityReplyContext) -> Bool {
        // Account title/artwork refresh does not change the responsible principal.
        canPublishPresentation(context.scope.read.publication) &&
            context.scope.revision == personalPresentation.revision && context.owner == currentMemberIdentity &&
            isAuthenticated && !phoneVerificationRequired && !accountPresentationUnavailable &&
            !unavailableContentIDs.contains(context.destination.contentID)
    }

    func keepCommunityReply(_ context: CommunityReplyContext, text: String,
                            parent: CommunityReplyParent?, attachment: UploadAttachment?) {
        guard isCurrentCommunityReply(context) else { return }
        let fits = text.utf8.count <= CommunityReplyEditing.maximumTextBytes
        // An oversized editor may continue locally, but never restores older or truncated text.
        personalPresentation.communityReplyEditing?.text = fits ? text : ""
        personalPresentation.communityReplyEditing?.textTooLarge = !fits
        personalPresentation.communityReplyEditing?.parent = parent
        personalPresentation.communityReplyEditing?.attachment = attachment
    }

    func submitCommunityReply(_ context: CommunityReplyContext) -> Bool {
        guard isCurrentCommunityReply(context) else { return false }
        // The ordinary Comment send now owns any selected attachment.
        personalPresentation.communityReplyEditing = nil
        return true
    }

    func beginContentCreation(accountPosts: Bool = false) {
        pendingInitialWelcome = nil
        if isAuthenticated {
            if isCommunityContext || accountPosts, let owner = currentMemberIdentity {
                let scope = personalPresentationScope
                Task { _ = await openCommunityPostEditor(owner: owner, scope: scope, accountPosts: accountPosts) }
            } else {
                communityPostComposer.presentPersonal()
            }
        } else {
            showsAuthentication = true
        }
    }

    var canOpenCommunityPostEditor: Bool {
        phase == .ready && connection?.account != nil && isAuthenticated &&
            !phoneVerificationRequired && !accountPresentationUnavailable && !sessionCleanupInProgress &&
            memberSafety != nil && memberSafety?.deletionRequestedAt == nil
    }

    @discardableResult
    func openCommunityPostEditor(owner: MemberIdentity, scope: PersonalPresentation.Scope,
                                 accountPosts: Bool = false) async -> CommunityPostComposer.Admission? {
        guard scope == personalPresentationScope, currentMemberIdentity == owner,
              (isCommunityContext || accountPosts), canOpenCommunityPostEditor, let source = connection,
              let token = sessionToken, let name = member?.displayName else { return nil }
        if let abandoned = communityPostComposer.draft, abandoned.phase == .invalidated {
            guard await disposeInvalidCommunityPost(id: abandoned.id), scope == personalPresentationScope,
                  currentMemberIdentity == owner, sessionToken == token else { return nil }
        }
        let previous = communityPostComposer.draft
        if let previous {
            guard previous.phase == .kept, previous.source.baseURL == source.baseURL,
                  previous.owner == owner, previous.token == token else {
                notice = AppNotice(style: .error, title: localized("A post is still unfinished"),
                    message: localized("Return to its community to finish or discard it."), retryable: false)
                return nil
            }
        }
        do {
            // New unsent composition uses the already-admitted presentation
            // immediately. Only restoring retained work crosses a fresh source
            // session and attachment-ownership admission boundary.
            if previous != nil {
                let savedToken = try await vault.token(for: source)
                guard scope == personalPresentationScope, currentMemberIdentity == owner, sessionToken == token,
                      communityPostComposer.matches(previous) else { return nil }
                guard savedToken == token else { invalidateCommunityPostEditing(); return nil }
                let principal = try await withAPIAuthorization(admittedUnder: scope.read.publication) {
                    try await api.validateSession()
                }
                guard scope == personalPresentationScope, currentMemberIdentity == owner, sessionToken == token,
                      communityPostComposer.matches(previous) else { return nil }
                guard principal.memberID == owner.memberID, principal.admitted else {
                    invalidateCommunityPostEditing()
                    return nil
                }
            }
            let values = previous?.values ??
                CommunityPostComposer.Values(labelIDs: Set([selectedLabelID].compactMap { $0 }))
            let attachmentsPresent = values.attachments.isEmpty ? true : await pendingAssets.contains(values.attachments)
            // A deliberate Account selection has started before discovery or its
            // saved credential can be read. Keep the retained buffer available
            // to that switch until the destination has been resolved.
            guard phase == .ready, scope == personalPresentationScope,
                  currentMemberIdentity == owner, sessionToken == token,
                  communityPostComposer.matches(previous) else { return nil }
            for attachment in values.attachments {
                if let registered = stagedAttachments[.contentCreation]?[attachment.id], registered.attachment != attachment { return nil }
            }
            let admission = CommunityPostComposer.Admission(bufferID: previous?.id ?? UUID(), id: UUID(),
                source: source, owner: owner, memberName: name, scope: scope, attachmentsAvailable: attachmentsPresent)
            for attachment in values.attachments {
                stagedAttachments[.contentCreation, default: [:]][attachment.id] = .ready(attachment, admission)
            }
            communityPostComposer.present(admission, token: token, values: values)
            return admission
        } catch {
            if let denial = error as? BasstokAPIError, denial.isDefinitivePresentationClosure,
               scope == personalPresentationScope, currentMemberIdentity == owner, sessionToken == token,
               communityPostComposer.matches(previous) {
                invalidateCommunityPostEditing()
            }
            await handle(error, title: localized("Couldn’t open this post"), admittedUnder: scope.read.publication)
            return nil
        }
    }

    func communityPostValues(for admission: CommunityPostComposer.Admission) -> CommunityPostComposer.Values? {
        isCurrentCommunityPostEditor(admission) ? communityPostComposer.draft?.values : nil
    }

    func isCurrentCommunityPostEditor(_ admission: CommunityPostComposer.Admission) -> Bool {
        guard let draft = communityPostComposer.draft else { return false }
        return communityPostComposer.isPresented && communityPostComposer.admission == admission &&
            draft.source.baseURL == connection?.baseURL && draft.owner == currentMemberIdentity &&
            draft.token == sessionToken && admission.scope == personalPresentationScope &&
            isAuthenticated && !phoneVerificationRequired && !accountPresentationUnavailable &&
            memberSafety != nil && memberSafety?.deletionRequestedAt == nil
    }

    @discardableResult
    func keepCommunityPostEditor(_ admission: CommunityPostComposer.Admission, values: CommunityPostComposer.Values) async -> Bool {
        guard isCurrentCommunityPostEditor(admission), let draft = communityPostComposer.draft else { return false }
        guard admission.attachmentsAvailable else { return false }
        guard values.fitsBuffer else {
            notice = AppNotice(style: .error, title: localized("Couldn’t keep this post"),
                message: localized("It is too large to keep open. Continue editing or discard it."), retryable: false)
            return false
        }
        guard ownsCompleteCommunityPostAttachments(values.attachments, from: admission) else {
            notice = AppNotice(style: .error, title: localized("Couldn’t keep this post"),
                message: localized("An attachment is no longer available. The post has not been published."), retryable: false)
            return false
        }
        // Claim the selected references before yielding: unscoped callbacks
        // cannot start deleting them while the saved-session/file checks run.
        communityPostComposer.updateValues(values)
        let savedToken = try? await vault.token(for: draft.source)
        guard isCurrentCommunityPostEditor(admission) else { return false }
        guard savedToken == draft.token else { invalidateCommunityPostEditing(); return false }
        let filesPresent = await pendingAssets.contains(values.attachments)
        guard isCurrentCommunityPostEditor(admission) else { return false }
        guard filesPresent else {
            notice = AppNotice(style: .error, title: localized("Attachment unavailable"),
                message: localized("The complete post could not be kept. Discard it or continue editing."), retryable: false)
            return false
        }
        transferStagedAttachments(values.attachments, scope: .contentCreation)
        communityPostComposer.keep(values)
        return true
    }

    @discardableResult
    func discardCommunityPostEditor(_ admission: CommunityPostComposer.Admission) async -> Bool {
        guard communityPostComposer.admission == admission, let id = retireCommunityPostEditor() else { return false }
        return await disposeInvalidCommunityPost(id: id)
    }

    func communityPostEditorDisappeared(_ admission: CommunityPostComposer.Admission) async {
        // A kept editor has no staged ownership. A resumed appearance has a
        // different admission, even though its exact files are the same.
        // A native picker or internal destination may temporarily cover the
        // editor without closing the root presentation.
        guard !communityPostComposer.isPresented else { return }
        _ = await discardCommunityPostEditor(admission)
    }

    func admitCommunityPostAttachment(_ attachment: UploadAttachment, from admission: CommunityPostComposer.Admission) -> Bool {
        guard isCurrentCommunityPostEditor(admission) else { return false }
        if let entry = stagedAttachments[.contentCreation]?[attachment.id] {
            return entry.attachment == attachment && entry.communityPost == admission && entry.removalID == nil
        }
        // Photos may already be bounded in-memory bytes. File-backed media
        // must have passed through the existing PendingAssetStore importer.
        guard attachment.data != nil, attachment.fileURL == nil else { return false }
        stagedAttachments[.contentCreation, default: [:]][attachment.id] = .ready(attachment, admission)
        return true
    }

    func rejectCommunityPostAttachment(_ attachment: UploadAttachment, from admission: CommunityPostComposer.Admission) async {
        // A duplicate completion from an old appearance cannot delete a file
        // which the retained/resumed editor already owns.
        guard communityPostComposer.draft?.values.attachments.contains(attachment) != true else { return }
        await discardStagedAttachment(attachment, scope: .contentCreation, quarantineConnection: admission.source, communityPost: admission)
    }

    func removeCommunityPostAttachment(_ attachment: UploadAttachment, from admission: CommunityPostComposer.Admission) async {
        if isCurrentCommunityPostEditor(admission) {
            communityPostComposer.removeAttachment(attachment)
        } else {
            // A Remove tap may finish after Keep, but can only delete a file
            // which that exact retained buffer did not keep.
            guard communityPostComposer.draft?.id == admission.bufferID, communityPostComposer.draft?.phase == .kept,
                  admission.scope == personalPresentationScope,
                  communityPostComposer.draft?.values.attachments.contains(attachment) == false else { return }
        }
        await discardStagedAttachment(attachment, scope: .contentCreation, quarantineConnection: admission.source, communityPost: admission)
    }

    private func communityPostProtects(_ attachment: UploadAttachment, scope: AttachmentStagingScope) -> Bool {
        scope == .contentCreation && communityPostComposer.protects(attachment)
    }

    private func ownsCompleteCommunityPostAttachments(
        _ attachments: [UploadAttachment], from admission: CommunityPostComposer.Admission
    ) -> Bool {
        let entries = stagedAttachments[.contentCreation, default: [:]].filter { $0.value.communityPost == admission }
        guard !entries.values.contains(where: { $0.isPreparing }),
              Set(attachments.map(\.id)).count == attachments.count,
              attachments.allSatisfy({ entries[$0.id]?.attachment == $0 && entries[$0.id]?.removalID == nil }) else { return false }
        let ready = entries.values.filter { $0.removalID == nil }.compactMap(\.attachment)
        return Set(ready.map(\.id)) == Set(attachments.map(\.id))
    }

    private func retireCommunityPostEditor() -> UUID? {
        // Newly picked files may not yet be in the retained values.
        let staged = communityPostComposer.admission.map { admission in
            stagedAttachments[.contentCreation, default: [:]].values
                .filter { $0.communityPost == admission }.compactMap(\.attachment)
        } ?? []
        return communityPostComposer.invalidate(stagedAttachments: staged)
    }

    private func invalidateCommunityPostEditing() {
        guard let id = retireCommunityPostEditor() else { return }
        Task { _ = await disposeInvalidCommunityPost(id: id) }
    }

    private func disposeInvalidCommunityPost(id: UUID) async -> Bool {
        let fence = presentationPublicationFence()
        return await communityPostComposer.dispose(id, assets: pendingAssets) { attachments in
            unregisterStagedAttachments(attachments, scope: .contentCreation)
        } failed: { draft in
            // The failed removal belongs to unsubmitted editing state and cannot
            // invalidate a newer same-origin credential.
            if canPublishPresentation(fence), connection?.baseURL == draft.source.baseURL,
               currentMemberIdentity == draft.owner, sessionToken == draft.token {
                notice = AppNotice(style: .error, title: localized("Couldn’t discard this post"),
                    message: localized("Its attachments could not be removed. Open the editor to retry."), retryable: false)
            }
        }
    }

    private func communityPostAccountSwitch() async -> CommunityPostComposer.AccountSwitch? {
        guard let draft = communityPostComposer.draft, draft.phase == .kept, !phoneVerificationRequired,
              let token = sessionToken else { return nil }
        // A denied switch to another Account did not close the original
        // source. Its retained post can return through the same deliberate
        // switch path, with the original saved credential checked below.
        guard isAuthenticated || (accountPresentationUnavailable &&
            authorizationIdentity(for: connection) != authorizationIdentity(for: draft.source)) else { return nil }
        let scope = personalPresentationScope
        guard (try? await vault.token(for: draft.source)) == draft.token,
              scope == personalPresentationScope, sessionToken == token,
              communityPostComposer.matches(draft) else { return nil }
        return CommunityPostComposer.AccountSwitch(admission: draft.admission, leavingScope: scope, leavingToken: token)
    }

    private func beginCommunityPostAccountSwitch(_ permit: CommunityPostComposer.AccountSwitch?, attempt: UUID) -> CommunityPostComposer.AccountSwitch? {
        guard let permit, permit.leavingScope == personalPresentationScope, permit.leavingToken == sessionToken,
              communityPostComposer.beginSwitch(permit, attempt: attempt) else { return nil }
        return permit
    }

    private func communityPostSwitchForUnavailableTarget() -> CommunityPostComposer.AccountSwitch? {
        guard let draft = communityPostComposer.draft,
              authorizationIdentity(for: connection) != authorizationIdentity(for: draft.source) else { return nil }
        if let attempt = connectionAttemptID, let permit = communityPostComposer.activeSwitch(attempt: attempt) { return permit }
        // Later refresh/foreground cleanup of the same denied target must not
        // turn its Account closure into closure of the retained source.
        guard draft.phase == .kept, accountPresentationUnavailable, let token = sessionToken else { return nil }
        return CommunityPostComposer.AccountSwitch(admission: draft.admission, leavingScope: personalPresentationScope, leavingToken: token)
    }

    private func protectsUnavailableCommunityTarget(_ permit: CommunityPostComposer.AccountSwitch) -> Bool {
        guard let draft = communityPostComposer.draft, draft.admission == permit.admission, draft.phase == .kept,
              accountPresentationUnavailable,
              authorizationIdentity(for: connection) != authorizationIdentity(for: draft.source) else { return false }
        let leaving = permit.leavingScope.read.publication
        // Purge intentionally clears presentation/privacy revisions. It does
        // not change this captured Account/session authority. Comparing the
        // old presentation revision would quarantine an unchanged denied
        // target and dispose the unrelated retained source on its next read.
        return leaving.sessionAuthorizationContextID == sessionAuthorizationContextID &&
            authorizationIdentity(for: leaving.connection) == authorizationIdentity(for: connection) &&
            permit.leavingToken == sessionToken
    }

    func startUsingBasstok() async {
        if let initialAccessTask { await initialAccessTask.value; return }
        guard initialAccess == .restoring || initialAccess == .unavailable else { return }
        let work = Task { await openInitialAccess() }
        initialAccessTask = work
        await work.value
        initialAccessTask = nil
    }

    private func openInitialAccess() async {
        let retrying = initialAccess == .unavailable
        initialAccess = .opening
        await start()
        if retrying { await foregroundRefresh() }
        do {
            if isAuthenticated || phoneVerificationRequired || recoveryEntry != nil || showsAuthentication || showsAccount {
                initialAccess = .ready
                return
            }
            if connection == nil,
               let saved = recentBasstoks.first(where: { URL(string: $0)?.host != "basstok.com" }) {
                await connect(to: saved)
            }
            let pending = try await vault.pendingCreation()
            if let connection, connection.baseURL.host != "basstok.com", pending == nil {
                if isAuthenticated || phoneVerificationRequired || isCommunityContext || accountAddressUnavailable {
                    initialAccess = .ready
                    return
                }
                if sessionToken != nil {
                    initialAccess = .unavailable
                    return
                }
            }
            await connect(to: "https://basstok.com") {
                guard !self.isAuthenticated, self.sessionToken == nil, self.notice == nil else { return }
                guard let pending else { return }
                do {
                    guard let privacy = pending.privacy else { throw BasstokTransportError.invalidResponse }
                    try await self.createAccount(hostname: pending.hostname ?? "", privacy: privacy)
                }
                catch is CancellationError {}
                catch { await self.handle(error, title: localized("Couldn’t open Basstok")) }
            }
            if isAuthenticated || phoneVerificationRequired { initialAccess = .ready }
            else if connection?.baseURL.host == "basstok.com", notice == nil, pending == nil {
                initialAccess = .phoneEntry
            } else { initialAccess = .unavailable }
        } catch {
            initialAccess = .unavailable
            await handle(error, title: localized("Couldn’t open Basstok"))
        }
    }

    func openAccountChooser() {
        guard initialAccess != .opening else { return }
        initialAccess = .ready
        phase = .entry
        notice = nil
    }

    func start() async {
        if hasStarted { return }
        if let startupTask { await startupTask.value; return }
        if isAuthenticated {
            hasStarted = true
            phase = .ready
            refreshInBackground()
            return
        }
        let work = Task { await startPresentation() }
        startupTask = work
        await work.value
    }

    private func startPresentation() async {
        defer {
            hasStarted = true
        }
        let snapshot = await snapshots.load()
        let durableMutations = await outbox.all()
        let durableDraft = await contentDrafts.pending()
        let durableAttachments = durableMutations.flatMap(\.attachments) +
            (durableDraft?.attachments ?? [])
        guard await pendingAssets.sweep(preserving: durableAttachments) else {
            if let storedConnection = snapshot?.connection {
                await quarantineUnsafeRetryState(for: storedConnection)
            }
            return
        }
        if let snapshot {
            let storedConnection = snapshot.connection
            let entryContext = sessionAuthorizationContextID
            let restoredToken: String?
            do {
                if try await vault.isRetryQuarantined(for: storedConnection) {
                    guard entryContext == sessionAuthorizationContextID else { return }
                    _ = await recoverQuarantinedRetryState(for: storedConnection)
                    return
                }
                restoredToken = try await vault.token(for: storedConnection)
                guard entryContext == sessionAuthorizationContextID else { return }
                _ = try await configureAuthorization(connection: storedConnection, bearerToken: restoredToken)
            } catch is APIAuthorizationContextError {
                return
            } catch {
                guard entryContext == sessionAuthorizationContextID else { return }
                await handle(error, title: localized("Couldn’t open your account"))
                return
            }
            let restoreFence = presentationPublicationFence()
            phase = .ready
            quarantinedSnapshotMemberID = snapshot.memberID
            if restoredToken == nil, snapshot.memberID != nil {
                guard await discardAllPendingPresentation() else {
                    guard isCurrentAuthorizationContext(restoreFence) else { return }
                    await quarantineUnsafeRetryState(for: storedConnection)
                    return
                }
                guard isCurrentAuthorizationContext(restoreFence) else { return }
                quarantinedSnapshotMemberID = nil
                retainOnlyTenantContext()
                persistAccountSelection()
            }
            await reconcileSession()
            if isCurrentAuthorizationContext(restoreFence), quarantinedSnapshotMemberID == nil {
                refreshInBackground()
            }
        }
        await retryPendingMutations()
    }


    func openBasstok() async {
        if pendingCreationHostname != nil {
            await beginCreation(destination: creationDestination)
            return
        }
        let saved = recentBasstoks.first { URL(string: $0)?.host != "basstok.com" }
        var signedOutContext: UUID?
        await connect(to: saved ?? "https://basstok.com") {
            if !self.isAuthenticated, !self.phoneVerificationRequired, self.sessionToken == nil {
                signedOutContext = self.sessionAuthorizationContextID
            }
        }
        if isAuthenticated || phoneVerificationRequired { initialAccess = .ready; return }
        // A known private home may withhold its ordinary refresh without saved
        // access. Its successfully discovered, still-current sign-in context
        // can continue to phone proof; failed discovery cannot select this path.
        guard signedOutContext == sessionAuthorizationContextID, sessionToken == nil else { return }
        if connection?.baseURL.host != "basstok.com" { await connect(to: "https://basstok.com") }
        guard connection?.baseURL.host == "basstok.com", sessionToken == nil,
              !accountPresentationUnavailable, notice == nil else { return }
        showsAuthentication = false
        initialAccess = .phoneEntry
    }

    func connect(to address: String, activityRequestID: UUID? = nil,
                 destination: AccountDestination? = nil, requiredTarget: AccountConnection? = nil,
                 requiredTargetToken: String? = nil,
                 keepingCommunityPost: Bool = false,
                 keepingNativeImages: Bool = false,
                 keepingAuthentication: Bool = false,
                 openingInitialWelcome: Bool = false,
                 onConnected: () async -> Void = {}) async {
        if activityRequestID == nil { cancelActivityPushNavigation() }
        else if activityRequestID != pushTapID { return }
        guard !sessionCleanupInProgress else { return }
        let attemptID = UUID()
        var keptPostSwitch: CommunityPostComposer.AccountSwitch?
        connectionAttemptID = attemptID
        activityConnectionAttemptID = activityRequestID == nil ? nil : attemptID
        defer {
            personalPresentation.finishNativeImageNavigation(attemptID, session: nil, scope: personalPresentationScope)
            communityPostComposer.finishSwitch(keptPostSwitch, attempt: attemptID)
            if connectionAttemptID == attemptID { connectionAttemptID = nil }
            if activityConnectionAttemptID == attemptID { activityConnectionAttemptID = nil }
        }
        phase = .connecting
        notice = nil
        do {
            let leaving = presentationPublicationFence()
            let requestedPostSwitch = keepingCommunityPost ? await communityPostAccountSwitch() : nil
            guard connectionAttemptID == attemptID else { return }
            guard canPublishPresentation(leaving) else {
                if phase == .connecting { phase = connection == nil ? .entry : .ready }
                return
            }
            let candidateFenceEstablished = await invalidatePasskeyCompletion()
            guard connectionAttemptID == attemptID else { return }
            authenticationStep = .idle
            if !keepingAuthentication { showsAuthentication = false }
            guard candidateFenceEstablished else {
                if let connection {
                    await quarantineUnsafeRetryState(for: connection)
                }
                throw BasstokTransportError.invalidResponse
            }
            let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let enteredOrigin = trimmed.hasSuffix("/account") ? String(trimmed.dropLast("/account".count)) : trimmed
            let discoveryContextID = sessionAuthorizationContextID
            let discovered = try await api.discover(enteredOrigin)
            guard connectionAttemptID == attemptID,
                  sessionAuthorizationContextID == discoveryContextID else { return }
            if let requiredTarget {
                guard discovered.accountID == requiredTarget.accountID, discovered.baseURL == requiredTarget.baseURL else {
                    throw BasstokTransportError.invalidResponse
                }
            }
            let retryQuarantined = try await vault.isRetryQuarantined(
                for: discovered
            )
            guard connectionAttemptID == attemptID,
                  sessionAuthorizationContextID == discoveryContextID else { return }
            if retryQuarantined {
                let recovered = await recoverQuarantinedRetryState(for: discovered)
                guard connectionAttemptID == attemptID else { return }
                guard recovered else {
                    throw BasstokTransportError.invalidResponse
                }
            }
            let discoveredToken = try await vault.token(for: discovered)
            guard connectionAttemptID == attemptID,
                  sessionAuthorizationContextID == discoveryContextID else { return }
            if let requiredTargetToken, discoveredToken != requiredTargetToken {
                throw PersonalCustodyHandoffError.contextChanged
            }
            let canonical = try BasstokAPI.canonicalConnection(discovered)
            let previousConnection = connection
            let previousToken = sessionToken
            let changesAuthorization =
                authorizationIdentity(for: previousConnection) !=
                    authorizationIdentity(for: canonical) ||
                previousToken != discoveredToken
            if changesAuthorization {
                let keepsFollowing = requiredTarget != nil && discoveredToken != nil &&
                    (destination == .community || destination == .account && keepingNativeImages)
                if keepsFollowing, !isCommunityContext {
                    parkedFollowing = nil
                    if let session = nativePresentationSession,
                       let rows = followingPresentation.nativeFollowingRows(in: self) {
                        parkedFollowing = (session, personalPresentationScope.read.blockedMembers, rows)
                    }
                }
                if keepingNativeImages, requiredTarget != nil, discoveredToken != nil,
                   let session = nativePresentationSession {
                    personalPresentation.beginNativeImageNavigation(attemptID, session: session, scope: personalPresentationScope)
                }
                // Close the old presentation and every composer admission
                // synchronously while the old API authority is still the
                // actor's current authority. Durable/staged work is then
                // discarded or quarantined before the new tenant/token is
                // installed in AppState and before the API actor hop.
                showsAccount = false
                if discoveredToken != nil, requiredTarget != nil {
                    keptPostSwitch = beginCommunityPostAccountSwitch(requestedPostSwitch, attempt: attemptID)
                }
                clearPresentedAccount(keepingCommunityPost: keptPostSwitch, keepingNativeImagesFor: attemptID,
                                      keepingParkedFollowing: keepsFollowing)
                let neutralContext = beginAuthorizationQuiescence(
                    connection: previousConnection
                )
                await api.updateBearerToken(
                    nil, authorizationContext: neutralContext
                )
                guard connectionAttemptID == attemptID,
                      sessionAuthorizationContextID == neutralContext.id,
                      authorizationIdentity(for: connection) ==
                        authorizationIdentity(for: previousConnection),
                      sessionToken == nil else {
                    throw APIAuthorizationContextError.staleOrMissingContext
                }
                let pendingPresentationDiscarded =
                    await discardAllPendingPresentation(keepingCommunityPost: keptPostSwitch)
                guard connectionAttemptID == attemptID else { return }
                guard pendingPresentationDiscarded else {
                    if let previousConnection {
                        await quarantineUnsafeRetryState(for: previousConnection)
                    }
                    throw BasstokTransportError.invalidResponse
                }
                if let previousConnection {
                    do {
                        try await discardSnapshotProven()
                    } catch {
                        guard connectionAttemptID == attemptID else { return }
                        await quarantineUnsafeRetryState(for: previousConnection)
                        throw BasstokTransportError.invalidResponse
                    }
                }
                guard connectionAttemptID == attemptID,
                      sessionAuthorizationContextID == neutralContext.id,
                      authorizationIdentity(for: connection) ==
                        authorizationIdentity(for: previousConnection),
                      sessionToken == nil else {
                    throw APIAuthorizationContextError.staleOrMissingContext
                }
            }
            if let requiredTargetToken {
                let configuring = presentationPublicationFence()
                guard try await vault.token(for: canonical) == requiredTargetToken,
                      connectionAttemptID == attemptID, canPublishPresentation(configuring) else {
                    throw PersonalCustodyHandoffError.contextChanged
                }
                try Task.checkCancellation()
            }
            let configured = try await configureAuthorization(
                connection: canonical,
                bearerToken: discoveredToken
            )
            guard connectionAttemptID == attemptID else { return }
            if changesAuthorization {
                member = nil
            }
            connection = configured
            if discoveredToken == nil { persistAccountSelection() }
            accountAddressUnavailable = false
            recentBasstoks = RecentBasstoks.adding(configured.baseURL.absoluteString, to: recentBasstoks)
            UserDefaults.standard.set(recentBasstoks, forKey: RecentBasstoks.key)
            rememberAccountLink(destination: destination)
            if openingInitialWelcome, initialAccess == .phoneEntry, destination == .account,
               requiredTarget != nil, discoveredToken != nil {
                selectedTab = .communities
                pendingInitialWelcome = presentationPublicationFence()
            }
            await reconcileSession()
            guard connectionAttemptID == attemptID else { return }
            try Task.checkCancellation()
            if !isCommunityContext, let parked = parkedFollowing {
                parkedFollowing = nil
                if nativePresentationSession == parked.session,
                   personalPresentationScope.read.blockedMembers == parked.blockedMembers {
                    followingPresentation.restoreNativeFollowingRows(parked.rows, in: self)
                }
            }
            await onConnected()
            guard connectionAttemptID == attemptID else { return }
            try Task.checkCancellation()
            if initialAccess == .opening, configured.baseURL.host == "basstok.com",
               !isAuthenticated, !phoneVerificationRequired { phase = .ready; return }
            await refresh()
            guard connectionAttemptID == attemptID else { return }
            try Task.checkCancellation()
            personalPresentation.finishNativeImageNavigation(attemptID, session: nativePresentationSession,
                scope: personalPresentationScope, pictureID: connection?.account?.pictureAssetID, memberAvatarID: member?.avatar?.id)
            phase = .ready
            finishInitialPhoneEntryIfReady()
        } catch {
            guard connectionAttemptID == attemptID else { return }
            phase = connection == nil ? .entry : .ready
            await handle(error, title: localized("Couldn’t connect"))
        }
    }


    func authenticate(purpose: SessionEntryPurpose = .signIn) async {
        if purpose == .join, connection?.baseURL.host == "basstok.com" {
            guard !isAuthenticated, sessionToken == nil else { return }
            let fence = presentationPublicationFence()
            do { try await createAccount() }
            catch is CancellationError {}
            catch { await handle(error, title: localized("Couldn’t add account"), admittedUnder: fence) }
            return
        }
        await completeSignIn(purpose: purpose)
    }

    func updateAccountName(_ displayName: String) async throws {
        guard isAuthenticated, let memberID = member?.id else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let refreshed = try await withAPIAuthorization(admittedUnder: fence) {
            try await api.updateAccountName(displayName)
            return try await api.member(id: memberID)
        }
        guard canPublishPresentation(fence), member?.id == memberID else { throw CancellationError() }
        guard refreshed.id == memberID else { throw BasstokTransportError.invalidResponse }
        member = refreshed
    }

    func updateProfilePhoto(_ data: Data?) async throws {
        guard isAuthenticated, let memberID = member?.id else { throw CancellationError() }
        let updated = try await performAuthenticated {
            try await api.setProfilePhoto(data, memberID: memberID)
            return try await api.member(id: memberID)
        }
        guard updated.id == memberID, member?.id == memberID else { throw CancellationError() }
        member = updated
    }

    func memberPrivacy() async throws -> MemberPrivacy {
        guard let owner = currentMemberIdentity else { throw CancellationError() }
        let context = sessionAuthorizationContextID
        let scope = personalPresentationScope
        let bufferID = communityPostComposer.draft?.id
        let privacy: MemberPrivacy
        do { privacy = try await performAuthenticated { try await api.memberPrivacy() } }
        catch {
            if scope == personalPresentationScope, let denial = error as? BasstokAPIError,
               [401, 403, 404, 421].contains(denial.status) {
                presentedMemberPrivacy = nil
                if let bufferID, communityPostComposer.draft?.id == bufferID { invalidateCommunityPostEditing() }
            }
            throw error
        }
        guard scope == personalPresentationScope, !Task.isCancelled else { throw CancellationError() }
        if let saved = presentedMemberPrivacy, saved.context == context, saved.owner == owner, saved.value != privacy {
            retireWebsiteConnections()
            invalidateCommunityPostEditing()
            personalPresentation.clear()
        }
        presentedMemberPrivacy = (context, owner, privacy)
        return privacy
    }

    func setMemberPrivacy(_ privacy: MemberPrivacy) async throws -> MemberPrivacy {
        retireWebsiteConnections()
        let owner = currentMemberIdentity
        let context = sessionAuthorizationContextID
        invalidateCommunityPostEditing()
        personalPresentation.clear()
        guard let owner else { throw CancellationError() }
        let scope = personalPresentationScope
        let updated: MemberPrivacy
        do {
            updated = try await performAuthenticated {
                try await api.setMemberPrivacy(privacy)
                return try await api.memberPrivacy()
            }
        } catch {
            if scope == personalPresentationScope, let denial = error as? BasstokAPIError,
               [401, 403, 404, 421].contains(denial.status) { presentedMemberPrivacy = nil }
            throw error
        }
        personalPresentation.clear()
        presentedMemberPrivacy = (context, owner, updated)
        return updated
    }

    func isLiveChat(_ chatID: ChatLocator) -> Bool { chats.contains { $0.id == chatID && $0.form.isLive } }

    func canComposeOrdinaryMessage(in chatID: ChatLocator) -> Bool {
        guard let chat = chats.first(where: { $0.id == chatID }), chat.form.isLive else { return false }
        return !chat.isHistoricalPersonalDirectChat(for: currentMemberIdentity) &&
            !chat.isHistoricalPersonalGroup(for: currentMemberIdentity,
                roomsSupported: personalPresentation.privateMessageInbox.permitsRooms(in: self))
    }

    func markChatRead(chatID: ChatLocator, messageID: String) async throws {
        guard isLiveChat(chatID) else { throw CancellationError() }
        try await performAuthenticated { try await api.markChatRead(chatID: chatID, messageID: messageID) }
    }

    func chatReadReceipts(chatID: ChatLocator) async throws -> ChatReadReceipts {
        guard isLiveChat(chatID) else { throw CancellationError() }
        return try await performAuthenticated { try await api.chatReadReceipts(chatID: chatID) }
    }

    func canReadChatNotificationPreference(_ chatID: ChatLocator) -> Bool {
        guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
              !isChatUnavailable(chatID), let currentMemberIdentity else { return false }
        return chats.contains { $0.id == chatID && $0.form.isLive && $0.participants.contains { $0.member == currentMemberIdentity } }
    }


    func chatNotificationPreference(chatID: ChatLocator, muted: Bool? = nil) async throws -> ChatNotificationPreference {
        try Task.checkCancellation()
        guard canReadChatNotificationPreference(chatID) else { throw CancellationError() }
        let scope = personalPresentationScope
        let result = try await performAuthenticated { try await api.chatNotificationPreference(chatID: chatID, muted: muted) }
        try Task.checkCancellation()
        guard scope == personalPresentationScope, canReadChatNotificationPreference(chatID) else { throw CancellationError() }
        return result
    }


    var canImportPrivateChatHistory: Bool {
        isAuthenticated && !phoneVerificationRequired && verifiedPhoneNumber != nil &&
            !accountPresentationUnavailable && !isCommunityContext && currentMemberIdentity != nil
    }

    func beginPrivateChatImport(file: URL? = nil) {
        guard presentedPrivateChatImport == nil else { return }
        presentedPrivateChatImport = PrivateChatImportRequest(state: self, file: file)
    }

    func importPrivateChatHistory(_ source: WhatsAppPreparedSource, workspaceParent: URL,
                                 admittedUnder fence: PresentationPublicationFence) async throws -> Chat {
        guard canPublishPresentation(fence), canImportPrivateChatHistory, source.owner == currentMemberIdentity else {
            throw CancellationError()
        }
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let chat = try await withAPIAuthorization(admittedUnder: fence) {
                try await WhatsAppHistorySubmission.submit(source, using: captured, workspaceParent: workspaceParent) {
                    try await MainActor.run {
                        guard self.canPublishPresentation(fence), self.canImportPrivateChatHistory,
                              source.owner == self.currentMemberIdentity else { throw CancellationError() }
                    }
                }
            }
            guard canPublishPresentation(fence), canImportPrivateChatHistory, source.owner == currentMemberIdentity else {
                throw CancellationError()
            }
            replaceChat(chat)
            return chat
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }


    func setMessageReaction(chatID: ChatLocator, messageID: String, kind: ReactionKind?) async {
        guard isLiveChat(chatID), isAuthenticated, !isChatUnavailable(chatID) else { return }
        let fence = presentationPublicationFence()
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let message = try await withAPIAuthorization(admittedUnder: fence) {
                try await captured.setReaction(ChatDestination(chatID: chatID, messageID: messageID), kind: kind)
                return try await captured.notificationMessage(chatID: chatID, messageID: messageID)
            }
            guard message.id == messageID else { throw BasstokTransportError.invalidResponse }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { return }
            reconcileMessageReaction(message, chatID: chatID)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { return }
            await handle(error, title: localized("Couldn’t update this reaction"), admittedUnder: fence)
        }
    }

    func reconcileMessageReaction(_ message: Message, chatID: ChatLocator) {
        reconcileMessageAssets(message, chatID: chatID)
        guard !isChatUnavailable(chatID), let index = messages[chatID]?.firstIndex(where: { $0.id == message.id }) else { return }
        messages[chatID]?[index] = message
        if let chatIndex = chats.firstIndex(where: { $0.id == chatID }) {
            if chats[chatIndex].latestMessage?.id == message.id { chats[chatIndex].latestMessage = message }
        }
    }

    private func refreshMessageReaction(chatID: ChatLocator, messageID: String) async {
        guard isAuthenticated, !isChatUnavailable(chatID),
              messages[chatID]?.contains(where: { $0.id == messageID }) == true else { return }
        let fence = presentationPublicationFence()
        do {
            let message = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.notificationMessage(chatID: chatID, messageID: messageID)
            }
            guard message.id == messageID else { throw BasstokTransportError.invalidResponse }
            guard canPublishPresentation(fence), !Task.isCancelled, !isChatUnavailable(chatID) else { return }
            reconcileMessageReaction(message, chatID: chatID)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { return }
            guard canPublishPresentation(fence), !Task.isCancelled,
                  (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true else { return }
            messages[chatID]?.removeAll { $0.id == messageID }
            invalidateMessageAssets(in: chatID, messageID: messageID)
            if let index = chats.firstIndex(where: { $0.id == chatID }) {
                if chats[index].latestMessage?.id == messageID { chats[index].latestMessage = nil }
            }
        }
    }

    func messageReactions(chatID: ChatLocator, messageID: String) async throws -> [MessageReactionPerson] {
        guard isAuthenticated, !isChatUnavailable(chatID) else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.messageReactions(ChatDestination(chatID: chatID, messageID: messageID))
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            return result
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { throw CancellationError() }
            throw error
        }
    }

    func deleteMessage(chatID: ChatLocator, messageID: String) async {
        guard isAuthenticated, !isChatUnavailable(chatID) else { return }
        let fence = presentationPublicationFence()
        do {
            let message = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.deleteMessage(chatID: chatID, messageID: messageID)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { return }
            replaceMessage(message, chatID: chatID)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { return }
            await handle(error, title: localized("Couldn’t delete this message"), admittedUnder: fence)
        }
    }



    func chatPhone(chatID: ChatLocator, action: ChatPhoneAction = .load) async throws -> ChatPhone {
        guard isAuthenticated, !isChatUnavailable(chatID) else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            if case let .configure(connectionID) = action {
                let current = try await withAPIAuthorization(admittedUnder: fence) {
                    try await captured.chatPhone(chatID: chatID)
                }
                guard canPublishPresentation(fence), !isChatUnavailable(chatID), !Task.isCancelled else { throw CancellationError() }
                guard current.configurableConnectionID == connectionID else { throw BasstokTransportError.invalidResponse }
            }
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await captured.chatPhone(chatID: chatID, action: action)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) {
                throw CancellationError()
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func sendSMS(chatID: ChatLocator, id: String, input: SMSInput) async throws -> Message {
        guard isAuthenticated, !isChatUnavailable(chatID), let author = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await captured.sendSMS(chatID: chatID, id: id, input: input)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID), value.author == author else { throw CancellationError() }
            replaceMessage(value, chatID: chatID)
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) {
                throw CancellationError()
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func managedSMS() async throws -> ManagedSMSState {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let value = try await withAPIAuthorization(admittedUnder: fence) { try await captured.managedSMS() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    // Borrow the existing outbox's
    // bytes for optimistic presentation; unpublished Assets have no read URL.
    private func messageMediaPresentation(chatID: ChatLocator, messageID: String) -> (id: String, media: [PendingMessageMedia])? {
        guard isAuthenticated, !isChatUnavailable(chatID) else { return nil }
        guard let entry = pendingMessageMedia.first(where: { id, value in
            (id == messageID || value.confirmedMessageID == messageID) && value.chat == chatID &&
                (pendingMutationIDs.contains(id) || value.confirmedMessageID != nil) && canPublishPresentation(value.fence)
        }) else { return nil }
        return (entry.key, entry.value.media)
    }

    func messageRowID(chatID: ChatLocator, messageID: String) -> String {
        messageMediaPresentation(chatID: chatID, messageID: messageID)?.id ?? messageID
    }

    func messageAttachmentPresentation(chatID: ChatLocator, messageID: String, assetID: String) -> PendingMessageMedia? {
        messageMediaPresentation(chatID: chatID, messageID: messageID)?.media.first {
            $0.attachment.id == assetID || $0.uploadedAssetID == assetID
        }
    }

    func messageAttachmentRowID(chatID: ChatLocator, messageID: String, assetID: String) -> String {
        messageAttachmentPresentation(chatID: chatID, messageID: messageID, assetID: assetID)?.attachment.id ?? assetID
    }

    private func recordMessageAssetUpload(messageID: String, attachmentID: String, assetID: String,
                                          admittedUnder fence: PresentationPublicationFence) {
        guard canPublishPresentation(fence), pendingMessageMedia[messageID]?.fence == fence,
              let index = pendingMessageMedia[messageID]?.media.firstIndex(where: { $0.attachment.id == attachmentID }) else { return }
        pendingMessageMedia[messageID]?.media[index].uploadedAssetID = assetID
    }

    // The server owns canonical identities. Preserve only the existing audio
    // row's presentation identity/facts across its exact admitted replacement.
    // This record owns no file or retry; normal outbox retirement still runs.
    private func confirmMessageMedia(_ message: Message, chatID: ChatLocator, pendingID: String,
                                     admittedUnder fence: PresentationPublicationFence) {
        guard var value = pendingMessageMedia[pendingID], value.chat == chatID,
              value.fence == fence, canPublishPresentation(fence), !isChatUnavailable(chatID),
              value.media.contains(where: { $0.attachment.mediaType.hasPrefix("audio/") }),
              value.media.allSatisfy({ media in
                  media.uploadedAssetID.map { id in message.assets.contains { $0.id == id } } == true
              }) else { return }
        value.confirmedMessageID = message.id
        for index in value.media.indices {
            let media = value.media[index]
            value.media[index] = PendingMessageMedia(attachment: UploadAttachment(metadataOf: media.attachment),
                waveform: media.waveform, uploadedAssetID: media.uploadedAssetID)
        }
        pendingMessageMedia[pendingID] = value
    }

    func restorePendingMessageAttachments(chatID: ChatLocator, messageID: String) async {
        guard isAuthenticated, !isChatUnavailable(chatID), pendingMutationIDs.contains(messageID),
              pendingMessageMedia[messageID] == nil, let author = currentMemberIdentity else { return }
        let fence = presentationPublicationFence(), scope = accountScopeKey
        let mutation = await outbox.all().first { mutation in
            guard case .message(let message) = mutation.payload else { return false }
            return mutation.id == messageID && mutation.accountScopeKey == scope &&
                mutation.author == author && message.chatID == chatID
        }
        guard !Task.isCancelled, canPublishPresentation(fence), !isChatUnavailable(chatID),
              pendingMutationIDs.contains(messageID), pendingMessageMedia[messageID] == nil,
              let mutation else { return }
        pendingMessageMedia[messageID] = (fence, chatID, mutation.attachments.map { PendingMessageMedia(attachment: $0) },
            mutation.createdAt, nil)
    }


    func pendingCallingText(chatID: ChatLocator) async throws -> PendingMutation? {
        guard isAuthenticated, !isChatUnavailable(chatID), let author = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let community = accountScopeKey
        let pending = await outbox.all().first { mutation in
            guard case let .callingText(text) = mutation.payload else { return false }
            return mutation.accountScopeKey == community && mutation.author == author && text.chatID == chatID
        }
        guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
        return pending
    }

    func discardCallingText(chatID: ChatLocator) async throws {
        guard !callingTextSending.contains(chatID) else { throw CancellationError() }
        callingTextSending.insert(chatID)
        defer { callingTextSending.remove(chatID) }
        let fence = presentationPublicationFence()
        if let pending = try await pendingCallingText(chatID: chatID) {
            try await finishPendingMutation(pending, quarantineConnection: fence.connection)
        }
        guard canPublishPresentation(fence) else { throw CancellationError() }
    }

    func sendCallingText(chatID: ChatLocator, input: SIPMessageInput) async throws -> Message {
        guard isAuthenticated, !isChatUnavailable(chatID), let author = currentMemberIdentity,
              input.isValid, !callingTextSending.contains(chatID) else { throw CancellationError() }
        callingTextSending.insert(chatID)
        defer { callingTextSending.remove(chatID) }
        let fence = presentationPublicationFence()
        let candidate = PendingMutation(id: StableIdentity.uuid(), accountScopeKey: accountScopeKey,
            author: author, createdAt: Date(), payload: .callingText(.init(chatID: chatID, input: input)))
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let existing = try await pendingCallingText(chatID: chatID)
            let calling = try await withAPIAuthorization(admittedUnder: fence) { try await captured.chatCalling(chatID: chatID) }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            guard existing != nil || (calling.sipMessageAvailable && calling.registration == .registered && calling.connection != nil)
            else {
                throw BasstokAPIError(status: 409, code: "calling_text_unavailable",
                    message: localized("Text sending is unavailable."), retryable: true, retryAfter: nil)
            }
            let pending = try await outbox.appendOrReuseCallingText(candidate)
            guard canPublishPresentation(fence), !isChatUnavailable(chatID), !Task.isCancelled else {
                if shouldDiscard(pending, admittedUnder: fence) {
                    _ = await discardPendingMutations([pending], quarantineConnection: fence.connection)
                }
                throw CancellationError()
            }
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await captured.sendCallingText(chatID: chatID, id: pending.id, input: input)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID), value.author == currentMemberIdentity else { throw CancellationError() }
            replaceMessage(value, chatID: chatID)
            if value.sip?.status != .unconfirmed {
                try await finishPendingMutation(pending, quarantineConnection: fence.connection)
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func accountPhone(_ action: MemberPhoneAction = .load) async throws -> MemberPhone {
        guard sessionToken != nil, isAuthenticated || phoneVerificationRequired else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope, revision = personalPresentation.myCardRevision
        let wasRequired = phoneVerificationRequired
        do {
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.accountPhone(action)
            }
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            if case .load = action {
                guard revision == personalPresentation.myCardRevision else { throw CancellationError() }
            } else { personalPresentation.myCardChanged() }
            verifiedPhoneNumber = value.verifiedPhone?.phoneNumber
            phoneRecoveryAvailable = value.canRecover
            personalPresentation.storeMyCardMobile(value.verifiedPhone, scope: scope)
            if value.verifiedPhone != nil, phoneVerificationRequired {
                await reconcileSession()
                if isAuthenticated { refreshInBackground() }
            } else if value.verifiedPhone == nil, case .remove = action {
                await reconcileSession()
                if isAuthenticated { refreshInBackground() }
            }
            if case .complete = action, wasRequired, value.verifiedPhone != nil, canPublishPresentation(fence) {
                try await ensurePersonalEmailAfterAdmission()
                guard canPublishPresentation(fence) else { throw CancellationError() }
            }
            return value
        } catch {
            if case .load = action, canPublishPresentation(fence), scope == personalPresentationScope,
               revision == personalPresentation.myCardRevision {
                discardMyCardAfterDeniedRead(error, scope: scope)
                if let failure = error as? BasstokAPIError,
                   failure.isDefinitivePresentationClosure || failure.status == 401 ||
                    failure.code == "member_admission_required" || failure.isAccountAddressUnavailable {
                    // A proven denial of the current phone read retires both
                    // its private number and any same-number caller-ID work.
                    if verifiedPhoneNumber == nil { personalPresentation.discardCallerIDSelection() }
                    else { verifiedPhoneNumber = nil }
                    phoneRecoveryAvailable = false
                }
            }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func callingSenderNumbers(fax: Bool = false) async throws -> [String] {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let numbers = try await withAPIAuthorization(admittedUnder: fence) { try await captured.callingSenderNumbers(fax: fax) }
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            personalPresentation.storeSenderNumbers(numbers, scope: scope, fax: fax)
            return numbers
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            if scope == personalPresentationScope, personalPresentation.senderNumbers(scope: scope, fax: fax) != nil,
               (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { personalPresentation.clear() }
            throw error
        }
    }

    func accountPhoneNumber(_ action: AccountPhoneNumberAction = .load) async throws -> AccountPhoneNumber {
        guard isAuthenticated, !isCommunityContext else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        let revision = personalPresentation.myCardRevision
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let value = try await withAPIAuthorization(admittedUnder: fence) { try await captured.accountPhoneNumber(action) }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            if action == .load {
                guard revision == personalPresentation.myCardRevision else { throw CancellationError() }
            } else { personalPresentation.clear() }
            personalPresentation.storeAssignedPhoneNumber(value, scope: personalPresentationScope)
            return value
        } catch {
            if action == .load { discardMyCardAfterDeniedRead(error, scope: scope) }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            throw error
        }
    }

    func managedEmail(setup: Bool = false) async throws -> ManagedEmailState {
        guard isAuthenticated, !isCommunityContext else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope, revision = personalPresentation.myCardRevision
        do {
            try Task.checkCancellation()
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.managedEmail(setup: setup)
            }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), scope == personalPresentationScope,
                  setup || revision == personalPresentation.myCardRevision else { throw CancellationError() }
            guard value.mailboxID == nil || value.mailboxID == currentMemberIdentity?.memberID else { throw BasstokTransportError.invalidResponse }
            if setup { personalPresentation.myCardChanged() }
            personalPresentation.storeMyCardEmail(value, scope: scope)
            if setup, value.address != nil { managedEmailRevision &+= 1 }
            return value
        } catch {
            if !setup { discardMyCardAfterDeniedRead(error, scope: scope) }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func accountUsage() async throws -> AccountUsage {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let result = try await withAPIAuthorization(admittedUnder: fence) { try await captured.accountUsage() }
            guard canPublishPresentation(fence), scope == personalPresentationScope, !Task.isCancelled else { throw CancellationError() }
            personalPresentation.storeAccountUsage(result, scope: scope)
            return result
        } catch {
            if scope == personalPresentationScope,
               let failure = error as? BasstokAPIError,
               [401, 403, 404, 421].contains(failure.status) {
                personalPresentation.discardAccountUsage()
            }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func accountPlan(refresh store: AccountPlan.Store? = nil, originalTransactionID: String? = nil) async throws -> AccountPlan {
        guard sessionToken != nil, isAuthenticated || phoneVerificationRequired else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        do {
            guard originalTransactionID == nil || store == .apple else { throw BasstokTransportError.invalidResponse }
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                if store == .apple { return try await captured.verifyApplePlan(originalTransactionID: originalTransactionID) }
                if store == .googlePlay { return try await captured.refreshGooglePlan() }
                return try await captured.accountPlan()
            }
            guard canPublishPresentation(fence), scope == personalPresentationScope, !Task.isCancelled else { throw CancellationError() }
            personalPresentation.storeAccountPlan(result, scope: scope)
            return result
        } catch {
            if scope == personalPresentationScope,
               let failure = error as? BasstokAPIError,
               [401, 403, 404, 421].contains(failure.status) {
                personalPresentation.discardAccountPlan()
            }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func callingCredit(transactionID: String? = nil) async throws -> CallingCredit {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                try await captured.callingCredit(transactionID: transactionID)
            }
            guard canPublishPresentation(fence), !Task.isCancelled else { throw CancellationError() }
            return result
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence), !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }


    var isPendingFounder: Bool { memberSafety?.pendingInitialFounder == true }
    var canUseManagedPhone: Bool {
        !isCommunityContext && memberSafety?.canUseManagedPhone == true
    }

    var showsPhone: Bool {
        isAuthenticated && (canUseManagedPhone || sharedCallingState?.canManage == true ||
            sharedCallingState?.lines.isEmpty == false || retainedPhoneActivity)
    }

    var offersManagedTelephone: Bool { BasstokDistribution.includesPaidOffer && canUseManagedPhone }

    var canChoosePhoneRoute: Bool {
        isAuthenticated && !accountPresentationUnavailable &&
            (offersManagedTelephone || sharedCallingState?.lines.isEmpty == false)
    }

    var canPrepareTelephoneCall: Bool {
        BasstokDistribution.includesPaidOffer ? showsPhone : canChoosePhoneRoute
    }

    var showsTelephoneTab: Bool {
        isAuthenticated && (canChoosePhoneRoute ||
            (BasstokDistribution.includesPaidOffer ? !isCommunityContext : retainedPhoneActivity))
    }

    func requireManagerActivation() throws {
        if isPendingFounder {
            activatesManager = true
            showsRecoveryEmail = true
            throw BasstokAPIError(status: 403, code: "founder_activation_required",
                message: localized("Add a recovery email to manage this community."), retryable: false, retryAfter: nil)
        }
    }

    func sendRecoveryEmail(_ email: String) async throws {
        try await performAuthenticated { try await api.verifyRecoveryEmail(email: email, activateManager: activatesManager) }
    }

    func refreshAccountAccess() async {
        guard passkeyCompletionAttemptID == nil else { return }
        await reconcileSession()
    }

    func foregroundRefresh() async {
        guard passkeyCompletionAttemptID == nil else { return }
        await reconcileSession(quietlyForKnownChannel: true)
        guard passkeyCompletionAttemptID == nil else { return }
        await refresh()
    }

    func requestAccountRecovery(_ email: String) async throws {
        let fence = presentationPublicationFence()
        try await withAPIAuthorization(admittedUnder: fence) { try await api.requestRecovery(email: email) }
        guard canPublishPresentation(fence) else { throw CancellationError() }
        pendingRecoveryCompletion = nil
    }

    func openRecoveryLink(_ url: URL) {
        cancelActivityPushNavigation()
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "email_sign_in_token" }) == true {
            if let attempt = custodyEmailAttempt, custodyEmailAttemptIsCurrent(attempt),
               let entry = try? RecoveryLink.parse(url.absoluteString, parameter: "email_sign_in_token",
                   expectedOrigin: attempt.destination.baseURL),
               attempt.proof.accepts(entry, currentOrigin: attempt.destination.baseURL) {
                custodyEmailLink = entry
                return
            }
            guard !openingEmailSignInLink, !isAuthenticated else { return }
            openingEmailSignInLink = true
            Task {
                defer { openingEmailSignInLink = false }
                do { try await completeEmailSignIn(link: url.absoluteString) }
                catch {
                    notice = AppNotice(style: .error, title: localized("Couldn’t open this email link"),
                        message: localized("Return to the browser or app that requested this email and paste the link there, or request a new email here."),
                        retryable: false)
                }
            }
            return
        }
        if let fragment = url.fragment, fragment.hasPrefix("founder=") {
            do {
                guard !isAuthenticated, authenticationStep == .idle,
                      let host = url.host, url.path == "/account", url.query == nil,
                      url.scheme == "https", url.user == nil, url.password == nil else { return }
                let origin = try BasstokAPI.normalizeCommunityAddress(
                    "https://" + host + (url.port.map { ":" + String($0) } ?? ""), allowLocalHTTP: false)
                let entry = try RecoveryLink.parse(origin.absoluteString + "/account?recovery_token=" +
                    String(fragment.dropFirst(8)), expectedOrigin: origin)
                Task {
                    await connect(to: entry.origin.absoluteString)
                    guard connection?.baseURL == entry.origin, !isAuthenticated else { return }
                    founderEntry = entry
                    showsAuthentication = true
                }
            } catch {}
            return
        }
        do {
            let entry = try RecoveryLink.parse(url.absoluteString)
            guard authenticationStep == .idle else { return }
            if recoveryEntry?.origin == entry.origin && recoveryEntry?.token == entry.token { return }
            if pendingRecoveryCompletion?.origin != entry.origin || pendingRecoveryCompletion?.proof != entry.token {
                pendingRecoveryCompletion = nil
            }
            showsAuthentication = false
            showsCreation = false
            showsAccount = false
            recoveryEntry = entry
        } catch {
            if url.path == "/account" {
                notice = AppNotice(style: .error, title: localized("Recovery link unavailable"),
                    message: error.localizedDescription, retryable: false)
            }
        }
    }

    // Account selection is navigation,
    // never an email lookup or a new membership. Keep the requesting sheet open.
    func selectRecoveryAccount(_ address: String) async -> URL? {
        guard !isAuthenticated, sessionToken == nil, authenticationStep == .idle,
              pendingCreationHostname == nil else { return nil }
        var selected: (AccountConnection, UUID)?
        await connect(to: address, keepingAuthentication: true) {
            if let connection = self.connection {
                selected = (connection, self.sessionAuthorizationContextID)
            }
        }
        guard let selected, selected.1 == sessionAuthorizationContextID, notice == nil,
              connection?.baseURL == selected.0.baseURL, connection?.accountID == selected.0.accountID,
              !accountAddressUnavailable, !accountPresentationUnavailable else { return nil }
        return selected.0.baseURL
    }

    func requestPhoneRecovery(number: String, completion: String,
                              voiceCallerIDConsent: Bool = false) async throws -> PhoneRecoveryChallenge {
        guard !isAuthenticated, connection?.baseURL.host == "basstok.com", authenticationStep == .idle,
              MemberPhone.validNumber(number) else { throw BasstokTransportError.invalidResponse }
        let fence = presentationPublicationFence()
        let result = try await withAPIAuthorization(admittedUnder: fence) {
            try await api.requestPhoneRecovery(number: number, completion: completion,
                voiceCallerIDConsent: voiceCallerIDConsent)
        }
        try Task.checkCancellation()
        guard canPublishPresentation(fence), result.verification_id.utf8.count == 64,
              result.expires_at > UInt64(Date().timeIntervalSince1970) else { throw BasstokTransportError.invalidResponse }
        return result
    }

    func verifyPhoneRecovery(challenge: String, completion: String, code: String) async throws -> [PhoneRecoveryAccount] {
        guard !isAuthenticated, connection?.baseURL.host == "basstok.com", authenticationStep == .idle else {
            throw BasstokTransportError.invalidResponse
        }
        let fence = presentationPublicationFence()
        let result = try await withAPIAuthorization(admittedUnder: fence) {
            try await api.verifyPhoneRecovery(challenge: challenge, completion: completion, code: code)
        }
        try Task.checkCancellation()
        guard canPublishPresentation(fence), result.accounts.count <= 48,
              Set(result.accounts.map(\.account_id)).count == result.accounts.count,
              result.accounts.allSatisfy({ account in
                  !account.account_id.isEmpty && account.account_id.utf8.count <= 128 &&
                      URL(string: "https://" + account.hostname).map(Self.validCreatedAccountOrigin) == true
              }) else { throw BasstokTransportError.invalidResponse }
        return result.accounts
    }

    func recoverPhoneSession(challenge: String, completion: String, account: PhoneRecoveryAccount) async throws {
        guard !isAuthenticated, connection?.baseURL.host == "basstok.com",
              passkeyCompletionAttemptID == nil else { throw BasstokTransportError.invalidResponse }
        let fence = presentationPublicationFence()
        let attemptID = UUID()
        passkeyCompletionAttemptID = attemptID
        authenticationStep = .completing
        defer {
            if passkeyCompletionAttemptID == attemptID {
                passkeyCompletionAttemptID = nil
                authenticationStep = .idle
            }
        }
        let result = try await withAPIAuthorization(admittedUnder: fence) {
            try await api.recoverPhoneSession(challenge: challenge, completion: completion, accountID: account.account_id)
        }
        try Task.checkCancellation()
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID,
              result.session_token == completion, let origin = result.origin,
              let destination = URL(string: origin), Self.validCreatedAccountOrigin(destination),
              destination.host == account.hostname else { throw BasstokTransportError.invalidResponse }
        let restored = try await api.discover(origin)
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID,
              restored.baseURL == destination, restored.accountID == account.account_id else { throw CancellationError() }
        let context = currentAPIAuthorizationContext
        guard try await vault.installCandidate(completion, for: restored, authorizationContext: context) else {
            throw CancellationError()
        }
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else {
            await abandonPasskeyCandidate(completion, for: restored, authorizationContext: context)
            throw CancellationError()
        }
        guard await vault.commitCandidate(completion, for: restored, authorizationContext: context),
              canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        passkeyCompletionAttemptID = nil
        authenticationStep = .idle
        recentBasstoks = RecentBasstoks.adding(origin, to: recentBasstoks)
        UserDefaults.standard.set(recentBasstoks, forKey: RecentBasstoks.key)
        let restoredDestination = accountLinks.first {
            $0.accountID == restored.accountID && $0.origin == restored.baseURL.absoluteString
        }?.destination ?? .account
        await connect(to: origin, destination: restoredDestination)
        guard self.connection?.accountID == account.account_id, sessionToken == completion, isAuthenticated else {
            throw BasstokTransportError.invalidResponse
        }
        selectedTab = restoredDestination == .community ? .home : .messages
    }

    func requestEmailSignIn(_ email: String) async throws {
        guard !isAuthenticated, let connection, authenticationStep == .idle,
              email.utf8.count <= 320 else { throw BasstokTransportError.invalidResponse }
        let fence = presentationPublicationFence()
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if pendingEmailSignIn?.origin != connection.baseURL || pendingEmailSignIn?.email != normalized ||
            (pendingEmailSignIn?.expires ?? .distantPast) <= Date() {
            pendingEmailSignIn = PendingEmailSignIn(origin: connection.baseURL, email: normalized,
                completion: try StableIdentity.sessionToken(), expires: Date().addingTimeInterval(15 * 60))
            emailSignInProof = nil
        }
        guard let pending = pendingEmailSignIn else { throw BasstokTransportError.invalidResponse }
        try await withAPIAuthorization(admittedUnder: fence) {
            try await api.requestEmailSignIn(email: normalized, completionToken: pending.completion)
        }
        guard canPublishPresentation(fence) else { throw CancellationError() }
    }

    func completeEmailSignIn(link: String) async throws {
        guard let pending = pendingEmailSignIn else { throw BasstokTransportError.invalidResponse }
        let entry = try RecoveryLink.parse(link, parameter: "email_sign_in_token", expectedOrigin: pending.origin)
        guard !isAuthenticated, authenticationStep == .idle,
              pending.accepts(entry, currentOrigin: connection?.baseURL) else {
            throw BasstokTransportError.invalidResponse
        }
        emailSignInProof = entry.token
        await authenticate(purpose: .email)
        guard isAuthenticated else { throw BasstokTransportError.invalidResponse }
    }


    var canUsePersonalCustody: Bool {
        admitsPersonalCustodyPresentation && phoneEntryTermsVersion == nil
    }

    private var admitsPersonalCustodyPresentation: Bool {
        phase == .ready && isAuthenticated && !phoneVerificationRequired && !accountPresentationUnavailable &&
            !accountAddressUnavailable && !sessionCleanupInProgress &&
            memberSafety?.deletionRequestedAt == nil
    }

    func personalCustodyOutlet() async throws -> PersonalCustodyDestination {
        guard canUsePersonalCustody,
              let connection, let owner = currentMemberIdentity, let token = sessionToken else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let fence = presentationPublicationFence()
        let captured = try await api.savedAccountSession(connection: connection, token: token)
        let context = try await captured.personalCustodyContext()
        guard context.memberID == owner.memberID, context.accountID == owner.accountID else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let result = PersonalCustodyDestination(connection: connection, context: context, api: captured) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.requirePersonalCustodyCredential(connection, token: token, anchor: fence, activeOwner: owner)
        }
        try await result.requireCurrent()
        return result
    }

    func savedPersonalCustodyDestinations(outlet: PersonalCustodyDestination, receive: (PersonalCustodyDestination) -> Void) async throws {
        let fence = presentationPublicationFence()
        for link in accountLinks(for: .account) where link.origin != outlet.context.origin.absoluteString &&
            link.accountID != outlet.context.accountID {
            try Task.checkCancellation()
            try await outlet.requireCurrent()
            guard let origin = URL(string: link.origin), origin.scheme == "https" else { continue }
            let selected = AccountConnection(baseURL: origin, accountID: link.accountID, account: nil)
            do {
                guard let token = try await vault.token(for: selected) else { continue }
                let candidate = try await api.savedAccountSession(connection: selected, token: token)
                let context = try await candidate.personalCustodyContext()
                _ = try await candidate.authoredContributionArchives(owner: context)
                let destination = personalCustodyDestination(selected, context: context, api: candidate, token: token, anchor: fence)
                try await destination.requireCurrent()
                try await outlet.requireCurrent()
                receive(destination)
            } catch {
                // Only successfully verified saved founders are choices.
                try await outlet.requireCurrent()
            }
        }
    }

    func currentPersonalContribution(_ selection: AuthoredContributionSelection,
                                     outlet: PersonalCustodyDestination) async throws -> PersonalCustodyItem {
        try await outlet.requireCurrent()
        let item = try await outlet.api.reviewedContribution(selection, owner: outlet.context)
        try await outlet.requireCurrent()
        return item
    }

    func isCurrentImportedCustodyAttachment(_ asset: Asset, source: MessageAssetSource,
                                           fence: PresentationPublicationFence) -> Bool {
        guard canUsePersonalCustody, canPublishPresentation(fence), !isChatUnavailable(source.chatID),
              let owner = currentMemberIdentity, source.chatID.ownerAccountID == owner.accountID,
              let chat = chats.first(where: { $0.id == source.chatID }), chat.form.imported?.owner == owner,
              chat.participants.map(\.member) == [owner],
              messages[source.chatID]?.contains(where: {
                  $0.id == source.messageID && $0.assets.contains(where: { $0.id == asset.id })
              }) == true else { return false }
        return assetMetadata(asset.id, messageSource: source) == asset
    }

    func prepareImportedCustodyAttachment(_ asset: Asset, source: MessageAssetSource,
                                          fence: PresentationPublicationFence) async throws -> PersonalCustodyAttachmentFile {
        guard isCurrentImportedCustodyAttachment(asset, source: source, fence: fence) else {
            throw CancellationError()
        }
        let account = try await personalCustodyOutlet()
        let current = try await account.api.importedMessageAttachment(asset.id, source: source, owner: account.context)
        guard current == asset, isCurrentImportedCustodyAttachment(asset, source: source, fence: fence) else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        return try await PersonalCustodyAttachmentFile.prepare(name: asset.name) { file in
            try await account.api.writeImportedMessageAttachment(asset, source: source, owner: account.context,
                to: file) { [weak self] in
                    guard let self, await self.isCurrentImportedCustodyAttachment(asset, source: source, fence: fence) else {
                        throw CancellationError()
                    }
                    try await account.requireCurrent()
                }
        }
    }

    func openPersonalCustodyConversation(_ id: String, review: PersonalCustodyJourney) async throws {
        let destination = review.destination
        let target = destination.connection
        let owner = MemberIdentity(accountID: destination.context.accountID, memberID: destination.context.memberID)
        guard case .conversation = review.review.source,
              let token = try await vault.token(for: target) else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        _ = try await review.inspect(id)
        guard try await vault.token(for: target) == token else { throw CancellationError() }
        try await review.requireCurrent()
        try Task.checkCancellation()
        await connect(to: target.baseURL.absoluteString, destination: .account, requiredTarget: target,
                      requiredTargetToken: token, keepingCommunityPost: true, keepingNativeImages: true)
        let fence = presentationPublicationFence()
        let opening = PendingCustodyChat(id: id, origin: target.baseURL, owner: owner, token: token, fence: fence)
        guard permitsCustodyChat(opening), try await vault.token(for: target) == token,
              permitsCustodyChat(opening) else { throw PersonalCustodyHandoffError.contextChanged }
        if phoneEntryTermsVersion != nil {
            // Keep only the already selected locator while the ordinary
            // Personal Account terms replace the shell. No Chat is loaded.
            pendingCustodyChat = opening
            return
        }
        try await presentCustodyChat(opening)
    }

    private struct PendingCustodyChat {
        let id: String
        let origin: URL
        let owner: MemberIdentity
        let token: String
        let fence: PresentationPublicationFence
    }

    private var pendingCustodyChat: PendingCustodyChat?

    private func permitsCustodyChat(_ opening: PendingCustodyChat) -> Bool {
        admitsPersonalCustodyPresentation && !isCommunityContext && canPublishPresentation(opening.fence) &&
            connection?.baseURL == opening.origin && currentMemberIdentity == opening.owner &&
            sessionToken == opening.token && !Task.isCancelled
    }

    private func presentCustodyChat(_ opening: PendingCustodyChat) async throws {
        guard canUsePersonalCustody, permitsCustodyChat(opening) else { throw CancellationError() }
        let account = try await personalCustodyOutlet()
        let chat = try await account.api.readClaimedConversation(opening.id, owner: account.context)
        try await account.requireCurrent()
        guard canUsePersonalCustody, permitsCustodyChat(opening) else { throw CancellationError() }
        replaceChat(chat)
        showsAccount = false
        requestedChatDestination = .init(chatID: chat.id, messageID: nil)
    }

    private func resumePendingCustodyChat() async {
        guard let pending = pendingCustodyChat else { return }
        pendingCustodyChat = nil
        do { try await presentCustodyChat(pending) }
        catch is CancellationError {
        } catch {
            guard canUsePersonalCustody, permitsCustodyChat(pending) else { return }
            await handle(error, title: localized("The personal copy could not be confirmed."),
                         admittedUnder: pending.fence)
        }
    }

    private func personalCustodyDestination(_ connection: AccountConnection, context: PersonalCustodyContext,
                                            api: BasstokAPI, token: String, anchor: PresentationPublicationFence) -> PersonalCustodyDestination {
        PersonalCustodyDestination(connection: connection, context: context, api: api) { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.requirePersonalCustodyCredential(connection, token: token, anchor: anchor)
        }
    }

    private func requirePersonalCustodyCredential(_ connection: AccountConnection, token: String, anchor: PresentationPublicationFence,
                                                   activeOwner: MemberIdentity? = nil) async throws {
        try Task.checkCancellation()
        guard canPublishPresentation(anchor), canUsePersonalCustody else {
            throw CancellationError()
        }
        let currentToken = try await vault.token(for: connection)
        guard currentToken == token, canPublishPresentation(anchor), canUsePersonalCustody,
              activeOwner.map({ currentMemberIdentity == $0 && sessionToken == token }) ?? true else { throw CancellationError() }
        try Task.checkCancellation()
    }

    // The existing email credential is saved for its exact destination while
    // the outlet keeps its active session, drafts and pending actions.
    func beginCustodyDestinationSignIn(address: String, email: String, id: UUID) async throws {
        guard canUsePersonalCustody, let source = connection, let sourceOwner = currentMemberIdentity, let sourceToken = sessionToken,
              passkeyCompletionAttemptID == nil,
              address.utf8.count <= 2048, !email.isEmpty, email.utf8.count <= 320 else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        cancelCustodyDestinationSignIn()
        startingCustodyEmailAttempt = id
        defer { if startingCustodyEmailAttempt == id { startingCustodyEmailAttempt = nil } }
        let fence = presentationPublicationFence()
        let vaultContext = currentAPIAuthorizationContext
        let normalizedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let origin = try BasstokAPI.normalizeCommunityAddress(address, allowLocalHTTP: false)
        guard !normalizedEmail.isEmpty else { throw BasstokTransportError.invalidResponse }
        let (destination, client) = try await api.personalCustodySignIn(at: origin)
        guard destination.baseURL != source.baseURL, destination.accountID != source.accountID,
              canPublishPresentation(fence), canUsePersonalCustody, startingCustodyEmailAttempt == id else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        let previousToken = try await vault.token(for: destination)
        try Task.checkCancellation()
        guard canPublishPresentation(fence), canUsePersonalCustody, startingCustodyEmailAttempt == id else {
            throw CancellationError()
        }
        let proof = PendingEmailSignIn(origin: origin, email: normalizedEmail,
            completion: try StableIdentity.sessionToken(), expires: Date().addingTimeInterval(15 * 60))
        let attempt = CustodyEmailAttempt(id: id, source: source, sourceOwner: sourceOwner, sourceToken: sourceToken,
            sourceFence: fence, vaultContext: vaultContext, destination: destination,
            previousToken: previousToken, client: client, proof: proof)
        custodyEmailAttempt = attempt
        do {
            try await requireCustodyEmailSource(attempt)
            try await client.beginPersonalCustodySignIn(proof)
            try await requireCustodyEmailSource(attempt)
        } catch {
            cancelCustodyDestinationSignIn(id)
            throw error
        }
    }

    func cancelCustodyDestinationSignIn(_ id: UUID? = nil) {
        if id == nil || startingCustodyEmailAttempt == id { startingCustodyEmailAttempt = nil }
        guard id == nil || custodyEmailAttempt?.id == id else { return }
        custodyEmailAttempt = nil
        completingCustodyEmailAttempt = nil
        custodyEmailLink = nil
    }

    func completeCustodyDestinationSignIn(link: String, id: UUID) async throws -> PersonalCustodyDestination {
        guard let attempt = custodyEmailAttempt, attempt.id == id else { throw CancellationError() }
        let entry = try RecoveryLink.parse(link, parameter: "email_sign_in_token", expectedOrigin: attempt.destination.baseURL)
        return try await completeCustodyDestinationSignIn(entry, id: id)
    }

    func completeCustodyDestinationSignIn(_ entry: RecoveryEntry, id: UUID) async throws -> PersonalCustodyDestination {
        guard let attempt = custodyEmailAttempt, attempt.id == id, completingCustodyEmailAttempt == nil,
              attempt.proof.accepts(entry, currentOrigin: attempt.destination.baseURL) else {
            throw PersonalCustodyHandoffError.contextChanged
        }
        completingCustodyEmailAttempt = id
        custodyEmailLink = nil
        defer { if completingCustodyEmailAttempt == id { completingCustodyEmailAttempt = nil } }
        try await requireCustodyEmailSource(attempt)
        let token = attempt.proof.completion
        let destination = attempt.destination
        let candidate = try await api.savedAccountSession(connection: destination, token: token)
        var saved = false
        do {
            let verified: PersonalCustodyContext
            do {
                try await attempt.client.completePersonalCustodySignIn(entry, pending: attempt.proof)
                verified = try await candidate.personalCustodyContext()
            } catch is CancellationError { throw CancellationError() }
            catch let completionError {
                // The caller owns this bearer. Reconcile uncertain completion
                // by reading that exact session before any new proof is sent.
                guard let recovered = try? await candidate.personalCustodyContext() else { throw completionError }
                verified = recovered
            }
            _ = try await candidate.authoredContributionArchives(owner: verified)
            try await requireCustodyEmailSource(attempt)
            saved = try await vault.saveBackgroundSession(token, for: destination, replacing: attempt.previousToken,
                from: attempt.source, identifiedBy: attempt.sourceToken, context: attempt.vaultContext)
            guard saved else { throw PersonalCustodyHandoffError.contextChanged }
            try await requireCustodyEmailSource(attempt)
            guard try await vault.token(for: destination) == token,
                  custodyEmailAttemptIsCurrent(attempt) else { throw CancellationError() }
            let selected = AccountLink(origin: destination.baseURL.absoluteString, accountID: destination.accountID,
                name: verified.name, destination: .account)
            accountLinks = Array(([selected] + accountLinks.filter { $0.origin != selected.origin }).prefix(128))
            if let encoded = try? JSONEncoder().encode(accountLinks) {
                UserDefaults.standard.set(encoded, forKey: RecentBasstoks.linksKey)
            }
            let result = personalCustodyDestination(destination, context: verified, api: candidate, token: token, anchor: attempt.sourceFence)
            cancelCustodyDestinationSignIn(id)
            return result
        } catch {
            if saved { try? await vault.restoreBackgroundSession(attempt.previousToken, replacing: token, for: destination) }
            cancelCustodyDestinationSignIn(id)
            // Cleanup must run even when the sheet's task was cancelled.
            await Task { try? await candidate.revokePersonalCustodySession() }.value
            throw error
        }
    }

    private func custodyEmailAttemptIsCurrent(_ attempt: CustodyEmailAttempt) -> Bool {
        canUsePersonalCustody && custodyEmailAttempt?.id == attempt.id && attempt.proof.expires > Date() &&
            canPublishPresentation(attempt.sourceFence) && currentMemberIdentity == attempt.sourceOwner &&
            sessionToken == attempt.sourceToken
    }

    private func requireCustodyEmailSource(_ attempt: CustodyEmailAttempt) async throws {
        try Task.checkCancellation()
        guard custodyEmailAttemptIsCurrent(attempt),
              try await vault.token(for: attempt.source) == attempt.sourceToken,
              custodyEmailAttemptIsCurrent(attempt) else { throw CancellationError() }
        let captured = try await api.savedAccountSession(connection: attempt.source, token: attempt.sourceToken)
        let source = try await captured.personalCustodyContext()
        guard source.memberID == attempt.sourceOwner.memberID, custodyEmailAttemptIsCurrent(attempt) else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    func addPasskey() async throws {
        guard isAuthenticated, let connection, let member,
              passkeyCompletionAttemptID == nil else { throw BasstokTransportError.invalidResponse }
        let fence = presentationPublicationFence()
        let attemptID = UUID()
        passkeyCompletionAttemptID = attemptID
        defer { if passkeyCompletionAttemptID == attemptID { passkeyCompletionAttemptID = nil } }
        let completion: PasskeyCompletion
        if let pending = pendingAddedPasskey, pending.origin == connection.baseURL, pending.memberID == member.id {
            completion = pending.input
        } else {
            let token = try StableIdentity.sessionToken()
            let options = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.passkeyOptions(.passkeys, input: PasskeyOptionsRequest(completion_token: token))
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            let credentialOrigin = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.passkeyAuthorizationOrigin(rpID: options.rp_id)
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            let response = try await passkeyProvider.authorize(options: options, registration: true, origin: credentialOrigin)
            guard canPublishPresentation(fence) else { throw CancellationError() }
            completion = PasskeyCompletion(challenge: options.challenge, response: response, completion_token: token)
            pendingAddedPasskey = (connection.baseURL, member.id, completion)
        }
        do {
            try await withAPIAuthorization(admittedUnder: fence) { try await api.addPasskey(completion) }
        } catch let error as BasstokAPIError where error.isDefinitiveAuthenticationRejection {
            if canPublishPresentation(fence) { pendingAddedPasskey = nil }
            throw error
        }
        guard canPublishPresentation(fence) else { throw CancellationError() }
        pendingAddedPasskey = nil
        let safety = try await withAPIAuthorization(admittedUnder: fence) { try await api.memberSafety() }
        guard canPublishPresentation(fence) else { throw CancellationError() }
        memberSafety = safety
    }

    func recoverFromLink(_ entry: RecoveryEntry) async throws {
        guard hasStarted, recoveryEntry?.id == entry.id else { throw CancellationError() }
        try Task.checkCancellation()
        if connection?.baseURL != entry.origin {
            await connect(to: entry.origin.absoluteString)
        }
        try Task.checkCancellation()
        guard recoveryEntry?.id == entry.id else { throw CancellationError() }
        guard phase == .ready, connection?.baseURL == entry.origin else {
            if let notice {
                throw BasstokAPIError(status: 503, code: "recovery_connection_unavailable",
                    message: notice.message, retryable: notice.retryable, retryAfter: nil)
            }
            throw BasstokTransportError.invalidRecoveryLink
        }
        guard sessionToken == nil else {
            throw BasstokAPIError(status: 409, code: "already_signed_in",
                message: localized("You’re already signed in to this community. Close recovery and sign out before replacing its passkey."),
                retryable: false, retryAfter: nil)
        }
        try await replacePasskey(recoveryToken: entry.token)
        guard recoveryEntry?.id == entry.id else { throw CancellationError() }
    }


    func replacePasskey(recoveryToken: String) async throws {
        guard sessionToken == nil, let connection, passkeyCompletionAttemptID == nil else {
            throw BasstokTransportError.invalidResponse
        }
        let attemptID = UUID()
        passkeyCompletionAttemptID = attemptID
        let fence = presentationPublicationFence()
        authenticationStep = .completing
        defer {
            if passkeyCompletionAttemptID == attemptID {
                passkeyCompletionAttemptID = nil
                authenticationStep = .idle
            }
        }
        let completion: PasskeyCompletion
        if let pending = pendingRecoveryCompletion {
            guard pending.origin == connection.baseURL, pending.proof == recoveryToken else {
                throw BasstokTransportError.invalidResponse
            }
            completion = pending.input
        } else {
            let token = try StableIdentity.sessionToken()
            let options = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.passkeyOptions(.recovery,
                    input: PasskeyOptionsRequest(completion_token: token, recovery_token: recoveryToken))
            }
            guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
            try Task.checkCancellation()
            let response = try await passkeyProvider.authorize(options: options, registration: true, origin: connection.baseURL)
            guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
            try Task.checkCancellation()
            completion = PasskeyCompletion(challenge: options.challenge, response: response, completion_token: token)
            pendingRecoveryCompletion = (connection.baseURL, recoveryToken, completion)
        }
        try Task.checkCancellation()
        do {
            try await withAPIAuthorization(admittedUnder: fence) { try await api.completeRecovery(completion) }
        } catch let error as BasstokAPIError where error.isDefinitiveAuthenticationRejection {
            if canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID {
                pendingRecoveryCompletion = nil
            }
            throw error
        }
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        pendingRecoveryCompletion = nil
    }


    func createAccount(hostname: String = "", privacy: AccountCreationPrivacy = .private,
                       phoneProof: (id: String, completion: String)? = nil) async throws {
        if showsCreation, creationDestination == .community, connection?.baseURL.host != "basstok.com" {
            await connect(to: "https://basstok.com")
            try Task.checkCancellation()
            guard showsCreation else { throw CancellationError() }
        }
        let namedAccount = showsCreation && creationDestination == .namedAccount
        let openingInitialWelcome = initialAccess == .phoneEntry && phoneProof != nil && hostname.isEmpty
        guard let connection, passkeyCompletionAttemptID == nil,
              namedAccount ? (canAddNamedAccount && !hostname.isEmpty && privacy == .private && phoneProof == nil)
                  : connection.baseURL.host == "basstok.com" else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        if let phoneProof {
            guard hostname.isEmpty, sessionToken == nil,
                  phoneProof.id.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
                  phoneProof.completion.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw BasstokTransportError.invalidResponse
            }
        }
        if !hostname.isEmpty {
            guard let expected = URL(string: "https://" + hostname),
                  Self.validCreatedAccountOrigin(expected), expected.host == hostname else {
                throw BasstokTransportError.invalidCommunityAddress
            }
        }
        let fence = presentationPublicationFence()
        let attemptID = UUID()
        passkeyCompletionAttemptID = attemptID
        authenticationStep = .completing
        defer {
            if passkeyCompletionAttemptID == attemptID {
                passkeyCompletionAttemptID = nil
                authenticationStep = .idle
            }
        }
        let completion: EnrollmentRequest
        if pendingCreationCompletion == nil, let saved = try await vault.pendingCreation() {
            pendingCreationCompletion = (connection.baseURL, saved)
        }
        if let pending = pendingCreationCompletion {
            guard pending.origin == connection.baseURL else {
                throw BasstokTransportError.invalidResponse
            }
            guard pending.input.hostname == hostname, pending.input.privacy == privacy,
                  phoneProof == nil || (pending.input.phone_verification_id == phoneProof?.id &&
                      pending.input.completion_token == phoneProof?.completion) else {
                throw BasstokAPIError(status: 409, code: "creation_pending",
                    message: localized("Account creation is not confirmed. Retry before adding another account."),
                    retryable: false, retryAfter: nil)
            }
            completion = pending.input
        } else {
            if namedAccount {
                guard let source = creationSource, source.accountID == connection.accountID,
                      source.sessionToken == sessionToken, canPublishPresentation(fence) else {
                    throw CancellationError()
                }
            }
            completion = EnrollmentRequest(completion_token: try phoneProof?.completion ?? StableIdentity.sessionToken(),
                hostname: hostname, phone_verification_id: phoneProof?.id,
                source_account_id: hostname.isEmpty ? nil : creationSource?.accountID,
                source_session_token: hostname.isEmpty ? nil : creationSource?.sessionToken, privacy: privacy)
            try await vault.savePendingCreation(completion)
            pendingCreationCompletion = (connection.baseURL, completion)
        }
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        if namedAccount {
            guard completion.source_account_id == connection.accountID,
                  completion.source_session_token == sessionToken else {
                throw BasstokAPIError(status: 409, code: "creation_pending",
                    message: localized("Open the account you started from to finish adding this account."),
                    retryable: false, retryAfter: nil)
            }
        }
        let token = completion.completion_token
        let result: SessionResponse
        // Named creation from Account and from News both issue independent
        // membership, so both open through the existing community context.
        let createdDestination: AccountDestination = hostname.isEmpty || creationDestination == .account
            ? .account : .community
        do {
            result = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.completeCreation(completion, atHostingAccount: namedAccount)
            }
        } catch let error as BasstokAPIError where error.isDefinitiveAuthenticationRejection {
            if canPublishPresentation(fence) {
                pendingCreationCompletion = nil
                try await vault.clearPendingCreation(completion)
            }
            throw error
        }
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        guard result.session_token == token, let origin = result.origin,
              let destination = URL(string: origin), Self.validCreatedAccountOrigin(destination),
              hostname.isEmpty || destination.absoluteString == "https://" + hostname else {
            throw BasstokTransportError.invalidResponse
        }
        let createdConnection = try await api.discover(origin)
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        guard createdConnection.baseURL == destination else { throw BasstokTransportError.invalidResponse }
        let context = currentAPIAuthorizationContext
        guard try await vault.installCandidate(token, for: createdConnection, authorizationContext: context) else {
            throw CancellationError()
        }
        guard canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else {
            await abandonPasskeyCandidate(token, for: createdConnection, authorizationContext: context)
            throw CancellationError()
        }
        guard await vault.commitCandidate(token, for: createdConnection, authorizationContext: context),
              canPublishPresentation(fence), passkeyCompletionAttemptID == attemptID else { throw CancellationError() }
        passkeyCompletionAttemptID = nil
        authenticationStep = .idle
        pendingCreationCompletion = nil
        recentBasstoks = RecentBasstoks.adding(origin, to: recentBasstoks)
        UserDefaults.standard.set(recentBasstoks, forKey: RecentBasstoks.key)
        if !namedAccount { try await vault.clearPendingCreation(completion) }
        await connect(to: origin, destination: createdDestination, requiredTarget: createdConnection,
                      openingInitialWelcome: openingInitialWelcome) {
            if !openingInitialWelcome {
                self.selectedTab = createdDestination == .community ? .home : .messages
            }
        }
        guard self.connection?.baseURL == destination, sessionToken == token,
              isAuthenticated || (!namedAccount && phoneVerificationRequired) else {
            throw BasstokTransportError.invalidResponse
        }
        // Keep the exact named operation retryable until the saved target opens.
        if namedAccount { try await vault.clearPendingCreation(completion) }
        if phoneProof != nil, sessionToken == token, self.connection?.baseURL == destination {
            try await ensurePersonalEmailAfterAdmission()
        }
    }

    private func ensurePersonalEmailAfterAdmission() async throws {
        guard isAuthenticated, !phoneVerificationRequired, !isCommunityContext, verifiedPhoneNumber != nil else { return }
        let fence = presentationPublicationFence()
        let task = personalPresentation.mailbox.beginAdmittedSetup(admittedUnder: fence)
        do { try await task.value }
        catch {
            guard !task.isCancelled, canPublishPresentation(fence) else { throw CancellationError() }
            await handle(error, title: localized("Email unavailable"), admittedUnder: fence)
        }
        guard !task.isCancelled, canPublishPresentation(fence) else { throw CancellationError() }
    }

    private static func validCreatedAccountOrigin(_ origin: URL) -> Bool {
        origin.absoluteString.range(of: "^https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\\.basstok\\.com$",
            options: .regularExpression) != nil
    }

    private func completeSignIn(purpose: SessionEntryPurpose) async {
        guard !sessionCleanupInProgress, phase == .ready, let connection,
              passkeyCompletionAttemptID == nil else { return }
        guard purpose != .join || sessionToken == nil else { return }
        let attemptID = UUID()
        passkeyCompletionAttemptID = attemptID
        defer {
            if passkeyCompletionAttemptID == attemptID {
                passkeyCompletionAttemptID = nil
            }
        }
        let admittedFence = presentationPublicationFence()
        let returnsToCommunityPosts = isCommunityContext && selectedTab == .home
        let admittedContext = currentAPIAuthorizationContext
        do {
            if try await vault.isRetryQuarantined(for: connection),
               !(await recoverQuarantinedRetryState(for: connection)) {
                throw BasstokTransportError.invalidResponse
            }
        } catch {
            await handle(
                error,
                title: localized("Couldn’t restore account access"),
                admittedUnder: admittedFence
            )
            return
        }
        guard isCurrentPasskeyCompletion(
            attemptID,
            connection: connection,
            authorizationContextID: admittedContext.id
        ) else { return }
        authenticationStep = .completing
        notice = nil
        let candidate: String
        do {
            if purpose == .email {
                guard let pending = pendingEmailSignIn, pending.origin == connection.baseURL,
                      pending.expires > Date(), emailSignInProof != nil else {
                    throw BasstokTransportError.invalidResponse
                }
                candidate = pending.completion
            } else if purpose == .founder {
                guard let entry = founderEntry, entry.origin == connection.baseURL else {
                    throw BasstokTransportError.invalidResponse
                }
                candidate = entry.token
            } else if purpose == .join {
                if let pending = pendingJoin {
                    guard pending.origin == connection.baseURL else {
                        throw BasstokTransportError.invalidResponse
                    }
                    candidate = pending.input.completion_token
                } else {
                    candidate = try StableIdentity.sessionToken()
                    pendingJoin = (connection.baseURL, EnrollmentRequest(completion_token: candidate))
                }
            } else {
                candidate = try StableIdentity.sessionToken()
            }
        } catch {
            authenticationStep = .idle
            await handle(error, title: localized("Couldn’t open your account"), admittedUnder: admittedFence)
            return
        }
        guard isCurrentPasskeyCompletion(
            attemptID,
            connection: connection,
            authorizationContextID: admittedContext.id
        ) else { return }
        // A candidate bearer may resolve to another Member on the same
        // Account. Make the old principal unpresentable synchronously,
        // before the first credential or cleanup suspension.
        quarantinedSnapshotMemberID = member?.id ?? quarantinedSnapshotMemberID
        clearPresentedAccount()
        let neutralContext = beginAuthorizationQuiescence(
            connection: connection
        )
        retainOnlyTenantContext()
        var candidateContext: APIAuthorizationContext?
        var candidateInstalled = false
        do {
            await api.updateBearerToken(
                nil, authorizationContext: neutralContext
            )
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: neutralContext.id
            ) else { return }
            guard await discardAllPendingPresentation() else {
                await quarantineUnsafeRetryState(
                    for: connection
                )
                throw BasstokTransportError.invalidResponse
            }
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: neutralContext.id
            ) else { return }
            candidateInstalled = try await vault.installCandidate(
                candidate,
                for: connection,
                authorizationContext: neutralContext
            )
            guard candidateInstalled else { return }
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: neutralContext.id
            ) else {
                await abandonPasskeyCandidate(
                    candidate,
                    for: connection,
                    authorizationContext: neutralContext
                )
                return
            }
            candidateContext = beginAuthorizationTransition(
                connection: connection,
                sessionToken: candidate
            )
            guard let candidateContext else { return }
            await api.updateBearerToken(
                candidate, authorizationContext: candidateContext
            )
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: candidateContext.id
            ) else {
                await abandonPasskeyCandidate(
                    candidate,
                    for: connection,
                    authorizationContext: neutralContext
                )
                return
            }
            let candidateFence = presentationPublicationFence()
            do {
                let completed = try await withAPIAuthorization(
                    admittedUnder: candidateFence
                ) {
                    switch purpose {
                    case .join:
                        guard let pending = pendingJoin, pending.origin == connection.baseURL,
                              pending.input.completion_token == candidate else { throw BasstokTransportError.invalidResponse }
                        return try await api.join(pending.input)
                    case .founder:
                        return try await api.completeFounder(completionToken: candidate)
                    case .email:
                        guard let proof = emailSignInProof else { throw BasstokTransportError.invalidResponse }
                        return try await api.completeEmailSignIn(token: proof, completionToken: candidate)
                    case .signIn:
                        let options = try await api.passkeyOptions(.signIn,
                            input: PasskeyOptionsRequest(completion_token: candidate))
                        guard canPublishPresentation(candidateFence) else { throw CancellationError() }
                        let response = try await passkeyProvider.authorize(options: options,
                            registration: false, origin: connection.baseURL)
                        guard canPublishPresentation(candidateFence) else { throw CancellationError() }
                        return try await api.completePasskey(.signIn, input: PasskeyCompletion(
                            challenge: options.challenge, response: response, completion_token: candidate))
                    }
                }
                guard completed.session_token == candidate else {
                    throw BasstokTransportError.invalidResponse
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as BasstokTransportError {
                throw error
            } catch let error as APIAuthorizationContextError {
                throw error
            } catch let error as BasstokAPIError where error.isDefinitiveAuthenticationRejection {
                throw error
            } catch let completionError {
                // The caller-owned bearer reconciles an ambiguously acknowledged
                // durable completion without consuming or replacing credentials.
                do { _ = try await api.validateSession() }
                catch { throw completionError }
            }
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: candidateContext.id
            ), sessionToken == candidate else {
                await abandonPasskeyCandidate(
                    candidate,
                    for: connection,
                    authorizationContext: neutralContext
                )
                return
            }
            let candidateCommitted = await vault.commitCandidate(
                candidate,
                for: connection,
                authorizationContext: neutralContext
            )
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: candidateContext.id
            ), sessionToken == candidate else { return }
            guard candidateCommitted else {
                throw BasstokTransportError.invalidResponse
            }
            candidateInstalled = false
            pendingJoin = nil
            pendingEmailSignIn = nil
            emailSignInProof = nil
            founderEntry = nil
            await reconcileSession()
            guard isCurrentPasskeyCompletion(
                attemptID,
                connection: connection,
                authorizationContextID: candidateContext.id
            ), sessionToken == candidate else {
                await abandonPasskeyCandidate(
                    candidate,
                    for: connection,
                    authorizationContext: neutralContext
                )
                return
            }
            if phoneVerificationRequired {
                authenticationStep = .idle
                showsAuthentication = false
                return
            }
            guard member != nil else {
                // The completion and exact bearer are current, but Member
                // hydration may be transiently unavailable. Preserve this
                // proven candidate for a later reconciliation.
                authenticationStep = .idle
                return
            }
            // Restore the modal
            // Posts entry only after this attempt's admitted success.
            if returnsToCommunityPosts, isCommunityContext, selectedTab == .messages {
                selectedTab = .home
            }
            authenticationStep = .idle
            showsAuthentication = false
            await refresh()
        } catch {
            if let candidateContext {
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: candidateContext.id
                ), sessionToken == candidate else {
                    await abandonPasskeyCandidate(
                        candidate,
                        for: connection,
                        authorizationContext: neutralContext
                    )
                    return
                }
            } else {
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: neutralContext.id
                ) else { return }
            }
            let tokenRemoved: Bool
            if candidateInstalled {
                do {
                    tokenRemoved = try await vault.removeCandidate(
                        candidate,
                        for: connection,
                        authorizationContext: neutralContext
                    )
                } catch {
                    tokenRemoved = false
                }
            } else {
                tokenRemoved = true
            }
            // Exact Keychain cleanup is an actor suspension. A newer connect,
            // disconnect, or attempt owns every transition if it changed the
            // fence while cleanup was waiting.
            if let candidateContext {
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: candidateContext.id
                ), sessionToken == candidate else { return }
            } else {
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: neutralContext.id
                ) else { return }
            }
            let clearedContext = beginAuthorizationTransition(
                connection: connection,
                sessionToken: nil
            )
            clearPresentedAccount()
            retainOnlyTenantContext()
            await api.updateBearerToken(
                nil, authorizationContext: clearedContext
            )
            if !tokenRemoved {
                await quarantineUnsafeRetryState(
                    for: connection
                )
            }
            authenticationStep = .idle
            if tokenRemoved, let denial = error as? BasstokAPIError, denial.isDefinitiveAuthenticationRejection {
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: clearedContext.id
                ) else { return }
                // Re-read as a guest after discarding the rejected candidate;
                // never restore the previous principal's saved presentation.
                await refresh()
                guard isCurrentPasskeyCompletion(
                    attemptID,
                    connection: connection,
                    authorizationContextID: clearedContext.id
                ) else { return }
            }
            if let denial = error as? BasstokAPIError, denial.isDefinitiveAuthenticationRejection {
                if purpose == .join { pendingJoin = nil }
                if purpose == .email {
                    notice = AppNotice(style: .error, title: localized("Couldn’t open your account"),
                        message: localized("This email link wasn’t accepted. Request a new email and use its link."),
                        retryable: false)
                } else {
                    presentActionDenial(denial, title: localized("Couldn’t open your account"))
                }
            } else if !(error is CancellationError) {
                await handle(error, title: localized("Couldn’t open your account"))
            }
        }
    }


    func signOut() async {
        groupInvitation = nil
        groupInvitationsScope = nil
        cancelActivityPushNavigation()
        communitySource = nil
        guard !sessionCleanupInProgress, let connection else { return }
        personalPresentation.mailbox.cancelAdmittedSetup()
        pushRegistrationSuspended = true
        defer { pushRegistrationSuspended = false }
        connectionAttemptID = nil
        sessionCleanupInProgress = true
        let candidateFenceEstablished = await invalidatePasskeyCompletion()
        sessionCleanupInProgress = false
        guard candidateFenceEstablished else {
            await quarantineUnsafeRetryState(for: connection)
            return
        }
        let fence = presentationPublicationFence()
        let clearsAppBadge = !isCommunityContext
        if sessionToken != nil {
            do {
                await deleteCurrentPushRegistration()
                guard isCurrentAuthorizationContext(fence) else { return }
                try await withAPIAuthorization(admittedUnder: fence) {
                    try await api.revokeSession()
                }
            } catch {
                if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) {
                    return
                }
                guard canPublishPresentation(fence) else { return }
                await handle(
                    error, title: localized("Sign-out needs attention"), admittedUnder: fence
                )
                return
            }
        }
        guard canPublishPresentation(fence) else { return }
        sessionCleanupInProgress = true
        defer { sessionCleanupInProgress = false }
        let cleanupContext = beginAuthorizationTransition(
            connection: connection,
            sessionToken: nil
        )
        clearPresentedAccount()
        retainOnlyTenantContext()
        showsAccount = false
        authenticationStep = .idle
        await api.updateBearerToken(
            nil, authorizationContext: cleanupContext
        )
        let tokenRemoved: Bool
        do {
            try await vault.removeToken(for: connection)
            tokenRemoved = true
        } catch {
            tokenRemoved = false
        }
        let retryDiscarded = await discardAllPendingPresentation()
        guard sessionAuthorizationContextID == cleanupContext.id else { return }
        let snapshotSecured = await secureAccountSelection(for: connection)
        if !(tokenRemoved && retryDiscarded && snapshotSecured) {
            await quarantineUnsafeRetryState(for: connection)
        }
        if clearsAppBadge, sessionAuthorizationContextID == cleanupContext.id {
            try? await UNUserNotificationCenter.current().setBadgeCount(0)
        }
        await refresh()
    }

    func disconnect() async {
        groupInvitation = nil
        groupInvitationsScope = nil
        cancelActivityPushNavigation()
        communitySource = nil
        guard !sessionCleanupInProgress else { return }
        sessionCleanupInProgress = true
        defer { sessionCleanupInProgress = false }
        pushRegistrationSuspended = true
        defer { pushRegistrationSuspended = false }
        let pushContext = sessionAuthorizationContextID
        let clearsAppBadge = !isCommunityContext
        await deleteCurrentPushRegistration()
        guard pushContext == sessionAuthorizationContextID else { return }
        connectionAttemptID = nil
        let candidateFenceEstablished = await invalidatePasskeyCompletion()
        let disconnectedConnection = connection
        let cleanupContext = beginAuthorizationTransition(
            connection: nil,
            sessionToken: nil
        )
        clearPresentedAccount()
        phase = .entry
        authenticationStep = .idle
        await api.clearAuthorizationContext(cleanupContext)
        if clearsAppBadge, sessionAuthorizationContextID == cleanupContext.id {
            try? await UNUserNotificationCenter.current().setBadgeCount(0)
        }
        var tokenRemoved = true
        if let disconnectedConnection {
            do {
                try await vault.removeToken(for: disconnectedConnection)
            } catch {
                tokenRemoved = false
            }
        }
        var snapshotDiscarded = true
        do {
            try await discardSnapshotProven()
        } catch {
            snapshotDiscarded = false
        }
        let retryDiscarded = await discardAllPendingPresentation()
        guard sessionAuthorizationContextID == cleanupContext.id else { return }
        if let disconnectedConnection,
           !(candidateFenceEstablished && tokenRemoved && snapshotDiscarded &&
                retryDiscarded) {
            await quarantineUnsafeRetryState(for: disconnectedConnection)
        }
    }

    func refresh(reportsRefreshFailure: Bool = false) async {
        guard !phoneVerificationRequired else { return }
        guard connection != nil, !isRefreshing else { return }
        // Discovery verified this
        // exact scope; withheld anonymous details still need a sign-in entry.
        if isCommunityContext, sessionToken == nil, connection?.account == nil { return }
        let fence = presentationPublicationFence()
        refreshingPresentation = fence
        notice = notice?.style == .offline ? nil : notice
        defer { if refreshingPresentation == fence { refreshingPresentation = nil } }
        do {
            async let loadedAccount = api.account()
            async let loadedLabels = api.labels(limit: 100)
            async let loadedContents = api.contents(
                labelID: selectedLabelID, limit: 30
            )
            let (account, labelPage, contentPage) = try await (
                loadedAccount, loadedLabels, loadedContents
            )
            guard canPublishPresentation(fence) else { return }
            guard let currentConnection = connection,
                  account.id == currentConnection.accountID else {
                throw BasstokTransportError.invalidResponse
            }
            connection = AccountConnection(
                baseURL: currentConnection.baseURL,
                accountID: currentConnection.accountID,
                account: account
            )
            accountPresentationUnavailable = false
            accountAddressUnavailable = false
            labels = labelPage.items
            if let selectedLabelID,
               !labels.contains(where: { $0.id == selectedLabelID }) {
                self.selectedLabelID = nil
                try await loadContents(labelID: nil)
            } else {
                contentFeeds[currentFeedKey] = contentPage.items
                update(contentPage.nextOffset, key: currentFeedKey, in: &contentNextOffsets)
            }
            if isAuthenticated {
                _ = try await readActivity(more: false, admittedUnder: fence)
                guard canPublishPresentation(fence) else { return }
                await refreshMemberConnections()
            }
            await retryPendingMutations()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true,
               isCurrentAuthorizationContext(fence) {
                await purgeAccountPresentation()
            } else {
                guard canPublishPresentation(fence) else { return }
            }
            guard shouldPresentReadRefreshFailure(error,
                hasSavedData: hasLoadedCurrentContentFeed,
                explicitlyRequested: reportsRefreshFailure) else { return }
            await handle(
                error,
                title: currentContents.isEmpty
                    ? localized("Couldn’t open your account")
                    : localized("You’re viewing saved content"),
                admittedUnder: fence
            )
        }
    }

    // Retain only the current authorized
    // Topic's optional context; collection pages remain lightweight.

    var selectedTopicDetail: TopicDetail? {
        guard let read = topicOverviewRead, read.detail.id == selectedLabelID,
              canPublishPresentation(read.fence), !accountPresentationUnavailable else { return nil }
        return read.detail
    }

    func refreshSelectedTopicOverview() async {
        guard let id = selectedLabelID, connection?.account != nil else {
            topicOverviewRead = nil
            return
        }
        let fence = presentationPublicationFence()
        do {
            let detail = try await withAPIAuthorization(admittedUnder: fence) {
                try await self.api.topicDetail(id: id)
            }
            guard !Task.isCancelled, canPublishPresentation(fence), selectedLabelID == id else { return }
            topicOverviewRead = (detail, fence)
        } catch {
            guard !Task.isCancelled, canPublishPresentation(fence), selectedLabelID == id else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                topicOverviewRead = nil
            }
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
        }
    }

    func selectLabel(_ labelID: String?) async {
        let fence = presentationPublicationFence()
        if selectedLabelID != labelID { topicOverviewRead = nil }
        selectedLabelID = labelID
        selectedTab = .home
        do {
            try await loadContents(labelID: labelID)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true,
               isCurrentAuthorizationContext(fence) {
                await purgeAccountPresentation()
            } else {
                guard canPublishPresentation(fence) else { return }
            }
            await handle(error, title: localized("Couldn’t refresh Content"), admittedUnder: fence)
        }
    }

    func loadMoreContents() async {
        let fence = presentationPublicationFence()
        let key = currentFeedKey
        guard let offset = contentNextOffsets[key] else { return }
        do {
            let page = try await api.contents(
                labelID: selectedLabelID,
                offset: offset,
                limit: 30
            )
            guard canPublishPresentation(fence) else { return }
            merge(page.items, into: &contentFeeds[key, default: []], append: true)
            update(page.nextOffset, key: key, in: &contentNextOffsets)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true,
               isCurrentAuthorizationContext(fence) {
                await purgeAccountPresentation()
            } else {
                guard canPublishPresentation(fence) else { return }
            }
            await handle(error, title: localized("Couldn’t load more Content"), admittedUnder: fence)
        }
    }

    // Exact public reads share this AppState's presentation lifetime, but never
    // borrow its current Member credentials or authority.
    private func contentReadSession(_ context: StoryReadContext,
        admittedUnder fence: PresentationPublicationFence) async throws -> BasstokAPI {
        let captured: BasstokAPI
        switch context {
        case .membership:
            captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
        case .officialPublic(let source):
            guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
                  canPublishPresentation(fence) else { throw CancellationError() }
            do { captured = try await BasstokAPI.officialPostsSession(source: source) }
            catch is OfficialPostsSourceChanged {
                guard canPublishPresentation(fence) else { throw CancellationError() }
                contentDetails.retire(source: context)
                for key in Array(assetCache.entries.keys) where key.readContext == context { invalidateAsset(key) }
                assetReadRevision &+= 1
                throw OfficialPostsSourceChanged()
            }
        }
        guard canPublishPresentation(fence), !Task.isCancelled else { throw CancellationError() }
        return captured
    }

    // Resolve the one server-owned
    // Welcome Story by its exact ID, not list rank, title or private membership.
    func resolveInitialWelcome(_ request: PresentationPublicationFence) async -> StoryDestination? {
        guard initialWelcomeRequest == request, let owner = currentMemberIdentity else { return nil }
        do {
            let reader = try await BasstokAPI.officialPostsSession()
            let source = try await reader.officialPostsSource()
            guard initialWelcomeRequest == request, currentMemberIdentity == owner, !Task.isCancelled else { return nil }
            let destination = StoryDestination(contentID: "d1ee7e1b-7e6e-406b-974d-038adfa5243f",
                commentID: nil, readContext: .officialPublic(source))
            let story = try await reader.content(destination)
            guard initialWelcomeRequest == request, currentMemberIdentity == owner, !Task.isCancelled,
                  story.id == destination.contentID, story.systemLabels.contains(.featured),
                  !story.systemLabels.contains(where: { [.membersOnly, .supportersOnly, .teamOnly, .hidden, .needsReview].contains($0) })
            else { return nil }
            seedContentSummary(StorySummary(content: story), for: destination)
            return destination
        } catch {
            // Official publishing is optional; the new Account already works.
            return nil
        }
    }


    // A feed excerpt is read-only presentation, never a complete Story or proof
    // of reply/edit authority. The existing detail owner replaces it on read.
    func seedContentSummary(_ summary: StorySummary, for destination: StoryDestination) {
        let resource = destination.contentResource
        guard summary.id == resource.contentID, !accountPresentationUnavailable, !phoneVerificationRequired,
              contentDetails[resource] == nil,
              !resource.readContext.isMembership || !unavailableContentIDs.contains(summary.id) else { return }
        contentDetails[resource] = .preview(summary)
        contentDetails.trim(pendingReplies: pendingMutationIDs)
    }

    func setStoryDetailReader(_ reader: UUID, destination: StoryDestination?) {
        if destination != nil, accountPresentationUnavailable || phoneVerificationRequired { return }
        contentDetails.setReader(reader, destination: destination, pendingReplies: pendingMutationIDs)
    }

    func loadContent(_ destination: StoryDestination) async {
        guard !accountPresentationUnavailable, !phoneVerificationRequired else { return }
        let resource = destination.contentResource
        let fence = presentationPublicationFence()
        let request = contentDetails.beginRead(resource)
        defer { contentDetails.endRead(request, of: resource, pendingReplies: pendingMutationIDs) }
        switch contentDetails[resource] {
        case .preview(let summary, true): contentDetails[resource] = .preview(summary)
        case .unavailable: contentDetails[resource] = nil
        default: break
        }
        func canPublish() -> Bool {
            canPublishPresentation(fence) && contentDetails.isCurrentRead(request, of: resource) && !Task.isCancelled
        }
        do {
            let readAPI = try await contentReadSession(resource.readContext, admittedUnder: fence)
            guard canPublish() else { return }
            let readsSubscription = resource.readContext.isMembership && isAuthenticated
            async let loadedContent = readAPI.content(resource)
            async let loadedComments = readAPI.comments(for: resource, limit: 50, newestFirst: true)
            async let loadedCapabilities = readAPI.contentCapabilities(resource)
            async let loadedReactions = readAPI.reactionSummary(resource)
            async let loadedSubscription = readsSubscription ? readAPI.contentSubscription(resource) : nil
            let content = try await loadedContent
            guard canPublish() else { return }
            // A first read can show the article while its reply window is in flight.
            // Refresh leaves the current article and reply window together until replacement.
            if contentDetails[resource]?.data == nil {
                contentDetails[resource] = .current(StoryDetailData(content: content,
                    comments: [], nextCommentOffset: nil,
                    capabilities: .init(canComment: false, canEngage: false, canModerate: false),
                    commentsLoaded: false, summary: contentDetails[resource]?.previewSummary))
            }
            let (commentPage, contentCapabilities, reactions, subscription) = try await (
                loadedComments,
                loadedCapabilities,
                loadedReactions,
                loadedSubscription
            )
            guard canPublish() else { return }
            var reconciledComments = Array(commentPage.items.reversed())
            if let commentID = destination.commentID,
               !reconciledComments.contains(where: { $0.id == commentID }) {
                let focused = try await readAPI.comment(id: commentID, destination: resource)
                guard canPublish() else { return }
                reconciledComments.insert(focused, at: 0)
            }
            let latestKnown = contentDetails[resource]?.data
            let localPending = latestKnown?.comments.filter { pending in
                resource.readContext.isMembership && pendingMutationIDs.contains(pending.id) &&
                    !reconciledComments.contains(where: { $0.id == pending.id })
            } ?? []
            reconciledComments.append(contentsOf: localPending)
            contentDetails[resource] = .current(StoryDetailData(
                content: content,
                comments: reconciledComments,
                nextCommentOffset: commentPage.nextOffset,
                capabilities: contentCapabilities,
                reactions: reactions,
                subscribed: subscription?.subscribed ?? false,
                commentReactions: latestKnown?.commentReactions?.filter { id, _ in
                    reconciledComments.contains { $0.id == id }
                }, summary: latestKnown?.summary
            ))
            if resource.readContext.isMembership { unavailableContentIDs.remove(resource.contentID) }
        } catch is OfficialPostsSourceChanged {
            // The source read already retired all Stories from this source.
        } catch {
            if resource.readContext.isMembership, await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            let accessRevoked = (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true
            if accessRevoked {
                guard isCurrentAuthorizationContext(fence) else { return }
            } else {
                guard canPublish(), !(error is CancellationError), (error as? URLError)?.code != .cancelled else { return }
            }
            let latestKnown = contentDetails[resource]?.data
            if accessRevoked {
                await purgeContentPresentation(resource)
            } else if let latestKnown {
                contentDetails[resource] = .saved(latestKnown)
            } else if let summary = contentDetails[resource]?.previewSummary {
                contentDetails[resource] = .preview(summary, failed: true)
            } else {
                contentDetails[resource] = .unavailable
            }
            guard resource.readContext.isMembership else { return }
            guard shouldPresentReadRefreshFailure(error,
                hasSavedData: latestKnown != nil) else { return }
            await handle(
                error,
                title: latestKnown != nil
                    ? localized("You’re viewing saved Content")
                    : localized("This Content isn’t available"),
                admittedUnder: fence
            )
        }
    }

    func setReaction(_ destination: StoryDestination, kind: ReactionKind?) async {
        await performContentBoundMutation(destination: destination, failureTitle: localized("Couldn’t save your reaction"),
            operation: {
                try await api.setReaction(destination, kind: kind)
                return try await api.reactionSummary(destination)
            }, publish: { reactions in
                let resource = destination.contentResource
                guard let current = self.contentDetails[resource], var data = current.data else { return }
                if let commentID = destination.commentID {
                    guard data.comments.contains(where: { $0.id == commentID }) else { return }
                    if data.commentReactions == nil { data.commentReactions = [:] }
                    data.commentReactions?[commentID] = reactions
                } else {
                    data.reactions = reactions
                }
                self.contentDetails[resource] = current.replacingData(data)
            })
    }

    func loadCommentReactions(_ destination: StoryDestination) async {
        guard let commentID = destination.commentID else { return }
        let fence = presentationPublicationFence()
        do {
            let readAPI = try await contentReadSession(destination.readContext, admittedUnder: fence)
            let reactions = try await readAPI.reactionSummary(destination)
            guard canPublishPresentation(fence), !Task.isCancelled,
                  let current = contentDetails[destination.contentResource], var data = current.data,
                  data.comments.contains(where: { $0.id == commentID }) else { return }
            if data.commentReactions == nil { data.commentReactions = [:] }
            data.commentReactions?[commentID] = reactions
            contentDetails[destination.contentResource] = current.replacingData(data)
        } catch {
            if destination.readContext.isMembership, await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence), !Task.isCancelled else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true,
               let current = contentDetails[destination.contentResource], var data = current.data {
                data.commentReactions?[commentID] = nil
                contentDetails[destination.contentResource] = current.replacingData(data)
            }
        }
    }

    func setContentSubscription(_ destination: StoryDestination, subscribed: Bool) async {
        await performContentBoundMutation(destination: destination, failureTitle: localized("Couldn’t change follow status"),
            operation: {
                try await api.setContentSubscription(destination, subscribed: subscribed)
                return try await api.contentSubscription(destination)
            }, publish: { subscription in
                let resource = destination.contentResource
                guard let current = self.contentDetails[resource], var data = current.data else { return }
                data.subscribed = subscription.subscribed
                self.contentDetails[resource] = current.replacingData(data)
            })
    }

    func replaceContentModeration(
        _ destination: StoryDestination,
        with label: SystemLabel?
    ) async {
        await performContentBoundMutation(
            destination: destination,
            failureTitle: localized("Couldn’t change moderation state"),
            operation: {
                try await api.replaceContentModeration(
                    destination.contentResource, label: label
                )
            },
            publish: applyContentMutation
        )
    }

    func replaceContentAudience(
        _ destination: StoryDestination,
        with label: SystemLabel?
    ) async {
        await performContentBoundMutation(
            destination: destination,
            failureTitle: localized("Couldn’t change Content access"),
            operation: {
                try await api.replaceContentAudience(
                    destination.contentResource, label: label
                )
            },
            publish: applyContentMutation
        )
    }

    func setContentRepliesPaused(
        _ destination: StoryDestination,
        paused: Bool
    ) async {
        await performContentBoundMutation(
            destination: destination,
            failureTitle: localized("Couldn’t change replies"),
            operation: {
                try await api.setContentRepliesPaused(
                    destination.contentResource, paused: paused
                )
            },
            publish: applyContentMutation
        )
    }

    func setContentFeatured(
        _ destination: StoryDestination,
        featured: Bool
    ) async {
        await performContentBoundMutation(
            destination: destination,
            failureTitle: localized("Couldn’t change featured state"),
            operation: {
                try await api.setContentFeatured(
                    destination.contentResource, featured: featured
                )
            },
            publish: applyContentMutation
        )
    }

    // Editors retain their
    // exact admitted session; async completion cannot publish into another owner.
    func editContentText(_ destination: StoryDestination, text: StoryTextEdit,
                         admittedUnder fence: PresentationPublicationFence) async -> Bool {
        await performContentBoundMutation(destination: destination,
            failureTitle: "Couldn’t save changes", admittedUnder: fence,
            operation: { try await api.editContentText(destination.contentResource, text: text) },
            publish: applyContentMutation)
    }

    func editCommentText(_ destination: StoryDestination, id: String, text: ReplyTextEdit,
                         admittedUnder fence: PresentationPublicationFence) async -> Bool {
        await performContentBoundMutation(destination: destination,
            failureTitle: "Couldn’t save changes", admittedUnder: fence,
            operation: { try await api.editCommentText(destination.contentResource, id: id, text: text) },
            publish: { self.replaceComment($0, destination: destination.contentResource) })
    }

    func replaceCommentModeration(
        _ commentID: String,
        in destination: StoryDestination,
        with label: SystemLabel?
    ) async {
        await performContentBoundMutation(
            destination: destination,
            failureTitle: localized("Couldn’t change comment moderation"),
            operation: {
                try await api.replaceCommentModeration(
                    id: commentID,
                    destination: destination.contentResource,
                    label: label
                )
            },
            publish: { committed in
                self.replaceComment(
                    committed,
                    destination: destination.contentResource
                )
            }
        )
    }

    @discardableResult
    private func performContentBoundMutation<Committed>(
        destination: StoryDestination,
        failureTitle: String,
        admittedUnder admission: PresentationPublicationFence? = nil,
        operation: @MainActor @Sendable () async throws -> Committed,
        publish: (Committed) -> Void
    ) async -> Bool where Committed: Sendable {
        guard destination.readContext.isMembership else { return false }
        let fence = admission ?? presentationPublicationFence()
        do {
            let committed = try await withAPIAuthorization(
                admittedUnder: fence,
                operation: operation
            )
            guard canPublishPresentation(fence) else { return false }
            publish(committed)
            return true
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return false }
            let resourceClosed = await purgeContentAfterDeniedMutationIfReadClosed(
                error, destination: destination.contentResource, fence: fence
            )
            guard canPublishPresentation(fence) else { return false }
            if !resourceClosed,
               let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure {
                presentActionDenial(apiError, title: failureTitle)
            } else {
                await handle(error, title: failureTitle, admittedUnder: fence)
            }
        }
        return false
    }

    func loadEarlierComments(_ destination: StoryDestination) async {
        let resource = destination.contentResource
        let fence = presentationPublicationFence()
        guard !accountPresentationUnavailable, !phoneVerificationRequired,
              let offset = contentDetails[resource]?.data?.nextCommentOffset else { return }
        let request = contentDetails.beginRead(resource, kind: .earlierReplies)
        defer { contentDetails.endRead(request, of: resource, kind: .earlierReplies, pendingReplies: pendingMutationIDs) }
        func canPublish() -> Bool {
            canPublishPresentation(fence) && contentDetails.isCurrentRead(request, of: resource, kind: .earlierReplies)
                && !Task.isCancelled
        }
        do {
            let readAPI = try await contentReadSession(resource.readContext, admittedUnder: fence)
            let page = try await readAPI.comments(
                for: resource,
                offset: offset,
                limit: 50,
                newestFirst: true
            )
            guard canPublish(),
                  var detail = contentDetails[resource]?.data, detail.nextCommentOffset == offset else { return }
            let older = Array(page.items.reversed())
            merge(older, into: &detail.comments, append: false)
            detail.nextCommentOffset = page.nextOffset
            updateContentDetail(detail, at: resource)
        } catch is OfficialPostsSourceChanged {
            // The source read already retired all Stories from this source.
        } catch {
            if resource.readContext.isMembership, await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                guard isCurrentAuthorizationContext(fence) else { return }
                await purgeContentPresentation(resource)
            } else {
                guard canPublish(),
                      contentDetails[resource]?.data?.nextCommentOffset == offset else { return }
            }
            guard resource.readContext.isMembership else { return }
            await handle(
                error, title: localized("Couldn’t load earlier replies"), admittedUnder: fence
            )
        }
    }

    private var nativePresentationSession: PersonalPresentation.NativePresentationSession? {
        guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
              let connection, let member, let sessionToken, let memberSafety,
              memberSafety.deletionRequestedAt == nil else { return nil }
        return .init(origin: connection.baseURL,
            owner: .init(accountID: connection.accountID, memberID: member.id),
            credentialDigest: Data(SHA256.hash(data: Data(sessionToken.utf8))))
    }

    func cachedMemberAvatar(id: String, maximumPixels: Int) -> CGImage? {
        guard !accountPresentationUnavailable, connection != nil else { return nil }
        if id == member?.id {
            guard isAuthenticated, let avatar = member?.avatar else { return nil }
            return personalPresentation.avatar(owner: .member(id), assetID: avatar.id,
                maximumPixels: maximumPixels, scope: personalPresentationScope)
        }
        return personalPresentation.avatar(owner: .member(id),
            maximumPixels: maximumPixels, scope: personalPresentationScope)
    }

    func memberAvatarImage(id: String, maximumPixels: Int) async -> CGImage? {
        guard (1...1024).contains(maximumPixels) else { return nil }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        let ownProfile = id == member?.id
        let ownAvatar = ownProfile ? member?.avatar : nil
        func current() -> Bool {
            canPublishPresentation(fence) && scope.matchesAccountRead(personalPresentationScope) &&
                (!ownProfile || (member?.id == id && member?.avatar == ownAvatar))
        }
        do {
            let profile = id == member?.id ? member : try await api.member(id: id)
            guard current(),
                  !accountPresentationUnavailable, !Task.isCancelled else { return nil }
            guard let reference = profile?.avatar else {
                personalPresentation.discardAvatar(.member(id), scope: scope); return nil
            }
            personalPresentation.discardAvatar(.member(id), retaining: reference.id, scope: scope)
            let metadata = try await api.assetMetadata(id: reference.id)
            guard current(), !Task.isCancelled else { return nil }
            guard metadata.id == reference.id, metadata.mediaType.hasPrefix("image/"), metadata.size <= 4 * 1024 * 1024,
                  metadata.memberImage == nil || metadata.memberImage == .profile else {
                personalPresentation.discardAvatar(.member(id), scope: scope)
                return nil
            }
            if let cached = cachedMemberAvatar(id: id, maximumPixels: maximumPixels) { return cached }
            let data: Data
            if let cached = assetPayload(reference.id) { data = cached }
            else { data = try await api.asset(id: reference.id).0 }
            guard data.count <= 4 * 1024 * 1024, !Task.isCancelled,
                  current(),
                  let image = attachmentThumbnail(data, maximumPixelSize: maximumPixels) else { return nil }
            if let key = assetKey(reference.id), cacheAssetMetadata(metadata, key: key) {
                _ = assetCache.store(data, for: key)
            }
            personalPresentation.storeAvatar(image, owner: .member(id), assetID: reference.id,
                maximumPixels: maximumPixels, scope: scope)
            return image
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            if current(),
               (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                personalPresentation.discardAvatar(.member(id), scope: scope)
            }
            return nil
        }
    }

    func cachedEmailBrandImage(id: String, ownerAccountID: String? = nil) -> CGImage? {
        guard !accountPresentationUnavailable, let key = assetKey(id, ownerAccountID: ownerAccountID) else { return nil }
        return personalPresentation.avatar(owner: .emailBrand(key), assetID: id, maximumPixels: 1, scope: personalPresentationScope)
    }

    func emailBrandImage(id: String, ownerAccountID: String? = nil) async -> CGImage? {
        guard let key = assetKey(id, ownerAccountID: ownerAccountID), !accountPresentationUnavailable else { return nil }
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            let metadata = try await captured.assetMetadata(id: id, ownerAccountID: ownerAccountID)
            guard canPublishPresentation(fence), scope == personalPresentationScope, !Task.isCancelled else { return nil }
            guard metadata.id == id, metadata.mediaType == "image/png", metadata.size > 0, metadata.size <= 64 * 1024 else {
                invalidateAsset(key); return nil
            }
            if let image = cachedEmailBrandImage(id: id, ownerAccountID: ownerAccountID) { return image }
            let data: Data
            if let cached = assetPayload(id, ownerAccountID: ownerAccountID) { data = cached }
            else { data = try await captured.assetRange(id: id, ownerAccountID: ownerAccountID, offset: 0, length: Int(metadata.size)) }
            guard canPublishPresentation(fence), scope == personalPresentationScope, !Task.isCancelled,
                  data.count <= 64 * 1024, let image = attachmentThumbnail(data, maximumPixelSize: 128) else { return nil }
            if cacheAssetMetadata(metadata, key: key) { _ = assetCache.store(data, for: key) }
            personalPresentation.storeAvatar(image, owner: .emailBrand(key), assetID: id, maximumPixels: 128, scope: scope)
            return image
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            if canPublishPresentation(fence), scope == personalPresentationScope,
               (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { invalidateAsset(key) }
            return nil
        }
    }

    func assetKey(_ id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil, readContext: StoryReadContext = .membership) -> AssetLocator? {
        guard readContext.isMembership || (messageSource == nil &&
            (ownerAccountID == nil || ownerAccountID == readContext.publicSource?.accountID)) else { return nil }
        guard let owner = readContext.publicSource?.accountID ?? messageSource?.chatID.ownerAccountID ?? ownerAccountID ?? connection?.accountID,
              messageSource == nil || ownerAccountID == nil || ownerAccountID == owner else { return nil }
        return AssetLocator(ownerAccountID: owner, assetID: id, messageSource: messageSource, readContext: readContext)
    }

    func assetsForOwner(_ ownerAccountID: String, messageSource: MessageAssetSource? = nil, readContext: StoryReadContext = .membership) -> [String: Asset] {
        Dictionary(uniqueKeysWithValues: assetCache.entries.compactMap { key, entry in
            key.ownerAccountID == ownerAccountID && key.messageSource == messageSource && key.readContext == readContext && canPresentAsset(key)
                ? (key.assetID, entry.metadata) : nil
        })
    }

    func assetMetadata(_ id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil, readContext: StoryReadContext = .membership) -> Asset? {
        assetKey(id, ownerAccountID: ownerAccountID, messageSource: messageSource, readContext: readContext).flatMap { canPresentAsset($0) ? assetCache.entries[$0]?.metadata : nil }
    }

    func assetPayload(_ id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil, readContext: StoryReadContext = .membership) -> Data? {
        assetKey(id, ownerAccountID: ownerAccountID, messageSource: messageSource, readContext: readContext).flatMap { canPresentAsset($0) ? assetCache.entries[$0]?.payload : nil }
    }

    // Retain only a bounded
    // visual read of one exact native source; no point Content read or player
    // survives this operation. The saved-membership helper keeps the foreground
    // Account untouched and validates the exact source session at completion.
    func postMediaPreview(_ media: StoryLeadMedia, contentID: String, source: AccountConnection, readContext: StoryReadContext = .membership) -> CGImage? {
        let key = AssetLocator(ownerAccountID: source.accountID, assetID: media.asset.id, messageSource: nil, readContext: readContext)
        guard canPresentAsset(key), postMediaSourceIsCurrent(source, readContext: readContext),
              assetCache.entries[key]?.metadata.mediaType == media.mediaType else { return nil }
        return personalPresentation.storyMediaPreviews.image(for: .init(asset: key, origin: source.baseURL, storyID: contentID))
    }

    private func postMediaSourceIsCurrent(_ source: AccountConnection, readContext: StoryReadContext = .membership) -> Bool {
        guard !accountPresentationUnavailable else { return false }
        if let publicSource = readContext.publicSource {
            return isAuthenticated && !phoneVerificationRequired && source.baseURL == OfficialPostsSource.origin &&
                source.accountID == publicSource.accountID
        }
        if connection?.accountID == source.accountID, connection?.baseURL == source.baseURL { return true }
        return isAuthenticated && accountLinks.contains { $0.destination == .community &&
            $0.accountID == source.accountID && $0.origin == source.baseURL.absoluteString }
    }

    func loadPostMediaPreview(_ media: StoryLeadMedia, contentID: String, source: AccountConnection, readContext: StoryReadContext = .membership) async {
        let key = AssetLocator(ownerAccountID: source.accountID, assetID: media.asset.id, messageSource: nil, readContext: readContext)
        let previews = personalPresentation.storyMediaPreviews
        let target = StoryMediaPreviews.Key(asset: key, origin: source.baseURL, storyID: contentID)
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        let permitted: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.canPresentAsset(key) && scope.matchesAccountRead(self.personalPresentationScope) &&
                self.postMediaSourceIsCurrent(source, readContext: readContext)
        }
        guard let attempt = await previews.beginRead(target, whileCurrent: permitted) else { return }
        defer { previews.finishRead(key, attempt) }
        let current: @MainActor @Sendable () -> Bool = {
            permitted() && previews.isReading(key, attempt)
        }
        guard current(), !Task.isCancelled else { return }
        do {
            let read: @MainActor @Sendable (BasstokAPI) async throws -> CGImage? = { [self] captured in
                let metadata = try await captured.assetMetadata(id: media.asset.id, ownerAccountID: source.accountID)
                guard !Task.isCancelled, current() else { throw CancellationError() }
                guard metadata.id == media.asset.id, metadata.mediaType == media.mediaType else {
                    invalidateAsset(key); return nil
                }

                guard cacheAssetMetadata(metadata, key: key) else { return nil }
                if let existing = postMediaPreview(media, contentID: contentID, source: source, readContext: readContext) { return existing }
                let currentResource: @MainActor @Sendable () -> Bool = { [self] in current() && assetCache.entries[key]?.metadata == metadata }
                if metadata.mediaType.hasPrefix("image/") {
                    guard metadata.size > 0, metadata.size <= 8 * 1024 * 1024 else { return nil }
                    let bytes: Data
                    if let cached = assetCache.entries[key]?.payload { bytes = cached }
                    else {
                        bytes = try await captured.asset(id: metadata.id, ownerAccountID: source.accountID,
                            maximumResponseBytes: 8 * 1024 * 1024).0
                    }
                    guard !Task.isCancelled, currentResource(), UInt64(bytes.count) == metadata.size,
                          let image = attachmentThumbnail(bytes, maximumPixelSize: 640) else { return nil }
                    _ = assetCache.store(bytes, for: key)
                    return image
                }
                return try await AssetPlaybackController.posterImage(api: captured, asset: metadata,
                    ownerAccountID: source.accountID,
                    authorizationContextID: sessionAuthorizationContextID,
                    isCurrentSession: { await currentResource() }, onFailure: { [weak self] error in
                        Task { @MainActor in
                            guard let self, current(), error.isDefinitivePresentationClosure else { return }
                            self.invalidateAsset(key)
                        }
                    })

            }
            let image: CGImage?
            if isAuthenticated { image = try await withPostsSession(connection: source, readContext: readContext, admittedUnder: fence, operation: read) }
            else {
                image = try await withAPIAuthorization(admittedUnder: fence) {
                    let captured = try await api.capturedSession()
                    return try await read(captured)
                }
            }
            guard !Task.isCancelled, current(), assetCache.entries[key]?.metadata != nil, let image else { return }
            previews.store(image, for: target)
        } catch {
            guard current(), !Task.isCancelled else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { invalidateAsset(key) }
            // Optional collection enrichment fails quietly; retained current
            // posters survive a transient read failure.
        }
    }

    func postVideoPlayback(_ media: StoryLeadMedia, source: AccountConnection, readContext: StoryReadContext = .membership) async throws -> AssetPlaybackController {
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        let key = AssetLocator(ownerAccountID: source.accountID, assetID: media.asset.id, messageSource: nil, readContext: readContext)
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.canPublishPresentation(fence) && self.personalPresentationScope == scope && self.postMediaSourceIsCurrent(source, readContext: readContext)
        }
        return try await withPostsSession(connection: source, readContext: readContext, admittedUnder: fence) { [self] captured in
            let metadata = try await captured.assetMetadata(id: media.asset.id, ownerAccountID: source.accountID)
            guard !Task.isCancelled, current(), metadata.id == media.asset.id,
                  metadata.mediaType == media.mediaType, metadata.mediaType.hasPrefix("video/") else { throw CancellationError() }
            guard cacheAssetMetadata(metadata, key: key) else { throw CancellationError() }
            return AssetPlaybackController(api: captured, asset: metadata, ownerAccountID: source.accountID,
                authorizationContextID: sessionAuthorizationContextID,
                isCurrentSession: { [weak self] in
                    await MainActor.run { current() && self?.assetCache.entries[key]?.metadata == metadata }
                }, onFailure: { [weak self] error in
                    Task { @MainActor in
                        guard let self, current(), error.isDefinitivePresentationClosure else { return }
                        self.invalidateAsset(key)
                    }
                })
        }
    }

    private func canPresentAsset(_ key: AssetLocator) -> Bool {
        !accountPresentationUnavailable && (key.readContext.isMembership || (isAuthenticated && !phoneVerificationRequired)) && (key.messageSource.map { isAuthenticated && !isChatUnavailable($0.chatID) } ?? true)
    }

    @discardableResult
    private func cacheAssetMetadata(_ metadata: Asset, key: AssetLocator) -> Bool {
        guard assetCache.store(metadata, for: key) else { return false }
        if case .unavailable? = messageAudioReads[key]?.value { messageAudioReads[key] = nil }
        return true
    }

    private func invalidateAsset(_ key: AssetLocator) {
        if key.messageSource != nil {
            let wasUnavailable: Bool
            if case .unavailable? = messageAudioReads[key]?.value { wasUnavailable = true }
            else { wasUnavailable = false }
            cacheMessageAudio(.unavailable, key: key)
            if !wasUnavailable { assetReadRevision &+= 1 }
        }
        personalPresentation.storyMediaPreviews.invalidateRead(key)
        personalPresentation.discardAvatar(.emailBrand(key))
        if key.messageSource == nil, let owner = currentMemberIdentity, owner.accountID == key.ownerAccountID,
           case .privateContact(let id)? = assetCache.entries[key]?.metadata.memberImage {
            personalPresentation.discardAvatar(.savedContact(.init(owner: owner, contactID: id)))
        }
        assetCache.remove(key)
        assetLoadRequests[key] = nil
    }

    private func invalidateMessageAssets(in chatID: ChatLocator?, messageID: String? = nil, retaining: Set<String> = []) {
        let keys = Set(assetCache.entries.keys).union(assetLoadRequests.keys).union(messageAudioReads.keys).filter { key in
            guard let source = key.messageSource else { return false }
            return (chatID == nil || source.chatID == chatID) && (messageID == nil || source.messageID == messageID) &&
                !retaining.contains(key.assetID)
        }
        guard !keys.isEmpty else { return }
        for key in keys { invalidateAsset(key) }
        assetReadRevision &+= 1
    }

    private func reconcileMessageAssets(_ message: Message, chatID: ChatLocator) {
        invalidateMessageAssets(in: chatID, messageID: message.id,
            retaining: message.deletedAt == nil ? Set(message.assets.map(\.id)) : [])
    }

    func localMemberID(_ identity: MemberIdentity?) -> String? {
        guard let identity, identity.accountID == connection?.accountID else { return nil }
        return identity.memberID
    }

    func mediaEditingFile(for asset: Asset, admittedUnder fence: PresentationPublicationFence,
                          isCurrent: @escaping @MainActor @Sendable () -> Bool) async throws -> MediaEditingFile {
        guard let key = assetKey(asset.id) else { throw CancellationError() }
        let requestID = assetLoadRequests[key]?.generation ?? UUID()
        assetLoadRequests[key] = (requestID, (assetLoadRequests[key]?.readers ?? 0) + 1)
        defer {
            if let active = assetLoadRequests[key], active.generation == requestID {
                assetLoadRequests[key] = active.readers == 1 ? nil : (requestID, active.readers - 1)
            }
        }
        let current: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.isAuthenticated && self.canPublishPresentation(fence) && isCurrent() &&
                self.assetKey(asset.id) == key && self.canPresentAsset(key) &&
                self.assetLoadRequests[key]?.generation == requestID &&
                (self.assetCache.entries[key].map { $0.metadata == asset } ?? true)
        }
        do {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            let file = try await withAPIAuthorization(admittedUnder: fence) {
                let captured = try await api.capturedSession()
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                let metadata = try await captured.assetMetadata(id: asset.id)
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                guard metadata == asset else { throw BasstokTransportError.invalidResponse }
                return try await MediaEditingFile.read(asset, api: captured, isCurrent: current)
            }
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            return file
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard current() else { throw CancellationError() }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { invalidateAsset(key) }
            throw error
        }
    }

    @discardableResult
    func loadAsset(id: String, ownerAccountID: String? = nil, messageSource: MessageAssetSource? = nil,
                   readContext: StoryReadContext = .membership, includePayload: Bool = false, reportFailure: Bool = true) async -> Bool {
        guard let key = assetKey(id, ownerAccountID: ownerAccountID, messageSource: messageSource, readContext: readContext),
              canPresentAsset(key), !Task.isCancelled else { return false }
        let fence = presentationPublicationFence()
        let requestID = assetLoadRequests[key]?.generation ?? UUID()
        assetLoadRequests[key] = (requestID, (assetLoadRequests[key]?.readers ?? 0) + 1)
        defer {
            if let active = assetLoadRequests[key], active.generation == requestID {
                assetLoadRequests[key] = active.readers == 1 ? nil : (requestID, active.readers - 1)
            }
        }
        do {
            let captured = try await contentReadSession(readContext, admittedUnder: fence)
            guard !Task.isCancelled, canPublishPresentation(fence), assetLoadRequests[key]?.generation == requestID else { return false }
            let metadata: Asset
            if !readContext.isMembership || messageSource != nil || assetCache.entries[key]?.metadata == nil {
                metadata = try await captured.assetMetadata(id: id, ownerAccountID: ownerAccountID, messageSource: messageSource)
                guard metadata.id == id else { throw BasstokTransportError.invalidResponse }
                guard !Task.isCancelled, canPublishPresentation(fence), assetLoadRequests[key]?.generation == requestID else { return false }
            } else if let cached = assetCache.entries[key]?.metadata {
                metadata = cached
            } else {
                return false
            }

            guard cacheAssetMetadata(metadata, key: key) else { return false }
            if includePayload, assetCache.entries[key]?.payload == nil {
                let payload = try await captured.asset(id: id, ownerAccountID: ownerAccountID, messageSource: messageSource).0
                guard !Task.isCancelled, canPublishPresentation(fence), assetLoadRequests[key]?.generation == requestID else { return false }
                guard cacheAssetMetadata(metadata, key: key), assetCache.store(payload, for: key) else { return false }
            }
            return true
        } catch {
            guard !Task.isCancelled, assetLoadRequests[key]?.generation == requestID else { return false }
            if readContext.isMembership, await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return false }
            guard !Task.isCancelled, canPublishPresentation(fence), assetLoadRequests[key]?.generation == requestID else { return false }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { invalidateAsset(key) }
            if readContext.isMembership && reportFailure { await handle(error, title: localized("Attachment unavailable"), admittedUnder: fence) }
            return false
        }
    }

    func prepareFileAttachment(
        _ source: URL,
        scope: AttachmentStagingScope,
        name: String? = nil,
        communityPost admission: CommunityPostComposer.Admission? = nil,
        id: String = StableIdentity.uuid()
    ) async -> UploadAttachment? {
        guard admission == nil || scope == .contentCreation else { return nil }
        let postOwner = scope == .contentCreation ? admission ?? communityPostComposer.admission : nil
        if let postOwner, !isCurrentCommunityPostEditor(postOwner) { return nil }
        let fence = presentationPublicationFence()
        let stagingConnection = connection
        stagedAttachments[scope, default: [:]][id] = .preparing(postOwner)
        defer {
            if stagedAttachments[scope]?[id]?.isPreparing == true {
                stagedAttachments[scope]?[id] = nil
                if stagedAttachments[scope]?.isEmpty == true { stagedAttachments[scope] = nil }
            }
        }
        let type = (try? source.resourceValues(forKeys: [.contentTypeKey]).contentType)?
            .preferredMIMEType ?? "application/octet-stream"
        do {
            let fileURL = try await pendingAssets.importFile(source, id: id)
            let attachment = UploadAttachment(
                id: id,
                name: name ?? source.lastPathComponent,
                mediaType: type,
                fileURL: fileURL
            )
            // Register ownership before any suspension or publication. A
            // delayed picker completion that races closure must still leave a
            // bounded owner capable of deleting the copied bytes.
            stagedAttachments[scope, default: [:]][attachment.id] = .ready(attachment, postOwner)
            guard canPublishPresentation(fence), canStageAttachment(in: scope),
                  postOwner.map({ isCurrentCommunityPostEditor($0) }) ?? true else {
                await discardStagedAttachment(
                    attachment,
                    scope: scope,
                    quarantineConnection: stagingConnection,
                    communityPost: postOwner
                )
                return nil
            }
            return attachment
        } catch {
            guard canPublishPresentation(fence) else { return nil }
            await handle(
                error, title: localized("Couldn’t prepare the attachment"), admittedUnder: fence
            )
            return nil
        }
    }

    func discardStagedAttachment(
        _ attachment: UploadAttachment,
        scope: AttachmentStagingScope,
        quarantineConnection: AccountConnection? = nil,
        communityPost admission: CommunityPostComposer.Admission? = nil
    ) async {
        guard !communityPostProtects(attachment, scope: scope) else { return }
        guard let entry = stagedAttachments[scope]?[attachment.id], let owned = entry.attachment,
              owned == attachment, admission == nil || entry.communityPost == admission else { return }
        let cleanupScope = personalPresentationScope
        let postOwner = scope == .contentCreation ? admission ?? entry.communityPost : nil
        let operation = UUID()
        guard entry.removalID == nil else { return }
        stagedAttachments[scope]?[attachment.id] = .removing(owned, postOwner, operation)
        defer {
            if stagedAttachments[scope]?[attachment.id]?.removalID == operation {
                stagedAttachments[scope]?[attachment.id] = .ready(owned, postOwner)
            }
        }
        guard await pendingAssets.remove([owned]) else {
            guard cleanupScope == personalPresentationScope,
                  postOwner.map({ communityPostComposer.isLastEditor($0) }) ?? true else { return }
            if let quarantineConnection = quarantineConnection ?? connection {
                await quarantineUnsafeRetryState(for: quarantineConnection)
            }
            return
        }
        unregisterStagedAttachments([attachment], scope: scope)
    }

    func discardStagedAttachments(
        _ attachments: [UploadAttachment],
        scope: AttachmentStagingScope
    ) async {
        let owned = attachments.compactMap { attachment -> UploadAttachment? in
            guard !communityPostProtects(attachment, scope: scope) else { return nil }
            guard let entry = stagedAttachments[scope]?[attachment.id], entry.removalID == nil,
                  let registered = entry.attachment,
                  registered == attachment else { return nil }
            return registered
        }
        guard !owned.isEmpty else { return }
        let cleanupScope = personalPresentationScope
        let owners = Dictionary(uniqueKeysWithValues: owned.map { ($0.id, stagedAttachments[scope]?[$0.id]?.communityPost) })
        let postOwners = owners.values.compactMap { $0 }
        let operation = UUID()
        for attachment in owned {
            stagedAttachments[scope]?[attachment.id] = .removing(attachment, owners[attachment.id] ?? nil, operation)
        }
        defer {
            for attachment in owned where stagedAttachments[scope]?[attachment.id]?.removalID == operation {
                stagedAttachments[scope]?[attachment.id] = .ready(attachment, owners[attachment.id] ?? nil)
            }
        }
        guard await pendingAssets.remove(owned) else {
            guard cleanupScope == personalPresentationScope,
                  postOwners.allSatisfy({ communityPostComposer.isLastEditor($0) }) else { return }
            await quarantineUnsafeRetryState()
            return
        }
        unregisterStagedAttachments(owned, scope: scope)
    }

    func transferStagedAttachments(
        _ attachments: [UploadAttachment],
        scope: AttachmentStagingScope
    ) {
        unregisterStagedAttachments(attachments, scope: scope)
    }

    private func unregisterStagedAttachments(
        _ attachments: [UploadAttachment],
        scope: AttachmentStagingScope
    ) {
        for attachment in attachments {
            if stagedAttachments[scope]?[attachment.id]?.attachment == attachment {
                stagedAttachments[scope]?[attachment.id] = nil
            }
        }
        if stagedAttachments[scope]?.isEmpty == true { stagedAttachments[scope] = nil }
    }

    private func canStageAttachment(in scope: AttachmentStagingScope) -> Bool {
        guard !accountPresentationUnavailable else { return false }
        switch scope {
        case .contentCreation, .messageCreation:
            return isAuthenticated
        case let .content(contentID):
            return isAuthenticated && !unavailableContentIDs.contains(contentID)
        case let .chat(chatID):
            return isAuthenticated && !unavailableChatIDs.contains(chatID)
        case let .mailbox(mailbox):
            return isAuthenticated && currentMemberIdentity?.accountID == mailbox.accountID &&
                currentMemberIdentity?.memberID == mailbox.mailboxID
        }
    }

    func canStageAttachment(
        in scope: AttachmentStagingScope,
        admittedUnder fence: PresentationPublicationFence
    ) -> Bool {
        canPublishPresentation(fence) && canStageAttachment(in: scope)
    }


    // True means the exact Message entered the existing outbox, not that its
    // remote delivery succeeded. Until then the creation workspace owns its file.
    func sendCapturedMessage(
        _ attachment: UploadAttachment?,
        body: String = "",
        id: String = StableIdentity.uuid(),
        createdAt: Date = Date(),
        chatID: ChatLocator,
        admittedUnder fence: PresentationPublicationFence,
        onAdmitted: (@MainActor () -> Void)? = nil
    ) async -> Bool {
        guard !Task.isCancelled,
              canStageAttachment(in: .messageCreation, admittedUnder: fence),
              !isChatUnavailable(chatID) else { return false }
        if let attachment {
            guard attachment.data != nil ||
                stagedAttachments[.messageCreation]?[attachment.id]?.attachment == attachment else { return false }
        }
        return await sendMessage(body: body, attachments: attachment.map { [$0] } ?? [],
            chatID: chatID, id: id, createdAt: createdAt, stagingScope: .messageCreation,
            onAdmitted: onAdmitted) == .admitted
    }

    func reportMediaFailure(_ error: Error) {
        Task { await handle(error, title: localized("Recording unavailable")) }
    }

    func messageAudioDuration(for asset: Asset, source: MessageAssetSource) -> Double? {
        guard let value = messageAudioPresentation(assetID: asset.id, source: source),
              value.sha256 == asset.sha256 else { return nil }
        return value.duration
    }

    func messageAudioPresentation(assetID: String, source: MessageAssetSource) -> MessageAudioPresentation? {
        guard isAuthenticated, !accountPresentationUnavailable, !isChatUnavailable(source.chatID) else { return nil }
        guard let key = assetKey(assetID, messageSource: source),
              messages[source.chatID]?.contains(where: {
                  $0.id == source.messageID && $0.deletedAt == nil && $0.assets.contains { $0.id == assetID }
              }) == true,
              case let .available(value)? = messageAudioReads[key]?.value else { return nil }
        return value
    }

    func isMessageAssetUnavailable(assetID: String, source: MessageAssetSource) -> Bool {
        guard let key = assetKey(assetID, messageSource: source) else { return true }
        if case .unavailable? = messageAudioReads[key]?.value { return true }
        return false
    }

    private func cacheMessageAudio(_ value: MessageAudioRead, key: AssetLocator) {
        messageAudioReads[key] = (value, Date())
        if let chatID = key.messageSource?.chatID {
            var messageIDs = Set(messageAudioReads.keys.compactMap { key in
                key.messageSource.flatMap { $0.chatID == chatID ? $0.messageID : nil }
            })
            while messageIDs.count > ChatMessageWindowPresentation.maximumMessages,
                  let oldest = messageAudioReads.filter({ $0.key.messageSource?.chatID == chatID })
                    .min(by: { $0.value.usedAt < $1.value.usedAt })?.key.messageSource?.messageID {
                messageAudioReads = messageAudioReads.filter {
                    $0.key.messageSource?.chatID != chatID || $0.key.messageSource?.messageID != oldest
                }
                messageIDs.remove(oldest)
            }
        }
        while messageAudioReads.count > AssetReadCache.maximumEntries,
              let oldest = messageAudioReads.min(by: { $0.value.usedAt < $1.value.usedAt })?.key {
            messageAudioReads[oldest] = nil
        }
    }

    private func pruneMessageAudio(in chatID: ChatLocator, retaining rows: [Message]) {
        let references = Dictionary(uniqueKeysWithValues: rows.prefix(ChatMessageWindowPresentation.maximumMessages).map {
            ($0.id, $0.deletedAt == nil ? Set($0.assets.map(\.id)) : [])
        })
        messageAudioReads = messageAudioReads.filter { key, _ in
            guard let source = key.messageSource, source.chatID == chatID else { return true }
            return references[source.messageID]?.contains(key.assetID) == true
        }
    }

    func retainMessageAudio(_ asset: Asset, source: MessageAssetSource, duration: Double? = nil,
                            waveform: AudioMessageWaveform? = nil) {
        guard let key = assetKey(asset.id, messageSource: source), canPresentAsset(key), assetCache.entries[key]?.metadata == asset,
              asset.mediaType.hasPrefix("audio/"), asset.size <= UInt64(AudioMessageWaveform.maximumBytes),
              messages[source.chatID]?.contains(where: { $0.id == source.messageID && $0.deletedAt == nil &&
                  $0.assets.contains { $0.id == asset.id } }) == true else { return }
        var value = messageAudioPresentation(assetID: asset.id, source: source).flatMap { $0.sha256 == asset.sha256 ? $0 : nil }
            ?? .init(sha256: asset.sha256)
        if let duration, duration.isFinite, duration > 0, duration <= AudioMessageWaveform.maximumDuration {
            value.duration = duration
        }
        if let waveform, waveform.duration.isFinite, waveform.duration > 0,
           waveform.duration <= AudioMessageWaveform.maximumDuration, waveform.peaks.count <= 48,
           !waveform.peaks.isEmpty, waveform.peaks.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
            value.waveform = waveform; value.duration = waveform.duration
        }
        cacheMessageAudio(.available(value), key: key)
    }

    func loadMessageAudioDuration(for asset: Asset, source: MessageAssetSource) async -> Double? {
        if let duration = messageAudioDuration(for: asset, source: source) { return duration }
        let fence = presentationPublicationFence()
        guard let key = assetKey(asset.id, messageSource: source), canPresentAsset(key),
              assetCache.entries[key]?.metadata == asset, !Task.isCancelled else { return nil }
        do {
            let captured = try await contentReadSession(.membership, admittedUnder: fence)
            let duration = try await AssetPlaybackController.audioDuration(api: captured, asset: asset,
                messageSource: source, authorizationContextID: sessionAuthorizationContextID,
                isCurrentSession: { [weak self] in
                    guard let self else { return false }
                    return await MainActor.run {
                        self.canPublishPresentation(fence) && self.canPresentAsset(key) && self.assetCache.entries[key]?.metadata == asset
                    }
                }, onFailure: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if await self.handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
                        guard self.canPublishPresentation(fence) else { return }
                        if error.isDefinitivePresentationClosure { self.invalidateAsset(key) }
                    }
                })
            guard !Task.isCancelled, canPublishPresentation(fence), canPresentAsset(key),
                  assetCache.entries[key]?.metadata == asset else { return nil }
            retainMessageAudio(asset, source: source, duration: duration)
            return duration
        } catch { return nil }
    }

    func playbackController(for asset: Asset, ownerAccountID: String? = nil,
                            messageSource: MessageAssetSource? = nil, readContext: StoryReadContext = .membership) async throws -> AssetPlaybackController {
        let fence = presentationPublicationFence()
        guard await loadAsset(id: asset.id, ownerAccountID: ownerAccountID, messageSource: messageSource, readContext: readContext),
              let key = assetKey(asset.id, ownerAccountID: ownerAccountID, messageSource: messageSource, readContext: readContext),
              let metadata = assetCache.entries[key]?.metadata, !Task.isCancelled, canPublishPresentation(fence) else { throw CancellationError() }
        let captured = try await contentReadSession(readContext, admittedUnder: fence)
        guard !Task.isCancelled, canPublishPresentation(fence) else { throw CancellationError() }
        return AssetPlaybackController(
            api: captured,
            asset: metadata,
            ownerAccountID: ownerAccountID,
            messageSource: messageSource,
            authorizationContextID: sessionAuthorizationContextID,
            isCurrentSession: { [weak self] in
                guard let self else { return false }
                return await MainActor.run { self.canPublishPresentation(fence) && self.assetCache.entries[key]?.metadata == metadata }
            },
            onFailure: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if readContext.isMembership, await self.handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
                    guard self.canPublishPresentation(fence) else { return }
                    if error.isDefinitivePresentationClosure { self.invalidateAsset(key) }
                }
            }
        )
    }

    private func performAuthenticated<T>(
        _ operation: @MainActor @Sendable () async throws -> T
    ) async throws -> T where T: Sendable {
        let fence = presentationPublicationFence()
        do {
            let result = try await withAPIAuthorization(
                admittedUnder: fence,
                operation: operation
            )
            guard isCurrentAuthorizationContext(fence) else {
                throw APIAuthorizationContextError.staleOrMissingContext
            }
            return result
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
    }

    func calls() async throws -> [BasstokCall] {
        try await performAuthenticated { try await api.calls() }
    }

    func callHistory(cursor: String? = nil) async throws -> CallHistoryPage {
        guard let member = currentMemberIdentity else { throw CancellationError() }
        return try await performAuthenticated {
            let page = try await api.callHistory(cursor: cursor)
            guard page.items.allSatisfy({ item in
                if case let .basstok(value) = item { return value.call.participants.contains { $0.member == member } }
                return true // Phone route admission remains Engine-owned.
            }) else { throw BasstokTransportError.invalidResponse }
            return page
        }
    }

    func phoneCallHistory(before: UInt64? = nil) async throws -> PhoneCallHistoryPage {
        try await performAuthenticated { try await api.phoneCallHistory(before: before) }
    }

    func phoneCallerBlock(callID: String, blocked: Bool? = nil) async throws -> PhoneCallerBlockState {
        try await performAuthenticated { try await api.phoneCallerBlock(callID: callID, blocked: blocked) }
    }

    func chatCalling(chatID: ChatLocator, action: ChatCallingAction = .load) async throws -> ChatCalling {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.chatCalling(chatID: chatID, action: action)
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            return result
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) {
                throw CancellationError()
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func sendFax(chatID: ChatLocator, id: String, input: FaxSendInput) async throws -> Message {
        guard isAuthenticated, !isChatUnavailable(chatID), let author = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.sendFax(chatID: chatID, id: id, input: input)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID), value.author == author else { throw CancellationError() }
            replaceMessage(value, chatID: chatID)
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func withPhoneAuthorization<Value: Sendable>(
        _ operation: @MainActor @Sendable (BasstokAPI) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard isAuthenticated, !accountPresentationUnavailable else { throw CancellationError() }
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            let value = try await withAPIAuthorization(admittedUnder: fence) { try await operation(captured) }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), scope == personalPresentationScope else { throw CancellationError() }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    // Current sponsor capability is a
    // server read; the preference belongs to the exact signed-in human.
    var canReadCallerIDSelection: Bool {
        isAuthenticated && !phoneVerificationRequired && !isPendingFounder &&
            !accountPresentationUnavailable && !accountAddressUnavailable &&
            memberSafety?.deletionRequestedAt == nil && offersManagedTelephone
    }

    var phoneCallerIDSelection: PhoneCallerIDSelection? {
        guard canReadCallerIDSelection, let owner = currentMemberIdentity else { return nil }
        return personalPresentation.callerIDSelection(scope: personalPresentationScope, owner: owner)
    }

    var managedCallerIDIntent: PhoneCallerIDIntent {
        guard !personalPresentation.changingCallerID else { return .unavailable }
        return phoneCallerIDSelection?.intent ?? .unavailable
    }

    private func isCurrentCallerIDScope(_ scope: PersonalPresentation.Scope, owner: MemberIdentity) -> Bool {
        canReadCallerIDSelection && scope.matchesAccountRead(personalPresentationScope) && currentMemberIdentity == owner
    }

    @discardableResult
    func refreshPhoneCallerIDSelection() async throws -> PhoneCallerIDSelection {
        guard canReadCallerIDSelection, let owner = currentMemberIdentity, let connection,
              let operation = personalPresentation.beginCallerIDOperation() else { throw CancellationError() }
        let scope = personalPresentationScope
        let previous = phoneCallerIDSelection
        func stillCurrent() -> Bool {
            !Task.isCancelled && isCurrentCallerIDScope(scope, owner: owner) &&
                personalPresentation.callerIDRevision == operation
        }
        let preference: PhoneCallerIDPreference
        do {
            preference = try await vault.phoneCallerIDPreference(for: connection, memberID: owner.memberID)
        } catch {
            guard stillCurrent() else { throw CancellationError() }
            let result = PhoneCallerIDSelection(preference: nil, capability: nil, current: false)
            personalPresentation.storeCallerIDSelection(result, scope: scope, owner: owner, operation: operation)
            throw error
        }
        guard stillCurrent() else { throw CancellationError() }
        let result: PhoneCallerIDSelection
        do {
            let identity = try await withPhoneAuthorization { try await $0.phoneCallingIdentity() }
            guard stillCurrent() else { throw CancellationError() }
            if case let .callerIDChoice(capability) = identity {
                guard capability.personal.number == verifiedPhoneNumber else { throw BasstokTransportError.invalidResponse }
                result = .init(preference: preference, capability: capability, current: true)
            } else {
                result = .init(preference: preference, capability: nil, current: true)
            }
        } catch {
            guard stillCurrent(), !(error is CancellationError), (error as? URLError)?.code != .cancelled else {
                throw CancellationError()
            }
            // Known same-owner content may remain for display after a transient
            // outage, but does not authorize a fresh explicit caller choice.
            result = .init(preference: preference,
                capability: isTemporaryPhoneReadFailure(error) ? previous?.capability : nil, current: false)
        }
        personalPresentation.storeCallerIDSelection(result, scope: scope, owner: owner, operation: operation)
        return result
    }

    // A deliberate Basstok choice also clears a now-unavailable saved personal
    // choice. It does not call, change the caller's number, or grant authority.
    @discardableResult
    func choosePhoneCallerID(_ choice: PhoneCallerIDChoice, expectedNumber: String? = nil) async throws -> PhoneCallerIDSelection {
        try Task.checkCancellation()
        guard canReadCallerIDSelection, let owner = currentMemberIdentity, let connection,
              let prior = phoneCallerIDSelection, let expected = prior.preference else { throw CancellationError() }
        let value: PhoneCallerIDPreference
        switch choice {
        case .basstok:
            value = .basstok
        case .verifiedPersonal:
            guard prior.current, let personal = prior.capability?.personal,
                  personal.status == .available, personal.number == expectedNumber,
                  personal.number == verifiedPhoneNumber else { throw BasstokAPIError.callerIDUnavailable }
            value = .verifiedPersonal(PhoneCallerIDPreference.fingerprint(personal.number))
        }
        guard let operation = personalPresentation.beginCallerIDOperation(changing: true) else { throw CancellationError() }
        defer { personalPresentation.finishCallerIDChange(operation) }
        let scope = personalPresentationScope
        do {
            try await vault.savePhoneCallerIDPreference(value, replacing: expected, for: connection, memberID: owner.memberID)
            guard isCurrentCallerIDScope(scope, owner: owner), personalPresentation.callerIDRevision == operation else {
                throw CancellationError()
            }
            let result = PhoneCallerIDSelection(preference: value, capability: prior.capability, current: prior.current)
            personalPresentation.storeCallerIDSelection(result, scope: scope, owner: owner, operation: operation)
            return result
        } catch {
            if isCurrentCallerIDScope(scope, owner: owner), personalPresentation.callerIDRevision == operation {
                // A failed or superseded Keychain write is not permission to
                // continue with a different identity. Re-read before review.
                personalPresentation.discardCallerIDSelection()
            }
            throw error
        }
    }

    var hasPersonalCallerIDPreference: Bool { phoneCallerIDSelection?.preference?.storedFingerprint != nil }

    struct CallerIDVerificationContext: Equatable {
        fileprivate let scope: PersonalPresentation.Scope
        fileprivate let owner: MemberIdentity
        let number: String
    }

    func callerIDVerificationContext(for number: String) -> CallerIDVerificationContext? {
        guard let selection = phoneCallerIDSelection, selection.current,
              let personal = selection.capability?.personal, personal.status == .verificationRequired,
              personal.number == number, verifiedPhoneNumber == number,
              let owner = currentMemberIdentity else { return nil }
        return .init(scope: personalPresentationScope, owner: owner, number: number)
    }

    func isCurrentCallerIDVerification(_ context: CallerIDVerificationContext) -> Bool {
        isCurrentCallerIDScope(context.scope, owner: context.owner) && verifiedPhoneNumber == context.number
    }

    // Reuse the admitted Member's existing device-bound SMS operation.
    // The fixed-number verification UI owns only the exact challenge from its
    // deliberate request; this path cannot edit/remove the number or recover access.
    func accountPhoneForCallerID(_ action: MemberPhoneAction, context: CallerIDVerificationContext) async throws -> MemberPhone {
        guard isCurrentCallerIDVerification(context) else { throw CancellationError() }
        switch action {
        case .load:
            break
        case let .request(number, channel, consent):
            guard number == context.number, channel == .sms, consent else { throw BasstokTransportError.invalidResponse }
            let refreshed = try await refreshPhoneCallerIDSelection()
            guard isCurrentCallerIDVerification(context), refreshed.current,
                  let personal = refreshed.capability?.personal, personal.number == number,
                  personal.status == .verificationRequired else { throw BasstokAPIError.callerIDUnavailable }
        case let .complete(id, code):
            guard ActivityPush.validReference(id), MemberPhone.validCode(code) else { throw BasstokTransportError.invalidResponse }
        case .remove:
            throw BasstokTransportError.invalidResponse
        }
        try Task.checkCancellation()
        guard isCurrentCallerIDVerification(context) else { throw CancellationError() }
        let result = try await accountPhone(action)
        guard isCurrentCallerIDVerification(context), result.verifiedPhone?.phoneNumber == context.number
        else { throw CancellationError() }
        switch action {
        case .request:
            guard let pending = result.pending, pending.phoneNumber == context.number, pending.channel == .sms,
                  ActivityPush.validReference(pending.verificationId) else { throw BasstokTransportError.invalidResponse }
        case .complete:
            guard result.pending == nil else { throw BasstokTransportError.invalidResponse }
        default: break
        }
        return result
    }

    func selectVerifiedCallerIDAfterVerification(_ context: CallerIDVerificationContext) async throws {
        try Task.checkCancellation()
        guard isCurrentCallerIDVerification(context) else { throw CancellationError() }
        let refreshed = try await refreshPhoneCallerIDSelection()
        try Task.checkCancellation()
        guard isCurrentCallerIDVerification(context), refreshed.current,
              refreshed.capability?.personal.number == context.number,
              refreshed.capability?.personal.status == .available else { throw BasstokAPIError.callerIDUnavailable }
        try await choosePhoneCallerID(.verifiedPersonal, expectedNumber: context.number)
    }

    func previewPhoneCall(number: String, selection: PhoneCallSelection = .managed,
                          callerIDIntent: PhoneCallerIDIntent = .automatic) async throws -> PhoneCallPreview {
        guard selection == .managed ? callerIDIntent == managedCallerIDIntent : callerIDIntent == .automatic
        else { throw CancellationError() }
        guard callerIDIntent != .unavailable else { throw BasstokAPIError.callerIDUnavailable }
        let preview = try await withPhoneAuthorization {
            try await $0.phoneCallPreview(number: number, selection: selection, callerIDChoice: callerIDIntent.choice)
        }
        guard selection != .managed || callerIDIntent == managedCallerIDIntent else { throw CancellationError() }
        guard callerIDIntent.matches(preview) else { throw BasstokAPIError.callerIDUnavailable }
        return preview
    }

    func claimPhoneTrial(_ preview: PhoneCallPreview, context: UUID) async throws {
        guard preview.valid, preview.trial == .eligible, context == sessionAuthorizationContextID,
              BasstokDistribution.includesPaidOffer, managedCallerIDIntent.matches(preview)
        else { throw CancellationError() }
        try await withPhoneAuthorization { try await $0.claimPhoneTrial(number: preview.number) }
    }

    func dialPrivatePhoneCall(lineID: String, connectionID: String, number: String, context: UUID) -> Bool {
        guard phoneRuntime.foreground, isAuthenticated, context == sessionAuthorizationContextID,
              !accountPresentationUnavailable, UUID(uuidString: lineID) != nil else { return false }
        reconcilePhone(signal: false)
        return phoneRuntime.dial(source: .privateLine(lineID: lineID, connectionID: connectionID), number: number)
    }

    func setPhoneForeground(_ foreground: Bool) {
        phoneRuntime.setForeground(foreground)
        if foreground {
            reconcilePhone()
            startMemberEventObservation()
            Task { await refreshPhonePushRegistration() }
        } else { cancelMemberEventObservation() }
    }

    func enablePhonePush() async {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
            openBasstokSettings()
            return
        }
        if !phoneMicrophoneAllowed { _ = await AVCaptureDevice.requestAccess(for: .audio) }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { phoneSystem.register() }
        await refreshPhonePushRegistration()
    }

    func refreshPhonePushRegistration() async {
        guard !pushRegistrationSuspended else { return }
        reconcilePhone(signal: false)
        await phoneRuntime.refreshRegistration()
        await refreshNativeCallPushRegistration()
    }

    func sharedCalling(_ action: SharedCallingAction = .load) async throws -> SharedCallingState {
        let context = sessionAuthorizationContextID
        do {
            let value = try await withPhoneAuthorization { try await $0.sharedCalling(action) }
            guard context == sessionAuthorizationContextID else { throw CancellationError() }
            sharedCallingPresentation = (context, value)
            if case let .remove(lineID) = action { phoneRuntime.revokeSelected(sharedLineID: lineID) }
            return value
        } catch {
            if context == sessionAuthorizationContextID,
               (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { sharedCallingPresentation = nil }
            throw error
        }
    }

    func dialSharedPhoneCall(line: SharedCallingLine, number: String, context: UUID) -> Bool {
        guard phoneRuntime.foreground, isAuthenticated, context == sessionAuthorizationContextID,
              !accountPresentationUnavailable, line.isValid,
              sharedCallingState?.lines.contains(line) == true else { return false }
        reconcilePhone(signal: false)
        return phoneRuntime.dial(source: .sharedLine(lineID: line.id, connectionID: line.connectionID), number: number)
    }

    func dialPreviewedPhoneCall(_ preview: PhoneCallPreview, context: UUID, recipient: KeypadRecipient? = nil) -> Bool {
        guard phoneRuntime.foreground, isAuthenticated, context == sessionAuthorizationContextID,
              !accountPresentationUnavailable, preview.valid, preview.available,
              BasstokDistribution.includesPaidOffer || !preview.route.managed,
              !preview.route.managed || managedCallerIDIntent.matches(preview) else { return false }
        reconcilePhone(signal: false)
        return phoneRuntime.dial(source: .preview(preview), number: preview.number,
            recipient: recipient.flatMap { $0.matches(number: preview.number, owner: currentMemberIdentity) ? $0 : nil })
    }

    private func reconcilePhone(signal: Bool = true) {
        phoneRuntime.select(connection: isAuthenticated && !accountPresentationUnavailable ? connection : nil,
            memberID: member?.id, token: sessionToken)
        if signal { phoneRuntime.signal() }
    }

    func officialApps() async throws -> ManagedAppCatalog {
        let fence = presentationPublicationFence()
        let catalog = try await performAuthenticated { try await api.officialApps() }
        guard isCurrentAuthorizationContext(fence) else {
            throw APIAuthorizationContextError.staleOrMissingContext
        }
        return catalog
    }

    // Management admission is supplied by Engine, not inferred from local roles
    // or from the availability of the separate App service.
    // Clear only the admitted origin after success.
    func deleteCommunity(_ name: String, tracksStatus: Bool = false) async throws {
        try requireManagerActivation()
        let fence = presentationPublicationFence()
        let handle: AccountDeletionHandle?
        if tracksStatus {
            guard !isCommunityContext, let accountID = currentMemberIdentity?.accountID,
                  accountID == connection?.accountID else { throw CancellationError() }
            handle = try await vault.prepareAccountDeletionHandle(accountID: accountID)
            trackedAccountDeletions.insert(accountID)
        } else { handle = nil }
        guard canPublishPresentation(fence) else { throw CancellationError() }
        let status: BasstokAPI.AccountDeletionStatus
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.deleteAccount(name, statusProofDigest: handle?.digest)
            }
            status = .pending
        } catch {
            guard let handle, canPublishPresentation(fence),
                  let recovered = try? await BasstokAPI.accountDeletionStatus(handle) else { throw error }
            status = recovered
        }
        guard canPublishPresentation(fence) else { return }
        await disconnect()
        if let handle, connection == nil {
            showsAccount = false
            showAccountDeletionStatus(status, handle: handle)
        }
    }

    var showsAccountDeletionNotice: Bool {
        accountDeletionNoticeID != nil && accountDeletionNoticeID == notice?.id
    }

    func checkAccountDeletionStatus(explicit: Bool = false) async {
        guard !checkingAccountDeletionStatus, !showsAccountDeletionNotice else { return }
        checkingAccountDeletionStatus = true
        defer { checkingAccountDeletionStatus = false }
        let fence = presentationPublicationFence()
        do {
            let handles = try await vault.accountDeletionHandles()
            trackedAccountDeletions = Set(handles.map(\.accountID))
            let selected = handles.first { $0.accountID == connection?.accountID }
            let handle = selected ?? (isAuthenticated ? nil : handles.first)
            guard let handle else { return }
            let status = try await BasstokAPI.accountDeletionStatus(handle)
            guard canPublishPresentation(fence) else { return }
            let closesSelectedAccess = connection?.accountID == handle.accountID && sessionToken != nil
            if closesSelectedAccess {
                await disconnect()
                if connection == nil { showsAccount = false }
            }
            guard !isAuthenticated, (explicit || closesSelectedAccess || status == .complete) else { return }
            showAccountDeletionStatus(status, handle: handle)
        } catch {
            guard explicit, canPublishPresentation(fence), !Task.isCancelled else { return }
            notice = AppNotice(style: .information, title: localized("Deletion status unavailable"),
                message: localized("Basstok couldn’t confirm the status of your request. Check again later."), retryable: false)
            accountDeletionNoticeID = notice?.id
            completedAccountDeletionHandle = nil
        }
    }

    private func showAccountDeletionStatus(_ status: BasstokAPI.AccountDeletionStatus, handle: AccountDeletionHandle) {
        switch status {
        case .pending:
            notice = AppNotice(style: .information, title: localized("Account deletion started"),
                message: localized("Your access has ended. Cleanup runs in the background. If it stops, Basstok tries again when the service restarts. Check deletion status for confirmation."), retryable: false)
            completedAccountDeletionHandle = nil
        case .complete:
            notice = AppNotice(style: .information, title: localized("Account cleanup complete"),
                message: localized("Basstok has removed the data stored in this Account. Messages and attachments stored in another Account can remain."), retryable: false)
            completedAccountDeletionHandle = handle
        }
        accountDeletionNoticeID = notice?.id
    }

    func acknowledgeAccountDeletionNotice(_ id: UUID) {
        guard accountDeletionNoticeID == id else { return }
        accountDeletionNoticeID = nil
        guard let handle = completedAccountDeletionHandle else { return }
        completedAccountDeletionHandle = nil
        Task {
            do {
                try await vault.acknowledgeAccountDeletion(handle)
                trackedAccountDeletions.remove(handle.accountID)
            } catch { /* Keep the proof available for another check. */ }
        }
    }

    // A Stats screen is bound to
    // the human Manager and Account under which it was opened, never a pending
    // founder, a historical role or an unrelated saved membership.
    struct ChannelStatisticsScope: Equatable, Sendable {
        fileprivate let owner: MemberIdentity
        fileprivate let fence: PresentationPublicationFence
    }

    var channelStatisticsScope: ChannelStatisticsScope? {
        guard canSignInOnWeb, !isPendingFounder, memberSafety?.canReadAdministration == true,
              member?.systemLabels.contains(.manager) == true, let owner = currentMemberIdentity else { return nil }
        return .init(owner: owner, fence: presentationPublicationFence())
    }

    func permitsChannelStatistics(_ scope: ChannelStatisticsScope) -> Bool {
        channelStatisticsScope != nil && currentMemberIdentity == scope.owner &&
            connection?.baseURL == scope.fence.connection?.baseURL &&
            canPublishPresentation(scope.fence)
    }

    func channelStatistics(scope: ChannelStatisticsScope) async throws -> ChannelStatistics {
        guard permitsChannelStatistics(scope) else { throw CancellationError() }
        do {
            let result = try await withAPIAuthorization(admittedUnder: scope.fence) {
                let captured = try await api.capturedSession()
                try Task.checkCancellation()
                guard permitsChannelStatistics(scope) else { throw CancellationError() }
                return try await captured.accountStatistics()
            }
            try Task.checkCancellation()
            guard permitsChannelStatistics(scope) else { throw CancellationError() }
            return result
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: scope.fence)
            guard permitsChannelStatistics(scope) else { throw CancellationError() }
            throw error
        }
    }

    func managedAccount() async throws -> Account {
        try await performAuthenticated { try await api.managedAccount() }
    }

    func communityEmail() async throws -> AccountEmailSettings {
        try await performAuthenticated { try await api.communityEmail() }
    }

    func checkEmailDNS(_ input: EmailDNSCheck, context: UUID) async throws -> EmailDNSObservation {
        guard context == sessionAuthorizationContextID else { throw APIAuthorizationContextError.staleOrMissingContext }
        try requireManagerActivation()
        return try await performAuthenticated { try await api.checkEmailDNS(input) }
    }

    func cloudflareConnection(_ claim: DNSClaim, context: UUID) async throws -> CloudflareConnection {
        guard context == sessionAuthorizationContextID else { throw APIAuthorizationContextError.staleOrMissingContext }
        return try await performAuthenticated { try await api.cloudflareConnection(claim) }
    }
    func withCloudflareManagement<Result: Sendable>(
        context: UUID,
        _ operation: @MainActor @Sendable (BasstokAPI) async throws -> Result
    ) async throws -> Result {
        guard context == sessionAuthorizationContextID else { throw APIAuthorizationContextError.staleOrMissingContext }
        try requireManagerActivation()
        return try await performAuthenticated { try await operation(api) }
    }

    func dnsClaims() async throws -> DNSClaims {
        try await performAuthenticated { try await api.dnsClaims() }
    }

    func domainMail(_ claim: DNSClaim, mailbox: Mailbox, action: DomainMailAction, context: UUID) async throws -> DomainMailState {
        guard context == sessionAuthorizationContextID, mailbox.owner == currentMemberIdentity else { throw CancellationError() }
        try requireManagerActivation()
        let fence = presentationPublicationFence()
        let revision = personalPresentation.mailbox.mailboxAccessRevision
        let result = try await performAuthenticated { try await api.domainMail(claim, action: action) }
        guard context == sessionAuthorizationContextID, canPublishPresentation(fence),
              revision == personalPresentation.mailbox.mailboxAccessRevision,
              mailbox.owner == currentMemberIdentity, result.mailboxID == mailbox.id else { throw CancellationError() }
        return result
    }
    func domainAvailability(_ domain: String) async throws -> DomainAvailability {
        try await performAuthenticated { try await api.domainAvailability(domain) }
    }
    func dnsZones() async throws -> DNSZones {
        try await performAuthenticated { try await api.dnsZones() }
    }
    func createDNSClaim(apex: String) async throws -> DNSClaims {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.createDNSClaim(apex: apex) }
    }
    func verifyDNSClaim(_ claim: DNSClaim) async throws -> DNSClaims {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.verifyDNSClaim(claim) }
    }
    func cancelDNSClaim(_ claim: DNSClaim) async throws -> DNSClaims {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.cancelDNSClaim(claim) }
    }
    func saveDNSDraft(_ draft: DNSDraft) async throws -> DNSZone {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.saveDNSDraft(draft) }
    }
    func publishDNSZone(_ zone: DNSZone) async throws -> DNSZone {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.publishDNSZone(zone) }
    }
    func setNotificationsPaused(_ paused: Bool) async throws -> Account {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.setNotificationsPaused(paused) }
    }


    func checkCommunityEmail(_ input: AccountEmailInput) async throws {
        try requireManagerActivation()
        try await performAuthenticated { try await api.checkCommunityEmail(input) }
    }

    func saveCommunityEmail(_ input: AccountEmailInput) async throws -> AccountEmailSettings {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.saveCommunityEmail(input) }
    }

    func accountStorage() async throws -> AccountStorage {
        try await performAuthenticated { try await api.accountStorage() }
    }

    func checkAccountStorage(_ input: CustomerStorageInput) async throws {
        try requireManagerActivation()
        try await performAuthenticated { try await api.checkAccountStorage(input) }
    }

    func activateAccountStorage(_ input: CustomerStorageInput) async throws -> AccountStorage {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.activateAccountStorage(input) }
    }

    func resumeAccountStorage() async throws -> AccountStorage {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.resumeAccountStorage() }
    }

    func memberProfile(_ id: String) async throws -> Member {
        try await performAuthenticated { try await api.member(id: id) }
    }

    func memberLastActivity(_ id: String) async throws -> MemberLastActivity {
        try await performAuthenticated { try await api.memberLastActivity(id) }
    }

    func memberPosts(_ id: String, offset: UInt64) async throws -> ResourcePage<StorySummary> {
        try await performAuthenticated { try await api.memberPosts(id: id, offset: offset) }
    }

    func memberComments(_ id: String, offset: UInt64) async throws -> ResourcePage<AuthoredReply> {
        try await performAuthenticated { try await api.memberComments(id: id, offset: offset) }
    }

    func connectionWithMember(_ localID: String) async throws -> MemberConnection? {
        guard let owner = currentMemberIdentity else { throw CancellationError() }
        return try await readMemberConnection(with: .init(accountID: owner.accountID, memberID: localID))
    }

    func managedMembers(offset: UInt64 = 0) async throws -> ResourcePage<Member> {
        try await performAuthenticated {
            _ = try await api.managedAccount()
            return try await api.members(offset: offset)
        }
    }

    func renameCommunity(_ name: String) async throws -> Account {
        try requireManagerActivation()
        let fence = presentationPublicationFence()
        let value = try await performAuthenticated { try await api.renameAccount(name) }
        guard canPublishPresentation(fence), !accountPresentationUnavailable, let current = connection,
              current.accountID == value.id else { throw CancellationError() }
        connection = .init(baseURL: current.baseURL, accountID: value.id, account: value)
        rememberAccountLink()
        return value
    }

    // Reuse the existing bounded presentation
    // cache and exact current Account/session; pixels never authorize an edit.
    func cachedCommunityPicture(_ account: Account, maximumPixels: Int) -> CGImage? {
        guard !accountPresentationUnavailable, connection?.accountID == account.id,
              let id = account.pictureAssetID, connection?.account?.pictureAssetID == id else { return nil }
        return personalPresentation.avatar(owner: .account(account.id), assetID: id,
            maximumPixels: maximumPixels, scope: personalPresentationScope)
    }

    func communityPictureImage(_ account: Account, maximumPixels: Int) async -> CGImage? {
        guard (1...1024).contains(maximumPixels), !accountPresentationUnavailable,
              connection?.accountID == account.id,
              connection?.account?.pictureAssetID == account.pictureAssetID else { return nil }
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        guard let id = account.pictureAssetID else {
            personalPresentation.discardAvatar(.account(account.id), scope: scope); return nil
        }
        do {
            let (metadata, data): (Asset, Data?) = try await withAPIAuthorization(admittedUnder: fence) {
                let source = try await api.capturedSession()
                let metadata = try await source.assetMetadata(id: id)
                guard canPublishPresentation(fence), scope.matchesAccountRead(personalPresentationScope), !Task.isCancelled,
                      !accountPresentationUnavailable, connection?.accountID == account.id,
                      connection?.baseURL == fence.connection?.baseURL,
                      connection?.account?.pictureAssetID == id else { throw CancellationError() }
                guard metadata.id == id, metadata.mediaType.hasPrefix("image/"), metadata.memberImage == nil,
                      metadata.size <= 8 * 1024 * 1024 else { throw BasstokTransportError.invalidResponse }
                if cachedCommunityPicture(account, maximumPixels: maximumPixels) != nil { return (metadata, nil) }
                if let cached = assetPayload(id) { return (metadata, cached) }
                return (metadata, try await source.asset(id: id, maximumResponseBytes: 8 * 1024 * 1024).0)
            }
            guard canPublishPresentation(fence), scope.matchesAccountRead(personalPresentationScope), !Task.isCancelled,
                  !accountPresentationUnavailable, connection?.accountID == account.id,
                  connection?.baseURL == fence.connection?.baseURL,
                  connection?.account?.pictureAssetID == id else { return nil }
            personalPresentation.discardAvatar(.account(account.id), retaining: id, scope: scope)
            if let cached = cachedCommunityPicture(account, maximumPixels: maximumPixels) { return cached }
            guard let data, data.count <= 8 * 1024 * 1024,
                  let image = attachmentThumbnail(data, maximumPixelSize: maximumPixels) else { return nil }
            if let key = assetKey(id), cacheAssetMetadata(metadata, key: key) { _ = assetCache.store(data, for: key) }
            personalPresentation.storeAvatar(image, owner: .account(account.id), assetID: id,
                maximumPixels: maximumPixels, scope: scope)
            return image
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            if canPublishPresentation(fence), scope.matchesAccountRead(personalPresentationScope),
               (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                personalPresentation.discardAvatar(.account(account.id), scope: scope)
            }
            return nil
        }
    }

    func managedCommunityPicture(accountID: String) async throws -> Account {
        let fence = presentationPublicationFence()
        guard connection?.accountID == accountID, !accountPresentationUnavailable else { throw CancellationError() }
        let value = try await performAuthenticated { try await api.managedAccount() }
        guard canPublishPresentation(fence), !accountPresentationUnavailable,
              let current = connection, current.baseURL == fence.connection?.baseURL,
              current.accountID == accountID, value.id == accountID else { throw CancellationError() }
        connection = .init(baseURL: current.baseURL, accountID: accountID, account: value)
        personalPresentation.discardAvatar(.account(accountID), retaining: value.pictureAssetID, scope: personalPresentationScope)
        return value
    }

    func updateCommunityPicture(accountID: String, data: Data?) async throws -> Account {
        try requireManagerActivation()
        let fence = presentationPublicationFence()
        guard connection?.accountID == accountID, !accountPresentationUnavailable else { throw CancellationError() }
        let (value, image): (Account, Asset?) = try await performAuthenticated {
            let source = try await api.capturedSession()
            let image: Asset?
            if let data { image = try await source.uploadAccountPicture(data) }
            else { image = nil }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), !accountPresentationUnavailable,
                  connection?.accountID == accountID else { throw CancellationError() }
            return (try await source.setAccountPicture(image?.id), image)
        }
        guard canPublishPresentation(fence), !accountPresentationUnavailable,
              let current = connection, current.accountID == accountID, value.id == accountID else { throw CancellationError() }
        connection = .init(baseURL: current.baseURL, accountID: accountID, account: value)
        personalPresentation.discardAvatar(.account(accountID), retaining: value.pictureAssetID, scope: personalPresentationScope)
        if let data, let image, value.pictureAssetID == image.id, let key = assetKey(image.id),
           cacheAssetMetadata(image, key: key), assetCache.store(data, for: key),
           let thumbnail = attachmentThumbnail(data, maximumPixelSize: 384) {
            personalPresentation.storeAvatar(thumbnail, owner: .account(accountID), assetID: image.id,
                maximumPixels: 384, scope: personalPresentationScope)
        }
        return value
    }

    func setCommunityAudience(_ label: SystemLabel?) async throws -> Account {
        try requireManagerActivation()
        let value = try await performAuthenticated { try await api.replaceAccountAudience(label: label) }
        guard !accountPresentationUnavailable, let current = connection,
              current.accountID == value.id else { throw CancellationError() }
        connection = .init(baseURL: current.baseURL, accountID: value.id, account: value)
        return value
    }

    func setMemberRole(_ memberID: String, label: SystemLabel?) async throws -> Member {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.replaceMemberRole(id: memberID, label: label) }
    }

    func setMemberSupporter(_ memberID: String, supporter: Bool) async throws -> Member {
        try requireManagerActivation()
        return try await performAuthenticated { try await api.setMemberSupporter(id: memberID, supporter: supporter) }
    }

    func setOfficialApp(_ app: ManagedApp, enabled: Bool, welcomeMessage: String? = nil) async throws {
        try requireManagerActivation()
        try await performAuthenticated {
            try await api.setOfficialApp(app, enabled: enabled, welcomeMessage: welcomeMessage)
        }
    }

    // A visible Account is needed only to capture a new source. Existing calls
    // continue with their immutable saved session after navigation or switching.
    func isSelectedCallSource(_ source: CallSession) -> Bool {
        source.matches(connection: connection, token: sessionToken) && source.member == currentMemberIdentity && !source.revoked
    }

    func capturedCallSession() async throws -> CallSession {
        guard isAuthenticated, !accountPresentationUnavailable, let connection,
              let token = sessionToken, let member = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence()
        if callRuntime.occupied, let source = callRuntime.source, !source.revoked,
           source.matches(connection: connection, token: token), source.member == member {
            try await source.requireCurrent()
            guard canPublishPresentation(fence) else { throw CancellationError() }
            return source
        }
        let source = try await makeCallSession(connection: connection, member: member, token: token,
                                               authorizationID: sessionAuthorizationContextID)
        guard canPublishPresentation(fence) else { throw CancellationError() }
        try await source.validate()
        // Losing this opening's visible scope is not revocation of the saved
        // source. Its independent pending recordings must remain available.
        guard canPublishPresentation(fence) else { throw CancellationError() }
        return source
    }

    // Foreground and saved-source wake
    // share one constructor and the same recording/outbox cleanup callbacks.
    private func makeCallSession(connection: AccountConnection, member: MemberIdentity, token: String,
                                 authorizationID: UUID,
                                 pushRegistration: (account: PushAccount, store: PushAccountStore)? = nil) async throws -> CallSession {
        let client = try await api.savedAccountSession(connection: connection, token: token)
        return CallSession(connection: connection, member: member, token: token,
            authorizationID: authorizationID, api: client, vault: vault, pushRegistration: pushRegistration,
            stage: { [weak self] source, target, file, id in
                guard let self else { throw CancellationError() }
                return try await stageCallRecording(target: target, fileURL: file, assetID: id, source: source)
            }, retry: { [weak self] source, mutation in
                guard let self else { throw CancellationError() }
                return try await retryCallRecording(mutation, source: source)
            }, purge: { [weak self] source in
                guard let self else { return }
                let pending = await outbox.all().filter {
                    guard case .callRecording = $0.payload else { return false }
                    return $0.author == source.member && $0.accountScopeKey == source.scopeKey
                }
                // A replacement saved credential may already own new work.
                // Never let an old reader's delayed revocation purge that work.
                let saved = try? await vault.token(for: source.connection)
                guard saved == nil || source.matches(connection: source.connection, token: saved) else { return }
                _ = await discardPendingMutations(pending, quarantineConnection: source.connection)
            }, discard: { [weak self] source, file in
                guard let self else { return false }
                let attachment = UploadAttachment(id: "capture-cleanup", name: file.lastPathComponent,
                    mediaType: "application/octet-stream", fileURL: file)
                let removed = await pendingAssets.remove([attachment])
                if !removed { await quarantineUnsafeRetryState(for: source.connection) }
                return removed
            })
    }


    // The hint supplies no origin or credential; only one retained saved binding
    // can resolve its recipient. Arrival never authenticates/selects AppState.
    func nativeCallPushAccount(for wake: NativeCallWake) -> PushAccount? {
        let matches = nativeCallAccounts.accounts.filter {
            $0.accountID == wake.accountID && $0.memberID == wake.memberID
        }
        return matches.count == 1 ? matches.first : nil
    }

    private func nativeCallToken(_ account: PushAccount) async throws -> String {
        guard account.purpose == .native_call, nativeCallAccounts.accounts.contains(account),
              let token = try await vault.token(for: account.connection), account.matches(token: token),
              nativeCallAccounts.accounts.contains(account), !Task.isCancelled else { throw CancellationError() }
        return token
    }

    func hydrateNativeCall(_ wake: NativeCallWake, account: PushAccount) async throws -> (CallSession, BasstokCall) {
        guard nativeCallPushAccount(for: wake) == account,
              !nativeCallTokenKnown || nativeCallDeviceToken != nil else { throw CancellationError() }
        let token = try await nativeCallToken(account)
        let source = try await makeCallSession(connection: account.connection,
            member: .init(accountID: account.accountID, memberID: account.memberID), token: token,
            authorizationID: UUID(), pushRegistration: (account, nativeCallAccounts))
        try await source.validate()
        try await source.validateNativePushRegistration(account)
        let call = try await source.call(wake.call)
        try await source.requireCurrent()
        guard nativeCallPushAccount(for: wake) == account, try await nativeCallToken(account) == token,
              !nativeCallTokenKnown || nativeCallDeviceToken != nil, wake.expires > Date(),
              call.locator == wake.call, call.status.isActive, call.endpointState == .unjoined,
              NativeCallWake.permitsInvitation(recording: call.recordingStatus),
              let recipient = call.participants.first(where: { $0.member == source.member }),
              !recipient.joined, recipient.endpointID == nil else { throw CancellationError() }
        return (source, call)
    }

    func nativeCallPushTokenChanged(_ data: Data?) async {
        nativeCallTokenKnown = true
        nativeCallDeviceToken = data.flatMap {
            !$0.isEmpty && $0.count <= 256 ? $0.map { String(format: "%02x", $0) }.joined() : nil
        }
        if nativeCallDeviceToken == nil { phoneSystem.cancelPendingNativeWake() }
        await refreshNativeCallPushRegistration()
    }

    func refreshNativeCallPushRegistration() async {
        guard !pushRegistrationSuspended else { return }
        if let pending = nativeCallRegistration {
            nativeCallRegistrationAgain = true
            await pending.value
            return
        }
        let pending = Task {
            defer { nativeCallRegistration = nil }
            repeat {
                nativeCallRegistrationAgain = false
                for account in nativeCallAccounts.accounts {
                    do {
                        if let token = try await vault.token(for: account.connection), account.matches(token: token) { continue }
                        try nativeCallAccounts.remove(account)
                        registeredNativeCalls[account.registrationID] = nil
                        phoneSystem.cancelPendingNativeWake(account: account)
                    } catch { } // Locked/unavailable Keychain cannot establish removal.
                }
                if !pushRegistrationSuspended, isAuthenticated, !accountPresentationUnavailable, let connection, let member = currentMemberIdentity,
                   let token = sessionToken {
                    let fence = presentationPublicationFence()
                    if (try? await vault.token(for: connection)) == token, canPublishPresentation(fence), !pushRegistrationSuspended {
                        let installation = PushRegistrationIdentity.installation()
                        let account = PushAccount(origin: connection.baseURL, accountID: connection.accountID,
                            memberID: member.memberID, registrationID: PushRegistrationIdentity.id(installation: installation,
                                connection: connection, memberID: member.memberID, sessionToken: token, purpose: "native_call"),
                            installation: installation, purpose: .native_call)
                        try? nativeCallAccounts.remember(account)
                    }
                }
                let retained = Set(nativeCallAccounts.accounts.map(\.registrationID))
                registeredNativeCalls = registeredNativeCalls.filter { retained.contains($0.key) }
                guard !Task.isCancelled, !pushRegistrationSuspended else { return }
                if !nativeCallTokenKnown { continue }
                let token = nativeCallDeviceToken
                // Existing store is bounded to twelve saved Accounts. Sequential
                // reconciliation bounds work without another queue or registry.
                for account in nativeCallAccounts.accounts {
                    guard !Task.isCancelled, !pushRegistrationSuspended else { return }
                    await registerNativeCallPush(account, deviceToken: token)
                }
            } while nativeCallRegistrationAgain && !Task.isCancelled
        }
        nativeCallRegistration = pending
        await pending.value
    }

    private func registerNativeCallPush(_ account: PushAccount, deviceToken: String?) async {
        guard let token = try? await nativeCallToken(account) else { return }
        do {
            let source = try await makeCallSession(connection: account.connection,
                member: .init(accountID: account.accountID, memberID: account.memberID), token: token,
                authorizationID: UUID(), pushRegistration: (account, nativeCallAccounts))
            try await source.validate()
            guard nativeCallDeviceToken == deviceToken else { return }
            if let deviceToken {
                if registeredNativeCalls[account.registrationID] == deviceToken { return }
                do {
                    try await source.perform { try await $0.registerPush(id: account.registrationID, token: deviceToken, purpose: "native_call") }
                    guard nativeCallDeviceToken == deviceToken, !Task.isCancelled else { throw CancellationError() }
                } catch {
                    // A PUT can finish after local removal/rotation. Cleanup uses
                    // only its captured credential-derived ID, never a successor.
                    await deleteNativeCallPushRegistration(account, token: token)
                    throw error
                }
                registeredNativeCalls[account.registrationID] = deviceToken
            } else {
                try await source.perform { try await $0.deletePushRegistration(id: account.registrationID) }
                registeredNativeCalls[account.registrationID] = nil
            }
        } catch {
            if (error as? BasstokAPIError)?.isSessionExpired == true {
                try? nativeCallAccounts.remove(account)
                registeredNativeCalls[account.registrationID] = nil
                phoneSystem.cancelPendingNativeWake(account: account)
                callRuntime.revoke(connection: account.connection, token: token)
            }
        }
    }

    @discardableResult
    private func forgetNativeCallBindings(connection: AccountConnection?, token: String?) -> [PushAccount] {
        guard let connection, let token else { return [] }
        let removed = nativeCallAccounts.accounts.filter {
            $0.origin == connection.baseURL && $0.accountID == connection.accountID && $0.matches(token: token)
        }
        for account in removed {
            try? nativeCallAccounts.remove(account)
            registeredNativeCalls[account.registrationID] = nil
            phoneSystem.cancelPendingNativeWake(account: account)
        }
        return removed
    }

    private func removeNativeCallPushRegistration(connection: AccountConnection?, token: String?) async {
        guard let token else { return }
        let removed = forgetNativeCallBindings(connection: connection, token: token)
        await nativeCallRegistration?.value
        for account in removed {
            await deleteNativeCallPushRegistration(account, token: token)
        }
    }

    private func deleteNativeCallPushRegistration(_ account: PushAccount, token: String) async {
        guard account.matches(token: token),
              let client = try? await api.savedAccountSession(connection: account.connection, token: token) else { return }
        try? await client.deletePushRegistration(id: account.registrationID)
    }

    func callOpening(_ launch: CallLaunch) -> CallOpening? {
        guard isAuthenticated, !accountPresentationUnavailable, let source = currentMemberIdentity else { return nil }
        return CallOpening(launch: launch, source: source, authorizationID: sessionAuthorizationContextID)
    }

    func presentCall(_ opening: CallOpening) async {
        guard opening.authorizationID == sessionAuthorizationContextID, opening.source == currentMemberIdentity else { return }
        let fence = presentationPublicationFence()
        do {
            let source = try await capturedCallSession()
            guard canPublishPresentation(fence), opening.source == source.member else { throw CancellationError() }
            switch opening.launch {
            case let .start(invitation, _):
                guard invitation.participants.contains(source.member),
                      Set(invitation.participants).count == invitation.participants.count else {
                    throw BasstokTransportError.invalidResponse
                }
            case let .answer(call):
                guard call.participants.contains(where: { $0.member == source.member }), call.status.isActive else {
                    throw BasstokTransportError.invalidResponse
                }
            }
            try await callRuntime.open(opening.launch, using: source)
        } catch is CancellationError {
        } catch {
            await handle(error, title: localized("Couldn’t open the call"), admittedUnder: fence)
        }
    }

    func stageCallRecording(target: CallRecordingTarget, fileURL: URL, assetID: String,
                            source: CallSession) async throws -> PendingMutation {
        try await source.requireCurrent()
        if let existing = await outbox.all().first(where: { $0.id == assetID }) {
            guard existing.author == source.member, existing.accountScopeKey == source.scopeKey,
                  case let .callRecording(recording) = existing.payload, recording.target == target else {
                throw CancellationError()
            }
            try await source.requireCurrent()
            return existing
        }
        // Move the exact completed recording into the existing private buffer.
        // Until publication below this task alone owns its cleanup.
        let recording = try await pendingAssets.adoptCallRecording(fileURL, target: target, id: assetID)
        var published: PendingMutation?
        do {
            try await source.requireCurrent()
            let mutation = PendingMutation(id: assetID, accountScopeKey: source.scopeKey, author: source.member,
                createdAt: Date(), payload: .callRecording(recording))
            let retained = try await outbox.appendOrReuseCallRecording(mutation)
            published = retained
            try await source.requireCurrent()
            return retained
        } catch {
            if let published {
                _ = await discardPendingMutations([published], quarantineConnection: source.connection)
            } else if !(await pendingAssets.remove([recording.attachment])) {
                await quarantineUnsafeRetryState(for: source.connection)
            }
            throw error
        }
    }

    // A local menu hint only. Opening or changing a recording still requires
    // the existing captured Call session and its current authorization.
    func hasPendingCallRecordings() async -> Bool {
        guard isAuthenticated, !accountPresentationUnavailable,
              let member = currentMemberIdentity else { return false }
        let scope = accountScopeKey
        let fence = presentationPublicationFence()
        let pending = await outbox.all()
        guard !Task.isCancelled, canPublishPresentation(fence) else { return false }
        return pending.contains {
            guard case .callRecording = $0.payload else { return false }
            return $0.author == member && $0.accountScopeKey == scope
        }
    }

    func pendingCallRecordings(call: CallLocator? = nil) async throws -> [PendingMutation] {
        let source = try await capturedCallSession()
        return try await pendingCallRecordings(call: call, source: source)
    }

    func pendingCallRecordings(call: CallLocator?, source: CallSession) async throws -> [PendingMutation] {
        try await source.requireCurrent()
        let pending = await outbox.all().filter {
            guard case let .callRecording(recording) = $0.payload else { return false }
            return $0.author == source.member && $0.accountScopeKey == source.scopeKey &&
                (call == nil || recording.target.call == call)
        }
        try await source.requireCurrent()
        return pending
    }

    func retryCallRecording(_ mutation: PendingMutation) async throws -> Asset {
        let source = try await capturedCallSession()
        return try await retryCallRecording(mutation, source: source)
    }

    func retryCallRecording(_ mutation: PendingMutation, source: CallSession) async throws -> Asset {
        guard case let .callRecording(recording) = mutation.payload,
              try await pendingCallRecordings(call: recording.target.call, source: source).contains(mutation),
              !pendingMutationIDs.contains(mutation.id) else { throw CancellationError() }
        pendingMutationIDs.insert(mutation.id)
        defer { pendingMutationIDs.remove(mutation.id) }
        do {
            let result = try await source.uploadRecording(recording)
            try await source.requireCurrent()
            try await finishPendingMutation(mutation, quarantineConnection: source.connection)
            try await source.requireCurrent()
            return result
        } catch {
            if source.revoked {
                _ = await discardPendingMutations([mutation], quarantineConnection: source.connection)
            }
            throw error
        }
    }

    func discardCallRecording(_ mutation: PendingMutation) async throws {
        let source = try await capturedCallSession()
        try await discardCallRecording(mutation, source: source)
    }

    func discardCallRecording(_ mutation: PendingMutation, source: CallSession) async throws {
        guard case let .callRecording(recording) = mutation.payload,
              try await pendingCallRecordings(call: recording.target.call, source: source).contains(mutation),
              !pendingMutationIDs.contains(mutation.id) else { throw CancellationError() }
        pendingMutationIDs.insert(mutation.id)
        defer { pendingMutationIDs.remove(mutation.id) }
        try await finishPendingMutation(mutation, quarantineConnection: source.connection)
        try await source.requireCurrent()
    }

    func memberForegroundEvents() async throws -> AsyncThrowingStream<ForegroundSignal, Error> {
        guard let memberID = member?.id else {
            throw BasstokTransportError.invalidResponse
        }
        let fence = presentationPublicationFence()
        let upstream: AsyncThrowingStream<ForegroundSignal, Error>
        do {
            upstream = try await api.foregroundEvents(scope: .member(memberID))
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
        return AsyncThrowingStream { continuation in
            let observation = Task { @MainActor [weak self] in
                do {
                    for try await signal in upstream {
                        guard let self,
                              self.isCurrentAuthorizationContext(fence) else { break }
                        continuation.yield(signal)
                    }
                    continuation.finish()
                } catch {
                    if let self {
                        _ = await self.handleSessionExpirationIfNeeded(
                            error, admittedUnder: fence
                        )
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in observation.cancel() }
        }
    }

    func sendComment(
        body: String,
        parentID: String? = nil,
        attachments: [UploadAttachment] = [],
        to destination: StoryDestination
    ) async {
        guard requireAuthentication(), let author = currentMemberIdentity else { return }
        let fence = presentationPublicationFence()
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        let id = StableIdentity.uuid()
        let resource = destination.contentResource
        let payload = PendingReplyMutation(
            body: trimmed,
            destination: resource,
            parentCommentID: parentID,
            attachments: attachments
        )
        let mutation = PendingMutation(
            id: id,
            accountScopeKey: accountScopeKey,
            author: author,
            createdAt: Date(),
            payload: .comment(payload)
        )
        do {
            try await outbox.append(mutation)
            transferStagedAttachments(attachments, scope: .content(resource.contentID))
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                return
            }
            if canPublishPresentation(fence) {
                failedMutationIDs.remove(id)
                pendingMutationIDs.insert(id)
                replaceComment(optimisticComment(for: mutation, payload: payload), destination: resource)
            }
            let committed = try await submitReply(id: id, payload: payload, admittedUnder: fence)
            try await finishPendingMutation(
                mutation, quarantineConnection: fence.connection
            )
            guard canPublishPresentation(fence) else { return }
            replaceComment(committed, destination: resource)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            let resourceClosed = await purgeContentAfterDeniedMutationIfReadClosed(
                error, destination: resource, fence: fence
            )
            if !resourceClosed,
               let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure,
               isCurrentAuthorizationContext(fence) {
                _ = await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                removeOptimisticMutation(mutation)
                guard canPublishPresentation(fence) else { return }
                presentActionDenial(apiError, title: localized("Reply wasn’t permitted"))
                return
            }
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                return
            }
            guard canPublishPresentation(fence) else { return }
            markMutationFailure(id: id, error: error)
            await handle(
                error,
                title: pendingMutationIDs.contains(id)
                    ? localized("Reply saved on this iPhone")
                    : localized("Attachment couldn’t upload"),
                admittedUnder: fence
            )
        }
    }

    private func submitReply(id: String, payload: PendingReplyMutation,
                             admittedUnder fence: PresentationPublicationFence) async throws -> Reply {
        try await withAPIAuthorization(admittedUnder: fence) {
            var assetIDs: [String] = []
            assetIDs.reserveCapacity(payload.attachments.count)
            for attachment in payload.attachments {
                let asset = try await uploadAttachment(attachment, content: payload.destination, chatID: nil,
                    attachToParent: false, compoundContent: false)
                assetIDs.append(asset.id)
            }
            return try await api.putComment(id: id, body: payload.body, parentID: payload.parentCommentID,
                assetIDs: assetIDs, destination: payload.destination)
        }
    }

    func createContent(
        title: String,
        body: String,
        attachments: [UploadAttachment],
        labelIDs: [String],
        audience: SystemLabel?,
        communityPost admission: CommunityPostComposer.Admission? = nil
    ) async -> StoryDestination? {
        if let admission {
            guard isCurrentCommunityPostEditor(admission), admission.attachmentsAvailable, let editing = communityPostComposer.draft,
                  ownsCompleteCommunityPostAttachments(attachments, from: admission) else { return nil }
            communityPostComposer.protectAttachments(attachments)
            guard (try? await vault.token(for: admission.source)) == editing.token,
                  isCurrentCommunityPostEditor(admission) else { return nil }
            let filesPresent = await pendingAssets.contains(attachments)
            guard filesPresent, isCurrentCommunityPostEditor(admission) else { return nil }
        }
        guard requireAuthentication() else { return nil }
        let fence = presentationPublicationFence()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty || !cleanBody.isEmpty || !attachments.isEmpty else { return nil }
        // A written post uses the
        // bundled channel artwork unless the author selected visual media.
        // These are ordinary bytes in this exact Story's existing upload intent,
        // never a reference to another owner's picture or a synthetic Asset.
        var publicationAttachments = attachments
        if !attachments.contains(where: \.isVisualMedia) {
            guard let data = UIImage(named: "ForumIllustration001")?.jpegData(compressionQuality: 0.9),
                  !data.isEmpty, data.count <= 8 * 1024 * 1024 else {
                await handle(BasstokTransportError.invalidResponse, title: localized("Couldn’t publish this post"), admittedUnder: fence)
                return nil
            }
            publicationAttachments.insert(.init(id: StableIdentity.uuid(), name: "Channel.jpg", mediaType: "image/jpeg", data: data), at: 0)
        }
        let contentID = StableIdentity.uuid()
        let draft = PendingStoryDraft(
            id: contentID,
            accountScopeKey: accountScopeKey,
            authorMemberID: member?.id ?? "",
            title: cleanTitle,
            body: cleanBody,
            labelIDs: labelIDs,
            audience: audience,
            attachments: publicationAttachments,
            createdAt: Date()
        )
        do {
            try await contentDrafts.save(draft)
            transferStagedAttachments(attachments, scope: .contentCreation)
            // Existing submitted-intent/outbox ownership starts here.
            if let admission { communityPostComposer.handOffSubmission(from: admission) }
            if shouldDiscard(draft, admittedUnder: fence) {
                await discardPendingDraft(
                    draft, quarantineConnection: fence.connection
                )
                return nil
            }
            guard canPublishPresentation(fence) else { return nil }
            return try await publish(draft)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return nil }
            if let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure,
               isCurrentAuthorizationContext(fence) {
                // A never-admitted proposed ID reads as 404; that does not
                // prove closure of an existing Content presentation.
                await discardPendingDraft(
                    draft, quarantineConnection: fence.connection
                )
                guard canPublishPresentation(fence) else { return nil }
                presentActionDenial(
                    apiError, title: localized("Publishing wasn’t permitted")
                )
                return nil
            }
            if shouldDiscard(draft, admittedUnder: fence) {
                await discardPendingDraft(
                    draft, quarantineConnection: fence.connection
                )
                return nil
            }
            guard canPublishPresentation(fence) else { return nil }
            await handle(
                error, title: localized("Content saved on this iPhone"), admittedUnder: fence
            )
            return nil
        }
    }

    func isSomeoneTyping(in chatID: ChatLocator) -> Bool {
        typingChatID == chatID
    }

    func composerTextChanged(_ text: String, chatID: ChatLocator) {
        guard isAuthenticated,
              typingPostTask == nil,
              typingPostThrottle.shouldSend(
                  chatID: chatID,
                  text: text,
                  now: ProcessInfo.processInfo.systemUptime
              )
        else { return }

        typingPostChatID = chatID
        typingPostGeneration &+= 1
        let generation = typingPostGeneration
        let fence = presentationPublicationFence()
        typingPostTask = Task { [weak self] in
            guard let self else { return }
            if !Task.isCancelled {
                do {
                    try await self.withAPIAuthorization(
                        admittedUnder: fence
                    ) {
                        try await self.api.sendTyping(chatID: chatID)
                    }
                } catch {
                    if await self.handleSessionExpirationIfNeeded(
                        error, admittedUnder: fence
                    ) { return }
                }
            }
            guard self.typingPostGeneration == generation else { return }
            self.typingPostTask = nil
            self.typingPostChatID = nil
        }
    }

    func loadMessages(chatID: ChatLocator, messageID: String? = nil,
                      viewportMessageID: String? = nil, reportsRefreshFailure: Bool = false,
                      refreshChat: Bool = false) async {
        let previous = messageWindows[chatID]
        let sameDestination = previous?.destinationMessageID == messageID
        let position: ChatMessageWindowPosition
        if let viewportMessageID { position = .around(viewportMessageID) }
        else if sameDestination, let anchor = previous?.refreshAnchorMessageID { position = .around(anchor) }
        else if !sameDestination, let messageID { position = .around(messageID) }
        else if sameDestination, let cursor = previous?.latestCursor { position = .continuation(cursor) }
        else { position = .latest }
        if await loadMessageWindow(chatID: chatID, position: position, destinationMessageID: messageID,
            keepsSavedPresentationOnFailure: !reportsRefreshFailure,
            traversal: position == .latest || position.cursor != nil ? .latest : nil, refreshChat: refreshChat) != nil,
           let chat = chats.first(where: { $0.id == chatID }) {
            await refreshMemberConnections(for: chat)
        }
    }

    func loadEarlierMessages(chatID: ChatLocator) async {
        guard messageWindowRequests[chatID] == nil, let window = messageWindows[chatID], window.hasEarlier else { return }
        let position: ChatMessageWindowPosition
        if let cursor = window.earlierCursor { position = .continuation(cursor) }
        else if let anchor = window.firstMessageID { position = .before(anchor) }
        else { return }
        _ = await loadMessageWindow(chatID: chatID, position: position,
            destinationMessageID: window.destinationMessageID, traversal: .earlier)
    }


    @discardableResult
    func openChatMessage(chatID: ChatLocator, messageID: String) async -> Bool {
        await loadMessageWindow(chatID: chatID, position: .around(messageID),
            destinationMessageID: messageWindows[chatID]?.destinationMessageID, consumeCatchUp: true) != nil
    }

    func catchUpChatMessages(chatID: ChatLocator) async -> String? {
        guard isLiveChat(chatID), let window = messageWindows[chatID], messageWindowRequests[chatID] == nil else { return nil }
        if let target = window.catchUpMessageID {
            return await openChatMessage(chatID: chatID, messageID: target) ? target : nil
        }
        guard let cursor = window.unreadCursor else { return nil }
        return await loadMessageWindow(chatID: chatID, position: .continuation(cursor),
            destinationMessageID: window.destinationMessageID, consumeCatchUp: true, traversal: .unread)?.messageID
    }

    func loadNewerMessages(chatID: ChatLocator) async {
        guard let window = messageWindows[chatID], window.hasLater,
              messageWindowRequests[chatID] == nil else { return }
        let position: ChatMessageWindowPosition
        if let cursor = window.laterCursor { position = .continuation(cursor) }
        else if let anchor = window.lastMessageID { position = .after(anchor) }
        else { return }
        _ = await loadMessageWindow(chatID: chatID, position: position,
            destinationMessageID: window.destinationMessageID, traversal: .later)
    }

    @discardableResult
    func loadLatestMessages(chatID: ChatLocator) async -> Bool {
        let window = messageWindows[chatID]
        return await loadMessageWindow(chatID: chatID,
            position: window?.latestCursor.map(ChatMessageWindowPosition.continuation) ?? .latest,
            destinationMessageID: window?.destinationMessageID, traversal: .latest) != nil
    }

    func setChatViewport(chatID: ChatLocator, messageID: String?, followsLatest: Bool) {
        guard messageWindows[chatID] != nil else { return }
        if !followsLatest {
            guard let messageID, !pendingMutationIDs.contains(messageID),
                  messages[chatID, default: []].contains(where: { $0.id == messageID }) else { return }
        }
        let anchor = followsLatest ? nil : messageID
        guard messageWindows[chatID]?.refreshAnchorMessageID != anchor else { return }
        messageWindows[chatID]?.refreshAnchorMessageID = anchor
    }

    func isLoadingChatMessages(_ chatID: ChatLocator) -> Bool { messageWindowRequests[chatID] != nil }

    func visibleChatReadTarget(chatID: ChatLocator, visibleIDs: Set<String>) -> String? {
        guard isLiveChat(chatID), messageWindows[chatID] != nil, !isChatUnavailable(chatID), !accountPresentationUnavailable,
              let currentMemberIdentity else { return nil }
        return messages[chatID, default: []].last {
            visibleIDs.contains($0.id) && $0.author != currentMemberIdentity
        }?.id
    }

    func endChatWindow(_ chatID: ChatLocator) {
        messageWindows[chatID] = nil
        messageWindowRequests[chatID] = nil
        trimChatPresentation()
    }

    private enum MessageWindowTraversal { case latest, earlier, later, unread }

    private func loadMessageWindow(chatID: ChatLocator, position: ChatMessageWindowPosition,
                                   destinationMessageID: String?, consumeCatchUp: Bool = false,
                                   keepsSavedPresentationOnFailure: Bool = false,
                                   traversal: MessageWindowTraversal? = nil,
                                   refreshChat: Bool = false) async -> ChatMessageWindowPosition? {
        let fence = presentationPublicationFence()
        let requestID = UUID()
        messageWindowRequests[chatID] = requestID
        defer {
            if messageWindowRequests[chatID] == requestID {
                messageWindowRequests[chatID] = nil
                trimChatPresentation()
            }
        }
        var requestPosition = position
        var range = traversal
        do {
            let captured = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            while true {
                guard !Task.isCancelled, canPublishPresentation(fence), messageWindowRequests[chatID] == requestID else { return nil }
                let page = try await captured.messageWindow(chatID: chatID, position: requestPosition)
                guard !Task.isCancelled, canPublishPresentation(fence), messageWindowRequests[chatID] == requestID else { return nil }
                if range == .unread {
                    guard page.items.isEmpty, !page.hasEarlier, !page.hasLater,
                          page.earlierCursor == nil, page.laterCursor == nil else { throw BasstokTransportError.invalidResponse }
                    messageWindows[chatID]?.catchUpMessageID = page.firstUnreadMessageID
                    messageWindows[chatID]?.unreadCursor = page.unreadCursor
                    if let target = page.firstUnreadMessageID {
                        requestPosition = .around(target)
                        range = nil
                    } else if let cursor = page.unreadCursor {
                        requestPosition = .continuation(cursor)
                    } else { return nil }
                    await Task.yield()
                    continue
                }
                if page.items.isEmpty, let range,
                   let cursor = range == .later ? page.laterCursor : page.earlierCursor {
                    if range == .latest {
                        if messageWindows[chatID] == nil {
                            messageWindows[chatID] = ChatMessageWindowPresentation(destinationMessageID: destinationMessageID,
                                hasEarlier: false, hasLater: false, catchUpMessageID: page.firstUnreadMessageID,
                                unreadCursor: page.unreadCursor)
                        }
                        messageWindows[chatID]?.latestCursor = cursor
                    } else if range == .earlier { messageWindows[chatID]?.earlierCursor = cursor }
                    else { messageWindows[chatID]?.laterCursor = cursor }
                    requestPosition = .continuation(cursor)
                    await Task.yield()
                    continue
                }
                let savedChat = chats.first { $0.id == chatID }
                let chat: Chat
                if let savedChat, !refreshChat {
                    chat = savedChat
                } else {
                    chat = try await withAPIAuthorization(admittedUnder: fence) {
                        try await captured.notificationChat(id: chatID)
                    }
                    guard !Task.isCancelled, canPublishPresentation(fence), messageWindowRequests[chatID] == requestID else { return nil }
                    guard chat.id == chatID,
                          chat.participants.contains(where: { $0.member == currentMemberIdentity }) else {
                        throw BasstokTransportError.invalidResponse
                    }
                }
                guard page.items.allSatisfy(chat.accepts),
                      chat.form.imported.map({ $0.owner == currentMemberIdentity }) ?? true,
                      chat.form.isLive || (page.firstUnreadMessageID == nil && page.unreadCursor == nil) else { throw BasstokTransportError.invalidResponse }
                guard !Task.isCancelled, canPublishPresentation(fence), messageWindowRequests[chatID] == requestID else { return nil }
                if savedChat != chat { replaceChat(chat) }
                let previous = messageWindows[chatID]
                let keepPrevious = previous != nil && previous?.destinationMessageID == destinationMessageID
                var canonical = messages[chatID, default: []].filter { !pendingMutationIDs.contains($0.id) }
                if keepPrevious, let first = previous?.firstMessageID, let last = previous?.lastMessageID,
                   let lower = canonical.firstIndex(where: { $0.id == first }),
                   let upper = canonical.lastIndex(where: { $0.id == last }), lower <= upper {
                    canonical = Array(canonical[lower...upper])
                }
                var hasEarlier = page.hasEarlier
                var hasLater = page.hasLater
                var earlierCursor = page.earlierCursor
                var laterCursor = page.laterCursor
                switch range {
                case .earlier where keepPrevious:
                    merge(page.items, into: &canonical, append: false)
                    hasLater = previous?.hasLater == true
                    laterCursor = previous?.laterCursor
                    if canonical.count > ChatMessageWindowPresentation.maximumMessages { hasLater = true; laterCursor = nil }
                    canonical = Array(canonical.prefix(ChatMessageWindowPresentation.maximumMessages))
                case .later where keepPrevious:
                    merge(page.items, into: &canonical, append: true)
                    hasEarlier = previous?.hasEarlier == true
                    earlierCursor = previous?.earlierCursor
                    if canonical.count > ChatMessageWindowPresentation.maximumMessages { hasEarlier = true; earlierCursor = nil }
                    canonical = Array(canonical.suffix(ChatMessageWindowPresentation.maximumMessages))
                default:
                    canonical = page.items
                }
                let identifiers = Set(canonical.map(\.id))
                let pending = messages[chatID, default: []].filter { pendingMutationIDs.contains($0.id) && !identifiers.contains($0.id) }
                messages[chatID] = canonical + pending
                for message in page.items { reconcileMessageAssets(message, chatID: chatID) }
                let replacement = ChatMessageWindowPresentation(destinationMessageID: destinationMessageID,
                    firstMessageID: canonical.first?.id, lastMessageID: canonical.last?.id,
                    hasEarlier: hasEarlier, hasLater: hasLater,
                    earlierCursor: earlierCursor, laterCursor: laterCursor,
                    catchUpMessageID: consumeCatchUp ? nil : (keepPrevious ? previous?.catchUpMessageID : page.firstUnreadMessageID),
                    unreadCursor: consumeCatchUp ? nil : (keepPrevious ? previous?.unreadCursor : page.unreadCursor),
                    refreshAnchorMessageID: traversal == .unread ? requestPosition.messageID :
                        (keepPrevious ? previous?.refreshAnchorMessageID : position.messageID))
                pruneMessageAudio(in: chatID, retaining: canonical)
                messageWindows[chatID] = replacement
                unavailableChatIDs.remove(chatID)
                return requestPosition
            }
        } catch {
            guard messageWindowRequests[chatID] == requestID else { return nil }
            if Task.isCancelled { return nil }
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return nil }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                guard isCurrentAuthorizationContext(fence) else { return nil }
                await purgeChatPresentation(chatID)
                await handle(error, title: localized("Chat unavailable"), admittedUnder: fence)
            } else if !Task.isCancelled, canPublishPresentation(fence), messageWindowRequests[chatID] == requestID {
                if let cursor = requestPosition.cursor, let error = error as? BasstokAPIError,
                   (error.status == 409 && error.code == "conflict") ||
                    (error.status == 400 && error.code == "invalid_request") {
                    switch range {
                    case .latest where messageWindows[chatID]?.latestCursor == cursor:
                        messageWindows[chatID]?.latestCursor = nil
                    case .earlier where messageWindows[chatID]?.earlierCursor == cursor:
                        messageWindows[chatID]?.earlierCursor = nil
                    case .later where messageWindows[chatID]?.laterCursor == cursor:
                        messageWindows[chatID]?.laterCursor = nil
                    case .unread where messageWindows[chatID]?.unreadCursor == cursor:
                        messageWindows[chatID]?.unreadCursor = nil
                    default: break
                    }
                }
                let saved = messages[chatID, default: []]
                guard shouldPresentReadRefreshFailure(error,
                    hasSavedData: !saved.isEmpty && (destinationMessageID == nil || saved.contains(where: { $0.id == destinationMessageID })),
                    explicitlyRequested: !keepsSavedPresentationOnFailure) else { return nil }
                await handle(error, title: localized("Couldn’t load messages"), admittedUnder: fence)
            }
            return nil
        }
    }

    func searchMembers(
        _ query: String,
        offset: UInt64 = 0,
        limit: Int = 20
    ) async throws -> ResourcePage<Participant> {
        let fence = presentationPublicationFence()
        do {
            let page = try await api.searchMembers(query, offset: offset, limit: limit)
            guard canPublishPresentation(fence) else {
                throw CancellationError()
            }
            return page
        } catch let error as BasstokAPIError where error.isDefinitivePresentationClosure {
            if isCurrentAuthorizationContext(fence) {
                await purgeAccountPresentation()
            }
            throw error
        } catch let error as BasstokAPIError where error.isSessionExpired {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
    }

    func memberContact() async throws -> MemberContact {
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope, revision = personalPresentation.myCardRevision
        guard let source = currentMemberIdentity else { throw CancellationError() }
        do {
            let result = try await performAuthenticated { try await api.memberContact() }
            guard canPublishPresentation(fence), scope == personalPresentationScope,
                  revision == personalPresentation.myCardRevision, !Task.isCancelled else { throw CancellationError() }
            guard result.member == source else { throw BasstokTransportError.invalidResponse }
            personalPresentation.storeMyCardContact(result, scope: scope)
            return result
        } catch {
            discardMyCardAfterDeniedRead(error, scope: scope)
            throw error
        }
    }


    // This is an authorized read. A missing match stays an unsent new message.
    func existingChat(recipientID: String) async throws -> Chat? {
        guard requireAuthentication(), let source = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let chat = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.chats(limit: 1, recipientID: recipientID).items.first
            }
            guard canPublishPresentation(fence), !Task.isCancelled else { throw CancellationError() }
            guard let chat else { return nil }
            let participants = chat.participants.map(\.member)
            guard Set(participants) == Set([source, MemberIdentity(accountID: source.accountID, memberID: recipientID)]),
                  Set(participants).count == participants.count, chat.form.isLive else { throw BasstokTransportError.invalidResponse }
            replaceChat(chat)
            return chat
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }

    // No Chat is created by a read.
    func discoverDirectChat(_ address: PersonalContactTarget) async throws -> DirectChatDiscovery {
        guard requireAuthentication(), !phoneVerificationRequired, !accountPresentationUnavailable,
              let source = currentMemberIdentity else { throw CancellationError() }
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        do {
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.discoverDirectChat(contact: address)
            }
            guard canPublishPresentation(fence), scope == personalPresentationScope,
                  source == currentMemberIdentity, !phoneVerificationRequired,
                  !accountPresentationUnavailable, !Task.isCancelled else { throw CancellationError() }
            try result.validate(source: source)
            guard !scope.read.blockedMembers.contains(result.recipient.member) else { throw BasstokTransportError.invalidResponse }
            if let chat = result.chat { replaceChat(chat) }
            return result
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }


    // The transport's authorization ends with the exact Messages owner.
    func preparePrivateMessaging(_ contact: PersonalContactTarget, expected: MemberIdentity?) async throws -> PrivateMessagingSession? {
        try await withPrivateMessagingInstallation(peer: expected) { installation, support, scope in
            let exact = try await self.api.privateMessagingRecipient(contact)
            guard expected == nil || exact.identity == expected else { throw PrivateMessagingSession.Failure.differentDevice }
            let admission: @MainActor @Sendable () async throws -> Void = { [weak self] in
                try await installation.authorize()
                guard let self, exact.identity.accountID != installation.owner.member.accountID,
                      !self.personalPresentationScope.read.blockedMembers.contains(exact.identity)
                else { throw CancellationError() }
            }
            try await admission()
            let state = try PrivateMessagingState(owner: installation.owner, recipient: exact, scope: scope, support: support)
            return try PrivateMessagingSession(installation: installation, recipient: exact,
                contact: contact, state: state, authorize: admission)
        }
    }

    func privateMessagesInbox(cursor: String? = nil) async throws
        -> (page: PrivateMessagingInboxPage, recoverySupported: Bool, roomsSupported: Bool)? {
        try await withPrivateMessagingInstallation { installation, _, _ -> (PrivateMessagingInboxPage, Bool, Bool)? in
            guard installation.profile.archiveInbox == true else { return nil }
            let page = try await installation.api.privateMessagingInbox(owner: installation.owner.member,
                profile: installation.profile, cursor: cursor)
            let attribution = (try? await installation.state.historicalAttribution(for: page.encryptedDirect)) ?? [:]
            let rows = page.encryptedDirect.map { row in
                guard let name = attribution[row.id], row.peer.displayName == nil else { return row }
                return PrivateMessagingInboxRow(conversationID: row.id, peer: .init(jid: row.peer.jid,
                    identity: row.peer.identity, displayName: name), visibleThrough: row.visibleThrough)
            }
            return (.init(owner: page.owner, items: page.items, encryptedDirect: rows, nextCursor: page.nextCursor),
                    installation.profile.supportsReadableHistoryRecovery, installation.profile.supportsEncryptedRooms)
        } ?? nil
    }

    func preparePrivateMessaging(_ row: PrivateMessagingInboxRow) async throws -> PrivateMessagingSession? {
        try await withPrivateMessagingInstallation { installation, support, scope in
            guard installation.profile.archiveInbox == true,
                  row.isValid(owner: installation.owner.member, profile: installation.profile)
            else { throw PrivateMessagingSession.Failure.unavailable }
            let recipient = PrivateMessagingRecipient(jid: row.peer.jid, identity: row.peer.identity,
                displayName: row.peer.displayName ?? "")
            let state = try PrivateMessagingState(owner: installation.owner, recipient: recipient, scope: scope, support: support)
            return try PrivateMessagingSession(installation: installation, recipient: recipient,
                contact: nil, state: state, authorize: installation.authorize)
        }
    }


    func privateMessagesRooms(cursor: String? = nil) async throws -> PrivateMessagingRoomsPage? {
        try await withPrivateMessagingInstallation { installation, _, _ in
            guard installation.profile.supportsEncryptedRooms else { return nil }
            return try await installation.api.privateMessagingRooms(owner: installation.owner.member,
                profile: installation.profile, cursor: cursor)
        } ?? nil
    }

    func supportsPrivateMessagingRooms() async throws -> Bool {
        try await withPrivateMessagingInstallation { installation, _, _ in
            installation.profile.supportsEncryptedRooms
        } == true
    }

    func preparePrivateMessagingRoom(_ target: PrivateMessagingRoomLocator) async throws -> PrivateMessagingRoomSession? {
        try await withPrivateMessagingInstallation { installation, _, _ in
            guard installation.profile.supportsEncryptedRooms else { return nil }
            let session = PrivateMessagingRoomSession(installation: installation, id: target)
            _ = try await session.metadata()
            return session
        } ?? nil
    }

    func createPrivateMessagingRoom(_ people: [(contact: PersonalContactTarget, member: MemberIdentity)],
                                    title: String) async throws -> PrivateMessagingRoom {
        guard (2..<PrivateMessagingRoom.maximumMembers).contains(people.count),
              Set(people.map(\.member)).count == people.count
        else { throw PrivateMessagingRoomSession.Failure.roomUnavailable }
        let created = try await withPrivateMessagingInstallation { installation, _, _ in
            guard installation.profile.supportsEncryptedRooms else {
                throw PrivateMessagingRoomSession.Failure.roomUnavailable
            }
            let owner = installation.owner.member
            for person in people {
                try await installation.authorize()
                let exact = try await installation.api.privateMessagingRecipient(person.contact)
                guard exact.identity == person.member, exact.identity.accountID != owner.accountID,
                      exact.jid != installation.profile.jid,
                      PrivateMessagingProfile.validJID(exact.jid, domain: installation.profile.host)
                else { throw PrivateMessagingSession.Failure.differentDevice }
            }
            try await installation.authorize()
            return try await installation.createRoom(title: title, members: people.map(\.member))
        }
        guard let created else { throw PrivateMessagingRoomSession.Failure.roomUnavailable }
        return created
    }

    func usePrivateMessagingRoom<Result: Sendable>(
        _ session: PrivateMessagingRoomSession, operation: @escaping @Sendable (PrivateMessagingRoomSession) async throws -> Result
    ) async throws -> Result {
        let fence = presentationPublicationFence()
        return try await withPrivateMessagingAuthorization(admittedUnder: fence, authorize: { [weak self] in
            guard let self, self.isAuthenticated, self.canPublishPresentation(fence) else { throw CancellationError() }
        }) {
            try await operation(session)
        }
    }

    func enrollPrivateMessaging(retryCredentialSetup: Bool = false, replacing: PrivateMessagingWire.OwnDevice? = nil,
                                revoking id: String? = nil) async throws
        -> PrivateMessagingInstallation.Enrollment? {
        let fence = presentationPublicationFence()
        let result = try await withPrivateMessagingInstallation { installation, _, _ in
            try await installation.enroll(retryCredentialSetup: retryCredentialSetup, replacing: replacing, revoking: id)
        }
        if case .some(.ready) = result {
            personalPresentation.privateMessageInbox.scheduleRecoveryBackup(in: self)
            Task {
                await resumePrivateMessagingCredentialRetirement(admittedUnder: fence)
            }
        }
        return result
    }

    private func resumePrivateMessagingCredentialRetirement(admittedUnder fence: PresentationPublicationFence) async {
        guard canPublishPresentation(fence) else { return }
        _ = try? await withPrivateMessagingInstallation { installation, _, _ in
            await installation.refreshDisplacedCredential()
        }
    }

    func privateMessagingRecoveryStep(key: String, restoring: Bool) async throws -> PrivateMessagingRecovery.Progress {
        guard let progress = try await withPrivateMessagingInstallation(operation: { installation, _, _ in
            try await installation.recoveryStep(key: key, restoring: restoring)
        }) else { throw PrivateMessagingRecovery.Failure.unavailable }
        return progress
    }

    func backUpPrivateMessagingStep() async throws -> PrivateMessagingRecovery.Progress {
        guard let progress = try await withPrivateMessagingInstallation(operation: { installation, _, _ in
            try await installation.backupRecoveryStep()
        }) else { throw PrivateMessagingRecovery.Failure.unavailable }
        return progress
    }

    func automaticPrivateMessagingStep(admittedUnder fence: PresentationPublicationFence) async throws
        -> PrivateMessagingRecovery.Progress {
        guard canPublishPresentation(fence) else { throw CancellationError() }
        return try await withPrivateMessagingInstallation { installation, _, _ in
            guard installation.profile.supportsReadableHistoryRecovery else { return .empty }
            return try await installation.automaticRecoveryStep()
        } ?? .empty
    }

    func restorePrivateMessagingStep() async throws -> PrivateMessagingRecovery.Progress {
        guard let progress = try await withPrivateMessagingInstallation(operation: { installation, _, _ in
            try await installation.restoreRecoveryStep()
        }) else { throw PrivateMessagingRecovery.Failure.unavailable }
        return progress
    }

    func restorePrivateMessagingFromKeychain() async throws -> PrivateMessagingRecovery.Progress {
        try await withPrivateMessagingInstallation { installation, _, _ in
            guard installation.profile.supportsReadableHistoryRecovery else { return .empty }
            return try await installation.restoreRecoveryFromKeychain()
        } ?? .empty
    }

    func privateMessagingRecoveryCode() async throws -> String {
        guard let code = try await withPrivateMessagingInstallation(operation: { installation, _, _ in
            try await installation.recoveryCode()
        }) else { throw PrivateMessagingRecovery.Failure.unavailable }
        return code
    }

    func savePrivateMessagingRecoveryKeyToKeychain(_ key: String? = nil) async throws {
        guard try await withPrivateMessagingInstallation(operation: { installation, _, _ -> Void in
            try await installation.saveRecoveryKeyToKeychain(key)
        }) != nil else { throw PrivateMessagingRecovery.Failure.unavailable }
    }

    func privateMessagingRecoverySelection() async throws -> PrivateMessagingRecovery.Head? {
        try await withPrivateMessagingInstallation { installation, _, _ -> PrivateMessagingRecovery.Head? in
            guard installation.profile.supportsReadableHistoryRecovery else { return nil }
            return try await installation.recoverySelection()
        } ?? nil
    }

    func privateMessagingRecoveryStatus() async throws -> PrivateMessagingRecovery.Status? {
        try await withPrivateMessagingInstallation { installation, _, _ -> PrivateMessagingRecovery.Status? in
            guard installation.profile.supportsReadableHistoryRecovery else { return nil }
            return try await installation.recoveryStatus()
        } ?? nil
    }

    func privateMessagingRecoveryOffer() async throws -> PrivateMessagingRecovery.Head? {
        try await withPrivateMessagingInstallation { installation, _, _ -> PrivateMessagingRecovery.Head? in
            guard installation.profile.supportsReadableHistoryRecovery else { return nil }
            return try await installation.recoveryOffer()
        } ?? nil
    }

    func setAutomaticPrivateMessagingRecovery(enablingAt selection: PrivateMessagingRecovery.Head?) async throws {
        guard try await withPrivateMessagingInstallation(operation: { installation, _, _ -> Void in
            try await installation.setAutomaticRecovery(enablingAt: selection)
        }) != nil else { throw PrivateMessagingRecovery.Failure.unavailable }
        let inbox = personalPresentation.privateMessageInbox
        inbox.hideRecoveryOffer()
        if selection != nil { inbox.scheduleRecoveryBackup(in: self) }
        else { inbox.suspendRecoveryBackup() }
    }

    func performPrivateMessagingRecovery(_ request: PrivateMessagingRecovery.Request,
        update: @escaping @MainActor @Sendable (PrivateMessagingRecovery.Head) -> Void) async throws
        -> PrivateMessagingRecovery.Result {
        switch request {
        case .backup:
            return .progress(try await backUpPrivateMessagingStep())
        case let .restore(key):
            if let key { return .progress(try await privateMessagingRecoveryStep(key: key, restoring: true)) }
            return .progress(try await restorePrivateMessagingStep())
        case .revealKey:
            return .key(try await privateMessagingRecoveryCode())
        case .saveWithKeychain:
            try await savePrivateMessagingRecoveryKeyToKeychain()
            return .changed
        case let .enableAutomatic(selection):
            try await setAutomaticPrivateMessagingRecovery(enablingAt: selection)
            return .changed
        case .disableAutomatic:
            try await setAutomaticPrivateMessagingRecovery(enablingAt: nil)
            return .changed
        case let .maintenance(action, selection):
            let result = try await maintainPrivateMessagingRecovery(action, expected: selection) { value in
                await update(value)
            }
            return .selected(result)
        }
    }

    func maintainPrivateMessagingRecovery(_ action: PrivateMessagingRecovery.Maintenance,
        expected: PrivateMessagingRecovery.Head,
        progress: @escaping @Sendable (PrivateMessagingRecovery.Head) async -> Void) async throws -> PrivateMessagingRecovery.Head {
        guard let result = try await withPrivateMessagingInstallation(operation: { installation, _, _ in
            try await installation.maintainRecovery(action, expected: expected, progress: progress)
        }) else { throw PrivateMessagingRecovery.Failure.unavailable }
        return result
    }

    private func withPrivateMessagingInstallation<Result: Sendable>(
        peer: MemberIdentity? = nil,
        operation: @MainActor @Sendable (PrivateMessagingInstallation, URL, AppPrivateKeychainScope) async throws -> Result
    ) async throws -> Result? {
        guard isAuthenticated, !isCommunityContext, !phoneVerificationRequired, !accountPresentationUnavailable,
              let source = currentMemberIdentity, let origin = connection?.baseURL else { throw CancellationError() }
        let fence = presentationPublicationFence(), scope = personalPresentationScope
        let authorize: @MainActor @Sendable () throws -> Void = { [weak self] in
            guard let self, self.isAuthenticated, !self.isCommunityContext, self.canPublishPresentation(fence),
                  scope.matchesAccountRead(self.personalPresentationScope),
                  source == self.currentMemberIdentity, origin == self.connection?.baseURL, !self.phoneVerificationRequired,
                  !self.accountPresentationUnavailable else { throw CancellationError() }
            if let peer, peer.accountID == source.accountID || self.personalPresentationScope.read.blockedMembers.contains(peer) {
                throw CancellationError()
            }
        }
        return try await withPrivateMessagingAuthorization(admittedUnder: fence, authorize: authorize) {
            guard let profile = try await self.api.privateMessagingProfile(), profile.supportsFirstParty else { return nil }
            let owner = PrivateMessagingOwner(origin: origin, member: source, jid: profile.jid)
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let keychain = try AppPrivateKeychainScope.current
            let state = try PrivateMessagingState(owner: owner, scope: keychain, support: support)
            let installation = PrivateMessagingInstallation(api: self.api, owner: owner, profile: profile, state: state,
                                                             authorize: authorize)
            return try await operation(installation, support, keychain)
        }
    }

    func usePrivateMessaging<Result: Sendable>(
        _ session: PrivateMessagingSession, operation: @escaping @Sendable (PrivateMessagingSession) async throws -> Result
    ) async throws -> Result {
        let fence = presentationPublicationFence()
        let result = try await withPrivateMessagingAuthorization(admittedUnder: fence, authorize: { [weak self] in
            guard let self, self.isAuthenticated, self.canPublishPresentation(fence) else { throw CancellationError() }
        }) {
            try await operation(session)
        }
        personalPresentation.privateMessageInbox.scheduleRecoveryBackup(in: self)
        return result
    }

    private func withPrivateMessagingAuthorization<Result: Sendable>(
        admittedUnder fence: PresentationPublicationFence, authorize: @MainActor @Sendable () throws -> Void,
        _ operation: @MainActor @Sendable () async throws -> Result
    ) async throws -> Result {
        do {
            try Task.checkCancellation()
            try authorize()
            let result = try await withAPIAuthorization(admittedUnder: fence, operation: operation)
            try Task.checkCancellation()
            try authorize()
            return result
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }

    func createChat(
        id: String,
        createdAt: Date,
        participantIDs: [String],
        title: String?
    ) async -> Chat? {
        guard requireAuthentication(), let member, let author = currentMemberIdentity else { return nil }
        let fence = presentationPublicationFence()
        let participants = Array(Set(participantIDs + [member.id])).sorted()
        guard (1 ... 32).contains(participants.count) else { return nil }
        let normalizedTitle = participants.count != 2
            ? title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            : nil
        guard (normalizedTitle?.utf8.count ?? 0) <= 256 else {
            notice = AppNotice(
                style: .error,
                title: localized("Group name is too long"),
                message: localized("Use a shorter group name and try again."),
                retryable: false
            )
            return nil
        }
        let proposedMutation = PendingMutation(
            id: id,
            accountScopeKey: accountScopeKey,
            author: author,
            createdAt: createdAt,
            payload: .chatCreation(PendingChatCreation(
                participantIDs: participants,
                title: normalizedTitle
            ))
        )
        var admittedMutation: PendingMutation?
        do {
            let mutation = try await outbox.appendOrReuseChatCreation(
                proposedMutation
            )
            admittedMutation = mutation
            guard case let .chatCreation(pendingChat) = mutation.payload else {
                throw BasstokTransportError.invalidResponse
            }
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                return nil
            }
            if canPublishPresentation(fence) {
                failedMutationIDs.remove(mutation.id)
                pendingMutationIDs.insert(mutation.id)
            }
            let chat = try await withAPIAuthorization(
                admittedUnder: fence
            ) {
                try await api.createChat(
                    id: mutation.id,
                    participantIDs: pendingChat.participantIDs,
                    title: pendingChat.title
                )
            }
            try await finishPendingMutation(
                mutation, quarantineConnection: fence.connection
            )
            guard canPublishPresentation(fence) else { return nil }
            replaceChat(chat)
            return chat
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return nil }
            if let admittedMutation,
               let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure,
               isCurrentAuthorizationContext(fence) {
                // The request key is not a Chat identity. Treat a denied
                // create as an action denial, not Chat revocation.
                _ = await discardPendingMutations(
                    [admittedMutation], quarantineConnection: fence.connection
                )
                guard canPublishPresentation(fence) else { return nil }
                presentActionDenial(
                    apiError,
                    title: localized("Starting this message wasn’t permitted")
                )
                return nil
            }
            if let admittedMutation,
               shouldDiscard(admittedMutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [admittedMutation], quarantineConnection: fence.connection
                )
                return nil
            }
            guard canPublishPresentation(fence) else { return nil }
            let pendingID = admittedMutation?.id
            if let pendingID { markMutationFailure(id: pendingID, error: error) }
            await handle(
                error,
                title: pendingID != nil
                    ? localized("New message saved on this iPhone")
                    : localized("Couldn’t start the message"),
                admittedUnder: fence
            )
            return nil
        }
    }

    func requestMemberConnection(with memberID: MemberIdentity) async {
        await changeMemberConnection(with: memberID, failureTitle: localized("Couldn’t send the connection request")) {
            try await api.requestMemberConnection(memberID: memberID)
        }
    }

    func acceptMemberConnection(with memberID: MemberIdentity) async {
        await changeMemberConnection(with: memberID, failureTitle: localized("Couldn’t accept the connection")) {
            try await api.acceptMemberConnection(memberID: memberID)
        }
    }

    func removeMemberConnection(with memberID: MemberIdentity) async {
        await changeMemberConnection(with: memberID, failureTitle: localized("Couldn’t update the connection")) {
            try await api.removeMemberConnection(memberID: memberID)
            return nil
        }
    }

    private func changeMemberConnection(with peer: MemberIdentity, failureTitle: String,
                                        operation: @MainActor @Sendable () async throws -> MemberConnection?) async {
        guard requireAuthentication(), let owner = currentMemberIdentity, owner != peer,
              memberSafety?.blockedMembers.contains(peer) != true,
              let mutation = personalPresentation.memberConnections.beginMutation(for: peer) else { return }
        let scope = personalPresentationScope
        let fence = scope.read.publication
        defer { personalPresentation.memberConnections.endMutation(mutation, for: peer) }
        do {
            let connection = try await withAPIAuthorization(admittedUnder: fence, operation: operation)
            guard scope.matchesAccountRead(personalPresentationScope) else { return }
            guard connection.map({ $0.involves(owner, peer) }) != false else { throw BasstokTransportError.invalidResponse }
            let read = personalPresentation.memberConnections.beginRead()
            personalPresentation.memberConnections.replacePeer(peer, status: connection.map { .present($0) } ?? .absent, read: read)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard scope.matchesAccountRead(personalPresentationScope) else { return }
            await handle(error, title: failureTitle, admittedUnder: fence)
        }
    }


    func replyTarget(chatID: ChatLocator, target: MessageReplyTarget) async throws -> Message {
        let fence = presentationPublicationFence()
        let scope = personalPresentationScope
        guard target.isValid, isLiveChat(chatID), !isChatUnavailable(chatID) else { throw CancellationError() }
        do {
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.notificationMessage(chatID: chatID, messageID: target.messageID)
            }
            guard !Task.isCancelled, canPublishPresentation(fence), scope == personalPresentationScope, !isChatUnavailable(chatID) else { throw CancellationError() }
            guard value.id == target.messageID, value.canReply else { throw BasstokTransportError.invalidResponse }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            _ = await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence)
            throw error
        }
    }

    enum MessageSendAdmission: Equatable, Sendable { case notAdmitted, admitted }

    @discardableResult
    func sendMessage(
        body: String,
        attachments: [UploadAttachment] = [],
        chatID: ChatLocator,
        location: MessageLocation? = nil,
        replyTo: MessageReplyTarget? = nil,
        forwardFrom: MessageForwardSource? = nil,
        id: String = StableIdentity.uuid(),
        createdAt: Date = Date(),
        stagingScope: AttachmentStagingScope? = nil,
        audioWaveforms: [String: AudioMessageWaveform] = [:],
        prepareAttachments: (@MainActor () async -> [UploadAttachment]?)? = nil,
        onAdmitted: (@MainActor () -> Void)? = nil
    ) async -> MessageSendAdmission {
        var admission = MessageSendAdmission.notAdmitted
        let attachmentScope = stagingScope ?? .chat(chatID)
        guard attachmentScope == .chat(chatID) || attachmentScope == .messageCreation else { return admission }
        guard canComposeOrdinaryMessage(in: chatID) else { return admission }
        let fence = presentationPublicationFence()
        guard !Task.isCancelled, canPublishPresentation(fence) else { return admission }
        guard requireAuthentication(), let author = currentMemberIdentity else { return admission }
        guard !unavailableChatIDs.contains(chatID) else { return admission }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard forwardFrom.map({ $0.isValid && attachments.isEmpty && replyTo == nil }) ?? true else { return admission }
        guard location?.isValid ?? true,
              !trimmed.isEmpty || !attachments.isEmpty || location != nil || forwardFrom != nil else { return admission }
        let initialPayload = PendingMessageMutation(
            body: trimmed,
            chatID: chatID,
            attachments: attachments,
            location: location,
            replyTo: replyTo,
            forwardFrom: forwardFrom
        )
        let initialMutation = PendingMutation(
            id: id,
            accountScopeKey: accountScopeKey,
            author: author,
            createdAt: createdAt,
            payload: .message(initialPayload)
        )
        // Draw the exact submitted intent before typing cleanup, file assembly
        // or durable outbox I/O. This is presentation, never send confirmation.
        // Reuse the existing bounded presentation owner. Older confirmed rows
        // may forget local facts; admitted outbox entries are never evicted.
        while pendingMessageMedia.count >= 64,
              let oldest = pendingMessageMedia.filter({ $0.value.confirmedMessageID != nil && !pendingMutationIDs.contains($0.key) })
                .min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
            pendingMessageMedia[oldest] = nil
        }
        guard pendingMessageMedia.count < 64, !pendingMutationIDs.contains(id) else { return admission }
        pendingMutationIDs.insert(id)
        pendingMessageMedia[id] = (fence, chatID, attachments.map { attachment in
            PendingMessageMedia(attachment: attachment, waveform: audioWaveforms[attachment.id],
                isPrepared: prepareAttachments == nil)
        }, initialMutation.createdAt, nil)
        failedMutationIDs.remove(id)
        messages[chatID, default: []].append(optimisticMessage(for: initialMutation, payload: initialPayload))
        messageSendTarget = .init(submissionID: id, source: .init(chatID: chatID, messageID: id))
        defer {
            if admission == .notAdmitted {
                if pendingMessageMedia[id]?.fence == fence {
                    pendingMessageMedia[id] = nil
                    pendingMutationIDs.remove(id)
                    failedMutationIDs.remove(id)
                }
                if canPublishPresentation(fence) { removeOptimisticMutation(initialMutation) }
            }
        }
        let prepared: [UploadAttachment]
        if let prepareAttachments {
            guard let value = await prepareAttachments(), value.map(\.id) == attachments.map(\.id) else { return admission }
            prepared = value
        } else { prepared = attachments }
        guard !Task.isCancelled, canPublishPresentation(fence), !isChatUnavailable(chatID) else { return admission }
        pendingMessageMedia[id] = (fence, chatID, prepared.map { attachment in
            PendingMessageMedia(attachment: attachment, waveform: audioWaveforms[attachment.id])
        }, initialMutation.createdAt, nil)
        let typingPost = cancelOutgoingTyping(chatID: chatID)
        await typingPost?.value
        guard !Task.isCancelled, canPublishPresentation(fence), !isChatUnavailable(chatID) else { return admission }
        let attachments = prepared
        let payload = PendingMessageMutation(body: trimmed, chatID: chatID, attachments: attachments,
            location: location, replyTo: replyTo, forwardFrom: forwardFrom)
        let mutation = PendingMutation(id: id, accountScopeKey: initialMutation.accountScopeKey,
            author: author, createdAt: createdAt, payload: .message(payload))
        do {
            try await outbox.append(mutation)
            admission = .admitted
            transferStagedAttachments(attachments, scope: attachmentScope)
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                return admission
            }
            if canPublishPresentation(fence) {
                failedMutationIDs.remove(id)
                pendingMutationIDs.insert(id)
            }
            // The existing outbox owns the frozen payload and its files now.
            // A creation workspace may hand off before remote delivery completes.
            onAdmitted?()
            let committed = try await withAPIAuthorization(
                admittedUnder: fence
            ) {
                var assetIDs: [String] = []
                assetIDs.reserveCapacity(attachments.count)
                for attachment in attachments {
                    let asset = try await uploadAttachment(
                        attachment, content: nil, chatID: chatID,
                        attachToParent: false, compoundContent: false
                    )
                    assetIDs.append(asset.id)
                    recordMessageAssetUpload(messageID: id, attachmentID: attachment.id, assetID: asset.id, admittedUnder: fence)
                }
                return try await api.sendMessage(
                    id: id,
                    body: trimmed,
                    assetIDs: assetIDs,
                    chatID: chatID,
                    location: location,
                    replyTo: replyTo,
                    forwardFrom: forwardFrom
                )
            }
            confirmMessageMedia(committed, chatID: chatID, pendingID: mutation.id, admittedUnder: fence)
            try await finishPendingMutation(
                mutation, quarantineConnection: fence.connection
            )
            guard canPublishPresentation(fence) else { return admission }
            replaceMessage(committed, chatID: chatID, replacingPendingID: mutation.id)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return admission }
            let resourceClosed = await purgeChatAfterDeniedMutationIfReadClosed(
                error, chatID: chatID, fence: fence
            )
            if !resourceClosed,
               let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure,
               isCurrentAuthorizationContext(fence) {
                _ = await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                removeOptimisticMutation(mutation)
                guard canPublishPresentation(fence) else { return admission }
                presentActionDenial(apiError, title: localized("Sending wasn’t permitted"))
                return admission
            }
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                return admission
            }
            guard canPublishPresentation(fence) else { return admission }
            markMutationFailure(id: id, error: error)
            await handle(
                error,
                title: pendingMutationIDs.contains(id)
                    ? localized("Message saved on this iPhone")
                    : localized("Attachment couldn’t upload"),
                admittedUnder: fence
            )
        }
        return admission
    }

    func addSharedChatAsset(_ attachment: UploadAttachment, chatID: ChatLocator) async -> Bool {
        guard requireAuthentication(), !unavailableChatIDs.contains(chatID) else {
            await discardStagedAttachment(attachment, scope: .chat(chatID))
            return false
        }
        let fence = presentationPublicationFence()
        do {
            _ = try await withAPIAuthorization(
                admittedUnder: fence
            ) {
                let stored = try await uploadAttachment(
                    attachment, content: nil, chatID: chatID,
                    attachToParent: false, compoundContent: false
                )
                let shared = try await api.publishChatAsset(
                    sourceID: stored.id, chatID: chatID, publicationID: attachment.id)
                guard shared.id != stored.id, !shared.id.isEmpty,
                      shared.name == stored.name, shared.mediaType == stored.mediaType,
                      shared.size == stored.size, shared.sha256 == stored.sha256 else {
                    throw BasstokTransportError.invalidResponse
                }
                return shared
            }
            await discardStagedAttachment(attachment, scope: .chat(chatID))
            guard canPublishPresentation(fence) else { return false }
            return true
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return false }
            let resourceClosed = await purgeChatAfterDeniedMutationIfReadClosed(
                error, chatID: chatID, fence: fence
            )
            if !resourceClosed,
               let apiError = error as? BasstokAPIError,
               apiError.isDefinitivePresentationClosure,
               isCurrentAuthorizationContext(fence) {
                // A mutation-level denial does not close a still-readable Chat,
                // but the rejected attachment must not remain staged for an
                // implicit retry that the Member did not request.
                await discardStagedAttachment(
                    attachment,
                    scope: .chat(chatID),
                    quarantineConnection: fence.connection
                )
                guard canPublishPresentation(fence) else { return false }
                presentActionDenial(apiError, title: localized("Sharing wasn’t permitted"))
                return false
            }
            guard canPublishPresentation(fence) else {
                await discardStagedAttachment(
                    attachment,
                    scope: .chat(chatID),
                    quarantineConnection: fence.connection
                )
                return false
            }
            await handle(error, title: localized("Couldn’t share the file"), admittedUnder: fence)
            return false
        }
    }

    func sharedChatAssets(chatID: ChatLocator, cursor: String? = nil) async throws -> ChatAssetPage {
        guard isAuthenticated, !isChatUnavailable(chatID) else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let page = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.chatAssets(chatID: chatID, cursor: cursor)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            return page
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            _ = await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence)
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            throw error
        }
    }

    func removeSharedChatAsset(id: String, chatID: ChatLocator) async -> Bool {
        guard isAuthenticated, !unavailableChatIDs.contains(chatID) else { return false }
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(
                admittedUnder: fence
            ) {
                try await api.removeChatAsset(id: id, chatID: chatID)
            }
            guard canPublishPresentation(fence) else { return false }
            invalidateAsset(.init(ownerAccountID: chatID.ownerAccountID, assetID: id))
            return true
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return false }
            _ = await purgeChatAfterDeniedMutationIfReadClosed(
                error, chatID: chatID, fence: fence
            )
            guard canPublishPresentation(fence) else { return false }
            await handle(
                error, title: localized("Couldn’t remove the shared file"), admittedUnder: fence
            )
            return false
        }
    }

    func search(_ text: String, more: Bool = false) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let read = storySearch.begin(query, more: more) else { return }
        let fence = presentationPublicationFence()
        defer { storySearch.finish(read) }
        do {
            let page = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.search(query, offset: read.offset ?? 0)
            }
            guard !Task.isCancelled, canPublishPresentation(fence) else { return }
            storySearch.accept(page, for: read)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard !Task.isCancelled, storySearch.isCurrent(read) else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true,
               isCurrentAuthorizationContext(fence) { await purgeAccountPresentation() }
            guard canPublishPresentation(fence), !accountPresentationUnavailable else { return }
            storySearch.fail(read)
            await handle(error, title: localized(more ? "Couldn’t load more results" : "Search didn’t finish"),
                admittedUnder: fence)
        }
    }

    func openNotification(_ notification: BasstokNotification) async {
        guard notification.kind != .email else { return }
        if notification.kind == .linkedWebsite {
            guard LinkedWebsiteAvailability.enabled, let target = notification.website, target.isValid else { return }
            let scope = personalPresentationScope
            let fence = presentationPublicationFence()
            do {
                try await withAPIAuthorization(admittedUnder: fence) {
                    let current = try await api.notification(id: notification.id)
                    guard current.website == target, case .website = try current.destination(expectedID: notification.id) else { throw CancellationError() }
                    let links = try await api.linkedWebsites()
                    guard let link = links.first(where: { $0.id == target.link_id && $0.generation == target.generation }),
                          link.hasSavedWebsiteSession, websiteReaderAddress(target.url, baseURL: link.base_url) == target.url,
                          scope == self.personalPresentationScope, !Task.isCancelled else { throw CancellationError() }
                    if !current.read { try await api.markNotificationRead(id: notification.id) }
                }
                guard scope == personalPresentationScope, canPublishPresentation(fence), !Task.isCancelled else { return }
                requestedWebsiteDestination = .init(target: target, authorizationID: sessionAuthorizationContextID)
                _ = await refreshNotifications()
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, scope == personalPresentationScope else { return }
                await handle(error, title: localized("This update is unavailable"), admittedUnder: fence)
            }
            return
        }
        if let target = notification.phoneTarget {
            let scope = personalPresentationScope
            let fence = presentationPublicationFence()
            guard let owner = currentMemberIdentity, target.isValid else { return }
            do {
                try await withPhoneAuthorization { api in
                    switch target {
                    case let .text(id): _ = try await api.externalSMSText(id: id, owner: owner)
                    case let .fax(id): _ = try await api.privatePhoneFax(id: id, owner: owner)
                    }
                    guard scope == self.personalPresentationScope, !Task.isCancelled else { throw CancellationError() }
                    if !notification.read { try await api.markNotificationRead(id: notification.id) }
                }
                guard scope == personalPresentationScope, !Task.isCancelled else { return }
                requestedPhoneDestination = target
                _ = await refreshNotifications()
            } catch {
                guard !(error is CancellationError), !Task.isCancelled, scope == personalPresentationScope else { return }
                await handle(error, title: localized("This update is unavailable"), admittedUnder: fence)
            }
            return
        }
        let fence = presentationPublicationFence()
        activity.markRead(notification.id)
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.markNotificationRead(id: notification.id)
            }
            guard canPublishPresentation(fence) else { return }
            scheduleNotificationUnreadRefresh()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await refreshNotifications()
        }
    }

    private func readActivity(more: Bool, admittedUnder fence: PresentationPublicationFence) async throws -> Bool {
        let accepted = try await activity.read(more: more) { offset in
            let page = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.notifications(offset: offset, limit: 50)
            }
            guard !Task.isCancelled, canPublishPresentation(fence) else { throw CancellationError() }
            return page
        }
        if accepted, !more { scheduleNotificationUnreadRefresh() }
        return accepted
    }

    @discardableResult
    func refreshNotifications(more: Bool = false) async -> Bool {
        guard isAuthenticated else { return false }
        let fence = presentationPublicationFence()
        do {
            return try await readActivity(more: more, admittedUnder: fence)
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return false }
            guard !Task.isCancelled, !(error is CancellationError), canPublishPresentation(fence) else { return false }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                await purgeAccountPresentation()
                return false
            }
            await handle(error, title: localized("Activity couldn’t refresh"), admittedUnder: fence)
            return false
        }
    }

    func markActivityNotificationRead(_ notification: BasstokNotification) async {
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.markNotificationRead(id: notification.id)
            }
            guard canPublishPresentation(fence) else { return }
            _ = await refreshNotifications()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await handle(error, title: localized("Couldn’t mark activity as read"), admittedUnder: fence)
        }
    }

    func dismissActivityNotification(_ notification: BasstokNotification) async {
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.dismissNotification(id: notification.id)
            }
            guard canPublishPresentation(fence) else { return }
            activity.remove { $0.id == notification.id }
            _ = await refreshNotifications()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await handle(error, title: localized("Couldn’t delete activity"), admittedUnder: fence)
        }
    }

    private func scheduleNotificationUnreadRefresh() {
        notificationUnreadRefreshTask?.cancel()
        notificationUnreadRefreshTask = Task {
            do { try await Task.sleep(for: .milliseconds(200)) }
            catch { return }
            await refreshNotificationUnreadCounts()
        }
    }

    func refreshNotificationUnreadCounts() async {
        guard isAuthenticated, !phoneVerificationRequired else { return }
        let fence = presentationPublicationFence()
        do {
            let counts = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.notificationUnreadCounts()
            }
            guard !Task.isCancelled, canPublishPresentation(fence) else { return }
            notificationUnreadCounts = counts
            if !isCommunityContext {
                try? await UNUserNotificationCenter.current().setBadgeCount(counts.communicationCount)
            }
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
        }
    }

    func cancelActivityPushNavigation() {
        // A deliberate successor navigation also retires a pending first-entry route.
        pendingInitialWelcome = nil
        pushTapID = UUID()
        pushLookupTask?.cancel()
        pushLookupTask = nil
        requestedPushNavigation = nil
        requestedEmailDestination = nil
        requestedPhoneDestination = nil
        requestedWebsiteDestination = nil
        if let activityConnectionAttemptID, activityConnectionAttemptID == connectionAttemptID {
            connectionAttemptID = nil
            phase = connection == nil ? .entry : .ready
        }
        activityConnectionAttemptID = nil
    }

    private func activityToken(_ account: PushAccount) async throws -> String {
        guard activityAccounts.accounts.contains(account),
              let token = try await vault.token(for: account.connection), account.matches(token: token),
              activityAccounts.accounts.contains(account), !Task.isCancelled else { throw CancellationError() }
        return token
    }

    private func forgetExpiredActivityAccount(_ account: PushAccount, token: String, error: Error) async {
        guard (error as? BasstokAPIError)?.isSessionExpired == true else { return }
        let fence = presentationPublicationFence()
        let current = connection?.baseURL == account.origin && connection?.accountID == account.accountID && sessionToken == token
        callRuntime.revoke(connection: account.connection, token: token)
        await removeNativeCallPushRegistration(connection: account.connection, token: token)
        _ = try? await vault.removeToken(ifMatching: token, for: account.connection)
        try? activityAccounts.remove(account)
        registeredPush[account.registrationID] = nil
        await phoneRuntime.refreshRegistration()
        if current { _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence) }
    }

    private func resolveActivityPush(_ push: ActivityPush, opensEmail: Bool = true) async throws -> ActivityPushResolution {
        let sourceScope = personalPresentationScope
        let candidates = activityAccounts.accounts.filter {
            $0.accountID == push.accountID && $0.memberID == push.memberID
        }
        guard candidates.count == 1, let account = candidates.first else { throw CancellationError() }
        let token = try await activityToken(account)
        let client = try await api.savedAccountSession(connection: account.connection, token: token)
        do {
            try await client.validateSavedAccount(memberID: account.memberID)
            guard try await activityToken(account) == token else { throw CancellationError() }
            let notification = try await client.notification(id: push.notificationID)
            guard try await activityToken(account) == token else { throw CancellationError() }
            let destination: PushNavigation.Destination
            switch try notification.destination(expectedID: push.notificationID) {
            case let .content(target):
                guard push.ownerAccountID == nil else { throw BasstokTransportError.invalidResponse }
                destination = .content(target)
            case let .chat(target):
                guard push.ownerAccountID == nil || push.ownerAccountID == target.chatID.ownerAccountID else { throw BasstokTransportError.invalidResponse }
                guard let messageID = target.messageID else { throw BasstokTransportError.invalidResponse }
                let message = try await client.notificationMessage(chatID: target.chatID, messageID: messageID)
                guard message.id == messageID else { throw BasstokTransportError.invalidResponse }
                guard try await activityToken(account) == token else { throw CancellationError() }
                destination = .chat(target)
            case let .email(target):
                guard push.ownerAccountID == nil, target.mailbox.accountID == account.accountID,
                      target.mailbox.mailboxID == account.memberID else { throw BasstokTransportError.invalidResponse }
                if opensEmail {
                    func currentScope() -> Bool {
                        sourceScope == personalPresentationScope && connection?.baseURL == account.origin &&
                            connection?.accountID == account.accountID && member?.id == account.memberID &&
                            isAuthenticated && sessionToken == token && !Task.isCancelled
                    }
                    guard currentScope() else { throw CancellationError() }
                    let mailbox = try await client.mailbox(owner: .init(accountID: account.accountID, memberID: account.memberID))
                    let currentToken = try await activityToken(account)
                    guard mailbox.locator == target.mailbox, currentToken == token, currentScope() else { throw CancellationError() }
                    _ = try await client.mailboxEmail(target, mailbox: mailbox)
                    let finalToken = try await activityToken(account)
                    guard finalToken == token, currentScope() else { throw CancellationError() }
                }
                destination = .email(target)
            case let .phone(target):
                func currentScope() -> Bool {
                    sourceScope == personalPresentationScope && connection?.baseURL == account.origin &&
                        connection?.accountID == account.accountID && member?.id == account.memberID &&
                        isAuthenticated && sessionToken == token && !Task.isCancelled
                }
                guard push.ownerAccountID == nil else { throw BasstokTransportError.invalidResponse }
                if opensEmail {
                    guard currentScope() else { throw CancellationError() }
                    let owner = MemberIdentity(accountID: account.accountID, memberID: account.memberID)
                    switch target {
                    case let .text(id): _ = try await client.externalSMSText(id: id, owner: owner)
                    case let .fax(id): _ = try await client.privatePhoneFax(id: id, owner: owner)
                    }
                    let currentToken = try await activityToken(account)
                    guard currentToken == token, currentScope() else { throw CancellationError() }
                }
                destination = .phone(target)
            case let .website(target):
                guard push.ownerAccountID == nil else { throw BasstokTransportError.invalidResponse }
                let links = try await client.linkedWebsites()
                guard let link = links.first(where: { $0.id == target.link_id && $0.generation == target.generation }),
                      link.hasSavedWebsiteSession, websiteReaderAddress(target.url, baseURL: link.base_url) == target.url,
                      try await activityToken(account) == token else { throw CancellationError() }
                destination = .website(target)
            }
            return .init(account: account, notification: notification, destination: destination)
        } catch {
            await forgetExpiredActivityAccount(account, token: token, error: error)
            if (error as? BasstokAPIError)?.isSessionExpired == true { throw CancellationError() }
            throw error
        }
    }

    @discardableResult
    func receiveActivityPush(_ push: ActivityPush, tapped: Bool, context: UUID) async -> Bool {
        guard context == sessionAuthorizationContextID, !sessionCleanupInProgress else { return false }
        if !tapped {
            let key = [push.accountID, push.memberID, push.notificationID].joined(separator: ":")
            guard activityPushReads.count < 4, activityPushReads.insert(key).inserted else { return false }
            defer { activityPushReads.remove(key) }
            guard let resolved = try? await resolveActivityPush(push, opensEmail: false), !resolved.notification.read else { return false }
            if context == sessionAuthorizationContextID,
               push.matches(accountID: connection?.accountID, memberID: member?.id) {
                _ = await refreshNotifications()
            }
            return (try? await activityToken(resolved.account)) != nil
        }
        cancelActivityPushNavigation()
        let requestID = UUID()
        pushTapID = requestID
        let fence = presentationPublicationFence()
        let lookup = Task { try await resolveActivityPush(push) }
        pushLookupTask = lookup
        defer { if pushTapID == requestID { pushLookupTask = nil } }
        do {
            let resolved = try await withTaskCancellationHandler { try await lookup.value } onCancel: { lookup.cancel() }
            guard pushTapID == requestID,
                  canPublishPresentation(fence), !Task.isCancelled else { return false }
            pushLookupTask = nil
            let account = resolved.account
            func matches() -> Bool {
                connection?.baseURL == account.origin && connection?.accountID == account.accountID &&
                    member?.id == account.memberID && sessionToken.map(account.matches(token:)) == true
            }
            if case .email = resolved.destination, !matches() { return false }
            if case .phone = resolved.destination, !matches() { return false }
            if !matches() { await connect(to: account.origin.absoluteString, activityRequestID: requestID) }
            guard pushTapID == requestID, matches(), !Task.isCancelled,
                  (try? await activityToken(account)) != nil else { return false }
            guard pushTapID == requestID, matches(), !Task.isCancelled else { return false }
            let notification = resolved.notification
            let destination = resolved.destination
            let destinationFence = presentationPublicationFence()
            if !notification.read, notification.kind != .email {
                do {
                    try await withAPIAuthorization(admittedUnder: destinationFence) {
                        try await api.markNotificationRead(id: notification.id)
                    }
                } catch {
                    if await handleSessionExpirationIfNeeded(error, admittedUnder: destinationFence) { return false }
                    guard pushTapID == requestID, canPublishPresentation(destinationFence), !Task.isCancelled else { return false }
                    await handle(error, title: localized("Activity couldn’t refresh"), admittedUnder: destinationFence)
                    return false
                }
            }
            guard pushTapID == requestID, canPublishPresentation(destinationFence), !Task.isCancelled,
                  (try? await activityToken(account)) != nil else { return false }
            guard pushTapID == requestID, matches(), canPublishPresentation(destinationFence), !Task.isCancelled else { return false }
            requestedPushNavigation = .init(context: sessionAuthorizationContextID, memberID: push.memberID, destination: destination)
            return true
        } catch {
            guard !(error is CancellationError), !Task.isCancelled,
                  pushTapID == requestID, canPublishPresentation(fence) else { return false }
            if let apiError = error as? BasstokAPIError {
                notice = AppNotice(style: .error, title: localized("Activity couldn’t refresh"),
                    message: apiError.message, retryable: apiError.retryable)
            } else {
                await handle(error, title: localized("Activity couldn’t refresh"), admittedUnder: fence)
            }
            return false
        }
    }

    func enablePushNotifications() async {
        guard isAuthenticated else {
            showsAuthentication = true
            return
        }
        guard !requestingPushPermission else { return }
        requestingPushPermission = true
        defer { requestingPushPermission = false }
        let context = sessionAuthorizationContextID
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            guard context == sessionAuthorizationContextID, isAuthenticated else { return }
            pushAuthorizationDenied = !granted
            if granted { UIApplication.shared.registerForRemoteNotifications() }
        } catch {
            if context == sessionAuthorizationContextID { pushAuthorizationDenied = true }
        }
    }

    func registerPushToken(_ data: Data) async {
        guard !data.isEmpty, data.count <= 512 else { return }
        devicePushToken = data.map { String(format: "%02x", $0) }.joined()
        await synchronizePushRegistration()
    }

    private var pushRegistrationID: String? {
        guard let connection, let memberID = member?.id, let sessionToken else { return nil }
        return PushRegistrationIdentity.id(installation: PushRegistrationIdentity.installation(), connection: connection,
            memberID: memberID, sessionToken: sessionToken)
    }

    private func pruneActivityAccounts() async {
        for account in activityAccounts.accounts {
            do {
                let token = try await vault.token(for: account.connection)
                if token.map(account.matches(token:)) != true {
                    try activityAccounts.remove(account)
                    registeredPush[account.registrationID] = nil
                }
            } catch { }
        }
        let retained = Set(activityAccounts.accounts.map(\.registrationID))
        registeredPush = registeredPush.filter { retained.contains($0.key) }
    }

    private func rememberActivityAccount() async throws {
        guard let connection, let memberID = member?.id, let token = sessionToken else { return }
        let fence = presentationPublicationFence()
        await pruneActivityAccounts()
        guard try await vault.token(for: connection) == token,
              canPublishPresentation(fence), sessionToken == token else { throw CancellationError() }
        let installation = PushRegistrationIdentity.installation()
        try activityAccounts.remember(.init(origin: connection.baseURL, accountID: connection.accountID,
            memberID: memberID, registrationID: PushRegistrationIdentity.id(installation: installation,
                connection: connection, memberID: memberID, sessionToken: token), installation: installation))
        let retained = Set(activityAccounts.accounts.map(\.registrationID))
        registeredPush = registeredPush.filter { retained.contains($0.key) }
    }

    func refreshPushRegistration(requestPermission: Bool = false) async {
        guard !pushRegistrationSuspended else { return }
        if isAuthenticated {
            try? await rememberActivityAccount()
            await refreshPhonePushRegistration()
        }
        let context = sessionAuthorizationContextID
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        guard context == sessionAuthorizationContextID, !pushRegistrationSuspended else { return }
        var mayRequestPermission = requestPermission
        if mayRequestPermission, initialAccess == .ready,
           shouldRequestActivityPushPermission(status: settings.authorizationStatus,
               authenticated: isAuthenticated, phoneRequired: phoneVerificationRequired,
               termsAccepted: memberSafety.map { $0.acceptedTermsVersion == $0.requiredTermsVersion } == true) {
            await enablePushNotifications()
            return
        }
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            pushAuthorizationDenied = false
            UIApplication.shared.registerForRemoteNotifications()
            await synchronizePushRegistration()
        case .denied:
            pushAuthorizationDenied = true
            await synchronizePushRegistration()
        default: break
        }
    }

    private func synchronizePushRegistration() async {
        guard !pushRegistrationSuspended else { return }
        if let task = pushRegistrationTask {
            await task.value
            guard !Task.isCancelled, !pushRegistrationSuspended else { return }
        }
        try? await rememberActivityAccount()
        await pruneActivityAccounts()
        guard !pushRegistrationSuspended, !Task.isCancelled else { return }
        let token = pushAuthorizationDenied ? nil : devicePushToken
        let badgeOrigin = pushBadgeOrigin
        guard token != nil || pushAuthorizationDenied else { return }
        let accounts = activityAccounts.accounts.filter { account in
            guard let token else { return true }
            return registeredPush[account.registrationID] != RegisteredActivityPush(
                token: token, updatesBadge: account.origin.absoluteString == badgeOrigin)
        }
        guard !accounts.isEmpty else { return }
        if let task = pushRegistrationTask {
            await task.value
            guard !Task.isCancelled, !pushRegistrationSuspended else { return }
            await synchronizePushRegistration()
            return
        }
        let task = Task {
            defer { pushRegistrationTask = nil }
            for offset in stride(from: 0, to: accounts.count, by: 4) {
                guard !Task.isCancelled else { return }
                await withTaskGroup(of: Void.self) { group in
                    for account in accounts[offset..<min(offset + 4, accounts.count)] {
                        group.addTask {
                            await self.synchronizeActivityAccount(account, token: token,
                                updatesBadge: account.origin.absoluteString == badgeOrigin)
                        }
                    }
                }
            }
        }
        pushRegistrationTask = task
        await task.value
        if !Task.isCancelled, !pushRegistrationSuspended,
           (pushAuthorizationDenied ? nil : devicePushToken) != token || pushBadgeOrigin != badgeOrigin {
            await synchronizePushRegistration()
        }
    }

    private func synchronizeActivityAccount(_ account: PushAccount, token: String?, updatesBadge: Bool) async {
        guard let session = try? await activityToken(account) else { return }
        do {
            let client = try await api.savedAccountSession(connection: account.connection, token: session)
            try await client.validateSavedAccount(memberID: account.memberID)
            guard try await activityToken(account) == session else { return }
            if let token {
                guard devicePushToken == token, !pushAuthorizationDenied else { return }
                try await client.registerPush(id: account.registrationID, token: token, updatesBadge: updatesBadge)
                guard !Task.isCancelled else { return }
                if (try? await activityToken(account)) == session, devicePushToken == token, !pushAuthorizationDenied {
                    registeredPush[account.registrationID] = RegisteredActivityPush(token: token, updatesBadge: updatesBadge)
                } else { try? await client.deletePushRegistration(id: account.registrationID) }
            } else {
                try await client.deletePushRegistration(id: account.registrationID)
                registeredPush[account.registrationID] = nil
            }
        } catch { await forgetExpiredActivityAccount(account, token: session, error: error) }
    }

    private func deleteCurrentPushRegistration() async {
        let fence = presentationPublicationFence()
        callRuntime.revoke(connection: connection, token: sessionToken)
        await removeNativeCallPushRegistration(connection: connection, token: sessionToken)
        guard isCurrentAuthorizationContext(fence) else { return }
        await phoneRuntime.removeSelectedRegistration()
        guard isCurrentAuthorizationContext(fence) else { return }
        guard let id = pushRegistrationID else { return }
        let task = pushRegistrationTask
        task?.cancel()
        await task?.value
        guard isCurrentAuthorizationContext(fence) else { return }
        registeredPush[id] = nil
        if let account = activityAccounts.accounts.first(where: { $0.registrationID == id }) {
            try? activityAccounts.remove(account)
        }
        do {
            try await withAPIAuthorization(admittedUnder: fence) { try await api.deletePushRegistration(id: id) }
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
        }
    }

    func observeContent(_ destination: StoryDestination) async {
        guard destination.readContext.isMembership else { return }
        let resource = destination.contentResource
        await observe(.content(resource)) { [weak self] signal in
            guard let self else { return false }
            return await self.handleContentSignal(signal, destination: destination)
        }
    }

    func handleContentSignal(
        _ signal: ForegroundSignal,
        destination: StoryDestination
    ) async -> Bool {
        let resource = destination.contentResource
        if signal.type == "authentication-expired" {
            await reconcileSession()
            return false
        }
        if signal.type == "access-revoked" || signal.type == "resource-unavailable" {
            await purgeContentPresentation(resource)
            notice = AppNotice(
                style: .accessRevoked,
                title: localized("Content unavailable"),
                message: localized("This Content was removed or your access changed."),
                retryable: false
            )
            return false
        }
        if signal.type == "reaction", let commentID = signal.commentID {
            if contentDetails[resource]?.data?.comments.contains(where: { $0.id == commentID }) == true {
                await loadCommentReactions(StoryDestination(contentID: resource.contentID, commentID: commentID))
            }
            return true
        }
        if signal.type == "ready" || signal.type == "content" || signal.type == "comment" ||
            signal.type == "reaction" || signal.type == "subscription" ||
            signal.type == "reset" {
            await loadContent(destination)
        }
        return true
    }

    func observeChat(_ chatID: ChatLocator, messageID: String? = nil) async {
        guard isLiveChat(chatID) else { return }
        defer { endChatObservation(chatID) }
        await observe(.chat(chatID)) { [weak self] signal in
            guard let self else { return false }
            return await self.handleChatSignal(signal, chatID: chatID, messageID: messageID)
        }
    }

    func handleChatSignal(_ signal: ForegroundSignal, chatID: ChatLocator, messageID: String? = nil) async -> Bool {
        guard signal.chatID == nil || signal.chatID == chatID else { return true }
        if ["message", "chat", "reset"].contains(signal.type) {
            invalidateMessageAssets(in: chatID, messageID: signal.type == "message" ? signal.messageID : nil)
        }

        if signal.type == "reaction" {
            guard signal.chatID == chatID, let target = signal.messageID else { return true }
            await refreshMessageReaction(chatID: chatID, messageID: target)
            return isAuthenticated && !isChatUnavailable(chatID)
        }
        if signal.type == "typing" {
            showTypingIndicator(chatID: chatID)
            return true
        }
        if signal.type == "ready" || signal.type == "message" || signal.type == "reset" {
            clearTypingIndicator(chatID: chatID)
        }
        if signal.type == "authentication-expired" {
            clearTypingIndicator(chatID: chatID)
            await reconcileSession()
            return false
        }
        if signal.type == "access-revoked" || signal.type == "resource-unavailable" {
            await purgeChatPresentation(chatID)
            notice = AppNotice(
                style: .accessRevoked,
                title: localized("Chat unavailable"),
                message: localized("This chat was removed or your access changed."),
                retryable: false
            )
            return false
        }
        if signal.type == "ready" || signal.type == "chat" ||
            signal.type == "message" || signal.type == "reset" {
            await loadMessages(chatID: chatID, messageID: messageID, refreshChat: signal.type != "message")
        }
        return true
    }

    private func showTypingIndicator(chatID: ChatLocator) {
        typingIndicatorTask?.cancel()
        typingChatID = chatID
        let lifetime = typingIndicatorLifetime
        typingIndicatorTask = Task { [weak self] in
            do {
                try await Task.sleep(for: lifetime)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.clearTypingIndicator(chatID: chatID)
        }
    }

    private func clearTypingIndicator(chatID: ChatLocator) {
        guard typingChatID == chatID else { return }
        typingIndicatorTask?.cancel()
        typingIndicatorTask = nil
        typingChatID = nil
    }

    func endChatObservation(_ chatID: ChatLocator) {
        clearTypingIndicator(chatID: chatID)
        _ = cancelOutgoingTyping(chatID: chatID)
    }

    private func cancelOutgoingTyping(chatID: ChatLocator) -> Task<Void, Never>? {
        typingPostThrottle.reset(chatID: chatID)
        guard typingPostChatID == chatID else { return nil }
        let task = typingPostTask
        task?.cancel()
        return task
    }

    private func clearTypingState() {
        typingIndicatorTask?.cancel()
        typingIndicatorTask = nil
        typingChatID = nil
        typingPostGeneration &+= 1
        typingPostTask?.cancel()
        typingPostTask = nil
        typingPostChatID = nil
        typingPostThrottle = TypingPostThrottle()
    }

    func handleIncomingURL(_ url: URL) async -> AppDeepLink? {
        guard let route = AppURLRoute.parse(url) else { return nil }
        cancelActivityPushNavigation()
        switch route {
        case let .destination(.content(destination)):
            selectedTab = .home
            return .content(destination)
        case let .destination(.chat(destination)):
            guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
                  let owner = currentMemberIdentity else { return nil }
            selectedTab = isCommunityContext ? .communityMessages : .messages
            let fence = presentationPublicationFence()
            let chatID = destination.chatID
            // Confirm access to the Chat before navigation. The reader loads its exact Message window.
            do {
                let chat = try await withAPIAuthorization(admittedUnder: fence) {
                    try await api.notificationChat(id: chatID)
                }
                guard canPublishPresentation(fence), currentMemberIdentity == owner, !Task.isCancelled else { return nil }
                guard chat.id == chatID,
                      chat.form.imported.map({ $0.owner == owner }) ??
                        chat.participants.contains(where: { $0.member == owner }) else {
                    await handle(BasstokTransportError.invalidResponse,
                        title: localized("Couldn’t load messages"), admittedUnder: fence)
                    return nil
                }
                replaceChat(chat)
            } catch {
                guard canPublishPresentation(fence), currentMemberIdentity == owner, !Task.isCancelled else { return nil }
                if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return nil }
                if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    await purgeChatPresentation(chatID)
                    guard isCurrentAuthorizationContext(fence) else { return nil }
                    await handle(error, title: localized("Chat unavailable"), admittedUnder: fence)
                    return nil
                }
                guard canPublishPresentation(fence) else { return nil }
                if shouldPresentReadRefreshFailure(error,
                    hasSavedData: !messages[chatID, default: []].isEmpty, explicitlyRequested: false) {
                    await handle(error, title: localized("Couldn’t load messages"), admittedUnder: fence)
                }
            }
            guard canPublishPresentation(fence), !Task.isCancelled, !isChatUnavailable(chatID) else { return nil }
            return .chat(destination)
        case .destination(.email):
            return nil
        case .destination(.phone):
            return nil
        case .destination(.website):
            return nil
        }
    }


    private func reconcileSession(quietlyForKnownChannel: Bool = false) async {
        guard let connection else { return }
        defer { finishInitialPhoneEntryIfReady() }
        var fence = presentationPublicationFence()
        let myCardScope = personalPresentationScope, myCardRevision = personalPresentation.myCardRevision
        guard sessionToken != nil else {
            if member != nil {
                clearPresentedAccount()
                retainOnlyTenantContext()
                persistAccountSelection()
            }
            return
        }
        do {
            var principal = try await api.validateSession()
            guard canPublishPresentation(fence) else { return }
            // A saved selection scopes unsent work. Validate the principal once, before
            // either admission or a fresh read can expose that work to a different member.
            if let previousID = member?.id ?? quarantinedSnapshotMemberID, previousID != principal.memberID {
                clearPresentedAccount()
                retainOnlyTenantContext()
                fence = presentationPublicationFence()
                do { try await discardSnapshotProven() }
                catch { await quarantineUnsafeRetryState(for: connection); return }
                guard canPublishPresentation(fence) else { return }
                guard await discardAllPendingPresentation() else {
                    await quarantineUnsafeRetryState(for: connection)
                    return
                }
                guard canPublishPresentation(fence) else { return }
                quarantinedSnapshotMemberID = nil
            }
            var phone = try await api.accountPhone(.load)
            guard canPublishPresentation(fence) else { return }
            if !principal.admitted, isCommunityContext, let source = communitySource,
               let targetToken = sessionToken, source.connection.accountID != connection.accountID,
               try await vault.token(for: source.connection) == source.token {
                guard canPublishPresentation(fence), sessionToken == targetToken else { return }
                let sourceAPI = try await api.savedAccountSession(connection: source.connection, token: source.token)
                try Task.checkCancellation()
                guard canPublishPresentation(fence), sessionToken == targetToken else { return }
                try await sourceAPI.reuseCommunityAdmission(sourceAccountID: source.connection.accountID,
                    sourceToken: source.token, targetAccountID: connection.accountID, targetToken: targetToken)
                guard canPublishPresentation(fence) else { return }
                let admitted = try await api.validateSession()
                guard canPublishPresentation(fence), admitted.memberID == principal.memberID else { return }
                principal = admitted
                phone = try await api.accountPhone(.load)
                guard canPublishPresentation(fence) else { return }
            }
            if !principal.admitted || (!isCommunityContext && phone.verifiedPhone == nil) {
                clearPresentedAccount()
                retainOnlyTenantContext()
                phoneVerificationRequired = true
                return
            }
            let loadedMember = try await api.member(id: principal.memberID)
            guard loadedMember.id == principal.memberID else { throw BasstokTransportError.invalidResponse }
            let loadedMemberSafety = try await api.memberSafety()
            guard canPublishPresentation(fence) else { return }
            let retainMyCardMobile = myCardScope == personalPresentationScope && myCardRevision == personalPresentation.myCardRevision
            let selectionChanged = (member?.id ?? quarantinedSnapshotMemberID) != loadedMember.id
            quarantinedSnapshotMemberID = nil
            member = loadedMember
            if selectionChanged { persistAccountSelection() }
            verifiedPhoneNumber = phone.verifiedPhone?.phoneNumber
            phoneRecoveryAvailable = phone.canRecover
            phoneVerificationRequired = false
            memberSafety = loadedMemberSafety
            if retainMyCardMobile { personalPresentation.storeMyCardMobile(phone.verifiedPhone, scope: personalPresentationScope) }
            // Optional capability discovery is not a new membership/admission gate.
            _ = try? await sharedCalling()
            guard canPublishPresentation(fence) else { return }
            let knownLink = accountLinks.contains { $0.origin == connection.baseURL.absoluteString && $0.accountID == connection.accountID }
            rememberAccountLink(destination: knownLink ? nil : (loadedMemberSafety.canUseManagedPhone == true ? .account : .community))
            await reconcileCommunityLinks(admittedUnder: fence)
            try? await rememberActivityAccount()
            guard canPublishPresentation(fence) else { return }
            reconcilePhone(signal: false)
            await phoneRuntime.rememberSelected()
            guard canPublishPresentation(fence) else { return }
            Task { await refreshPhonePushRegistration() }
            startMemberEventObservation()
        } catch let error as BasstokAPIError where error.isSessionExpired {
            await handle(error, title: localized("Sign in"), admittedUnder: fence)
        } catch let error as BasstokAPIError where error.isDefinitivePresentationClosure {
            guard isCurrentAuthorizationContext(fence) else { return }
            await purgeAccountPresentation()
            await handle(error, title: localized("Access changed"), admittedUnder: fence)
        } catch {
            guard canPublishPresentation(fence) else { return }
            // Keep the current Channel interactive through transient foreground
            // revalidation failures while its admitted presentation is current.
            let knownChannel = quietlyForKnownChannel && isCommunityContext && canOpenCommunityPostEditor
            guard shouldPresentReadRefreshFailure(error, hasSavedData: knownChannel) else { return }
            await handle(
                error, title: localized("You’re viewing saved content"), admittedUnder: fence
            )
        }
    }

    var phoneEntryTermsVersion: String? {
        guard isAuthenticated, let safety = memberSafety,
              safety.canUseManagedPhone == true,
              safety.acceptedTermsVersion != safety.requiredTermsVersion,
              !isCommunityContext || !hasPersonalDestination else { return nil }
        return safety.requiredTermsVersion
    }

    private func finishInitialPhoneEntryIfReady() {
        guard initialAccess == .phoneEntry else { return }
        if phoneVerificationRequired || (isAuthenticated && memberSafety != nil && phoneEntryTermsVersion == nil) {
            initialAccess = .ready
        }
    }

    func acceptCurrentTerms(version: String? = nil, confirming: Bool = true) async {
        guard let version = version ?? memberSafety?.requiredTermsVersion else { return }
        await acceptTerms(version: version, confirming: confirming)
    }

    private func acceptTerms(version: String, confirming: Bool) async {
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.acceptTerms(version: version)
            }
            let safety = try await withAPIAuthorization(admittedUnder: fence) { try await api.memberSafety() }
            guard canPublishPresentation(fence) else { return }
            memberSafety = safety
            finishInitialPhoneEntryIfReady()
            if phoneEntryTermsVersion == nil { await resumePendingCustodyChat() }
            if confirming {
                notice = AppNotice(
                    style: .information, title: localized("Terms of Use"),
                    message: localized("Terms accepted."),
                    retryable: false
                )
            }
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await handle(error, title: localized("Couldn’t accept the terms"), admittedUnder: fence)
        }
    }

    func requestAccountDeletion() async {
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.requestAccountDeletion()
            }
            guard canPublishPresentation(fence) else { return }
            await disconnect()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await handle(
                error, title: localized("Couldn’t request deletion"), admittedUnder: fence
            )
        }
    }

    var canReviewSafetyReports: Bool {
        isAuthenticated && !accountPresentationUnavailable &&
            (member?.systemLabels.contains(.moderator) == true || member?.systemLabels.contains(.manager) == true)
    }


    // The opening supplies its original session/Account; a returning sheet
    // cannot submit the target against a subsequently selected Account.
    func openSafetyReports(offset: UInt64, admittedUnder fence: PresentationPublicationFence) async throws -> ResourcePage<SafetyReport> {
        guard canReviewSafetyReports, canPublishPresentation(fence) else { throw CancellationError() }
        do {
            let page = try await withAPIAuthorization(admittedUnder: fence) { try await api.openSafetyReports(offset: offset) }
            guard canReviewSafetyReports, canPublishPresentation(fence) else { throw CancellationError() }
            return page
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
    }

    func submitSafetyReport(_ subject: SafetyReportSubject, reason: SafetyReportReason, details: String?,
                           admittedUnder fence: PresentationPublicationFence) async throws {
        guard isAuthenticated, !accountPresentationUnavailable, canPublishPresentation(fence) else { throw CancellationError() }
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.report(subject, reason: reason, details: details)
            }
            guard !accountPresentationUnavailable, canPublishPresentation(fence) else { throw CancellationError() }
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
    }

    func resolveSafetyReport(_ id: String, resolution: String?, admittedUnder fence: PresentationPublicationFence) async throws {
        guard canReviewSafetyReports, canPublishPresentation(fence) else { throw CancellationError() }
        do {
            try await withAPIAuthorization(admittedUnder: fence) { try await api.resolveSafetyReport(id, resolution: resolution) }
            guard canReviewSafetyReports, canPublishPresentation(fence) else { throw CancellationError() }
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            throw error
        }
    }

    func blockMember(id: MemberIdentity) async {
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.blockMember(id: id, blocked: true)
            }
            let safety = try await api.memberSafety()
            guard canPublishPresentation(fence) else { return }
            memberSafety = safety
            if let localID = localMemberID(id) {
                contentFeeds = contentFeeds.mapValues { items in
                    items.filter { $0.authorship.memberID != localID }
                }
                for (destination, state) in contentDetails.entries where destination.readContext.isMembership {
                    guard var detail = state.data else { continue }
                    if detail.content.authorship.memberID == localID {
                        contentDetails.retire(destination)
                    } else {
                        detail.comments.removeAll { $0.authorship.memberID == localID }
                        contentDetails[destination] = state.replacingData(detail)
                    }
                }
            }
            messages = messages.mapValues { items in
                items.filter { $0.author != id }
            }
            activity.remove { $0.actor == id }
            notice = AppNotice(
                style: .information, title: localized("Member blocked"),
                message: localized("Their content is hidden on this account."), retryable: false
            )
            await refresh()
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard canPublishPresentation(fence) else { return }
            await handle(error, title: localized("Couldn’t block this member"), admittedUnder: fence)
        }
    }

    private func loadContents(labelID: String?) async throws {
        let fence = presentationPublicationFence()
        let page = try await api.contents(
            labelID: labelID,
            limit: 30
        )
        guard canPublishPresentation(fence) else { return }
        let key = feedKey(labelID)
        contentFeeds[key] = page.items
        update(page.nextOffset, key: key, in: &contentNextOffsets)
    }

    private func retryPendingMutations() async {
        await discardClosedPendingPresentation()
        guard isAuthenticated, let memberID = member?.id else { return }
        if let draft = await contentDrafts.pending(),
           draft.accountScopeKey == accountScopeKey,
           draft.authorMemberID == memberID {
            let fence = presentationPublicationFence()
            do {
                _ = try await publish(draft)
            } catch {
                if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) {
                    return
                }
                if let apiError = error as? BasstokAPIError,
                   apiError.isDefinitivePresentationClosure,
                   isCurrentAuthorizationContext(fence) {
                    await discardPendingDraft(
                        draft, quarantineConnection: fence.connection
                    )
                    if canPublishPresentation(fence) {
                        presentActionDenial(
                            apiError,
                            title: localized("Saved Content wasn’t permitted")
                        )
                    }
                    return
                }
                if shouldDiscard(draft, admittedUnder: fence) {
                    await discardPendingDraft(
                        draft, quarantineConnection: fence.connection
                    )
                }
            }
        }
        for mutation in await outbox.all() {
            guard mutation.accountScopeKey == accountScopeKey,
                  mutation.author == currentMemberIdentity else { continue }
            let fence = presentationPublicationFence()
            if shouldDiscard(mutation, admittedUnder: fence) {
                await discardPendingMutations(
                    [mutation], quarantineConnection: fence.connection
                )
                continue
            }
            guard canPublishPresentation(fence) else { break }
            guard mutation.payload.allowsAutomaticRetry else { continue }
            pendingMutationIDs.insert(mutation.id)
            failedMutationIDs.remove(mutation.id)
            do {
                var committedComment: (Reply, StoryDestination)?
                var committedMessage: (Message, ChatLocator)?
                var committedChat: Chat?
                switch mutation.payload {
                case .callingText, .callRecording: continue
                case let .comment(comment):
                    replaceComment(
                        optimisticComment(for: mutation, payload: comment),
                        destination: comment.destination
                    )
                    let committed = try await submitReply(id: mutation.id, payload: comment, admittedUnder: fence)
                    committedComment = (committed, comment.destination)
                case let .message(message):
                    let target = try await withAPIAuthorization(admittedUnder: fence) { try await api.chat(id: message.chatID) }
                    guard target.id == message.chatID, let current = currentMemberIdentity,
                          target.form.isLive, target.participants.contains(where: { $0.member == current })
                    else { throw BasstokTransportError.invalidResponse }
                    if target.isHistoricalPersonalDirectChat(for: current) {
                        // Retain the captured draft in its existing outbox.
                        // A legacy pending write cannot be replayed as plaintext.
                        pendingMutationIDs.remove(mutation.id)
                        continue
                    }
                    pendingMessageMedia[mutation.id] = (fence, message.chatID, message.attachments.map { attachment in
                        PendingMessageMedia(attachment: attachment, waveform: pendingMessageMedia[mutation.id]?.media
                            .first { $0.attachment.id == attachment.id }?.waveform)
                    }, mutation.createdAt, nil)
                    replaceMessage(
                        optimisticMessage(for: mutation, payload: message),
                        chatID: message.chatID
                    )
                    let committed = try await withAPIAuthorization(
                        admittedUnder: fence
                    ) {
                        var assetIDs: [String] = []
                        assetIDs.reserveCapacity(message.attachments.count)
                        for attachment in message.attachments {
                            let asset = try await uploadAttachment(
                                attachment, content: nil, chatID: message.chatID,
                                attachToParent: false, compoundContent: false
                            )
                            assetIDs.append(asset.id)
                            recordMessageAssetUpload(messageID: mutation.id, attachmentID: attachment.id, assetID: asset.id, admittedUnder: fence)
                        }
                        return try await api.sendMessage(
                            id: mutation.id,
                            body: message.body,
                            assetIDs: assetIDs,
                            chatID: message.chatID,
                            location: message.location,
                            replyTo: message.replyTo,
                            forwardFrom: message.forwardFrom
                        )
                    }
                    confirmMessageMedia(committed, chatID: message.chatID, pendingID: mutation.id, admittedUnder: fence)
                    committedMessage = (committed, message.chatID)
                case let .chatCreation(chat):
                    committedChat = try await withAPIAuthorization(
                        admittedUnder: fence
                    ) {
                        try await api.createChat(
                            id: mutation.id,
                            participantIDs: chat.participantIDs,
                            title: chat.title
                        )
                    }
                }
                try await finishPendingMutation(
                    mutation, quarantineConnection: fence.connection
                )
                guard canPublishPresentation(fence) else { continue }
                if let (comment, destination) = committedComment {
                    replaceComment(comment, destination: destination)
                } else if let (message, chatID) = committedMessage {
                    replaceMessage(
                        message, chatID: chatID,
                        replacingPendingID: mutation.id
                    )
                } else if let committedChat {
                    replaceChat(committedChat)
                }
            } catch {
                if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) {
                    return
                }
                var resourceClosed = false
                if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    switch mutation.payload {
                    case .callingText, .callRecording: resourceClosed = false
                    case let .comment(comment):
                        resourceClosed = await purgeContentAfterDeniedMutationIfReadClosed(
                            error, destination: comment.destination, fence: fence
                        )
                    case let .message(message):
                        resourceClosed = await purgeChatAfterDeniedMutationIfReadClosed(
                            error, chatID: message.chatID, fence: fence
                        )
                    case .chatCreation:
                        // The idempotency key is not a Chat identity, so a
                        // denied create is not existing-Chat authorization
                        // closure.
                        resourceClosed = false
                    }
                }
                if !resourceClosed,
                   let apiError = error as? BasstokAPIError,
                   apiError.isDefinitivePresentationClosure,
                   isCurrentAuthorizationContext(fence) {
                    _ = await discardPendingMutations(
                        [mutation], quarantineConnection: fence.connection
                    )
                    removeOptimisticMutation(mutation)
                    guard canPublishPresentation(fence) else { continue }
                    presentActionDenial(
                        apiError,
                        title: localized("Saved action wasn’t permitted")
                    )
                    continue
                }
                if shouldDiscard(mutation, admittedUnder: fence) {
                    await discardPendingMutations(
                        [mutation], quarantineConnection: fence.connection
                    )
                    continue
                }
                guard canPublishPresentation(fence) else { continue }
                markMutationFailure(id: mutation.id, error: error)
                if let apiError = error as? BasstokAPIError, !apiError.retryable {
                    notice = AppNotice(
                        style: .error,
                        title: localized("Saved work needs attention"),
                        message: apiError.message,
                        retryable: false
                    )
                }
            }
        }
    }

    private func publish(_ draft: PendingStoryDraft) async throws -> StoryDestination? {
        let fence = presentationPublicationFence()
        let (committed, leadMedia): (Story, StoryLeadMedia?) = try await withAPIAuthorization(
            admittedUnder: fence
        ) {
            if draft.attachments.isEmpty {
                let content = try await api.createContent(
                    id: draft.id,
                    title: draft.title,
                    body: draft.body,
                    labelIDs: draft.labelIDs,
                    audience: draft.audience
                )
                return (content, nil)
            }
            _ = try await api.beginContent(
                id: draft.id,
                title: draft.title,
                body: draft.body,
                assetIDs: [],
                labelIDs: draft.labelIDs,
                audience: draft.audience
            )
            var lead: StoryLeadMedia?
            for attachment in draft.attachments {
                let uploaded = try await uploadAttachment(
                    attachment,
                    content: StoryDestination(
                        contentID: draft.id, commentID: nil
                    ),
                    chatID: nil,
                    attachToParent: true,
                    compoundContent: true
                )
                if lead == nil, uploaded.mediaType.hasPrefix("image/") || uploaded.mediaType.hasPrefix("video/") {
                    lead = StoryLeadMedia(asset: .init(id: uploaded.id), mediaType: uploaded.mediaType)
                }
            }
            let content = try await api.finalizeContent(id: draft.id)
            return (content, lead.flatMap { content.assets.contains($0.asset) ? $0 : nil })
        }
        try await finishPendingDraft(
            draft, quarantineConnection: fence.connection
        )
        guard canPublishPresentation(fence) else { return nil }
        unavailableContentIDs.remove(committed.id)
        let summary = StorySummary(content: committed, leadMedia: leadMedia)
        var known = contentFeeds[feedKey(nil), default: []]
        known.removeAll { $0.id == committed.id }
        known.insert(summary, at: 0)
        contentFeeds[feedKey(nil)] = known
        for label in committed.labels {
            var labeled = contentFeeds[feedKey(label.id), default: []]
            labeled.removeAll { $0.id == committed.id }
            labeled.insert(summary, at: 0)
            contentFeeds[feedKey(label.id)] = labeled
        }
        return StoryDestination(
            contentID: draft.id,
            commentID: nil
        )
    }

    private func uploadAttachment(
        _ attachment: UploadAttachment,
        content: StoryDestination?,
        chatID: ChatLocator?,
        attachToParent: Bool,
        compoundContent: Bool
    ) async throws -> Asset {
        if let fileURL = attachment.fileURL {
            return try await api.uploadFileAsset(
                id: attachment.id,
                name: attachment.name,
                mediaType: attachment.mediaType,
                fileURL: fileURL,
                contentID: content?.contentID,
                chatID: chatID,
                attachToParent: attachToParent
            )
        }
        guard let data = attachment.data else {
            throw BasstokTransportError.invalidResponse
        }
        if let content {
            if compoundContent {
                return try await api.uploadContentAsset(
                    id: attachment.id,
                    name: attachment.name,
                    mediaType: attachment.mediaType,
                    data: data,
                    contentID: content.contentID
                )
            }
            return try await api.uploadCommentAsset(
                id: attachment.id,
                name: attachment.name,
                mediaType: attachment.mediaType,
                data: data,
                destination: content
            )
        }
        guard let chatID else { throw BasstokTransportError.invalidResponse }
        return try await api.uploadChatAsset(
            id: attachment.id,
            name: attachment.name,
            mediaType: attachment.mediaType,
            data: data,
            chatID: chatID
        )
    }

    private func optimisticComment(
        for mutation: PendingMutation,
        payload: PendingReplyMutation
    ) -> Reply {
        Reply(
            id: mutation.id,
            body: payload.body,
            systemLabels: [],
            parentID: payload.parentCommentID,
            authorship: Authorship(
                memberID: member?.id,
                displayName: member?.displayName
            ),
            createdAt: mutation.createdAt.ISO8601Format(),
            updatedAt: nil,
            assets: payload.attachments.map { CanonicalReference(id: $0.id) }
        )
    }

    private func optimisticMessage(
        for mutation: PendingMutation,
        payload: PendingMessageMutation
    ) -> Message {
        Message(
            id: mutation.id,
            body: payload.body,
            authorship: .member(mutation.author),
            createdAt: mutation.createdAt.ISO8601Format(),
            updatedAt: nil,
            assets: payload.attachments.map { CanonicalReference(id: $0.id) },
            location: payload.location,
            forwarded: payload.forwardFrom != nil
        )
    }

    private func replaceComment(_ committed: Reply, destination: StoryDestination) {
        let resource = destination.contentResource
        guard var detail = contentDetails[resource]?.data else { return }
        if let index = detail.comments.firstIndex(where: { $0.id == committed.id }) {
            detail.comments[index] = committed
        } else {
            detail.comments.append(committed)
        }
        updateContentDetail(detail, at: resource)
        contentDetails.trim(pendingReplies: pendingMutationIDs)
    }

    private func applyContentMutation(_ committed: Story) {
        unavailableContentIDs.remove(committed.id)
        let resource = StoryDestination(contentID: committed.id, commentID: nil)
        if let state = contentDetails[resource], var detail = state.data {
            detail.content = committed
            contentDetails[resource] = state.replacingData(detail)
        }
        contentFeeds = contentFeeds.mapValues { items in
            items.map { summary in
                guard summary.id == committed.id else { return summary }
                return StorySummary(
                    id: summary.id,
                    title: committed.title,
                    excerpt: StorySummary(content: committed).excerpt,
                    labels: committed.labels,
                    systemLabels: committed.systemLabels,
                    authorship: committed.authorship,
                    createdAt: committed.createdAt,
                    updatedAt: committed.updatedAt,
                    engagement: committed.engagement,
                    commentCount: summary.commentCount,
                    leadMedia: summary.leadMedia.flatMap { committed.assets.contains($0.asset) ? $0 : nil },
                    attribution: committed.attribution
                )
            }
        }
        storySearch.removeStory(committed.id)
    }

    private func updateContentDetail(
        _ detail: StoryDetailData,
        at destination: StoryDestination
    ) {
        guard let state = contentDetails[destination] else { return }
        contentDetails[destination] = state.replacingData(detail)
    }

    private func replaceMessage(
        _ committed: Message,
        chatID: ChatLocator,
        replacingPendingID: String? = nil
    ) {
        let chatIndex = chats.firstIndex { $0.id == chatID }
        guard !unavailableChatIDs.contains(chatID),
              chatIndex != nil || (messages[chatID] != nil && isPendingMessage(committed.id, in: chatID))
        else { return }
        reconcileMessageAssets(committed, chatID: chatID)
        unavailableChatIDs.remove(chatID)
        var current = messages[chatID, default: []]
        if let replacingPendingID, replacingPendingID != committed.id {
            current.removeAll { $0.id == replacingPendingID }
        }
        if let index = current.firstIndex(where: { $0.id == committed.id }) {
            current[index] = committed
        } else {
            current.append(committed)
        }
        let windowSize = ChatMessageWindowPresentation.maximumMessages
        let retainedWindowRows = messageWindows[chatID] == nil ? 0 : windowSize
        if current.count > retainedWindowRows + windowSize {
            // The loaded window precedes the local send rows. Keep its
            // anchors and a bounded tail of deliveries until the next read.
            let canonicalCount = current.reduce(into: 0) { count, row in
                if !isPendingMessage(row.id, in: chatID) { count += 1 }
            }
            let discard = retainedWindowRows..<max(retainedWindowRows, canonicalCount - windowSize)
            if !discard.isEmpty {
                var index = 0
                current.removeAll {
                    guard !isPendingMessage($0.id, in: chatID) else { return false }
                    defer { index += 1 }
                    return discard.contains(index)
                }
            }
        }
        messages[chatID] = current
        if let replacingPendingID, let target = messageSendTarget,
           target.source == MessageAssetSource(chatID: chatID, messageID: replacingPendingID) {
            messageSendTarget = .init(submissionID: target.submissionID,
                source: .init(chatID: chatID, messageID: committed.id))
        }
        if let index = chatIndex {
            chats[index].latestMessage = committed
            chats.sort(by: Chat.mostRecentlyActive)
        }
    }

    private func isPendingMessage(_ messageID: String, in chatID: ChatLocator) -> Bool {
        pendingMutationIDs.contains(messageID) && pendingMessageMedia[messageID]?.chat == chatID
    }

    private func replaceChat(_ committed: Chat) {
        if let message = committed.latestMessage { reconcileMessageAssets(message, chatID: committed.id) }
        unavailableChatIDs.remove(committed.id)
        if let index = chats.firstIndex(where: { $0.id == committed.id }) {
            chats[index] = committed
        } else {
            chats.append(committed)
        }
        chats.sort(by: Chat.mostRecentlyActive)
        trimChatPresentation(keeping: committed.id)
    }

    // Inactive canonical rows
    // share the Chat metadata's budget. The outbox still owns pending work.
    private func trimChatPresentation(keeping committedID: ChatLocator? = nil) {
        while chats.count > Self.maximumCachedChats, let oldest = chats.lastIndex(where: {
            $0.id != committedID && messageWindows[$0.id] == nil && messageWindowRequests[$0.id] == nil
        }) {
            let chatID = chats.remove(at: oldest).id
            let pending = messages[chatID, default: []].filter { isPendingMessage($0.id, in: chatID) }
            messages[chatID] = pending.isEmpty ? nil : pending
            pruneMessageAudio(in: chatID, retaining: [])
        }
    }

    private func merge<Item: Identifiable>(
        _ additions: [Item],
        into current: inout [Item],
        append: Bool
    ) where Item.ID: Equatable {
        let unseen = additions.filter { item in !current.contains { $0.id == item.id } }
        if append { current.append(contentsOf: unseen) }
        else { current.insert(contentsOf: unseen, at: 0) }
    }

    private func update<Key: Hashable>(
        _ offset: UInt64?,
        key: Key,
        in offsets: inout [Key: UInt64]
    ) {
        if let offset { offsets[key] = offset }
        else { offsets[key] = nil }
    }

    private func requireAuthentication() -> Bool {
        guard isAuthenticated else {
            showsAuthentication = true
            return false
        }
        return true
    }

    private func markMutationFailure(id: String, error: Error) {
        guard pendingMutationIDs.contains(id),
              let apiError = error as? BasstokAPIError,
              !apiError.retryable else { return }
        failedMutationIDs.insert(id)
    }

    private var accountScopeKey: String {
        guard let connection else { return "" }
        return "\(connection.baseURL.absoluteString)|\(connection.accountID)"
    }

    private func authorizationIdentity(
        for connection: AccountConnection?
    ) -> String? {
        connection.map {
            "\($0.baseURL.absoluteString)|\($0.accountID)"
        }
    }

    /// AppState is the sole owner of the client authorization generation.
    /// Update its complete local tenant/session identity without suspension,
    /// then install this exact generation in the API actor. During the actor
    /// hop neither an old nor a new task can borrow the other's authority.
    @discardableResult
    private func beginAuthorizationTransition(
        connection newConnection: AccountConnection?,
        sessionToken newSessionToken: String?
    ) -> APIAuthorizationContext {
        let changed = authorizationIdentity(for: connection) !=
                authorizationIdentity(for: newConnection) ||
            sessionToken != newSessionToken
        if changed { callRuntime.closeRecordingPresentation() }
        if let newSessionToken {
            callRuntime.credentialsChanged(connection: newConnection, token: newSessionToken)
            phoneSystem.nativeCredentialsChanged(connection: newConnection, token: newSessionToken)
        }
        connection = newConnection
        sessionToken = newSessionToken
        if changed { rotateAuthorizationContext() }
        return currentAPIAuthorizationContext
    }

    private var currentAPIAuthorizationContext: APIAuthorizationContext {
        APIAuthorizationContext(
            generation: sessionAuthorizationGeneration,
            id: sessionAuthorizationContextID
        )
    }

    /// Close admission under the prior bearer without installing the next
    /// tenant or credential. This explicit neutral fence lets cleanup suspend
    /// without allowing an old composer/background task to join the upcoming
    /// authorization context.
    private func beginAuthorizationQuiescence(
        connection retainedConnection: AccountConnection?
    ) -> APIAuthorizationContext {
        incomingSharePublisher.clear()
        connection = retainedConnection
        sessionToken = nil
        rotateAuthorizationContext()
        return currentAPIAuthorizationContext
    }

    private func configureAuthorization(
        connection candidate: AccountConnection,
        bearerToken: String?
    ) async throws -> AccountConnection {
        let canonical = try BasstokAPI.canonicalConnection(candidate)
        let context = beginAuthorizationTransition(
            connection: canonical,
            sessionToken: bearerToken
        )
        let configured = try await api.configure(
            connection: canonical,
            bearerToken: bearerToken,
            authorizationContext: context
        )
        guard sessionAuthorizationContextID == context.id else {
            throw APIAuthorizationContextError.staleOrMissingContext
        }
        return configured
    }

    // Use the existing bounded private
    // presentation purge after this exact owner's durable operation succeeds.
    func permanentlyDeleteMessagesChat(_ attempt: MessagesChatDeletionAttempt,
        admittedUnder fence: PresentationPublicationFence, timeout: TimeInterval = 30) async throws -> MessagesChatDeletionResult {
        guard currentMemberIdentity == attempt.owner else { throw CancellationError() }
        let result = try await withCurrentMemberSession(admittedUnder: fence) {
            try await $0.permanentlyDeleteChat(attempt, timeout: timeout)
        }
        guard canPublishPresentation(fence), currentMemberIdentity == attempt.owner else { throw CancellationError() }
        // Once accepted, privacy cleanup must survive the read cancellation
        // caused by retiring this presentation's own scope.
        let cleanup = Task { @MainActor [self] in
            guard canPublishPresentation(fence), currentMemberIdentity == attempt.owner else { return false }
            await purgeChatPresentation(attempt.chat)
            guard isCurrentAuthorizationContext(fence), currentMemberIdentity == attempt.owner,
                  isAuthenticated, !accountPresentationUnavailable else { return false }
            // Participation remains current; later authorized history may use
            // this identity after the old presentation has been discarded.
            unavailableChatIDs.remove(attempt.chat)
            return true
        }
        guard await cleanup.value else { throw CancellationError() }
        return result
    }

    // Keep the Account row in place while session reconciliation finishes.
    // Opening and approving a browser request still require the ready session.
    var showsBrowserSignIn: Bool {
        isAuthenticated && !phoneVerificationRequired &&
            !accountPresentationUnavailable && !accountAddressUnavailable && !sessionCleanupInProgress &&
            phoneEntryTermsVersion == nil && memberSafety?.deletionRequestedAt == nil
    }

    var canSignInOnWeb: Bool {
        initialAccess == .ready && phase == .ready && showsBrowserSignIn && memberSafety != nil
    }

    struct BrowserSignInApproval: Sendable {
        let accountName: String
        let destinationOrigin: URL
        fileprivate let command: BrowserSignInCommand
        fileprivate let target: AccountConnection
        fileprivate let token: String
        fileprivate let client: BasstokAPI
        fileprivate let fence: PresentationPublicationFence
    }

    private func browserSignInTarget(_ origin: URL) -> AccountConnection? {
        if let connection, origin == connection.baseURL { return connection }
        let matches = accountLinks.filter { $0.origin == origin.absoluteString }
        guard matches.count == 1, let saved = matches.first else { return nil }
        return AccountConnection(baseURL: origin, accountID: saved.accountID, account: nil)
    }

    private func requireBrowserSignInSession(_ target: AccountConnection, token: String,
                                             fence: PresentationPublicationFence) async throws {
        try Task.checkCancellation()
        guard try await vault.token(for: target) == token,
              canSignInOnWeb, canPublishPresentation(fence),
              browserSignInTarget(target.baseURL)?.accountID == target.accountID,
              connection?.baseURL != target.baseURL || sessionToken == token else {
            throw BrowserSignInCommand.Failure.accountUnavailable
        }
        try Task.checkCancellation()
    }

    func inspectBrowserSignIn(_ command: BrowserSignInCommand,
                              fence: PresentationPublicationFence) async throws -> BrowserSignInApproval {
        guard canSignInOnWeb, canPublishPresentation(fence), let target = browserSignInTarget(command.origin),
              let token = try await vault.token(for: target) else {
            throw BrowserSignInCommand.Failure.accountUnavailable
        }
        let captured = try await api.savedAccountSession(connection: target, token: token)
        try await requireBrowserSignInSession(target, token: token, fence: fence)
        let inspection = try await captured.inspectBrowserSignIn(command)
        try await requireBrowserSignInSession(target, token: token, fence: fence)
        guard let destination = BrowserSignInCommand.exactHTTPSOrigin(inspection.destinationOrigin),
              !inspection.accountName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              inspection.accountName.utf8.count <= 256,
              !inspection.accountName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw BasstokTransportError.invalidResponse
        }
        return BrowserSignInApproval(accountName: inspection.accountName, destinationOrigin: destination,
            command: command, target: target, token: token, client: captured, fence: fence)
    }

    func approveBrowserSignIn(_ approval: BrowserSignInApproval) async throws {
        try await requireBrowserSignInSession(approval.target, token: approval.token, fence: approval.fence)
        try await approval.client.approveBrowserSignIn(approval.command)
        try await requireBrowserSignInSession(approval.target, token: approval.token, fence: approval.fence)
    }


    var applicationAccessScope: ApplicationAccessScope? {
        guard canSignInOnWeb, member?.systemLabels.contains(.manager) == true,
              let owner = currentMemberIdentity, let connection,
              BrowserSignInCommand.exactHTTPSOrigin(connection.baseURL.absoluteString) != nil else { return nil }
        return ApplicationAccessScope(owner: owner, fence: presentationPublicationFence())
    }

    func permitsApplicationAccess(_ scope: ApplicationAccessScope) -> Bool {
        canSignInOnWeb && member?.systemLabels.contains(.manager) == true &&
            currentMemberIdentity == scope.owner && connection?.baseURL == scope.fence.connection?.baseURL &&
            canPublishPresentation(scope.fence)
    }

    struct ApplicationAccessScope: Equatable, Sendable {
        fileprivate let owner: MemberIdentity
        fileprivate let fence: PresentationPublicationFence
    }

    struct ReviewedApplicationApproval: Sendable {
        let inspection: ApplicationApprovalInspection
        fileprivate let command: ApplicationApprovalCommand
        fileprivate let scope: ApplicationAccessScope
    }

    func applicationGrants(offset: UInt64, scope: ApplicationAccessScope) async throws -> ApplicationGrantPage {
        try await withApplicationAccess(scope) { try await $0.applicationGrants(offset: offset) }
    }

    func revokeApplicationGrant(_ grant: ApplicationGrant, scope: ApplicationAccessScope) async throws {
        try await withApplicationAccess(scope) { try await $0.revokeApplicationGrant(grant) }
    }

    func inspectApplicationApproval(_ command: ApplicationApprovalCommand,
        scope: ApplicationAccessScope) async throws -> ReviewedApplicationApproval {
        guard command.origin == scope.fence.connection?.baseURL else {
            throw ApplicationApprovalCommand.Failure.differentAccount
        }
        let inspection = try await withApplicationAccess(scope) { try await $0.inspectApplicationApproval(command) }
        guard inspection.accountID == scope.owner.accountID, inspection.hasValidReview else {
            throw BasstokTransportError.invalidResponse
        }
        return ReviewedApplicationApproval(inspection: inspection, command: command, scope: scope)
    }

    func approveApplication(_ approval: ReviewedApplicationApproval) async throws {
        try await withApplicationAccess(approval.scope) {
            try await $0.approveApplication(approval.command, inspection: approval.inspection)
        }
    }

    private func withApplicationAccess<Result: Sendable>(_ scope: ApplicationAccessScope,
        operation: @MainActor @Sendable (BasstokAPI) async throws -> Result) async throws -> Result {
        guard permitsApplicationAccess(scope) else { throw CancellationError() }
        do {
            let result = try await withAPIAuthorization(admittedUnder: scope.fence) {
                let captured = try await api.capturedSession()
                try Task.checkCancellation()
                guard permitsApplicationAccess(scope) else { throw CancellationError() }
                return try await operation(captured)
            }
            try Task.checkCancellation()
            guard permitsApplicationAccess(scope) else { throw CancellationError() }
            return result
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: scope.fence)
            guard permitsApplicationAccess(scope) else { throw CancellationError() }
            throw error
        }
    }

    // Read an exact saved membership
    // without replacing the foreground Account or creating a second login owner.
    func withPostsSession<Result: Sendable>(connection target: AccountConnection,
        readContext: StoryReadContext = .membership,
        admittedUnder fence: PresentationPublicationFence,
        operation: @MainActor @Sendable (BasstokAPI) async throws -> Result
    ) async throws -> Result {
        guard isAuthenticated, !phoneVerificationRequired, !accountPresentationUnavailable,
              canPublishPresentation(fence) else { throw CancellationError() }
        if let source = readContext.publicSource {
            guard target.baseURL == OfficialPostsSource.origin, target.accountID == source.accountID else { throw CancellationError() }
            let captured = try await contentReadSession(readContext, admittedUnder: fence)
            let result = try await operation(captured)
            guard canPublishPresentation(fence), !Task.isCancelled else { throw CancellationError() }
            return result
        }
        if connection?.accountID == target.accountID, connection?.baseURL == target.baseURL {
            return try await withCurrentMemberSession(admittedUnder: fence, operation: operation)
        }
        let matchesSaved = { self.accountLinks.contains { $0.destination == .community &&
            $0.accountID == target.accountID && $0.origin == target.baseURL.absoluteString } }
        guard matchesSaved(), let token = try await vault.token(for: target), canPublishPresentation(fence) else {
            throw CancellationError()
        }
        let captured = try await api.savedAccountSession(connection: target, token: token)
        guard canPublishPresentation(fence), matchesSaved(), try await vault.token(for: target) == token else {
            throw CancellationError()
        }
        let value = try await operation(captured)
        try Task.checkCancellation()
        guard canPublishPresentation(fence), matchesSaved(), try await vault.token(for: target) == token else {
            throw CancellationError()
        }
        return value
    }

    func withCurrentMemberSession<Result: Sendable>(
        admittedUnder fence: PresentationPublicationFence,
        operation: @MainActor @Sendable (BasstokAPI) async throws -> Result
    ) async throws -> Result {
        guard isAuthenticated, member != nil, !accountPresentationUnavailable,
              canPublishPresentation(fence) else { throw CancellationError() }
        do {
            let result = try await withAPIAuthorization(admittedUnder: fence) {
                let captured = try await api.capturedSession()
                try Task.checkCancellation()
                guard isAuthenticated, !accountPresentationUnavailable,
                      canPublishPresentation(fence) else { throw CancellationError() }
                return try await operation(captured)
            }
            try Task.checkCancellation()
            guard isAuthenticated, !accountPresentationUnavailable,
                  canPublishPresentation(fence) else { throw CancellationError() }
            return result
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func withWebsiteReaderSession<Result: Sendable>(
        admittedUnder context: WebsiteReaderContext,
        operation: @MainActor @Sendable (BasstokAPI) async throws -> Result
    ) async throws -> Result {
        let fence = context.fence
        guard context.permitsPublication(in: self) else {
            throw CancellationError()
        }
        do {
            try Task.checkCancellation()
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                let captured = try await api.capturedSession()
                try Task.checkCancellation()
                guard context.permitsPublication(in: self) else { throw CancellationError() }
                return try await operation(captured)
            }
            try Task.checkCancellation()
            guard context.permitsPublication(in: self) else {
                throw CancellationError()
            }
            return value
        } catch {
            _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
            guard context.permitsPublication(in: self) else { throw CancellationError() }
            throw error
        }
    }

    private func withAPIAuthorization<Result: Sendable>(
        admittedUnder fence: PresentationPublicationFence,
        operation: @MainActor @Sendable () async throws -> Result
    ) async throws -> Result {
        guard isCurrentAuthorizationContext(fence) else {
            throw APIAuthorizationContextError.staleOrMissingContext
        }
        return try await BasstokAPI.withAuthorizationContext(
            fence.sessionAuthorizationContextID,
            operation: operation
        )
    }

    @discardableResult
    private func invalidatePasskeyCompletion() async -> Bool {
        guard let invalidationContext = cancelPasskeyCompletion() else { return true }
        do {
            try await vault.fenceCandidateInstallations(
                through: invalidationContext
            )
            return true
        } catch {
            return false
        }
    }

    private func cancelPasskeyCompletion() -> APIAuthorizationContext? {
        pendingJoin = nil
        pendingCreationCompletion = nil
        pendingAddedPasskey = nil
        pendingEmailSignIn = nil
        emailSignInProof = nil
        founderEntry = nil
        pendingRecoveryCompletion = nil
        activatesManager = false
        showsRecoveryEmail = false
        guard passkeyCompletionAttemptID != nil else { return nil }
        passkeyCompletionAttemptID = nil
        passkeyProvider.cancel()
        rotateAuthorizationContext()
        return currentAPIAuthorizationContext
    }

    private func abandonPasskeyCandidate(
        _ candidate: String,
        for candidateConnection: AccountConnection,
        authorizationContext: APIAuthorizationContext
    ) async {
        let removed: Bool
        do {
            removed = try await vault.removeCandidate(
                candidate,
                for: candidateConnection,
                authorizationContext: authorizationContext
            )
        } catch {
            guard connection == candidateConnection,
                  sessionToken == candidate else { return }
            await quarantineUnsafeRetryState(for: candidateConnection)
            return
        }
        // A mismatch means a newer same-origin attempt already owns Keychain;
        // the superseded attempt must not disturb its memory/API transition.
        guard removed else { return }
        guard connection == candidateConnection, sessionToken == candidate else {
            return
        }
        let clearedContext = beginAuthorizationTransition(
            connection: connection,
            sessionToken: nil
        )
        await api.updateBearerToken(
            nil, authorizationContext: clearedContext
        )
    }

    private func isCurrentPasskeyCompletion(
        _ attemptID: UUID,
        connection expectedConnection: AccountConnection,
        authorizationContextID: UUID
    ) -> Bool {
        passkeyCompletionAttemptID == attemptID &&
            // Clearing presentation deliberately removes the Account
            // preview. That is not a change of tenant or authentication attempt.
            authorizationIdentity(for: connection) ==
                authorizationIdentity(for: expectedConnection) &&
            sessionAuthorizationContextID == authorizationContextID
    }

    private func rotateAuthorizationContext() {
        cancelCustodyDestinationSignIn()
        pendingCustodyChat = nil
        personalPresentation.mailbox.cancelAdmittedSetup()
        incomingSharePublisher.clear()
        phoneRuntime.select(connection: nil, memberID: nil, token: nil)
        if activityConnectionAttemptID == nil || activityConnectionAttemptID != connectionAttemptID {
            cancelActivityPushNavigation()
        }
        requestedPushNavigation = nil
        sessionAuthorizationGeneration &+= 1
        sessionAuthorizationContextID = UUID()
        presentationGeneration &+= 1
        personalPresentation.clearForAccountSelection(connectionAttemptID)
        presentedMemberPrivacy = nil
    }

    private var currentFeedKey: String { feedKey(selectedLabelID) }

    func presentationPublicationFence() -> PresentationPublicationFence {
        PresentationPublicationFence(
            generation: presentationGeneration,
            sessionAuthorizationContextID: sessionAuthorizationContextID,
            connection: connection
        )
    }

    func publishIncomingShareContext() {
        guard initialAccess == .ready, phase == .ready, isAuthenticated, !phoneVerificationRequired,
              !accountPresentationUnavailable, !sessionCleanupInProgress, phoneEntryTermsVersion == nil,
              let safety = memberSafety, safety.deletionRequestedAt == nil,
              let connection, let member, let sessionToken else { incomingSharePublisher.clear(); return }
        incomingSharePublisher.publish(origin: connection.baseURL,
            owner: .init(accountID: connection.accountID, memberID: member.id),
            accountName: connection.account?.name ?? "Basstok", memberName: member.displayName, token: sessionToken)
    }

    var personalPresentationScope: PersonalPresentation.Scope {
        .init(read: MessageReadScope(state: self), revision: personalPresentation.revision)
    }

    var cachedCallingSenderNumbers: [String] {
        guard isAuthenticated, !accountPresentationUnavailable else { return [] }
        return personalPresentation.senderNumbers(scope: personalPresentationScope) ?? []
    }

    var cachedAccountPhoneNumber: AccountPhoneNumber? {
        guard isAuthenticated, !accountPresentationUnavailable else { return nil }
        return personalPresentation.assignedPhoneNumber(scope: personalPresentationScope)
    }

    var myContactCard: MyContactCardProjection? {
        guard privateContacts.canRead, let owner = currentMemberIdentity else { return nil }
        let facts = personalPresentation.myCardFacts(scope: personalPresentationScope)
        return MyContactCardProjection(owner: owner, name: ownDisplayName, verifiedPhone: facts.mobile,
            email: facts.email, number: cachedAccountPhoneNumber, contact: facts.contact)
    }

    private func discardMyCardAfterDeniedRead(_ error: Error, scope: PersonalPresentation.Scope) {
        guard scope == personalPresentationScope, let failure = error as? BasstokAPIError,
              failure.isDefinitivePresentationClosure || failure.status == 401 ||
                failure.code == "member_admission_required" || failure.isAccountAddressUnavailable else { return }
        personalPresentation.discardMyCard()
    }

    func canPublishPresentation(_ fence: PresentationPublicationFence) -> Bool {
        fence.generation == presentationGeneration &&
            fence.sessionAuthorizationContextID == sessionAuthorizationContextID
    }

    private func isCurrentAuthorizationContext(
        _ fence: PresentationPublicationFence
    ) -> Bool {
        fence.sessionAuthorizationContextID == sessionAuthorizationContextID
    }

    private func shouldDiscard(
        _ mutation: PendingMutation,
        admittedUnder fence: PresentationPublicationFence
    ) -> Bool {
        guard isCurrentAuthorizationContext(fence),
              !accountPresentationUnavailable else { return true }
        switch mutation.payload {
        case let .comment(comment):
            return unavailableContentIDs.contains(comment.destination.contentID)
        case let .callingText(text):
            return unavailableChatIDs.contains(text.chatID)
        case .callRecording:
            return false
        case let .message(message):
            return unavailableChatIDs.contains(message.chatID)
        case .chatCreation:
            return false
        }
    }

    private func shouldDiscard(
        _ draft: PendingStoryDraft,
        admittedUnder fence: PresentationPublicationFence
    ) -> Bool {
        !isCurrentAuthorizationContext(fence) ||
            accountPresentationUnavailable ||
            unavailableContentIDs.contains(draft.id)
    }

    /// A 403 from a mutation proves only that the action was denied. It does
    /// not prove that the already-presented resource became unreadable. Purge
    /// only when an exact read under the same session context also closes.
    @discardableResult
    private func purgeContentAfterDeniedMutationIfReadClosed(
        _ error: Error,
        destination: StoryDestination,
        fence: PresentationPublicationFence
    ) async -> Bool {
        guard let apiError = error as? BasstokAPIError,
              apiError.isDefinitivePresentationClosure,
              isCurrentAuthorizationContext(fence) else { return false }
        do {
            _ = try await api.content(destination.contentResource)
            return false
        } catch let readError as BasstokAPIError
            where readError.isDefinitivePresentationClosure {
            guard isCurrentAuthorizationContext(fence) else { return false }
            await purgeContentPresentation(destination.contentResource)
            return true
        } catch let readError as BasstokAPIError where readError.isSessionExpired {
            _ = await handleSessionExpirationIfNeeded(readError, admittedUnder: fence)
            return true
        } catch {
            // A transient confirmation failure cannot broaden access because
            // no new bytes are published. Retain the last admitted view.
            return false
        }
    }

    @discardableResult
    private func purgeChatAfterDeniedMutationIfReadClosed(
        _ error: Error,
        chatID: ChatLocator,
        fence: PresentationPublicationFence
    ) async -> Bool {
        guard let apiError = error as? BasstokAPIError,
              apiError.isDefinitivePresentationClosure,
              isCurrentAuthorizationContext(fence) else { return false }
        do {
            _ = try await api.chat(id: chatID)
            return false
        } catch let readError as BasstokAPIError
            where readError.isDefinitivePresentationClosure {
            guard isCurrentAuthorizationContext(fence) else { return false }
            await purgeChatPresentation(chatID)
            return true
        } catch let readError as BasstokAPIError where readError.isSessionExpired {
            _ = await handleSessionExpirationIfNeeded(readError, admittedUnder: fence)
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func discardPendingDraft(
        _ draft: PendingStoryDraft,
        quarantineConnection: AccountConnection? = nil
    ) async -> Bool {
        do {
            try await contentDrafts.remove(id: draft.id)
        } catch {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            return false
        }
        guard await pendingAssets.remove(draft.attachments) else {
            // The rejected draft no longer has durable retry authority. The
            // quarantine marker now owns fail-closed orphan recovery.
            await quarantineUnsafeRetryState(for: quarantineConnection)
            return false
        }
        return true
    }

    private func feedKey(_ labelID: String?) -> String {
        labelID.map { "label:\($0)" } ?? "home"
    }

    private func refreshInBackground() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            await self?.refresh()
        }
    }

    func forwardingChats(offset: UInt64 = 0) async throws -> ResourcePage<Chat> {
        guard isAuthenticated, !accountPresentationUnavailable else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let page = try await withAPIAuthorization(admittedUnder: fence) { try await api.chats(offset: offset, limit: 8) }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            guard page.items.count <= 8, Set(page.items.map(\.id)).count == page.items.count,
                  page.nextOffset.map({ $0 > offset }) ?? true else { throw BasstokTransportError.invalidResponse }
            return page
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true, isCurrentAuthorizationContext(fence) {
                await purgeAccountPresentation()
            }
            throw error
        }
    }


    func searchMessageHistory(_ query: String, cursor: String? = nil, chatID: ChatLocator? = nil) async throws -> MessageSearchPage {
        guard isAuthenticated, !accountPresentationUnavailable, !query.isEmpty, query.utf8.count <= 512,
              chatID.map({ !isChatUnavailable($0) }) ?? true else { throw CancellationError() }
        guard MessageSearchPage.validCursor(cursor) else { throw BasstokTransportError.invalidResponse }
        let fence = presentationPublicationFence()
        do {
            let page = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.searchMessages(query, cursor: cursor, chatID: chatID)
            }
            try Task.checkCancellation()
            guard canPublishPresentation(fence), page.items.count <= 50,
                  chatID.map({ !isChatUnavailable($0) }) ?? true,
                  Set(page.items.map(\.id)).count == page.items.count,
                  MessageSearchPage.validCursor(page.nextCursor),
                  page.nextCursor == nil || page.nextCursor != cursor,
                  page.items.allSatisfy({ (chatID == nil || $0.id.chatID == chatID) &&
                      ActivityPush.validReference($0.ownerAccountID) && ActivityPush.validReference($0.chatID) &&
                      ActivityPush.validReference($0.messageID) && $0.excerpt.utf8.count <= 4096 }) else { throw BasstokTransportError.invalidResponse }
            return page
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if let chatID, (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true, isCurrentAuthorizationContext(fence) {
                await purgeChatPresentation(chatID)
            }
            throw error
        }
    }





    func ownEmailLabels() async throws -> [Label] {
        guard isAuthenticated, !accountPresentationUnavailable else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let labels = try await withAPIAuthorization(admittedUnder: fence) { try await api.emailLabels() }
            guard canPublishPresentation(fence), labels.count <= 64, Set(labels.map(\.id)).count == labels.count,
                  labels.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 128 && !$0.name.isEmpty && $0.name.utf8.count <= 256 }) else {
                throw BasstokTransportError.invalidResponse
            }
            return labels
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }

    func createEmailLabel(name: String, requestID: String) async throws -> Label {
        guard isAuthenticated, !accountPresentationUnavailable, !name.isEmpty, name.utf8.count <= 256 else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            let label = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.createEmailLabel(name: name, requestID: requestID)
            }
            guard canPublishPresentation(fence), !label.id.isEmpty, label.id.utf8.count <= 128, label.name == name else {
                throw BasstokTransportError.invalidResponse
            }
            return label
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            throw error
        }
    }

    func admitMessagesRows(_ rows: [MessagesRootEntry], under fence: PresentationPublicationFence) {
        guard !unavailableChatIDs.isEmpty, canPublishPresentation(fence), !Task.isCancelled else { return }
        unavailableChatIDs.subtract(rows.compactMap { $0.chat?.id })
    }

    func memberConnectionStatus(with peer: MemberIdentity) -> MemberConnectionPresentation.Status {
        guard isAuthenticated, !accountPresentationUnavailable, !accountAddressUnavailable,
              !phoneVerificationRequired, memberSafety?.blockedMembers.contains(peer) != true else { return .unknown }
        return personalPresentation.memberConnections.status(for: peer)
    }

    func memberConnections(in chat: Chat?) -> [MemberConnection] {
        chat?.participants.compactMap { memberConnectionStatus(with: $0.member).connection } ?? []
    }

    private func refreshMemberConnections() async {
        guard isAuthenticated, let owner = currentMemberIdentity else { return }
        let scope = personalPresentationScope
        let fence = scope.read.publication
        let read = personalPresentation.memberConnections.beginRead()
        do {
            let session = try await withAPIAuthorization(admittedUnder: fence) { try await api.capturedSession() }
            var inventory: [MemberIdentity: MemberConnection] = [:]
            var cursor: String?
            var cursors: Set<String> = []
            for _ in 0 ..< 1_000 {
                guard !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope) else { return }
                let page = try await session.memberConnections(cursor: cursor, limit: 100)
                guard !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope) else { return }
                for connection in page.items {
                    let peer = try connectionPeer(connection, owner: owner)
                    guard inventory.updateValue(connection, forKey: peer) == nil else {
                        throw BasstokTransportError.invalidResponse
                    }
                }
                guard inventory.count <= MemberConnectionPresentation.maximumInventoryCount else {
                    throw BasstokTransportError.invalidResponse
                }
                guard let next = page.nextCursor else {
                    personalPresentation.memberConnections.replaceInventory(inventory, read: read)
                    return
                }
                guard cursors.insert(next).inserted else { throw BasstokTransportError.invalidResponse }
                cursor = next
            }
            throw BasstokTransportError.invalidResponse
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { return }
            guard !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope),
                  let failure = error as? BasstokAPIError else { return }
            if failure.isDefinitivePresentationClosure {
                await purgeAccountPresentation()
            } else if failure.code == "member_admission_required" || failure.isAccountAddressUnavailable {
                await handle(failure, title: localized("Couldn’t load connections"), admittedUnder: fence)
            } else if failure.status == 401 {
                personalPresentation.memberConnections.clear()
            }
        }
    }

    private func refreshMemberConnections(for chat: Chat) async {
        guard chat.form.isLive, let owner = currentMemberIdentity,
              chat.participants.contains(where: { $0.member == owner }) else { return }
        let scope = personalPresentationScope
        for peer in Set(chat.participants.map(\.member)).sorted() where peer != owner {
            guard !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope),
                  !isChatUnavailable(chat.id) else { return }
            _ = try? await readMemberConnection(with: peer)
        }
    }

    private func readMemberConnection(with peer: MemberIdentity) async throws -> MemberConnection? {
        guard isAuthenticated, let owner = currentMemberIdentity, owner != peer,
              !accountPresentationUnavailable, memberSafety?.blockedMembers.contains(peer) != true else {
            throw CancellationError()
        }
        let scope = personalPresentationScope
        let read = personalPresentation.memberConnections.beginRead()
        do {
            let connection = try await performAuthenticated { try await api.memberConnection(with: peer) }
            guard !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope) else { throw CancellationError() }
            guard connection.map({ $0.involves(owner, peer) }) != false else { throw BasstokTransportError.invalidResponse }
            personalPresentation.memberConnections.replacePeer(peer, status: connection.map { .present($0) } ?? .absent, read: read)
            return connection
        } catch {
            if !Task.isCancelled, scope.matchesAccountRead(personalPresentationScope),
               let failure = error as? BasstokAPIError {
                if failure.code == "member_admission_required" || failure.isAccountAddressUnavailable {
                    await handle(failure, title: localized("Couldn’t load connections"), admittedUnder: scope.read.publication)
                } else if failure.isDefinitivePresentationClosure || failure.status == 401 {
                    // A removed or inadmissible peer can deny this exact read.
                    personalPresentation.memberConnections.replacePeer(peer, status: .unknown, read: read)
                }
            }
            throw error
        }
    }

    private func connectionPeer(_ connection: MemberConnection, owner: MemberIdentity) throws -> MemberIdentity {
        if connection.requester == owner { return connection.recipient }
        if connection.recipient == owner { return connection.requester }
        throw BasstokTransportError.invalidResponse
    }


    private func startMemberEventObservation() {
        guard let memberID = member?.id, memberEventTask == nil else { return }
        guard phoneRuntime.foreground else { return }
        reconcilePhone()
        memberEventTaskGeneration &+= 1
        let generation = memberEventTaskGeneration
        memberEventTask = Task { [weak self] in
            guard let self else { return }
            await self.observe(.member(memberID)) { [weak self] signal in
                guard let self else { return false }
                return await self.handleMemberSignal(signal)
            }
            guard self.memberEventTaskGeneration == generation else { return }
            self.memberEventTask = nil
        }
    }

    private func cancelMemberEventObservation() {
        memberEventTaskGeneration &+= 1
        memberEventTask?.cancel()
        memberEventTask = nil
    }

    func handleMemberSignal(_ signal: ForegroundSignal) async -> Bool {
        if ["message", "chat", "reset"].contains(signal.type) {
            invalidateMessageAssets(in: signal.chatID, messageID: signal.type == "message" ? signal.messageID : nil)
        }
        if signal.type == "authentication-expired" {
            await reconcileSession()
            return false
        }
        if signal.type == "access-revoked" || signal.type == "resource-unavailable" {
            if let chat = signal.chatID { await purgeChatPresentation(chat); return true }
            await purgeAccountPresentation()
            notice = AppNotice(
                style: .accessRevoked,
                title: localized("Community access changed"),
                message: localized("Community Content is no longer available to this account."),
                retryable: false
            )
            return false
        }
        if signal.type == "phone-call" || signal.type == "ready" || signal.type == "reset" {
            personalPresentation.callHistory.carrierHistoryChanged()
            reconcilePhone()
        } else if signal.type == "notification", selectedTab == .phone {
            // Private incoming SMS/fax publish the existing notification
            // signal; their current independent reads own the receipt facts.
            personalPresentation.callHistory.carrierHistoryChanged()
        }
        if signal.type == "call" || signal.type == "ready" || signal.type == "reset" {
            personalPresentation.callHistory.nativeCallsChanged()
        }
        if signal.type == "reaction", let chat = signal.chatID, let messageID = signal.messageID {
            await refreshMessageReaction(chatID: chat, messageID: messageID)
        }
        if !phoneRuntime.foreground { return false }
        if signal.type == "ready" || signal.type == "notification" ||
            signal.type == "notification-state" || signal.type == "reset" {
            await refreshNotifications()
        }
        if signal.type == "connection" || signal.type == "reset" {
            await refreshMemberConnections()
        }
        return true
    }

    private func observe(
        _ scope: ForegroundEventScope,
        receive: @escaping @MainActor (ForegroundSignal) async -> Bool
    ) async {
        let fence = presentationPublicationFence()
        var cursor: String?
        var failures = 0
        while !Task.isCancelled {
            do {
                let stream = try await api.foregroundEvents(scope: scope, cursor: cursor)
                for try await signal in stream {
                    try Task.checkCancellation()
                    guard isCurrentAuthorizationContext(fence) else { return }
                    if let next = signal.cursor, !next.isEmpty { cursor = next }
                    if signal.type == "authentication-expired" {
                        _ = await handleSessionExpirationIfNeeded(
                            BasstokAPIError(
                                status: 401,
                                code: "invalid_session",
                                message: localized("Sign in to continue."),
                                retryable: false,
                                retryAfter: nil
                            ),
                            admittedUnder: fence
                        )
                        return
                    }
                    guard await receive(signal) else { return }
                    failures = 0
                }
            } catch is CancellationError {
                return
            } catch let error as BasstokAPIError where error.isSessionExpired {
                _ = await handleSessionExpirationIfNeeded(error, admittedUnder: fence)
                return
            } catch let error as BasstokAPIError
                where error.isDefinitivePresentationClosure {
                guard isCurrentAuthorizationContext(fence) else { return }
                _ = await receive(ForegroundSignal(
                    type: error.status == 404 ? "resource-unavailable" : "access-revoked",
                    cursor: cursor
                ))
                return
            } catch {
                failures = min(failures + 1, 5)
            }
            let delay = min(10.0, pow(2.0, Double(failures)))
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    /// A committed remote mutation owns its staged files through the durable
    /// retry record until local file deletion is proven. Deleting the durable
    /// owner first could orphan sensitive bytes after a filesystem failure.
    private func finishPendingMutation(
        _ mutation: PendingMutation,
        quarantineConnection: AccountConnection?
    ) async throws {
        guard await pendingAssets.remove(mutation.attachments) else {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            throw BasstokTransportError.invalidResponse
        }
        do {
            try await outbox.remove(id: mutation.id)
        } catch {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            throw error
        }
        pendingMutationIDs.remove(mutation.id)
        failedMutationIDs.remove(mutation.id)
        if pendingMessageMedia[mutation.id]?.confirmedMessageID == nil { pendingMessageMedia[mutation.id] = nil }
        removeEvictedChatMutation(mutation)
    }

    /// Mirrors `finishPendingMutation`: the persisted draft remains the owner
    /// until all local attachment bytes are proven absent.
    private func finishPendingDraft(
        _ draft: PendingStoryDraft,
        quarantineConnection: AccountConnection?
    ) async throws {
        guard await pendingAssets.remove(draft.attachments) else {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            throw BasstokTransportError.invalidResponse
        }
        do {
            try await contentDrafts.remove(id: draft.id)
        } catch {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            throw error
        }
    }

    private func removeOptimisticMutation(_ mutation: PendingMutation) {
        switch mutation.payload {
        case .callingText, .callRecording: break
        case let .comment(comment):
            let resource = comment.destination.contentResource
            if let state = contentDetails[resource], var detail = state.data {
                detail.comments.removeAll { $0.id == mutation.id }
                contentDetails[resource] = state.replacingData(detail)
                contentDetails.trim(pendingReplies: pendingMutationIDs)
            }
        case let .message(message):
            if messageSendTarget?.submissionID == mutation.id { messageSendTarget = nil }
            messages[message.chatID]?.removeAll { $0.id == mutation.id }
            if messages[message.chatID]?.isEmpty == true, !chats.contains(where: { $0.id == message.chatID }) {
                messages[message.chatID] = nil
            }
            if let index = chats.firstIndex(where: { $0.id == message.chatID }) {
                if chats[index].latestMessage?.id == mutation.id {
                    chats[index].latestMessage = messages[message.chatID]?.last
                }
            }
        case .chatCreation:
            break
        }
    }

    private func removeEvictedChatMutation(_ mutation: PendingMutation) {
        guard case let .message(message) = mutation.payload,
              mutation.accountScopeKey == accountScopeKey, mutation.author == currentMemberIdentity,
              !chats.contains(where: { $0.id == message.chatID }) else { return }
        removeOptimisticMutation(mutation)
    }

    @discardableResult
    private func discardPendingMutations(
        _ mutations: [PendingMutation],
        quarantineConnection: AccountConnection? = nil
    ) async -> Bool {
        guard !mutations.isEmpty else { return true }
        let ids = Set(mutations.map(\.id))
        let retryDiscarded = await outbox.discard(ids: ids)
        guard retryDiscarded else {
            await quarantineUnsafeRetryState(for: quarantineConnection)
            return false
        }
        pendingMutationIDs.subtract(ids)
        failedMutationIDs.subtract(ids)
        for id in ids { pendingMessageMedia[id] = nil }
        for mutation in mutations { removeEvictedChatMutation(mutation) }
        if let target = messageSendTarget, ids.contains(target.submissionID) { messageSendTarget = nil }
        var assetsDiscarded = true
        for mutation in mutations {
            assetsDiscarded = await pendingAssets.remove(mutation.attachments) &&
                assetsDiscarded
        }
        if !assetsDiscarded {
            // Never leave a definitively rejected mutation in the durable
            // outbox merely because deleting its attachment failed. The
            // quarantine barrier prevents serving until orphan cleanup wins.
            await quarantineUnsafeRetryState(for: quarantineConnection)
        }
        return assetsDiscarded
    }

    @discardableResult
    private func discardPendingContent(
        _ contentID: String,
        accountScopeKey: String,
        quarantineConnection: AccountConnection?
    ) async -> Bool {
        let mutations = await outbox.all().filter { mutation in
            guard case let .comment(comment) = mutation.payload else { return false }
            return comment.destination.contentID == contentID &&
                mutation.accountScopeKey == accountScopeKey
        }
        var discarded = await discardPendingMutations(
            mutations,
            quarantineConnection: quarantineConnection
        )
        if let draft = await contentDrafts.pending(),
           draft.id == contentID,
           draft.accountScopeKey == accountScopeKey {
            discarded = await discardPendingDraft(
                draft,
                quarantineConnection: quarantineConnection
            ) && discarded
        }
        return discarded
    }

    private func discardPendingChat(
        _ chatID: ChatLocator,
        directParticipantIDs: Set<String>? = nil,
        accountScopeKey: String,
        quarantineConnection: AccountConnection?
    ) async -> Bool {
        let mutations = await outbox.all().filter { mutation in
            switch mutation.payload {
            case let .callingText(text):
                return text.chatID == chatID && mutation.accountScopeKey == accountScopeKey
            case .callRecording:
                return false
            case let .message(message):
                return message.chatID == chatID &&
                    mutation.accountScopeKey == accountScopeKey
            case let .chatCreation(chat):
                guard mutation.accountScopeKey == accountScopeKey else {
                    return false
                }
                guard let directParticipantIDs,
                      directParticipantIDs.count == 2,
                      chat.title == nil,
                      Set(chat.participantIDs) == directParticipantIDs else { return false }
                return true
            case .comment:
                return false
            }
        }
        return await discardPendingMutations(
            mutations,
            quarantineConnection: quarantineConnection
        )
    }

    @discardableResult
    private func discardAllPendingPresentation(keepingCommunityPost permit: CommunityPostComposer.AccountSwitch? = nil) async -> Bool {
        // Remove bytes while their retry record or live editor owner still exists. If this
        // cannot be proved, callers establish the credential quarantine and
        // recovery can still identify every durable retry record.
        let context = sessionAuthorizationContextID
        let oldBufferID = communityPostComposer.draft?.id
        let kept: CommunityPostComposer.Draft?
        if let permit {
            guard let draft = communityPostComposer.draft, draft.admission == permit.admission else { return false }
            let switching = connectionAttemptID.flatMap { communityPostComposer.activeSwitch(attempt: $0) } == permit
            guard switching || protectsUnavailableCommunityTarget(permit) else { return false }
            kept = draft
        } else {
            invalidateCommunityPostEditing()
            kept = nil
        }
        let assetsDiscarded: Bool
        if let kept { assetsDiscarded = await pendingAssets.sweep(preserving: kept.values.attachments) }
        else { assetsDiscarded = await pendingAssets.removeAll() }
        guard assetsDiscarded else { return false }
        guard sessionAuthorizationContextID == context else { return false }
        if let kept {
            guard communityPostComposer.matches(kept) else { return false }
        } else { communityPostComposer.finishSweep(of: oldBufferID) }
        stagedAttachments = [:]
        let outboxDiscarded = await outbox.discardAll()
        guard sessionAuthorizationContextID == context else { return false }
        let draftDiscarded = await contentDrafts.discardAll()
        guard sessionAuthorizationContextID == context else { return false }
        if let kept {
            guard communityPostComposer.matches(kept) else { return false }
        }
        pendingMutationIDs = []
        pendingMessageMedia = [:]
        messageSendTarget = nil
        failedMutationIDs = []
        return outboxDiscarded && draftDiscarded && assetsDiscarded
    }

    private func discardClosedPendingPresentation() async {
        if accountPresentationUnavailable {
            if !(await discardAllPendingPresentation(keepingCommunityPost: communityPostSwitchForUnavailableTarget())) {
                await quarantineUnsafeRetryState()
            }
            return
        }
        let mutations = await outbox.all().filter { mutation in
            switch mutation.payload {
            case let .comment(comment):
                return unavailableContentIDs.contains(comment.destination.contentID)
            case let .callingText(text):
                return unavailableChatIDs.contains(text.chatID)
            case .callRecording:
                return false
            case let .message(message):
                return unavailableChatIDs.contains(message.chatID)
            case .chatCreation:
                return false
            }
        }
        _ = await discardPendingMutations(mutations)
        if let draft = await contentDrafts.pending(),
           unavailableContentIDs.contains(draft.id) {
            await discardPendingDraft(draft)
        }
    }

    private func retainOnlyTenantContext() {
        guard let connection else { return }
        self.connection = AccountConnection(
            baseURL: connection.baseURL,
            accountID: connection.accountID,
            account: nil
        )
        labels = []
    }

    private func clearPresentedAccount(keepingCommunityPost permit: CommunityPostComposer.AccountSwitch? = nil,
                                       keepingNativeImagesFor imageNavigation: UUID? = nil,
                                       keepingParkedFollowing: Bool = false) {
        if !keepingParkedFollowing { parkedFollowing = nil }
        let activeSwitch = connectionAttemptID.flatMap { communityPostComposer.activeSwitch(attempt: $0) }
        if permit == nil || activeSwitch != permit { invalidateCommunityPostEditing() }
        phoneVerificationRequired = false
        accountPresentationUnavailable = false
        unavailableContentIDs = []
        unavailableChatIDs = []
        contentDetails.reset()
        resetAccountPresentation(keepingNativeImagesFor: imageNavigation)
    }

    private func resetAccountPresentation(keepingNativeImagesFor imageNavigation: UUID? = nil) {
        presentationGeneration &+= 1
        followingPresentation.clear()
        personalPresentation.mailbox.cancelAdmittedSetup()
        notificationUnreadRefreshTask?.cancel()
        notificationUnreadCounts = nil
        personalPresentation.clearForAccountSelection(imageNavigation)
        presentedMemberPrivacy = nil
        communityPostComposer.dismissSheet()
        refreshTask?.cancel()
        cancelMemberEventObservation()
        clearTypingState()
        selectedTab = .messages
        member = nil
        memberSafety = nil
        sharedCallingPresentation = nil
        verifiedPhoneNumber = nil
        phoneRecoveryAvailable = false
        labels = []
        selectedLabelID = nil
        topicOverviewRead = nil
        contentFeeds = [:]
        contentNextOffsets = [:]
        accountAddressUnavailable = false
        chats = []
        messages = [:]
        messageWindows = [:]
        messageWindowRequests = [:]
        activity.reset()
        storySearch.clear()
        clearAssetPresentation()
        pendingMutationIDs = []
        pendingMessageMedia = [:]
        messageSendTarget = nil
        failedMutationIDs = []
        requestedChatDestination = nil
        requestedMessageContact = nil
    }

    private func clearAssetPresentation() {
        // Assets hydrate again through their authorized owning presentation.
        assetCache.clear()
        messageAudioReads = [:]
        assetLoadRequests = [:]
    }

    private func purgeContentPresentation(_ destination: StoryDestination) async {
        let resource = destination.contentResource
        if !destination.readContext.isMembership {
            contentDetails.retire(resource)
            for key in Array(assetCache.entries.keys) where key.readContext == destination.readContext { invalidateAsset(key) }
            assetReadRevision &+= 1
            return
        }
        let closureFence = presentationPublicationFence()
        guard isCurrentAuthorizationContext(closureFence) else { return }
        let closureConnection = connection
        let closureCommunity = accountScopeKey
        presentationGeneration &+= 1
        personalPresentation.clear()
        let contentID = destination.contentID
        unavailableContentIDs.insert(contentID)
        let revokedCommentIDs = Set(contentDetails[resource]?.data?.comments.map(\.id) ?? [])
        contentFeeds = contentFeeds.mapValues { items in
            items.filter { $0.id != contentID }
        }
        contentDetails.retire(resource)
        storySearch.removeStory(contentID)
        activity.remove { $0.contentID == contentID }
        clearAssetPresentation()
        pendingMutationIDs.subtract(revokedCommentIDs)
        failedMutationIDs.subtract(revokedCommentIDs)
        let stagedDiscarded = await discardStagedScope(
            .content(contentID), admittedUnder: closureFence
        )
        guard isCurrentAuthorizationContext(closureFence) else { return }
        let retryDiscarded = await discardPendingContent(
            contentID,
            accountScopeKey: closureCommunity,
            quarantineConnection: closureConnection
        )
        guard isCurrentAuthorizationContext(closureFence) else { return }
        if !(stagedDiscarded && retryDiscarded) {
            await quarantineUnsafeRetryState(for: closureConnection)
        }
    }

    private func purgeChatPresentation(_ chatID: ChatLocator) async {
        let closureFence = presentationPublicationFence()
        guard isCurrentAuthorizationContext(closureFence) else { return }
        let closureConnection = connection
        let closureCommunity = accountScopeKey
        let revokedChat = chats.first { $0.id == chatID }
            ?? personalPresentation.messagesInbox.chatPreview(chatID, in: self)
        presentationGeneration &+= 1
        personalPresentation.clear()
        unavailableChatIDs.insert(chatID)
        let revokedMessageIDs = pendingMessageMedia.compactMap { $0.value.chat == chatID ? $0.key : nil }
        pendingMessageMedia = pendingMessageMedia.filter { $0.value.chat != chatID }
        if messageSendTarget?.source.chatID == chatID { messageSendTarget = nil }
        clearTypingIndicator(chatID: chatID)
        let outgoingTyping = cancelOutgoingTyping(chatID: chatID)
        let directParticipantIDs = revokedChat.map { chat -> Set<String>? in
            guard chat.ownerAccountID == connection?.accountID else { return nil }
            let ids = Set(chat.participants.map(\.member.memberID))
            return ids.count == 2 && chat.title == nil ? ids : nil
        } ?? nil
        chats.removeAll { $0.id == chatID }
        messages[chatID] = nil
        endChatWindow(chatID)
        activity.remove { $0.chatID == chatID }
        if requestedChatDestination?.chatID == chatID {
            requestedChatDestination = nil
        }
        clearAssetPresentation()
        pendingMutationIDs.subtract(revokedMessageIDs)
        failedMutationIDs.subtract(revokedMessageIDs)
        let stagedDiscarded = await discardStagedScope(
            .chat(chatID), admittedUnder: closureFence
        )
        guard isCurrentAuthorizationContext(closureFence) else { return }
        let retryDiscarded = await discardPendingChat(
            chatID,
            directParticipantIDs: directParticipantIDs,
            accountScopeKey: closureCommunity,
            quarantineConnection: closureConnection
        )
        guard isCurrentAuthorizationContext(closureFence) else { return }
        if !(stagedDiscarded && retryDiscarded) {
            await quarantineUnsafeRetryState(for: closureConnection)
        }
        // Transport cleanup cannot delay removal of already-revoked private
        // presentation or its durable retry state.
        await outgoingTyping?.value
    }

    private func purgeAccountPresentation() async {
        let closureFence = presentationPublicationFence()
        let closureConnection = connection
        let keptPostSwitch = communityPostSwitchForUnavailableTarget()
        if keptPostSwitch == nil { invalidateCommunityPostEditing() }
        callRuntime.revoke(connection: connection, token: sessionToken)
        forgetNativeCallBindings(connection: connection, token: sessionToken)
        phoneRuntime.revokeSelected()
        guard isCurrentAuthorizationContext(closureFence) else { return }

        accountPresentationUnavailable = true
        pendingInitialWelcome = nil
        parkedFollowing = nil
        incomingSharePublisher.clear()
        retireWebsiteConnections()
        for feed in contentFeeds.values { unavailableContentIDs.formUnion(feed.map(\.id)) }
        unavailableContentIDs.formUnion(contentDetails.entries.keys.map(\.contentID))
        contentDetails.reset(keepingUnavailable: true)
        unavailableChatIDs.formUnion(chats.map(\.id))
        resetAccountPresentation()
        retainOnlyTenantContext()
        let snapshotSecured = await secureAccountSelection(for: closureConnection)
        guard isCurrentAuthorizationContext(closureFence) else { return }
        let retryDiscarded = await discardAllPendingPresentation(keepingCommunityPost: keptPostSwitch)
        guard isCurrentAuthorizationContext(closureFence) else { return }
        if !(snapshotSecured && retryDiscarded) {
            await quarantineUnsafeRetryState(for: closureConnection)
        }
    }

    private func persistAccountSelection() {
        guard let connection else { return }
        let selection = SavedAccountSelection(connection: connection, memberID: member?.id)
        let generation = nextSnapshotGeneration()
        Task { try? await snapshots.save(selection, generation: generation) }
    }

    @discardableResult
    private func discardStagedScope(
        _ scope: AttachmentStagingScope,
        admittedUnder fence: PresentationPublicationFence
    ) async -> Bool {
        guard isCurrentAuthorizationContext(fence) else { return true }
        let attachments = stagedAttachments[scope]
            .map { $0.values.compactMap(\.attachment) } ?? []
        guard await pendingAssets.remove(attachments) else { return false }
        guard isCurrentAuthorizationContext(fence) else { return true }
        stagedAttachments.removeValue(forKey: scope)
        return true
    }

    @discardableResult
    private func secureAccountSelection(for quarantineConnection: AccountConnection?) async -> Bool {
        guard let connection else { return true }
        let selection = SavedAccountSelection(connection: connection, memberID: member?.id)
        do {
            try await snapshots.saveClosureOrDiscard(selection, generation: nextSnapshotGeneration())
            return true
        } catch {
            // If neither replacement nor deletion of the old snapshot can be
            // proven, invalidate the credential so it cannot authorize a
            // stale member-scoped snapshot after relaunch.
            await quarantineUnsafeRetryState(for: quarantineConnection)
            return false
        }
    }

    private func quarantineUnsafeRetryState(
        for scopedConnection: AccountConnection? = nil
    ) async {
        guard let quarantineConnection = scopedConnection ?? connection else {
            preconditionFailure(localized("Basstok lost the retry-state quarantine scope"))
        }
        if let draft = communityPostComposer.draft, draft.source.baseURL == quarantineConnection.baseURL,
           draft.source.accountID == quarantineConnection.accountID { invalidateCommunityPostEditing() }
        if let source = callRuntime.source, source.connection.baseURL == quarantineConnection.baseURL,
           source.connection.accountID == quarantineConnection.accountID { source.revoke() }
        var markerPersisted = false
        var tokenInvalidated = false
        do {
            try await vault.quarantineRetryState(for: quarantineConnection)
            markerPersisted = true
        } catch {
            // Credential invalidation is an independent fail-closed boundary.
        }
        do {
            try await vault.invalidateToken(for: quarantineConnection)
            tokenInvalidated = true
        } catch {
            // The durable marker, when present, makes token reads refuse this
            // account even if direct Keychain invalidation is unavailable.
        }
        guard markerPersisted || tokenInvalidated else {
            // No recoverable serving state exists if the durable quarantine
            // itself cannot be established.
            preconditionFailure(
                localized("Basstok could not quarantine revoked local authorization state")
            )
        }
        guard authorizationIdentity(for: connection) ==
                authorizationIdentity(for: quarantineConnection) else {
            return
        }
        connectionAttemptID = nil
        _ = await invalidatePasskeyCompletion()
        let cleanupContext = beginAuthorizationTransition(
            connection: connection,
            sessionToken: nil
        )
        if connection != nil {
            clearPresentedAccount()
            retainOnlyTenantContext()
        } else {
            member = nil
            memberSafety = nil
            sharedCallingPresentation = nil
            verifiedPhoneNumber = nil
            phoneRecoveryAvailable = false
            communityPostComposer.dismissSheet()
        }
        authenticationStep = .idle
        await api.updateBearerToken(
            nil, authorizationContext: cleanupContext
        )
    }

    private func recoverQuarantinedRetryState(
        for connection: AccountConnection
    ) async -> Bool {
        let outboxDiscarded = await outbox.discardAll()
        let draftDiscarded = await contentDrafts.discardAll()
        let assetsDiscarded = await pendingAssets.removeAll()
        var snapshotDiscarded = true
        do {
            try await discardSnapshotProven()
        } catch {
            snapshotDiscarded = false
        }
        guard outboxDiscarded, draftDiscarded, assetsDiscarded,
              snapshotDiscarded else { return false }
        do {
            try await vault.invalidateToken(for: connection)
            try await vault.clearRetryQuarantine(for: connection)
            return true
        } catch {
            return false
        }
    }

    private func nextSnapshotGeneration() -> UInt64 {
        snapshotGeneration &+= 1
        return snapshotGeneration
    }

    private func discardSnapshotProven() async throws {
        try await snapshots.discardProven(
            generation: nextSnapshotGeneration()
        )
    }

    @discardableResult
    private func expireCurrentSession(
        admittedUnder fence: PresentationPublicationFence
    ) async -> UUID? {
        guard isCurrentAuthorizationContext(fence) else { return nil }
        guard !sessionCleanupInProgress else { return nil }
        guard let expiredConnection = fence.connection,
              authorizationIdentity(for: expiredConnection) ==
                    authorizationIdentity(for: connection) else { return nil }

        // Make the authenticated presentation unobservable before the first
        // credential or filesystem suspension. The admitted remote operation
        // may finish, but none of its old-session continuation can publish.
        callRuntime.revoke(connection: connection, token: sessionToken)
        forgetNativeCallBindings(connection: connection, token: sessionToken)
        sessionCleanupInProgress = true
        defer { sessionCleanupInProgress = false }
        connectionAttemptID = nil
        let candidateContext = cancelPasskeyCompletion()
        let recoverMembership = isCommunityContext
        let cleanupContext = beginAuthorizationTransition(
            connection: connection,
            sessionToken: nil
        )
        clearPresentedAccount()
        retainOnlyTenantContext()
        quarantinedSnapshotMemberID = nil
        authenticationStep = .idle
        showsAuthentication = recoverMembership
        showsAccount = false

        // Establish a durable fail-closed barrier before any cleanup
        // suspension. A crash at any later point makes startup recover and
        // discard stale retry/presentation bytes before reading a bearer.
        var quarantinePersisted = false
        do {
            try await vault.quarantineRetryState(for: expiredConnection)
            quarantinePersisted = true
        } catch {
            do {
                try await vault.invalidateToken(for: expiredConnection)
            } catch {
                preconditionFailure(
                    localized("Basstok could not durably close an expired local session")
                )
            }
        }
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        var candidateFenceEstablished = candidateContext == nil
        if let candidateContext {
            do {
                try await vault.fenceCandidateInstallations(through: candidateContext)
                candidateFenceEstablished = true
            } catch {}
        }
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        await api.updateBearerToken(
            nil, authorizationContext: cleanupContext
        )
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        let tokenRemoved: Bool
        do {
            try await vault.removeToken(for: expiredConnection)
            tokenRemoved = true
        } catch {
            tokenRemoved = false
        }
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        let retryDiscarded = await discardAllPendingPresentation()
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        let snapshotSecured = await secureAccountSelection(for: expiredConnection)
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        let cleanupProven = candidateFenceEstablished && tokenRemoved &&
            retryDiscarded && snapshotSecured
        if cleanupProven, quarantinePersisted {
            // Clear last. A failure leaves availability quarantined but cannot
            // restore old authority; the next launch retries proven cleanup.
            try? await vault.clearRetryQuarantine(for: expiredConnection)
        }
        guard sessionAuthorizationContextID == cleanupContext.id else { return nil }
        return cleanupContext.id
    }

    /// Consume a 401 from its exact admitted authorization context. A stale
    /// old-session 401 is still consumed, but can never sign out a replacement
    /// session. Call this before presentation-generation guards: unrelated UI
    /// publication must not delay current-session credential invalidation.
    @discardableResult
    private func handleSessionExpirationIfNeeded(
        _ error: Error,
        admittedUnder fence: PresentationPublicationFence
    ) async -> Bool {
        guard let apiError = error as? BasstokAPIError,
              apiError.isSessionExpired else { return false }
        guard isCurrentAuthorizationContext(fence) else { return true }
        let recoverMembership = isCommunityContext
        guard let cleanupContextID = await expireCurrentSession(admittedUnder: fence),
              sessionAuthorizationContextID == cleanupContextID else { return true }
        if !recoverMembership {
            await Task { @MainActor in
                guard sessionAuthorizationContextID == cleanupContextID,
                      !isAuthenticated else { return }
                await openBasstok()
            }.value
            return true
        }
        notice = AppNotice(
            style: .sessionExpired,
            title: localized("Sign in"),
            message: localized("Use your saved email or device to get back into your account."),
            retryable: false
        )
        return true
    }

    /// A denied mutation can leave its owning resource fully readable. Keep
    /// that action failure distinct from proven presentation closure so the
    /// client neither implies revocation nor discards unrelated admitted data.
    private func presentActionDenial(
        _ error: BasstokAPIError,
        title: String
    ) {
        notice = AppNotice(
            style: .error,
            title: title,
            message: error.message,
            retryable: false
        )
    }

    private func handle(
        _ error: Error,
        title: String,
        admittedUnder fence: PresentationPublicationFence? = nil
    ) async {
        if let apiError = error as? BasstokAPIError {
            if apiError.code == "member_admission_required", sessionToken != nil {
                guard fence.map(canPublishPresentation) ?? false else { return }
                clearPresentedAccount()
                retainOnlyTenantContext()
                phoneVerificationRequired = true
            } else if apiError.isAccountAddressUnavailable {
                if let fence {
                    guard canPublishPresentation(fence) else { return }
                    accountAddressUnavailable = true
                    notice = nil
                } else {
                    notice = AppNotice(style: .error, title: localized("Address unavailable"),
                        message: localized("This address isn’t available. Check your account link or try again later."),
                        retryable: true)
                }
            } else if apiError.isSessionExpired {
                guard let fence else {
                    notice = AppNotice(
                        style: .error,
                        title: title,
                        message: apiError.message,
                        retryable: false
                    )
                    return
                }
                _ = await handleSessionExpirationIfNeeded(
                    error, admittedUnder: fence
                )
            } else if apiError.isDefinitivePresentationClosure {
                notice = AppNotice(
                    style: .accessRevoked,
                    title: localized("Access changed"),
                    message: localized("This area is no longer available to your account."),
                    retryable: false
                )
            } else {
                notice = AppNotice(
                    style: .error,
                    title: title,
                    message: apiError.message,
                    retryable: apiError.retryable
                )
            }
        } else if let transportError = error as? BasstokTransportError {
            notice = AppNotice(
                style: .error,
                title: title,
                message: transportError.errorDescription ?? localized("Try again."),
                retryable: false
            )
        } else {
            notice = AppNotice(
                style: .offline,
                title: title,
                message: localized("Check your connection and try again."),
                retryable: true
            )
        }
    }
}

extension AppState {
    func cancelScheduledSend(id: String) async throws {
        guard isAuthenticated else { throw CancellationError() }
        let fence = presentationPublicationFence()
        do {
            try await withAPIAuthorization(admittedUnder: fence) {
                try await api.cancelSchedule(id: id)
            }
            guard canPublishPresentation(fence) else { throw CancellationError() }
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }

    func scheduledChatMessages(chatID: ChatLocator) async throws -> [ScheduledBatch] {
        guard isAuthenticated, !isChatUnavailable(chatID), let sourceAccountID = connection?.accountID else {
            throw CancellationError()
        }
        let fence = presentationPublicationFence()
        do {
            let value = try await withAPIAuthorization(admittedUnder: fence) { try await api.ownedSchedules() }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            return value.filter { $0.messageChat(sourceAccountID: sourceAccountID) == chatID }
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }


    func scheduleChatMessage(chatID: ChatLocator, id: String, body: String, sendAt: Date) async throws -> ScheduledBatch {
        guard isAuthenticated, canComposeOrdinaryMessage(in: chatID), !isChatUnavailable(chatID),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CancellationError()
        }
        let fence = presentationPublicationFence()
        do {
            let value = try await withAPIAuthorization(admittedUnder: fence) {
                try await api.scheduleMessage(chatID: chatID, id: id,
                    input: MessageMutation(body: body, assetIDs: [], location: nil), sendAt: sendAt)
            }
            guard canPublishPresentation(fence), !isChatUnavailable(chatID) else { throw CancellationError() }
            return value
        } catch {
            if await handleSessionExpirationIfNeeded(error, admittedUnder: fence) { throw CancellationError() }
            if await purgeChatAfterDeniedMutationIfReadClosed(error, chatID: chatID, fence: fence) { throw CancellationError() }
            guard canPublishPresentation(fence) else { throw CancellationError() }
            throw error
        }
    }


}
