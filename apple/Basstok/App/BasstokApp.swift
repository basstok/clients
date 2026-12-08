import SwiftUI




import UIKit
@preconcurrency import UserNotifications

@MainActor
final class BasstokAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    let appState: AppState
    private var state: AppState?
    private var pendingTap: ActivityPush?
    private var pendingToken: Data?

    override convenience init() {
        self.init(appState: AppState())
    }

    init(appState: AppState) {
        self.appState = appState
        super.init()
    }

    func start() async {
        await appState.startUsingBasstok()
        await attach()
        await appState.checkAccountDeletionStatus()
    }

    func attach() async {
        let state = appState
        self.state = state
        let tap = pendingTap
        pendingTap = nil
        let context = state.sessionAuthorizationContextID
        if let tap { await state.receiveActivityPush(tap, tapped: true, context: context) }
        let token = pendingToken
        pendingToken = nil
        if let token { await state.registerPushToken(token) }
    }

    func receive(_ push: ActivityPush?, tapped: Bool) async -> Bool {
        guard let push else { return false }
        guard let state else {
            if tapped { pendingTap = push }
            return false
        }
        let context = state.sessionAuthorizationContextID
        return await state.receiveActivityPush(push, tapped: tapped, context: context)
    }
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        appState.phoneSystem.register()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        guard !deviceToken.isEmpty, deviceToken.count <= 512 else { return }
        if let state {
            pendingToken = nil
            Task { await state.registerPushToken(deviceToken) }
        }
        else { pendingToken = deviceToken }
    }

    func applicationDidEnterBackground(_ application: UIApplication) { appState.setPhoneForeground(false) }
    func applicationDidBecomeActive(_ application: UIApplication) {
        appState.setPhoneForeground(true)
        Task { await start() }
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let push = ActivityPush(userInfo: userInfo)
        Task {
            let refreshed = await receive(push, tapped: false)
            completionHandler(refreshed ? .newData : .noData)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        let push = ActivityPush(userInfo: notification.request.content.userInfo)
        let refreshed = await receive(push, tapped: false)
        return refreshed ? [.banner, .list, .sound, .badge] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let push = ActivityPush(userInfo: response.notification.request.content.userInfo)
        _ = await receive(push, tapped: true)
    }
}

@main
struct BasstokApp: App {
    @UIApplicationDelegateAdaptor(BasstokAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(appDelegate.appState)
                .environment(\.locale, AppLocalization.locale)
                .environment(\.layoutDirection, .leftToRight)
                .tint(Color.accentColor)
                .onChange(of: scenePhase, initial: true) { _, phase in
                    guard phase == .active else { return }
                    Task {
                        await appDelegate.start()
                    }
                }
        }
    }
}

private struct RootView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var communicationRequest: CommunicationEntryRequest?
    @State private var communicationGeneration = UUID()
    @State private var fileImportGeneration = UUID()
    @State private var pendingFileImport: PrivateChatImportRequest?

    var body: some View {
        applicationContent
    }

    private var applicationSurface: some View {
        VStack(spacing: 0) {
            BasstokCallReturnControl(runtime: state.callRuntime)
            if state.initialAccess == .phoneEntry {
                InitialPhoneEntryView()
            } else if state.initialAccess != .ready {
                InitialAccessView()
            } else if state.phoneVerificationRequired && !(state.isCommunityContext && state.hasPersonalDestination) {
                if state.isCommunityContext, let target = state.connection {
                    CommunityMembershipAdmissionView(target: target)
                }
                else { PhoneVerificationView() }
            } else if !state.phoneVerificationRequired, let version = state.phoneEntryTermsVersion {
                PhoneEntryTermsView(version: version)
                    .id(state.sessionAuthorizationContextID)
            } else if state.accountAddressUnavailable {
                UnavailableAccountView()
            } else if state.phase == .entry || state.connection == nil {
                CommunityEntryView()
            } else {
                CommunityShell()
            }
        }
        .modifier(BasstokCallPresentation(runtime: state.callRuntime))
        .modifier(ForegroundPhonePresentation())
    }

    private var accountPresentations: some View {
        applicationSurface
        .noticeAlert(state, active: (state.initialAccess == .ready || state.showsAccountDeletionNotice) &&
            !state.showsAuthentication && !state.showsCreation && !state.showsAccount && state.recoveryEntry == nil && !state.showsRequestedPlan)
        .sheet(isPresented: Binding(get: { state.showsCreation }, set: { state.showsCreation = $0 }), onDismiss: {
            Task { await state.closeCreationPresentation() }
        }) {
            AuthenticationView(creating: true).noticeAlert(state)
        }
        .sheet(isPresented: Binding(get: { state.showsRequestedPlan }, set: { if !$0 { state.requestedPlanContextID = nil } })) {
            NavigationStack {
                AccountPlanView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(localized("Done")) { state.requestedPlanContextID = nil }
                        }
                    }
            }
            .id(state.sessionAuthorizationContextID)
            .noticeAlert(state)
        }
        .sheet(item: Binding(get: { state.recoveryEntry }, set: { state.recoveryEntry = $0 })) { entry in
            RecoveryPasskeyView(entry: entry)
        }
        .onOpenURL { openIncomingURL($0) }
        .onChange(of: state.personalPresentationScope, initial: true) { state.publishIncomingShareContext() }
        .onChange(of: state.phase) { state.publishIncomingShareContext() }
        .onChange(of: state.initialAccess) { state.publishIncomingShareContext() }
        .onChange(of: state.isAuthenticated) { state.publishIncomingShareContext() }
        .onChange(of: state.phoneVerificationRequired) { state.publishIncomingShareContext() }
        .onChange(of: state.memberSafety != nil) { state.publishIncomingShareContext() }
        .onChange(of: state.phoneEntryTermsVersion) { state.publishIncomingShareContext() }
        .onChange(of: state.member?.displayName) { state.publishIncomingShareContext() }
    }

    private var applicationContent: some View {
        accountPresentations
        .sheet(item: Binding(get: {
            state.presentedPrivateChatImport.flatMap { $0.isCurrent(in: state) ? $0 : nil }
        }, set: { state.presentedPrivateChatImport = $0 })) { request in
            PrivateChatImportView(request: request) { chat in
                guard request.isCurrent(in: state) else { return }
                state.presentedPrivateChatImport = nil
                state.selectedTab = .messages
                state.requestedChatDestination = ChatDestination(chatID: chat.id, messageID: nil)
            }
            .id(request.id)
        }
        .onChange(of: state.presentationPublicationFence()) {
            if let request = state.presentedPrivateChatImport, !request.isCurrent(in: state) { state.presentedPrivateChatImport = nil }
            if let request = pendingFileImport, !request.isCurrent(in: state) { pendingFileImport = nil }
        }
        .onChange(of: state.canImportPrivateChatHistory) {
            if !state.canImportPrivateChatHistory { state.presentedPrivateChatImport = nil; pendingFileImport = nil }
        }
        .sheet(item: Binding(get: {
            communicationRequest.flatMap { $0.isCurrent(in: state) ? $0 : nil }
        }, set: { communicationRequest = $0 })) { request in
            CommunicationEntryView(request: request)
        }
        .onChange(of: state.personalPresentationScope) {
            if communicationRequest != nil { communicationRequest = nil; communicationGeneration = UUID() }
        }
        .sheet(isPresented: Binding(get: { state.showsCommunityJoin || state.presentedGroupInvitation != nil }, set: {
            if !$0 { state.showsCommunityJoin = false; state.dismissGroupInvitation() }
        })) {
            if let link = state.presentedGroupInvitation { GroupInvitationJoinView(link: link).id(link.id) }
            else { CommunityJoinEntryView() }
        }
        .onChange(of: state.personalPresentationScope) { state.groupInvitationsScope = nil }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { state.setPhoneForeground(false) }
            if phase == .active { state.setPhoneForeground(true); presentPendingFileImport() }
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL { openIncomingURL(url) }
        }
    }

    private func openIncomingURL(_ url: URL) {
        if url.isFileURL {
            guard url.pathExtension.lowercased() == "zip" else { return }
            let generation = UUID()
            fileImportGeneration = generation
            pendingFileImport = nil
            let fence = state.connection != nil ? state.presentationPublicationFence() : nil
            Task {
                await state.startUsingBasstok()
                guard generation == fileImportGeneration, fence.map(state.canPublishPresentation) ?? true else { return }
                guard state.initialAccess == .ready, state.canImportPrivateChatHistory else {
                    state.notice = AppNotice(style: .information, title: "Finish sign-in",
                        message: "Finish signing in to Basstok, then open your chat export again.", retryable: false)
                    return
                }
                pendingFileImport = PrivateChatImportRequest(state: state, file: url)
                presentPendingFileImport()
            }
            return
        }
        if CommunicationEntryTarget.recognizes(url) {
            guard let target = CommunicationEntryTarget.parse(url), communicationRequest == nil else { return }
            let generation = UUID()
            communicationGeneration = generation
            let fence = state.connection != nil ? state.presentationPublicationFence() : nil
            Task {
                await state.startUsingBasstok()
                guard generation == communicationGeneration, state.initialAccess == .ready,
                      fence.map(state.canPublishPresentation) ?? true, canPresentCommunication else { return }
                communicationRequest = CommunicationEntryRequest(target, state: state)
            }
            return
        }
        if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "invitation_token" }) == true {
            state.openGroupInvitation(url)
            return
        }
        guard let contact = BasstokContactAddress(url) else {
            state.openRecoveryLink(url)
            return
        }
        let sourceContextID = state.isAuthenticated ? state.sessionAuthorizationContextID : nil
        Task {
            await state.startUsingBasstok()
            guard state.initialAccess == .ready, state.isAuthenticated, !state.phoneVerificationRequired,
                  !state.accountPresentationUnavailable, !state.isCommunityContext,
                  sourceContextID == nil || sourceContextID == state.sessionAuthorizationContextID else { return }
            state.cancelActivityPushNavigation()
            state.selectedTab = .messages
            state.requestedMessageContact = contact
        }
    }

    private var canPresentCommunication: Bool {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }.flatMap(\.windows).filter(\.isKeyWindow)
        return windows.count == 1 && windows[0].rootViewController?.presentedViewController == nil
    }

    private func presentPendingFileImport() {
        guard let request = pendingFileImport else { return }
        guard request.isCurrent(in: state) else { pendingFileImport = nil; return }
        guard scenePhase == .active else { return }
        pendingFileImport = nil
        guard canPresentCommunication, state.presentedPrivateChatImport == nil else {
            state.notice = AppNotice(style: .information, title: "Open your chat export again",
                message: "Close the current screen in Basstok, then open the export again.", retryable: false)
            return
        }
        state.presentedPrivateChatImport = request
    }
}


private struct UnavailableAccountView: View {
    @Environment(AppState.self) private var state
    @State private var showsAccounts = false

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                SwiftUI.Label(localized("Account unavailable"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(localized("This account’s address isn’t available right now. Your saved access is still on this device. Try again or open another account."))
            } actions: {
                Button(localized("Try again")) {
                    guard let origin = state.connection?.baseURL else { return }
                    Task { await state.connect(to: origin.absoluteString) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.phase == .connecting)
                .accessibilityIdentifier("retry-unavailable-account")
                Button(localized("Accounts")) { showsAccounts = true }
                if state.hasAccountDeletionReceipt { AccountDeletionStatusButton() }
            }
            .navigationTitle(localized("Messages"))
            .sheet(isPresented: $showsAccounts) {
                NavigationStack {
                    BasstokPickerView()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button(localized("Done")) { showsAccounts = false }
                            }
                        }
                }
            }
        }
    }
}

extension View {
    // A presented account sheet, not its obscured root, owns account feedback.
    func noticeAlert(_ state: AppState, active: Bool = true) -> some View {
        alert(item: Binding(
            get: { active ? state.notice : nil },
            set: { state.notice = $0 }
        )) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message),
                  dismissButton: .default(Text(localized("OK"))) {
                      state.acknowledgeAccountDeletionNotice(notice.id)
                  })
        }
    }
}

private struct CommunityShell: View {
    private struct CallObservationContext: Equatable {
        let authorizationID: UUID
        let memberID: String?
    }
    private struct NativeCommunityDestination: Hashable {
        let origin: URL
        let accountID: String

        func matches(_ connection: AccountConnection?) -> Bool {
            connection?.baseURL == origin && connection?.accountID == accountID
        }
    }

    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var messagePath = NavigationPath([MessagesFolder.inbox])
    @State private var communityPath = NavigationPath([PostsCollectionDestination.all])
    @State private var postsTabReturnRevision: Int?
    @State private var followingReturn: NativeCommunityDestination?
    @State private var collectedPosts = TodayPresentation()
    @State private var nativeCommunityDestination: NativeCommunityDestination?
    @State private var activityPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    @State private var accountPath: [AccountNavigationDestination] = []
    @State private var expandedHomeDestination: StoryDestination?
    @State private var expandedMessageDestination: ChatDestination?
    @State private var expandedActivityDestination: ExpandedDestination?
    @State private var expandedSearchDestination: StoryDestination?
    @State private var phoneNumber = ""
    @State private var mailboxReader: MailboxReaderRoute?
    @State private var phoneReader: PhoneNotificationTarget?
    @State private var websiteRouteDepth: Int?
    @State private var websiteRouteScope: PersonalPresentation.Scope?
    @State private var websiteNavigationTask: Task<Void, Never>?

    var body: some View {
        primaryDestinations
        .sheet(isPresented: Binding(
            get: { state.showsAuthentication },
            set: { state.showsAuthentication = $0 }
        )) {
            AuthenticationView()
                .noticeAlert(state)
        }
        .sheet(isPresented: Binding(
            get: { state.showsAccount },
            set: { state.showsAccount = $0 }
        )) {
            Group {
                if state.isCommunityContext {
                    ChannelDetailsView(originatingTab: state.selectedTab, presentedAsSheet: true)
                } else {
                    AccountView(originatingTab: state.selectedTab)
                }
            }
            .noticeAlert(state)
        }
        .sheet(isPresented: Binding(
            get: { state.communityPostComposer.isPresented },
            set: { if !$0 { state.communityPostComposer.dismissSheet() } }
        )) {
            ContentComposerView(initialLabelID: state.selectedLabelID) { destination in
                state.communityPostComposer.dismissSheet()
                state.selectedTab = .home
                expandedHomeDestination = destination
                reconcileNativeCommunityDestination()
                communityPath.append(destination)
            }
        }
        .sheet(item: $mailboxReader) { route in
            NavigationStack {
                MailboxThreadView(destination: route.email, exact: true)
                    .toolbar { ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Close")) { mailboxReader = nil }
                    } }
            }
        }
        .onChange(of: state.personalPresentationScope) { mailboxReader = nil }
        .sheet(item: $phoneReader) { target in
            switch target {
            case let .text(id): PersonalTextReceiptView(recordID: id)
            case let .fax(id): PrivatePhoneFaxReceiptSheet(recordID: id)
            }
        }
        .onChange(of: state.personalPresentationScope) { phoneReader = nil; state.requestedPhoneDestination = nil }
        .onChange(of: state.personalPresentationScope) {
            if state.requestedWebsiteDestination?.authorizationID != state.sessionAuthorizationContextID {
                websiteNavigationTask?.cancel()
                state.requestedWebsiteDestination = nil
            }
            if websiteRouteScope != state.personalPresentationScope { clearWebsiteRoute() }
        }
        .onChange(of: state.requestedWebsiteDestination, initial: true) { _, request in
            websiteNavigationTask?.cancel()
            guard let request, request.authorizationID == state.sessionAuthorizationContextID,
                  request.target.isValid, state.isAuthenticated else { return }
            guard LinkedWebsiteAvailability.enabled else {
                state.requestedWebsiteDestination = nil
                return
            }
            let target = request.target
            let scope = state.personalPresentationScope
            let context = WebsiteReaderContext(state: state)
            let tab = state.selectedTab
            websiteNavigationTask = Task {
                guard let links = try? await state.withWebsiteReaderSession(admittedUnder: context, operation: { api in
                    try await api.linkedWebsites()
                }), let link = links.first(where: { $0.id == target.link_id && $0.generation == target.generation }),
                    link.hasSavedWebsiteSession, websiteReaderAddress(target.url, baseURL: link.base_url) == target.url,
                    state.requestedWebsiteDestination == request, scope == state.personalPresentationScope, tab == state.selectedTab,
                    context.permitsPublication(in: state), !Task.isCancelled else {
                    if !Task.isCancelled, state.requestedWebsiteDestination == request { state.requestedWebsiteDestination = nil }
                    return
                }
                state.requestedWebsiteDestination = nil
                guard !state.phoneVerificationRequired else { return }
                clearWebsiteRoute()
                state.selectedTab = .communities
                communityPath.append(WebsiteNotificationRoute(target: target, authorizationID: state.sessionAuthorizationContextID))
                websiteRouteDepth = communityPath.count
                websiteRouteScope = scope
            }
        }
        .onChange(of: state.requestedPhoneDestination, initial: true) { _, target in
            guard state.isAuthenticated, let target, target.isValid else { return }
            phoneReader = target
            state.requestedPhoneDestination = nil
        }
        .onChange(of: state.requestedEmailDestination, initial: true) { _, destination in
            guard state.isCommunityContext, let destination else { return }
            state.requestedEmailDestination = nil
            guard state.isAuthenticated, destination.mailbox.accountID == state.connection?.accountID,
                  destination.mailbox.mailboxID == state.member?.id else { return }
            mailboxReader = MailboxReaderRoute(email: destination, exact: true)
        }
        // Credentials rotate before the Member finishes loading. Observe both
        // so first sign-in starts delivery, while revocation still cancels it.
        .onChange(of: state.personalPresentation.callHistory.nativeCallRevision) { Task { await refreshIncomingCall() } }
        .task(id: CallObservationContext(
            authorizationID: state.sessionAuthorizationContextID,
            memberID: state.member?.id
        )) { await refreshIncomingCall() }
        .task(id: CallObservationContext(
            authorizationID: state.sessionAuthorizationContextID,
            memberID: state.member?.id
        )) { await state.refreshPushRegistration(requestPermission: scenePhase == .active) }
        .onOpenURL { url in
            guard !CommunicationEntryTarget.recognizes(url) else { return }
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "invitation_token" }) != true else { return }
            guard BasstokContactAddress(url) == nil else { return }
            let authorizationContextID = state.sessionAuthorizationContextID
            Task {
                if let destination = await state.handleIncomingURL(url) {
                    guard state.sessionAuthorizationContextID == authorizationContextID else {
                        return
                    }
                    switch destination {
                    case let .content(content):
                        expandedHomeDestination = content
                        communityPath = NavigationPath()
                        nativeCommunityDestination = nil
                        reconcileNativeCommunityDestination()
                        communityPath.append(content)
                    case let .chat(chat):
                        expandedMessageDestination = chat
                        messagePath = NavigationPath()
                        websiteRouteDepth = nil
                        websiteRouteScope = nil
                        messagePath.append(chat)
                    case let .email(email):
                        state.requestedEmailDestination = email
                        if !state.isCommunityContext { state.selectedTab = .email }
                    case let .phone(target):
                        state.requestedPhoneDestination = target
                    case let .website(target):
                        state.requestedWebsiteDestination = .init(target: target, authorizationID: state.sessionAuthorizationContextID)
                    }
                }
            }
        }
        .task(id: state.initialWelcomeRequest) { [request = state.initialWelcomeRequest] in
            guard let request else { return }
            defer { state.finishInitialWelcome(request) }
            let ordinary = NavigationPath([PostsCollectionDestination.all])
            guard communityPath == ordinary, let destination = await state.resolveInitialWelcome(request),
                  !Task.isCancelled, state.initialWelcomeRequest == request, communityPath == ordinary else { return }
            // The normal Channel remains immediately below its ordinary Story reader.
            var path = NavigationPath([PostsCollectionDestination.official])
            path.append(destination)
            communityPath = path
        }
        .onChange(of: state.sessionAuthorizationContextID) {
            resetAuthorizationScopedNavigation()
        }
        .onChange(of: state.selectedTab, initial: true) { _, tab in
            if state.isCommunityContext, tab == .messages, followingReturn == nil {
                state.selectedTab = .home
            }
            reconcileNativeCommunityDestination()
        }
        .onChange(of: state.phase, initial: true) { reconcileNativeCommunityDestination() }
        .onChange(of: state.connection) { reconcileNativeCommunityDestination() }
        .onChange(of: communityPath.count) { _, count in
            if let depth = websiteRouteDepth, count < depth {
                websiteRouteDepth = nil
                websiteRouteScope = nil
            }
        }
        .onChange(of: state.showsAccount) { _, shown in
            if shown { state.cancelActivityPushNavigation() }
        }
        .onChange(of: scenePhase, initial: true) { previous, phase in
            state.personalPresentation.privateMessageInbox.setRecoveryBackupForeground(phase == .active, in: state)
            guard phase == .active && previous != phase else { return }
            Task {
                await state.foregroundRefresh()
                await state.refreshPushRegistration(requestPermission: true)
            }
        }
        .onChange(of: state.requestedChatDestination, initial: true) { _, destination in
            guard let destination else { return }
            state.selectedTab = state.isCommunityContext ? .communityMessages : .messages
            expandedMessageDestination = destination
            messagePath = NavigationPath()
            websiteRouteDepth = nil
            websiteRouteScope = nil
            messagePath.append(destination)
            state.requestedChatDestination = nil
        }
        .onChange(of: state.requestedPushNavigation, initial: true) { _, request in
            guard let request, request.context == state.sessionAuthorizationContextID,
                  request.memberID == state.member?.id, state.isAuthenticated else { return }
            state.showsAccount = false
            switch request.destination {
            case let .content(destination):
                state.selectedTab = .activity
                expandedActivityDestination = .content(destination)
                activityPath = NavigationPath()
                activityPath.append(ActivityRoute.content(destination))
            case let .chat(destination):
                state.requestedChatDestination = destination
            case let .email(destination):
                state.requestedEmailDestination = destination
                if !state.isCommunityContext { state.selectedTab = .email }
            case let .phone(target):
                state.requestedPhoneDestination = target
            case let .website(target):
                state.requestedWebsiteDestination = .init(target: target, authorizationID: request.context)
            }
            state.requestedPushNavigation = nil
        }
    }

    private func clearWebsiteRoute() {
        guard let depth = websiteRouteDepth else { return }
        if communityPath.count >= depth { communityPath.removeLast(communityPath.count - depth + 1) }
        websiteRouteDepth = nil
        websiteRouteScope = nil
    }

    private func refreshIncomingCall() async {
        let authorizationContextID = state.sessionAuthorizationContextID
        guard !state.callRuntime.occupied, let memberID = state.currentMemberIdentity else { return }
        guard let calls = try? await state.calls() else { return }
        guard state.sessionAuthorizationContextID == authorizationContextID,
              state.currentMemberIdentity == memberID,
              !state.callRuntime.occupied
        else { return }
        if let next = calls.first(where: { call in
            call.status.isActive && call.participants.contains(where: {
                $0.member == memberID && !$0.joined
            })
        }) {
            if let opening = state.callOpening(.answer(next)) { await state.presentCall(opening) }
        }
    }

    private func resetAuthorizationScopedNavigation() {
        postsTabReturnRevision = nil
        accountPath = []
        collectedPosts.clear()
        messagePath = NavigationPath([MessagesFolder.inbox])
        nativeCommunityDestination = nil
        if followingReturn != nil ||
            (communityPath.isEmpty && (state.selectedTab == .communities || state.phase == .connecting)) {
            communityPath = NavigationPath()
        } else {
            communityPath = NavigationPath([PostsCollectionDestination.all])
        }
        websiteRouteDepth = nil
        websiteRouteScope = nil
        activityPath = NavigationPath()
        searchPath = NavigationPath()
        expandedHomeDestination = nil
        expandedMessageDestination = nil
        expandedActivityDestination = nil
        expandedSearchDestination = nil
        mailboxReader = nil
        phoneNumber = ""
        state.requestedChatDestination = nil
        state.requestedEmailDestination = nil
        if state.requestedPushNavigation?.context != state.sessionAuthorizationContextID {
            state.requestedPushNavigation = nil
        }
        reconcileNativeCommunityDestination()
    }

    private func navigationBinding<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding(get: { binding.wrappedValue }, set: {
            state.cancelActivityPushNavigation()
            binding.wrappedValue = $0
        })
    }

    // Only a native path pop invokes Back. A deliberate tab reselect
    // changes communityPath directly and retains its own transition completion.
    private var newsStackPath: Binding<NavigationPath> {
        Binding(get: { communityPath }, set: { path in
            guard path != communityPath else { return }
            state.cancelActivityPushNavigation()
            postsTabReturnRevision = nil
            if path.isEmpty, state.phase == .ready, let destination = nativeCommunityDestination,
               destination.matches(state.connection) {
                nativeCommunityDestination = nil
                followingReturn = state.hasPersonalDestination ? destination : nil
                state.selectedTab = .communities
                communityPath = path
                if followingReturn != nil {
                    Task {
                        defer { if followingReturn == destination { followingReturn = nil } }
                        guard followingReturn == destination, destination.matches(state.connection),
                              state.selectedTab == .communities else { return }
                        await state.leaveCommunity()
                    }
                }
            } else {
                communityPath = path
            }
        })
    }

    private func reconcileNativeCommunityDestination() {
        if state.isCommunityContext, state.selectedTab == .home, state.phase == .ready,
           !state.accountPresentationUnavailable, let connection = state.connection {
            let destination = NativeCommunityDestination(origin: connection.baseURL, accountID: connection.accountID)
            guard nativeCommunityDestination != destination else { return }
            nativeCommunityDestination = destination
            communityPath = NavigationPath()
            communityPath.append(destination)
        } else if state.selectedTab == .communities || state.selectedTab.primaryDestination != .communities || !state.isCommunityContext {
            if nativeCommunityDestination != nil { communityPath = NavigationPath() }
            nativeCommunityDestination = nil
        }
    }

    private func openCollectedNativePost(_ post: CollectedNativePost) {
        if let request = state.initialWelcomeRequest { state.finishInitialWelcome(request) }
        let target = post.source.connection
        let destination = StoryDestination(contentID: post.content.id, commentID: nil, readContext: post.source.readContext)
        if !post.source.readContext.isMembership {
            state.seedContentSummary(post.content, for: destination)
            communityPath.append(destination)
            return
        }
        if state.connection?.baseURL == target.baseURL, state.connection?.accountID == target.accountID {
            state.seedContentSummary(post.content, for: destination)
            communityPath.append(destination)
            return
        }
        let fence = state.presentationPublicationFence()
        Task {
            // The collection read never activates another Account. Deliberately
            // opening this exact native result reuses ordinary saved membership.
            guard state.canPublishPresentation(fence), !Task.isCancelled else { return }
            await state.openCommunity(target)
            guard !Task.isCancelled, state.phase == .ready, state.isAuthenticated,
                  !state.phoneVerificationRequired, state.connection?.baseURL == target.baseURL,
                  state.connection?.accountID == target.accountID else { return }
            reconcileNativeCommunityDestination()
            state.seedContentSummary(post.content, for: destination)
            communityPath.append(destination)
        }
    }

    private func activatePrimaryDestination(_ destination: AppTab, reselecting: Bool = false) {
        if destination == .contacts || state.selectedTab == .contacts {
            accountPath = []
        }
        _ = state.selectPrimaryDestination(destination,
            reselecting: reselecting && !UIAccessibility.isReduceMotionEnabled)
    }

    private var primaryDestinations: some View {
        TabView(selection: Binding(
            get: { state.selectedTab.primaryDestination },
            set: { activatePrimaryDestination($0) }
        )) {
            Tab(value: .communities) {
                communityDestinations
            } label: {
                destinationLabel(localized("News"), systemImage: "newspaper")
            }
            Tab(value: .messages) {
                if state.phoneVerificationRequired { PhoneVerificationView().id(state.sessionAuthorizationContextID) }
                else if !state.isCommunityContext {
                    MessagesView(path: navigationBinding($messagePath), expandedSelection: navigationBinding($expandedMessageDestination),
                        websiteRouteDepth: .constant(nil))
                        .id(state.sessionAuthorizationContextID)
                }
            } label: {
                destinationLabel(localized("Messages"), systemImage: "message")
            }
            .badge(state.isCommunityContext ? 0 : state.notificationUnreadCounts?.messages ?? 0)
            if state.showsTelephoneTab {
                Tab(value: .phone) {
                    PhoneToolsView(number: $phoneNumber)
                        .id(state.sessionAuthorizationContextID)
                } label: {
                    destinationLabel(localized("Phone"), systemImage: "phone")
                }
            }
            Tab(value: .email) {
                if !state.isCommunityContext { MailboxInboxView().id(state.sessionAuthorizationContextID) }
            } label: {
                destinationLabel(localized("Email"), systemImage: "envelope")
            }
            .badge(state.isCommunityContext ? 0 : state.notificationUnreadCounts?.emailBadgeCount ?? 0)
            Tab(value: .contacts) {
                if !state.isCommunityContext {
                    ContactsView(path: $accountPath)
                        .id(state.sessionAuthorizationContextID)
                }
            } label: {
                accountDestinationLabel
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .background(NativeTabReselection {
            activatePrimaryDestination(state.selectedTab.primaryDestination, reselecting: true)
        })
        .task(id: state.personalPresentationScope) {
            // Channel identity reuses this owner's assigned address on cold
            // return, without requiring a visit to Email or My Card first.
            guard !state.isCommunityContext, state.isAuthenticated,
                  state.personalPresentation.myCardFacts(scope: state.personalPresentationScope).email == nil else { return }
            _ = try? await state.managedEmail()
        }
        .task(id: "\(state.sessionAuthorizationContextID):\(state.personalPresentation.revision):\(state.isCommunityContext):\(state.member?.avatar?.id ?? "")") {
            guard !state.isCommunityContext, let member = state.member, member.avatar != nil else { return }
            _ = await state.memberAvatarImage(id: member.id, maximumPixels: 160)
        }
        .onChange(of: state.showsTelephoneTab) { _, available in
            if !available && state.selectedTab == .phone {
                state.selectedTab = .messages
            }
        }
    }

    private var awaitingFollowingPresentation: Bool {
        if followingReturn != nil {
            return state.isCommunityContext || !state.isAuthenticated || state.selectedTab != .communities
        }
        // The covered parent belongs to the personal session on Back. Keep
        // other-account rows out of the native transition snapshot.
        return state.isCommunityContext && state.selectedTab == .home &&
            (state.phase == .connecting || state.hasPersonalDestination)
    }

    @ViewBuilder
    private var communityDestinations: some View {
        if state.phoneVerificationRequired { PhoneVerificationView().id(state.sessionAuthorizationContextID) }
        else { switch state.selectedTab {
        // Personal tab changes
        // preserve this stack and its bounded reader presentation. Scope and
        // authorization changes still reset navigation above.
        case .communities, .home, .messages, .phone, .email, .contacts:
            NavigationStack(path: newsStackPath) {
                Group {
                    CommunitiesView(path: navigationBinding($communityPath),
                        transitioningAccount: awaitingFollowingPresentation,
                        websiteEntered: { context in
                        guard context.permitsPublication(in: state), !communityPath.isEmpty, websiteRouteDepth == nil else { return }
                        websiteRouteDepth = communityPath.count
                        websiteRouteScope = context.scope
                    }, openNativePost: openCollectedNativePost, collectedPosts: collectedPosts)
                    .id(state.sessionAuthorizationContextID)
                    .background(NativeTabReturnOnAppearance {
                        guard let revision = postsTabReturnRevision else { return }
                        postsTabReturnRevision = nil
                        guard revision == state.postsNavigationRevision,
                              state.selectedTab == .communities, !state.accountPresentationUnavailable,
                              state.isAuthenticated, communityPath.isEmpty else { return }
                        withAnimation { communityPath = NavigationPath([PostsCollectionDestination.all]) }
                    })
                }
                .navigationDestination(for: NativeCommunityDestination.self) { destination in
                    if destination.matches(state.connection), !state.accountPresentationUnavailable {
                        HomeView(path: navigationBinding($communityPath), expandedSelection: navigationBinding($expandedHomeDestination))
                            .id(state.sessionAuthorizationContextID)
                    } else if state.phase == .connecting {
                        // No old-owner content or transient access-error screen
                        // while the exact new destination is being admitted.
                        Color.clear
                    } else {
                        CommunityAccessPlaceholder()
                    }
                }
                .navigationDestination(for: StoryDestination.self) { destination in
                    ContentDetailView(destination: destination)
                        .id(state.sessionAuthorizationContextID)
                }
            }
            .onChange(of: state.postsNavigationRevision) {
                guard state.selectedTab.primaryDestination == .communities else { return }
                followingReturn = nil
                expandedHomeDestination = nil
                websiteRouteDepth = nil
                websiteRouteScope = nil
                let replay = state.primaryDestinationWasReselected && !state.isCommunityContext &&
                    !collectedPosts.confirmsEmpty(in: state) &&
                    communityPath == NavigationPath([PostsCollectionDestination.all])
                postsTabReturnRevision = replay ? state.postsNavigationRevision : nil
                // A repeated tap can reveal Following and return once the native
                // pop completes. It never leaves a second persistent tab state.
                withAnimation {
                    if replay { communityPath = NavigationPath() }
                    else if state.isCommunityContext, let nativeCommunityDestination {
                        communityPath = NavigationPath([nativeCommunityDestination])
                    } else {
                        communityPath = collectedPosts.confirmsEmpty(in: state)
                            ? NavigationPath() : NavigationPath([PostsCollectionDestination.all])
                    }
                }
            }
        case .communityMessages:
            MessagesView(path: navigationBinding($messagePath), expandedSelection: navigationBinding($expandedMessageDestination),
                websiteRouteDepth: .constant(nil))
                .id(state.sessionAuthorizationContextID)
        case .search:
            SearchView(path: navigationBinding($searchPath), expandedSelection: navigationBinding($expandedSearchDestination))
                .id(state.sessionAuthorizationContextID)
        case .activity:
            ActivityView(path: navigationBinding($activityPath), expandedSelection: navigationBinding($expandedActivityDestination))
                .id(state.sessionAuthorizationContextID)
        }
        }
    }

    private func destinationLabel(_ title: String, systemImage: String) -> some View {
        SwiftUI.Label(title, systemImage: systemImage)
    }

    // Tab bars accept native images. Rasterize the existing avatar renderer
    // from its current decoded owner; no second image or loading cache.
    // Current native uploads have creation chronology; generated portraits
    // omit it. This presentation hint leaves older undated supplied photos on
    // the system icon; it establishes neither origin nor authority.
    private var accountTabPhoto: UIImage? {
        guard !state.isCommunityContext, let member = state.member, let avatar = member.avatar,
              let metadata = state.assetMetadata(avatar.id), metadata.createdAt != nil,
              let photo = state.cachedMemberAvatar(id: member.id, maximumPixels: 1) else { return nil }
        let renderer = ImageRenderer(content: AvatarView(name: state.ownProfileName,
            identity: member.id, size: 26, image: photo))
        renderer.scale = displayScale
        return renderer.uiImage?.withRenderingMode(.alwaysOriginal)
    }

    private var accountDestinationLabel: some View {
        SwiftUI.Label {
            Text(localized("Account"))
        } icon: {
            if let photo = accountTabPhoto { Image(uiImage: photo).renderingMode(.original) }
            else { Image(systemName: "person.crop.circle") }
        }
    }
}

// A selected-tab tap belongs to the
// same ordinary entry operation as a different-tab tap. UIKit's automatic pop
// would otherwise race that operation and expose Mailboxes/Following/Folders.
// Intercept only reselection; SwiftUI still owns tabs, navigation and transitions.
private struct NativeTabReselection: UIViewControllerRepresentable {
    let activate: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.activate = activate
        controller.attach()
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.detach() }

    final class Controller: UIViewController, UITabBarControllerDelegate {
        var activate: () -> Void = {}
        private weak var observedTabs: UITabBarController?
        // NSObject asks about optional callbacks outside Swift actor isolation.
        // Only native containment changes this weak forwarding reference.
        nonisolated(unsafe) private weak var originalDelegate: (any UITabBarControllerDelegate)?

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil { detach() } else { attach() }
        }
        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            attach()
        }
        override func viewWillLayoutSubviews() {
            super.viewWillLayoutSubviews()
            attach()
        }

        func attach() {
            if let observedTabs, observedTabs.delegate === self { return }
            var ancestor = parent
            while let owner = ancestor {
                if let tabs = findTabs(in: owner) {
                    detach()
                    originalDelegate = tabs.delegate
                    observedTabs = tabs
                    tabs.delegate = self
                    return
                }
                ancestor = owner.parent
            }
        }
        private func findTabs(in owner: UIViewController) -> UITabBarController? {
            if let tabs = owner as? UITabBarController { return tabs }
            for child in owner.children where child !== self {
                if let tabs = findTabs(in: child) { return tabs }
            }
            return nil
        }
        func detach() {
            if let observedTabs, observedTabs.delegate === self { observedTabs.delegate = originalDelegate }
            observedTabs = nil
            originalDelegate = nil
        }

        func tabBarController(_ tabs: UITabBarController, shouldSelect viewController: UIViewController) -> Bool {
            if tabs.selectedViewController === viewController { activate(); return false }
            return originalDelegate?.tabBarController?(tabs, shouldSelect: viewController) ?? true
        }
        func tabBarController(_ tabs: UITabBarController, shouldSelectTab tab: UITab) -> Bool {
            if tabs.selectedTab?.identifier == tab.identifier { activate(); return false }
            return originalDelegate?.tabBarController?(tabs, shouldSelectTab: tab) ?? true
        }

        // Preserve SwiftUI's remaining optional UIKit delegate behavior.
        nonisolated override func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            return originalDelegate?.responds(to: selector) ?? false
        }
        nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
            originalDelegate
        }
    }
}
