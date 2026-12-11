import AVFoundation
import Combine
import ContactsUI
import ReplayKit
import SwiftUI


// This is presentation only. PhoneRuntime and CallKit retain the call, including
// when its cover is minimized or its original dial workspace is underneath it.
private struct ForegroundPhoneDestination: Identifiable {
    let phone: ForegroundPhone
    var id: ObjectIdentifier { ObjectIdentifier(phone) }
}

private extension ForegroundPhone {
    var needsCallPresentation: Bool {
        (!closed || cleanupFailed) &&
            (call != nil || outgoingNumber != nil || message != nil || cleanupFailed)
    }
}

struct ForegroundPhonePresentation: ViewModifier {
    @Environment(AppState.self) private var state
    @State private var presented: ForegroundPhoneDestination?

    private var current: ForegroundPhoneDestination? {
        guard let phone = state.foregroundPhone,
              phone.needsCallPresentation || (!phone.closed && phone.lastDial != nil && state.phoneSystem.hasTelephoneCall) else { return nil }
        return .init(phone: phone)
    }

    func body(content: Self.Content) -> some View {
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                if presented == nil, let current {
                    Button { present(current) } label: {
                        SwiftUI.Label(localized("Return to call"), systemImage: "phone.fill")
                            .frame(maxWidth: .infinity).padding(.vertical, 10)
                    }
                    .background(.bar)
                    .accessibilityIdentifier("return-to-phone-call")
                }
            }
            .fullScreenCover(item: $presented) { destination in
                ForegroundPhoneView(phone: destination.phone, minimize: { present(nil) })
            }
            .onChange(of: current?.id, initial: true) { _, _ in present(current) }
    }

    private func present(_ destination: ForegroundPhoneDestination?) {
        // Phone changes workspace directly. A modal slide makes a quick failed
        // attempt look like two unrelated screens, and retry must never remount it.
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { presented = destination }
    }
}


struct ForegroundPhoneView: View {
    @Environment(AppState.self) private var state
    let phone: ForegroundPhone
    var minimize: (() -> Void)? = nil
    @State private var speaker = false
    @State private var speakerFailed = false
    @State private var showsPlan = false
    @State private var showsKeypad = false
    @State private var retry: Task<Void, Never>?
    @State private var retryID: UUID?
    @State private var attemptDwell: Task<Void, Never>?
    @State private var attemptDwellExpired = false
    @State private var retainedNumber: String?
    @State private var retainedIdentity: PhoneOutgoingIdentity?
    @State private var recipientSearch = RecipientSearch()
    @State private var selectedContact: KeypadContactDestination?

    private var currentNumber: String? {
        phone.outgoingNumber ?? phone.call?.remoteAddress ?? phone.failedNumber ?? phone.lastDial?.number
    }
    private var currentIdentity: PhoneOutgoingIdentity? {
        guard !phone.closed, phone.call?.direction != .incoming else { return nil }
        if let identity = phone.outgoingIdentity { return identity }
        if let dial = phone.lastDial, case let .preview(reviewed) = dial.source { return reviewed.outgoingIdentity }
        return nil
    }
    private var terminal: Bool {
        (phone.message != nil || phone.cleanupFailed || phone.hasOwnedAttempt) &&
            phone.call == nil && phone.outgoingNumber == nil
    }
    private var holdsAttemptPresentation: Bool {
        guard !phone.closed, !phone.cleanupFailed, !phone.live, phone.lastDial != nil,
              !terminal || phone.connectionFailed else { return false }
        // Even a failure received before the first rendered frame starts with
        // the attempt. An already shown, ended call keeps its original clock.
        guard let began = phone.attemptFirstShownAt else { return true }
        return !attemptDwellExpired && ContinuousClock.now < began.advanced(by: .milliseconds(1200))
    }
    private var finished: Bool { terminal && retry == nil && !holdsAttemptPresentation }
    private var audioAvailable: Bool {
        !finished && retry == nil && !phone.closed && phone.audioPreparationAttempt != nil &&
            state.phoneSystem.controlIdentity(for: phone) != nil && state.phoneSystem.audio.active
    }
    private var canReadCallContacts: Bool {
        !phone.closed && state.privateContacts.canRead && state.phoneRuntime.owner === phone && state.phoneRuntime.isSelected
    }
    private var recipientContext: RecipientSearch.Context {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: currentNumber ?? "", contactsRevision: state.privateContacts.revision, kind: .call)
    }
    private var recipient: KeypadRecipient? {
        guard !phone.closed else { return nil }
        guard canReadCallContacts else { return nil }
        if recipientSearch.context == recipientContext, !recipientSearch.busy, !recipientSearch.failed {
            guard let number = currentNumber, let entry = recipientSearch.exactCallRecipient(in: recipientContext) else { return nil }
            return .init(number: number, entry: entry)
        }
        if let known = phone.lastDial?.recipient,
           known.matches(number: currentNumber, owner: state.currentMemberIdentity) { return known }
        guard let number = currentNumber, let entry = recipientSearch.exactCallRecipient(in: recipientContext) else { return nil }
        return .init(number: number, entry: entry)
    }
    private var contact: KeypadContact? {
        guard canReadCallContacts else { return nil }
        return .resolve(recipient: recipient, number: currentNumber, owner: state.currentMemberIdentity,
            verifiedNumber: state.verifiedPhoneNumber)
    }
    private var contactName: String? {
        if let contact { return contact.callDisplayName(ownName: state.ownDisplayName) }
        return recipient?.displayName
    }
    private var contactScope: KeypadContactScope {
        .init(scope: state.personalPresentationScope, originatingTab: state.selectedTab,
            authorizationID: state.sessionAuthorizationContextID)
    }
    private var remainingMinutes: UInt64? {
        guard !phone.closed, phone.call?.direction != .incoming,
              let dial = phone.lastDial, case let .preview(preview) = dial.source,
              preview.trial == nil, case let .basstok(_, usage, _, _) = preview.allowance,
              !usage.reconciliationRequired else { return nil }
        // This is the server's Account balance, never maximum_connected_seconds
        // (a call ceiling) or a conversion of retail currency/rate.
        return usage.current?.callingMinutesAvailable
    }

    private var workspaceSurface: some View {
        Group {
            if phone.closed && !phone.needsCallPresentation { Color.clear }
            else { callWorkspace }
        }
        .background {
            LinearGradient(colors: [Color(uiColor: .systemGray3), Color(uiColor: .systemGray5),
                                    Color(uiColor: .systemGray6)], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
        }
        .preferredColorScheme(.dark)
        .foregroundStyle(.primary)
        .toolbar(.hidden, for: .navigationBar, .tabBar)
        .interactiveDismissDisabled()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("foreground-phone-call")
    }

    private var observedWorkspace: some View {
        workspaceSurface
        .onAppear {
            speaker = audioAvailable && state.phoneSystem.speakerEnabled
            retainedNumber = phone.closed ? nil : currentNumber
            retainedIdentity = currentIdentity
            paceAttemptPresentation()
        }
        .onChange(of: currentNumber) { _, number in if !phone.closed, let number { retainedNumber = number } }
        .onChange(of: currentIdentity) { _, identity in if let identity { retainedIdentity = identity } }
        .onChange(of: phone.closed) { _, closed in
            if closed {
                retainedNumber = nil; retainedIdentity = nil; selectedContact = nil
                recipientSearch.clear()
                showsPlan = false; showsKeypad = false; speaker = false; speakerFailed = false
                retry?.cancel(); retry = nil; retryID = nil
                finishAttemptPresentation()
            }
        }
        .onChange(of: phone.attemptFirstShownAt) { _, _ in paceAttemptPresentation() }
        .onChange(of: phone.live) { _, live in if live { finishAttemptPresentation() } }
        .onChange(of: finished) { _, finished in if finished { showsKeypad = false; speaker = false } }
        .onChange(of: audioAvailable) { _, available in speaker = available && state.phoneSystem.speakerEnabled }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) { _ in
            speaker = audioAvailable && state.phoneSystem.speakerEnabled
        }
        .task(id: recipientContext) {
            let requested = recipientContext
            guard canReadCallContacts, PhoneCall.validNumber(requested.query) else {
                recipientSearch.clear(); return
            }
            await recipientSearch.load(requested, stillCurrent: {
                canReadCallContacts && requested == recipientContext
            }) { query, cursor, limit in
                try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit)
            }
        }
        .onChange(of: canReadCallContacts) { _, allowed in
            if !allowed { recipientSearch.clear(); selectedContact = nil }
        }
    }

    var body: some View {
        observedWorkspace
        .sheet(item: $selectedContact) { destination in
            NavigationStack {
                KeypadContactCard(destination: destination).toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(localized("Done")) { selectedContact = nil }
                    }
                }
            }
        }
        .sheet(isPresented: $showsPlan) {
            NavigationStack {
                AccountPlanView().toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Done")) { showsPlan = false }
                    }
                }
            }
        }
        .alert(localized("Couldn’t change the audio output"), isPresented: $speakerFailed) {
            Button(localized("OK"), role: .cancel) {}
        }
        .onDisappear {
            showsKeypad = false
            recipientSearch.pauseCallLookup(recipientContext)
            retry?.cancel(); retry = nil; retryID = nil
            attemptDwell?.cancel(); attemptDwell = nil
        }
    }

    private func paceAttemptPresentation() {
        attemptDwell?.cancel(); attemptDwell = nil
        guard !phone.closed, !phone.cleanupFailed, !phone.live, phone.lastDial != nil else {
            attemptDwellExpired = true; return
        }
        let began = phone.markAttemptPresented()
        let deadline = began.advanced(by: .milliseconds(1200))
        guard ContinuousClock.now < deadline else { attemptDwellExpired = true; return }
        attemptDwellExpired = false
        attemptDwell = Task {
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, !phone.closed, phone.attemptFirstShownAt == began else { return }
            attemptDwellExpired = true
            attemptDwell = nil
        }
    }

    private func finishAttemptPresentation() {
        attemptDwell?.cancel(); attemptDwell = nil
        attemptDwellExpired = true
    }

    private var callWorkspace: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 0) {
                    callHeading
                    Spacer(minLength: 16)
                    callGuidance
                    Spacer(minLength: 16)
                    controls
                }
                .padding(.horizontal, 24).padding(.top, 36).padding(.bottom, 24)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var callHeading: some View {
        VStack(spacing: 7) {
            Group {
                if finished {
                    Text(localized(phone.connectionFailed || phone.cleanupFailed ? "Call Failed" : "Call Ended"))
                        .accessibilityIdentifier("phone-call-failed")
                } else if phone.held {
                    Text(localized("On Hold")).accessibilityIdentifier("phone-active-hold")
                } else if retry == nil, phone.live, let connectedAt = phone.connectedAt {
                    Text(connectedAt, style: .timer).monospacedDigit()
                        .accessibilityIdentifier("phone-active-duration")
                } else {
                    Text(localized(phone.call?.direction == .incoming && !phone.answering ? "Incoming call" : "Calling…"))
                        .accessibilityIdentifier("phone-active-status")
                }
            }.font(.title3).foregroundStyle(.secondary)
            if !phone.closed, let number = currentNumber ?? retainedNumber {
                Text(verbatim: contactName ?? (PhoneCall.validNumber(number) ? PhoneCall.displayNumber(number) : localized("Incoming call")))
                    .font(.largeTitle.weight(.semibold)).lineLimit(2).minimumScaleFactor(0.7)
                    .accessibilityIdentifier("phone-active-counterpart")
                if contactName != nil {
                    Text(verbatim: PhoneCall.displayNumber(number)).font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("phone-active-number")
                }
                let presentation = PhoneNumberPresentation(e164: number)
                PhoneNumberTypeCaption(presentation: presentation).lineLimit(2)
                    .accessibilityIdentifier("phone-active-number-metadata")
            } else { Text(" ").font(.largeTitle).accessibilityHidden(true) }
            Group {
                if !phone.closed, phone.call?.direction != .incoming,
                   let identity = currentIdentity ?? retainedIdentity, case .number = identity {
                    Text(identity.callingFrom).textSelection(.enabled)
                        .accessibilityIdentifier("phone-active-caller-id")
                } else { Text(" ").accessibilityHidden(true) }
            }.font(.caption).foregroundStyle(.secondary)
        }.multilineTextAlignment(.center)
    }

    private var callGuidance: some View {
        VStack(spacing: 12) {
            if phone.cleanupFailed { Text(localized("Couldn’t finish closing the call. Retry to restore call audio.")) }
            else if finished, let guidance = phone.failureGuidance { Text(guidance) }
            if BasstokDistribution.includesPaidOffer, finished && !phone.closed && phone.allowanceExhausted {
                Button(localized("View plan")) { showsPlan = true }.buttonStyle(.bordered)
            }
            if finished, phone.rejectedPersonalCallerID, state.hasPersonalCallerIDPreference {
                Button(localized("Use Basstok number"), action: switchFailedCallerID)
                    .buttonStyle(.bordered).disabled(retry != nil || !phone.canDial)
                    .accessibilityIdentifier("phone-failure-use-basstok-number")
            }
        }.font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
    }

    @ViewBuilder private var controls: some View {
        let identity = state.phoneSystem.controlIdentity(for: phone)
        if finished {
            VStack(spacing: 28) {
                nativeControlRow(identity: identity).hidden().accessibilityHidden(true)
                HStack(spacing: 44) {
                    if phone.cleanupFailed {
                        callControl("Retry", symbol: "arrow.clockwise") { phone.retryCleanup() }
                    } else {
                        callControl("Cancel", symbol: "xmark", action: cancel)
                            .accessibilityIdentifier("phone-failure-cancel").accessibilityValue("")
                        controlPlaceholder
                        if phone.lastDial != nil && !phone.allowanceExhausted && !phone.callerIDUnavailable {
                            callControl("Call Again", symbol: "phone.fill", tint: Color(uiColor: .systemGreen), action: callAgain)
                                .disabled(!phone.canRetry).accessibilityIdentifier("phone-failure-retry")
                        } else { controlPlaceholder }
                    }
                }
            }
        } else if phone.call?.direction == .incoming && !phone.answering && !phone.live {
            HStack(spacing: 64) {
                callControl("Ignore", symbol: "phone.down.fill", tint: Color(uiColor: .systemRed)) { state.phoneSystem.requestEnd(for: identity) }
                callControl("Answer", symbol: "phone.fill", tint: Color(uiColor: .systemGreen)) { state.phoneSystem.requestAnswer(for: identity) }
            }
        } else {
            VStack(spacing: 28) {
                if showsKeypad { PhoneKeypad(phone: phone, close: { showsKeypad = false }) }
                else { nativeControlRow(identity: identity) }
                HStack(spacing: 44) {
                    if showsKeypad { controlPlaceholder }
                    else {
                        Menu {
                            if let contact, contact.hasCard, let number = currentNumber {
                                Button(localized("Contact Info"), systemImage: "person.crop.circle") {
                                    selectedContact = .init(contact: contact, number: number, scope: contactScope)
                                }
                            }
                            if let minimize { Button(localized("Hide call"), systemImage: "chevron.down", action: minimize) }
                        } label: { callControlLabel("More", symbol: "ellipsis") }
                            .buttonStyle(.plain).disabled(contact?.hasCard != true && minimize == nil)
                            .accessibilityLabel(localized("More")).accessibilityIdentifier("phone-call-more")
                    }
                    callControl("End", symbol: "phone.down.fill", tint: Color(uiColor: .systemRed)) {
                        finishAttemptPresentation()
                        if retry != nil || terminal { cancel() }
                        else { state.phoneSystem.requestEnd(for: identity) }
                    }.accessibilityLabel(localized("End call")).accessibilityIdentifier("phone-end")
                    if showsKeypad {
                        Button(localized("Hide")) { showsKeypad = false }
                            .font(.body).frame(width: 76, height: 103)
                            .accessibilityLabel(localized("Hide keypad")).accessibilityIdentifier("phone-keypad-hide")
                    } else {
                        callControl("Keypad", symbol: "circle.grid.3x3.fill") { showsKeypad = true }
                            .disabled(phone.keypadAttempt == nil || retry != nil).accessibilityIdentifier("phone-keypad")
                    }
                }
            }
        }
    }

    private func cancel() {
        finishAttemptPresentation()
        retry?.cancel(); retry = nil; retryID = nil
        phone.clearMessage()
        state.phoneRuntime.clearMessage(for: phone)
    }

    private func switchFailedCallerID() {
        guard retry == nil, phone.rejectedPersonalCallerID, phone.canDial,
              state.foregroundPhone === phone, state.hasPersonalCallerIDPreference else { return }
        let context = state.sessionAuthorizationContextID
        let requested = UUID()
        retryID = requested
        retry = Task {
            defer { if retryID == requested { retry = nil; retryID = nil } }
            do {
                try await state.choosePhoneCallerID(.basstok)
                guard !Task.isCancelled, state.sessionAuthorizationContextID == context,
                      state.foregroundPhone === phone else { return }
                // Return to the dial. The user must deliberately review and
                // start the next call; changing preference never redials.
                cancel()
            } catch { /* Keep the actual caller-ID rejection on screen. */ }
        }
    }

    private func callAgain() {
        guard retry == nil, phone.canRetry else { return }
        showsKeypad = false; speaker = false
        phone.resetAttemptPresentation()
        paceAttemptPresentation()
        let requested = UUID()
        retryID = requested
        retry = Task {
            await state.phoneRuntime.retry(phone)
            if retryID == requested { retry = nil; retryID = nil }
        }
    }

    private var controlPlaceholder: some View {
        callControlLabel(" ", symbol: "circle").hidden().accessibilityHidden(true)
    }

    private func nativeControlRow(identity: SystemPhone.ControlIdentity?) -> some View {
        HStack(alignment: .top, spacing: 44) {
            callControl("Speaker", symbol: "speaker.wave.3.fill", selected: audioAvailable && speaker) {
                do { speaker = try state.phoneSystem.setSpeakerphone(!speaker, for: identity) }
                catch { speakerFailed = true }
            }.accessibilityIdentifier("phone-speaker").disabled(!audioAvailable)
            Group {
                if let minutes = remainingMinutes {
                    VStack(spacing: 8) {
                        Text(verbatim: minutes.formatted()).font(.system(size: 30).monospacedDigit())
                            .frame(width: 76, height: 76).modifier(PhoneCallButtonSurface())
                        Text(localized(minutes == 1 ? "minute left" : "minutes left")).font(.subheadline)
                            .multilineTextAlignment(.center)
                    }.frame(width: 76)
                        .accessibilityElement(children: .combine).accessibilityIdentifier("phone-call-remaining-minutes")
                } else { controlPlaceholder }
            }
            callControl(phone.held ? "Hold" : "Mute", symbol: phone.held ? "pause.fill" : "mic.slash.fill",
                        selected: phone.held || (phone.muteAvailable && phone.muted)) {
                if phone.held { changeHold(false, identity: identity) }
                else { state.phoneSystem.requestMute(!phone.muted, for: identity) }
            }
            .highPriorityGesture(LongPressGesture().onEnded { _ in
                if phone.holdAvailable && !phone.held { changeHold(true, identity: identity) }
            })
            .accessibilityAction(named: localized(phone.held ? "Resume" : "Hold")) {
                changeHold(!phone.held, identity: identity)
            }
            .accessibilityLabel(localized(phone.held ? "Resume call" : "Mute"))
            .accessibilityIdentifier("phone-mute").disabled(!phone.muteAvailable || phone.holding || retry != nil)
        }
    }

    private func changeHold(_ held: Bool, identity: SystemPhone.ControlIdentity?) {
        state.phoneSystem.requestHold(held, for: identity)
    }

    private func callControl(_ title: String, symbol: String, selected: Bool = false,
                             tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) { callControlLabel(title, symbol: symbol, selected: selected, tint: tint) }
            .buttonStyle(.plain).accessibilityLabel(localized(title))
            .accessibilityValue(tint == nil ? localized(selected ? "On" : "Off") : "")
    }

    private func callControlLabel(_ title: String, symbol: String, selected: Bool = false, tint: Color? = nil) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 30, weight: .regular))
                .foregroundStyle(selected ? Color(uiColor: .systemBackground) : .primary)
                .frame(width: 76, height: 76)
                .modifier(PhoneCallButtonSurface(selected: selected, tint: tint))
            Text(localized(title)).font(.subheadline)
        }.frame(width: 76)
    }
}






@preconcurrency import WebRTC

enum CallLaunch: Identifiable, Equatable, Sendable {
    case start(invitation: CallInvitation, media: CallMedia)
    case answer(BasstokCall)

    var media: CallMedia {
        switch self {
        case .start(_, let media): media
        case .answer(let call): call.media
        }
    }

    var id: String {
        switch self {
        case let .start(invitation, media): "start:\(invitation.id):\(media.rawValue)"
        case let .answer(call): "answer:\(call.ownerAccountID):\(call.id)"
        }
    }
}


// Presentation of one deliberately chosen record/endpoint, never a lookup by
// name or a claim that records sharing a phone number are the same person.
struct KeypadRecipient: Hashable, Sendable {
    let number: String
    let name: ContactDisplayName
    let target: ContactTarget
    var displayName: String { name.text }
    var savedReference: SavedContactReference? {
        if case .savedContact(let reference) = target { return reference }
        return name.source.savedReference
    }

    init(number: String, displayName: String, target: ContactTarget) {
        self.number = number; self.target = target
        if case .savedContact(let reference) = target { name = .init(text: displayName, source: .savedContact(reference)) }
        else { name = .init(text: displayName) }
    }
    init?(number: String, entry: ContactDirectoryEntry) {
        guard entry.isValid, entry.target == .phone(number),
              entry.secondaryValue != nil || entry.name.source.savedReference != nil else { return nil }
        self.number = number; target = entry.target; name = entry.name
    }

    // Match the saved card's title using only its supplied exact reference.
    // SavedContactAvatar already loads this record through the existing owner.
    // Explicit absence of a saved name replaces an older directory title.
    @MainActor func resolvedDisplayName(in state: AppState) -> String {
        guard let reference = savedReference,
              let details = state.privateContacts.cachedSavedPrivateContact(reference)?.contact.details else { return displayName }
        return details.displayName ?? PhoneCall.displayNumber(number)
    }

    func matches(number: String?, owner: MemberIdentity?) -> Bool {
        guard number == self.number, PhoneCall.validNumber(self.number), name.isValid,
              savedReference.map({ $0.isValid && $0.owner == owner }) ?? true else { return false }
        switch target {
        case .phone(let endpoint): return endpoint == self.number
        case .savedContact(let reference): return reference.isValid && reference.owner == owner
        default: return false
        }
    }
}

// Own-number presentation is private derived state, never a saved self-contact.
enum KeypadContact: Hashable {
    case myCard(owner: MemberIdentity, number: String)
    case recipient(KeypadRecipient)

    static func resolve(recipient: KeypadRecipient?, number: String?, owner: MemberIdentity?, verifiedNumber: String?) -> Self? {
        let selected = recipient.flatMap { $0.matches(number: number, owner: owner) ? $0 : nil }
        // Deliberately choosing a saved record must retain that exact identity,
        // even when its endpoint is also the owner's verified number.
        if let selected, case .savedContact = selected.target { return .recipient(selected) }
        if let number, let owner, number == verifiedNumber, PhoneCall.validNumber(number) {
            return .myCard(owner: owner, number: number)
        }
        return selected.map(Self.recipient)
    }

    var displayName: String {
        switch self {
        case .myCard: localized("My Card")
        case .recipient(let recipient): recipient.displayName
        }
    }
    func callDisplayName(ownName: String?) -> String? {
        // No known personal name: the call header already falls back to the
        // exact number, without duplicating it beneath a generic title.
        if case .myCard = self { return ownName }
        return displayName
    }
    @MainActor func dialDisplayName(in state: AppState) -> String {
        switch self {
        case .myCard: state.ownDisplayName ?? displayName
        case .recipient(let recipient): recipient.resolvedDisplayName(in: state)
        }
    }
    var hasCard: Bool {
        switch self {
        case .myCard: true
        case .recipient(let recipient):
            recipient.savedReference != nil
        }
    }
    func matches(number: String?, owner: MemberIdentity?, verifiedNumber: String?) -> Bool {
        switch self {
        case .myCard(let capturedOwner, let capturedNumber):
            guard let owner, owner == capturedOwner else { return false }
            return capturedNumber == number && capturedNumber == verifiedNumber && PhoneCall.validNumber(capturedNumber)
        case .recipient(let recipient): return recipient.matches(number: number, owner: owner)
        }
    }
}

struct KeypadContactScope: Equatable {
    let scope: PersonalPresentation.Scope
    let originatingTab: AppTab
    let authorizationID: UUID

    @MainActor func isCurrent(in state: AppState) -> Bool {
        state.privateContacts.canRead && scope == state.personalPresentationScope &&
            originatingTab == state.selectedTab && authorizationID == state.sessionAuthorizationContextID
    }
}

struct KeypadContactDestination: Hashable, Identifiable {
    var id: Self { self }
    let contact: KeypadContact
    let number: String
    let scope: KeypadContactScope
    func hash(into hasher: inout Hasher) {
        hasher.combine(contact); hasher.combine(number); hasher.combine(scope.authorizationID)
    }
}

private struct KeypadContactCard: View {
    @Environment(AppState.self) private var state
    let destination: KeypadContactDestination
    var body: some View {
        if destination.scope.isCurrent(in: state),
           destination.contact.matches(number: destination.number, owner: state.currentMemberIdentity,
               verifiedNumber: state.verifiedPhoneNumber) {
            switch destination.contact {
            case .myCard:
                MyContactCardView(originatingTab: destination.scope.originatingTab)
            case .recipient(let recipient):
                if let reference = recipient.savedReference {
                    SavedContactCard(reference: reference, scope: destination.scope.scope,
                        originatingTab: destination.scope.originatingTab)
                }
            }
        } else {
            ContentUnavailableView(localized("Account unavailable"), systemImage: "person.crop.circle.badge.exclamationmark")
        }
    }
}

private struct KeypadContactLink<Label: View>: View {
    @Environment(AppState.self) private var state
    let contact: KeypadContact
    let number: String?
    let scope: KeypadContactScope
    let identifier: String
    @Binding var destination: KeypadContactDestination?
    var showsDisclosure = false
    @ViewBuilder var label: Label

    var body: some View {
        if let number, scope.isCurrent(in: state),
           contact.matches(number: number, owner: state.currentMemberIdentity, verifiedNumber: state.verifiedPhoneNumber) {
            if contact.hasCard {
                Button { destination = .init(contact: contact, number: number, scope: scope) } label: {
                    HStack(spacing: 12) {
                        label.frame(maxWidth: showsDisclosure ? .infinity : nil, alignment: .leading)
                        if showsDisclosure {
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: showsDisclosure ? .infinity : nil)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityIdentifier(identifier)
            } else { label }
        }
    }
}

private struct KeypadPickerChoice: Equatable {
    let endpoint: SavedContactSelection
    let context: PrivateContactPickerContext
    let originatingTab: AppTab

    @MainActor func matches(number: String?, saving: PrivateContactPickerPresentation, state: AppState) -> Bool {
        guard context == saving.context, originatingTab == state.selectedTab,
              state.privateContacts.isCurrentPrivateContactPicker(context), endpoint.kind == .phone, let number else { return false }
        return PhoneDialNumber(endpoint.value,
            defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)).e164 == number
    }

    @MainActor func recipient(number: String?, saving: PrivateContactPickerPresentation, state: AppState) -> KeypadRecipient? {
        guard matches(number: number, saving: saving, state: state), let number,
              let saved = saving.savedSelection(matching: endpoint, state: state) else { return nil }
        let recipient = KeypadRecipient(number: number, displayName: saved.displayName ?? localized("Contact"),
            target: .savedContact(saved.reference))
        return recipient.matches(number: number, owner: state.currentMemberIdentity) ? recipient : nil
    }
}


@MainActor
final class KeypadNumberEditor: NSObject, UITextViewDelegate {
    private(set) weak var field: UITextView?
    var changed: ((String) -> Void)?
    var defaultRegion: String?

    func makeField() -> UITextView {
        let field = UITextView()
        field.delegate = self
        field.font = .preferredFont(forTextStyle: .largeTitle)
        field.adjustsFontForContentSizeCategory = true
        field.isScrollEnabled = false
        field.textContainerInset = .zero
        field.textContainer.lineFragmentPadding = 0
        field.textContainer.maximumNumberOfLines = 1
        field.textContainer.lineBreakMode = .byClipping
        field.textAlignment = .center
        field.textColor = .label
        field.backgroundColor = .clear
        field.keyboardType = .phonePad
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.smartInsertDeleteType = .no
        field.inputView = UIView(frame: .zero)
        field.inputAssistantItem.leadingBarButtonGroups = []
        field.inputAssistantItem.trailingBarButtonGroups = []
        field.accessibilityLabel = localized("Phone number")
        field.accessibilityIdentifier = "calls-number"
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.field = field
        return field
    }

    func insert(_ value: String) {
        guard let field else { return }
        let selection = field.selectedTextRange ?? field.textRange(from: field.endOfDocument, to: field.endOfDocument)
        guard let selection else { return }
        let range = NSRange(location: field.offset(from: field.beginningOfDocument, to: selection.start),
                            length: field.offset(from: selection.start, to: selection.end))
        guard textView(field, shouldChangeTextIn: range, replacementText: value) else { return }
        field.insertText(value)
        textViewDidChange(field)
    }

    func deleteBackward() {
        guard let field else { return }
        while field.selectedRange.length == 0, field.selectedRange.location > 0,
              " ()-.".contains((field.text as NSString).substring(with: NSRange(location: field.selectedRange.location - 1, length: 1))) {
            field.deleteBackward()
        }
        field.deleteBackward()
        textViewDidChange(field)
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange,
                  replacementText string: String) -> Bool {
        let value = textView.text ?? ""
        guard string.utf8.count <= 64, let selection = Range(range, in: value) else { return false }
        let result = value.replacingCharacters(in: selection, with: string)
        return result.utf8.count <= 64 && result.allSatisfy { "0123456789+*# ()-.".contains($0) }
    }

    func textViewDidChange(_ field: UITextView) {
        let edit = PhoneNumberEdit(field.text ?? "", selection: field.selectedRange, editing: true,
            defaultRegion: defaultRegion, annotateTrunk: true)
        if field.text != edit.display {
            field.text = edit.display
            field.selectedRange = edit.selection
        }
        changed?(edit.number)
    }
}

struct PhoneNumberPrefix: UIViewRepresentable {
    let text: String
    let font: UIFont

    static func makeLabel(text: String, font: UIFont) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = font
        label.textColor = .secondaryLabel
        label.textAlignment = .center
        label.numberOfLines = 1
        label.lineBreakMode = .byClipping
        label.accessibilityIdentifier = "phone-number-prefix"
        return label
    }

    func makeUIView(context: Context) -> UILabel { Self.makeLabel(text: text, font: font) }

    func updateUIView(_ label: UILabel, context: Context) {
        label.text = text
        label.font = font
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UILabel, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? ceil(uiView.intrinsicContentSize.width), height: 48)
    }
}

@MainActor
struct PhoneNumberLineLayout {
    let font: UIFont
    let prefixWidth: CGFloat
    let numberWidth: CGFloat

    init(display: String, prefix: String?, availableWidth: CGFloat, enlarged: Bool = false) {
        let preferred = enlarged ? UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: .systemFont(ofSize: 40))
            : UIFont.preferredFont(forTextStyle: .largeTitle)
        let measure = PhoneNumberPrefix.makeLabel(text: "", font: preferred)
        let spacing: CGFloat = prefix == nil ? 0 : 4
        func widths(_ font: UIFont) -> (prefix: CGFloat, number: CGFloat) {
            measure.font = font
            measure.text = prefix ?? ""
            let prefixWidth = prefix == nil ? 0 : ceil(measure.intrinsicContentSize.width)
            measure.text = display
            return (prefixWidth, ceil(measure.intrinsicContentSize.width) + 2)
        }
        var fitted = preferred
        let initial = widths(preferred)
        if initial.prefix + spacing + initial.number > availableWidth {
            var lower: CGFloat = 1
            var upper = preferred.pointSize
            for _ in 0..<12 {
                let pointSize = (lower + upper) / 2
                let candidate = preferred.withSize(pointSize)
                let measured = widths(candidate)
                if measured.prefix + spacing + measured.number <= availableWidth { lower = pointSize }
                else { upper = pointSize }
            }
            fitted = preferred.withSize(lower)
        }
        let measured = widths(fitted)
        font = fitted
        prefixWidth = measured.prefix
        numberWidth = measured.number
    }
}

struct KeypadNumberInput: UIViewRepresentable {
    @Binding var number: String
    let editor: KeypadNumberEditor
    var identifier = "calls-number"
    var defaultRegion: String? = nil
    let font: UIFont

    func makeCoordinator() -> KeypadNumberEditor { editor }

    func makeUIView(context: Context) -> UITextView {
        let field = editor.makeField()
        editor.defaultRegion = defaultRegion
        field.accessibilityIdentifier = identifier
        return field
    }

    func updateUIView(_ field: UITextView, context: Context) {
        let binding = $number
        editor.defaultRegion = defaultRegion
        editor.changed = { binding.wrappedValue = $0 }
        let display = PhoneDialNumber(number, defaultRegion: defaultRegion).annotatedDisplay
        field.font = font
        field.textContainerInset.top = max(0, (48 - (field.font?.lineHeight ?? 48)) / 2)
        field.textAlignment = .center
        if field.text != display {
            field.text = display
            field.selectedTextRange = field.textRange(from: field.endOfDocument, to: field.endOfDocument)
        }
    }

    static func dismantleUIView(_ field: UITextView, coordinator: KeypadNumberEditor) {
        field.resignFirstResponder()
        field.delegate = nil
        coordinator.changed = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? 388
        return CGSize(width: width, height: 48)
    }
}

struct PhoneNumberRows: View {
    let size: CGFloat
    var adaptsTextToSize = false
    let insert: (String) -> Void
    private static let keys: [(digit: String, letters: String)] = [
        ("1", ""), ("2", "ABC"), ("3", "DEF"),
        ("4", "GHI"), ("5", "JKL"), ("6", "MNO"),
        ("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ"),
        ("*", ""), ("0", "+"), ("#", "")
    ]

    var body: some View {
        ForEach(0..<4) { row in
            GridRow {
                ForEach(0..<3) { column in
                    let key = Self.keys[row * 3 + column]
                    if key.digit == "0" {
                        button(key)
                            .highPriorityGesture(LongPressGesture().onEnded { _ in insert("+") })
                            .accessibilityLabel(Text(verbatim: "0"))
                            .accessibilityHint(localized("Touch and hold to enter +."))
                            .accessibilityAction(named: Text(verbatim: "+")) { insert("+") }
                    } else { button(key) }
                }
            }
        }
    }

    private func button(_ key: (digit: String, letters: String)) -> some View {
        let textScale = adaptsTextToSize ? min(1, size / 64) : 1
        let digitFont: Font = textScale < 1 ? .system(size: 34 * textScale) : .largeTitle
        let lettersFont: Font = adaptsTextToSize && size < 56 ? .system(size: 11 * size / 56) : .caption2
        return Button { insert(key.digit) } label: {
            Text("\(Text(verbatim: key.digit).font(digitFont))\(Text(verbatim: key.letters.isEmpty ? "" : "\n" + key.letters).font(lettersFont))")
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 4 * textScale).frame(width: size).frame(minHeight: size)
                .background(Color(uiColor: .systemGray5), in: RoundedRectangle(cornerRadius: size / 2))
                .dynamicTypeSize(.large)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: key.letters.isEmpty ? key.digit : key.digit + " " + key.letters))
        .accessibilityIdentifier("calls-key-" + key.digit)
    }
}

// Shared by the dial and live call.
private struct PhoneNumberTypeCaption: View {
    let presentation: PhoneNumberPresentation

    var body: some View {
        Text(verbatim: presentation.metadata.numberType ?? "")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct KeypadNumberCaption: View {
    let presentation: PhoneNumberPresentation
    let destinationNotIncluded: Bool

    var body: some View {
        Group {
            if destinationNotIncluded {
                Text(localized("This number isn’t included"))
                    .accessibilityIdentifier("calls-destination-not-included")
            } else {
                PhoneNumberTypeCaption(presentation: presentation)
                    .accessibilityIdentifier("calls-number-metadata")
            }
        }
        .lineLimit(1)
    }
}


struct PhoneNumberDial<Accessory: View, Identity: View, Action: View>: View {
    @Environment(AppState.self) private var state
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var number: String
    let editor: KeypadNumberEditor
    var maximumKeySize: CGFloat = 80
    var fitsAvailableHeight = false
    var inputIdentifier = "calls-number"
    var deleteIdentifier = "calls-delete"
    var usesPhoneLayout = false
    var inlineAccessory = true
    var showsDefaultPrefixWhenEmpty = true
    var recipient: KeypadContact? = nil
    var recipientScope: KeypadContactScope? = nil
    var selectedContact: Binding<KeypadContactDestination?> = .constant(nil)
    var callInfo: (() -> Void)? = nil
    var infoLabel = "Call info"
    var infoIdentifier = "calls-info"
    var destinationNotIncluded = false
    var matches: [ContactDirectoryEntry] = []
    var matchesSelectable = true
    var matchQuery = ""
    var hasMoreMatches = false
    var chooseMatch: (ContactDirectoryEntry) -> Void = { _ in }
    var showMatches: (() -> Void)? = nil
    var keyFeedback: (String) -> Void = { _ in }
    var didEdit: () -> Void = {}
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var identity: Identity
    @ViewBuilder var action: Action
    @State private var availableWidth: CGFloat = 388
    @ScaledMetric(relativeTo: .caption) private var metadataHeight: CGFloat = 20

    var body: some View {
        let keySize = max(44, min(maximumKeySize, (availableWidth - 44) / 3))
        let prefix = number.hasPrefix("+") ? nil : PhoneDialNumber.callingPrefix(verifiedNumber: state.verifiedPhoneNumber)
        let defaultRegion = PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)
        let dial = PhoneDialNumber(number, defaultRegion: defaultRegion)
        let display = dial.annotatedDisplay
        let presentation = PhoneNumberPresentation(e164: dial.e164)
        let showsPrefix = !number.isEmpty && prefix != nil
        let metadataLines = usesPhoneLayout && dynamicTypeSize.isAccessibilitySize ? 2 : 1
        VStack(spacing: usesPhoneLayout ? 4 : fitsAvailableHeight ? 8 : 16) {
            GeometryReader { geometry in
                let entryWidth = max(1, geometry.size.width - (inlineAccessory ? 2 * (44 + 8) : 0))
                let line = PhoneNumberLineLayout(display: number.isEmpty && showsDefaultPrefixWhenEmpty ? prefix ?? "" : display,
                    prefix: showsPrefix ? prefix : nil, availableWidth: entryWidth, enlarged: usesPhoneLayout)
                HStack(spacing: 8) {
                    if inlineAccessory { Color.clear.frame(width: 44, height: 44).accessibilityHidden(true) }
                    HStack(spacing: 4) {
                        if showsPrefix, let prefix {
                            PhoneNumberPrefix(text: prefix, font: line.font)
                                .frame(width: line.prefixWidth, height: 48)
                        }
                        KeypadNumberInput(number: $number, editor: editor, identifier: inputIdentifier,
                            defaultRegion: defaultRegion, font: line.font)
                            .frame(width: number.isEmpty ? min(entryWidth, max(48, line.numberWidth)) : line.numberWidth, height: 48)
                            .overlay {
                                if number.isEmpty, showsDefaultPrefixWhenEmpty, let prefix {
                                    PhoneNumberPrefix(text: prefix, font: line.font).allowsHitTesting(false)
                                }
                            }
                    }
                    .frame(width: entryWidth, height: 48)
                    if inlineAccessory { accessory.frame(width: 44, height: 44) }
                }
                .frame(width: geometry.size.width, height: 48)
            }
            .frame(height: 48)
            if usesPhoneLayout {
                matchingContacts(presentation: presentation, dial: dial)
            } else {
                HStack(alignment: .center, spacing: 6) {
                    VStack(spacing: 2) {
                        if let recipient, let recipientScope {
                            KeypadContactLink(contact: recipient, number: dial.e164, scope: recipientScope,
                                identifier: "calls-recipient-contact", destination: selectedContact) {
                                Text(verbatim: recipient.displayName).font(.subheadline)
                                    .foregroundStyle(recipient.hasCard ? Color.accentColor : Color.primary)
                                    .multilineTextAlignment(.center).lineLimit(2)
                                    .accessibilityIdentifier("calls-recipient-name")
                            }.buttonStyle(.plain)
                        }
                        let numberMetadata = presentation.dialSummary(
                            isVerifiedOwnerNumber: dial.e164 != nil && dial.e164 == state.verifiedPhoneNumber,
                            includeAllocation: false)
                        HStack(spacing: 6) {
                            if !numberMetadata.isEmpty {
                                Image(systemName: presentation.symbolName).accessibilityHidden(true)
                            }
                            Text(verbatim: numberMetadata).multilineTextAlignment(.leading)
                                .accessibilityIdentifier("calls-number-metadata")
                        }
                        .lineLimit(metadataLines)
                    }
                    callInfoButton
                }
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: metadataHeight)
            }
            identity
            if fitsAvailableHeight {
                // The grid receives only the height left by the number, metadata
                // and caller's status. Preserve touch sizes; shorter viewports scroll.
                GeometryReader { geometry in
                    let minimumSize = min(60, keySize)
                    let fittedSize = max(minimumSize, min(keySize, (geometry.size.height - 4 * 12) / 5))
                    let spacing = max(0, min(12, (geometry.size.height - 5 * fittedSize) / 4))
                    keypad(size: fittedSize, spacing: spacing)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
                .frame(minHeight: 5 * min(60, keySize))
            } else {
                keypad(size: keySize, spacing: 8)
            }
        }
        .frame(maxWidth: 388)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
    }

    private func matchingContacts(presentation: PhoneNumberPresentation, dial: PhoneDialNumber) -> some View {
        // Match and type share the original metadata region. The grid receives
        // the remaining viewport, without another status row above it.
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Group {
                    if let recipient, let recipientScope, recipient.hasCard {
                        let name = recipient.dialDisplayName(in: state)
                        KeypadContactLink(contact: recipient, number: dial.e164,
                            scope: recipientScope, identifier: "calls-recipient-contact", destination: selectedContact) {
                            KeypadMatchRow(name: name, number: dial.e164 ?? number,
                                query: dial.e164 ?? matchQuery, numberType: presentation, destinationNotIncluded: destinationNotIncluded,
                                contact: recipient, scope: recipientScope)
                        }
                        .accessibilityLabel(Text(verbatim: {
                            if case .myCard = recipient { return recipient.displayName }
                            return name
                        }()))
                        .accessibilityValue(destinationNotIncluded ? localized("This number isn’t included") : "")
                    } else if let recipient {
                        KeypadMatchRow(name: recipient.dialDisplayName(in: state),
                            number: dial.e164 ?? number, query: dial.e164 ?? matchQuery, numberType: presentation,
                            destinationNotIncluded: destinationNotIncluded,
                            contact: recipient, scope: recipientScope)
                    } else if let first = matches.first, case let .phone(value) = first.target,
                              !destinationNotIncluded || value == dial.e164 {
                        Button { chooseMatch(first) } label: {
                            KeypadMatchRow(name: first.title, number: value, query: dial.e164 ?? matchQuery, numberType: presentation,
                                destinationNotIncluded: destinationNotIncluded,
                                target: first.avatarTarget,
                                scope: recipientScope)
                        }
                        .buttonStyle(KeypadMatchButtonStyle()).accessibilityIdentifier("keypad-recipient-" + first.target.key)
                        .disabled(!matchesSelectable)
                    } else {
                        HStack(spacing: 8) {
                            Color.clear.frame(width: 44).accessibilityHidden(true)
                            KeypadNumberCaption(presentation: presentation, destinationNotIncluded: destinationNotIncluded)
                                .frame(maxWidth: .infinity)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                callInfoButton
            }
            .frame(height: 44)
            Group {
                if matches.count > 1, let showMatches {
                    Button(action: showMatches) {
                        HStack(spacing: 10) {
                            Image(systemName: "person.2").frame(width: 32).accessibilityHidden(true)
                            Text(hasMoreMatches ? localized("More matches") : localized("{0} more", String(matches.count - 1)))
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                        }
                        .font(.subheadline).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("calls-more-matches")
                    .overlay(alignment: .top) { Divider() }
                } else { Color.clear.accessibilityHidden(true) }
            }
            .frame(height: 44)
        }
    }

    @ViewBuilder private var callInfoButton: some View {
        if let callInfo {
            Button(action: callInfo) {
                Image(systemName: "info.circle").font(.system(size: 20)).frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(localized(infoLabel)).accessibilityIdentifier(infoIdentifier)
        } else if usesPhoneLayout {
            Color.clear.frame(width: 44, height: 44).accessibilityHidden(true)
        }
    }

    private func keypad(size: CGFloat, spacing: CGFloat) -> some View {
        Grid(horizontalSpacing: 22, verticalSpacing: spacing) {
            PhoneNumberRows(size: size, adaptsTextToSize: fitsAvailableHeight) { keyFeedback($0); editor.insert($0); didEdit() }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                action.frame(width: size, height: size)
                Group {
                    if !number.isEmpty {
                        Button { editor.deleteBackward(); didEdit() } label: {
                            Image(systemName: "delete.left").font(.system(size: 24))
                                .frame(width: 44, height: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).buttonRepeatBehavior(.enabled)
                        .accessibilityLabel(localized("Delete"))
                        .accessibilityIdentifier(deleteIdentifier)
                        .contextMenu {
                            Button(localized("Clear")) { number = ""; didEdit() }
                        }
                    } else { Color.clear }
                }
                .frame(width: size, height: size)
            }
        }
    }
}

// A retained same-owner match keeps its ordinary appearance while the next
// lookup runs. Disabled eligibility still blocks taps and accessibility actions.
private struct KeypadMatchButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.5 : 1)
    }
}

// Apple's dial shows a person and the matching digits, without promoting a
// search result into a saved selection or inferring a Member from its number.
private struct KeypadMatchRow: View {
    @Environment(AppState.self) private var state
    let name: String
    let number: String
    let query: String
    var numberType: PhoneNumberPresentation? = nil
    var destinationNotIncluded = false
    var contact: KeypadContact? = nil
    var target: ContactTarget? = nil
    var scope: KeypadContactScope? = nil
    private var avatarTarget: ContactTarget {
        switch contact {
        case .myCard(let owner, _): .member(owner)
        case .recipient(let recipient): recipient.savedReference.map(ContactTarget.savedContact) ?? recipient.target
        case nil: target ?? .phone(number)
        }
    }
    private var displayedName: String {
        // A partial search can return the owner's complete verified endpoint.
        // Reuse the same exact-self identity as the shared avatar and My Card;
        // a saved-record choice keeps its separately supplied identity.
        if scope?.isCurrent(in: state) ?? state.privateContacts.canRead,
           case .phone = avatarTarget, let owner = state.currentMemberIdentity,
           avatarTarget.avatarMember(currentMember: owner, verifiedNumber: state.verifiedPhoneNumber) == owner,
           PhoneDialNumber(name, defaultRegion: nil).e164 == number {
            return state.ownDisplayName ?? localized("My Card")
        }
        guard case .savedContact(let reference) = avatarTarget else { return name }
        return KeypadRecipient(number: number, displayName: name, target: .savedContact(reference))
            .resolvedDisplayName(in: state)
    }
    private var repeatsDial: Bool { PhoneDialNumber(query, defaultRegion: nil).e164 == number }
    var body: some View {
        HStack(spacing: 10) {
            SavedContactAvatar(name: displayedName, target: avatarTarget, size: 32, fallback: .initials, available: {
                scope?.isCurrent(in: state) ?? state.privateContacts.canRead
            })
                .accessibilityIdentifier("calls-recipient-avatar")
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if !repeatsDial || PhoneDialNumber(displayedName, defaultRegion: nil).e164 != number {
                        Text(verbatim: displayedName).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                            .accessibilityIdentifier("calls-recipient-name")
                    }
                    if let numberType {
                        KeypadNumberCaption(presentation: numberType, destinationNotIncluded: destinationNotIncluded)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !repeatsDial {
                    highlightedNumber.font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        .accessibilityIdentifier("calls-recipient-number")
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
    }
    private var highlightedNumber: Text {
        let display = PhoneCall.displayNumber(number)
        let digits = display.filter(\.isNumber)
        let query = query.filter(\.isNumber)
        let matched = query.isEmpty ? nil : digits.range(of: query)
        let lower = matched.map { digits.distance(from: digits.startIndex, to: $0.lowerBound) } ?? -1
        let upper = matched.map { digits.distance(from: digits.startIndex, to: $0.upperBound) } ?? -1
        var digit = 0
        var text = Text("")
        for character in display {
            let segment = Text(verbatim: String(character))
            text = text + (character.isNumber && digit >= lower && digit < upper ? segment.bold() : segment)
            if character.isNumber { digit += 1 }
        }
        return text
    }
}


struct PhoneEntryDefault {
    private(set) var revision = 0
    private(set) var pending = true
    private(set) var unresolved = true

    mutating func begin(resolved: Bool = false) {
        revision &+= 1
        pending = !resolved
        unresolved = !resolved
    }

    mutating func cancel() { pending = false; unresolved = false }

    mutating func didFail(historyRevision: Int) {
        guard pending, historyRevision == revision else { return }
        unresolved = false
    }

    mutating func useKeypad(historyRevision: Int, empty: Bool, canNavigate: Bool) -> Bool {
        guard pending, historyRevision == revision else { return false }
        pending = false
        unresolved = false
        return empty && canNavigate
    }
}


extension PhoneOutgoingIdentity {
    var callingFrom: String {
        switch self {
        case let .number(number, _): localized("Calling from {0}", PhoneCall.displayNumber(number))
        case .providerControlled: localized("Calling number not confirmed")
        }
    }
}

// iOS 18 may leave the
// navigation bar's own tint adjustment dimmed after a dismissed sheet.
// Restore native inheritance only on the uncovered, current presenter.
@MainActor
enum PhoneToolbarTintRestoration {
    static func presenterChain(_ navigation: UINavigationController) -> [UIViewController] {
        var chain: [UIViewController] = []
        var next: UIViewController? = navigation.topViewController ?? navigation
        while let controller = next {
            chain.append(controller); next = controller.parent
        }
        return chain
    }

    static func isUncovered(_ navigation: UINavigationController) -> Bool {
        guard let window = navigation.viewIfLoaded?.window, !window.isHidden,
              navigation.topViewController?.viewIfLoaded?.window === window else { return false }
        return presenterChain(navigation).allSatisfy {
            $0.presentedViewController == nil && $0.transitionCoordinator == nil &&
                !$0.isBeingPresented && !$0.isBeingDismissed && !$0.isMovingFromParent
        }
    }

    @discardableResult
    static func restoreIfNeeded(in navigation: UINavigationController, current: Bool) -> Bool {
        guard current, isUncovered(navigation) else { return false }
        let bar = navigation.navigationBar
        guard bar.tintAdjustmentMode == .dimmed, bar.superview?.tintAdjustmentMode == .normal else { return false }
        bar.tintAdjustmentMode = .automatic
        return true
    }
}

private struct PhoneLegacyToolbarRestoration: UIViewControllerRepresentable {
    let request: UUID?
    let stillCurrent: (UUID) -> Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.request = request; controller.stillCurrent = stillCurrent
        controller.restoreWhenUncovered()
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.request = nil; controller.stillCurrent = { _ in false }
    }

    final class Controller: UIViewController {
        var request: UUID?
        var stillCurrent: (UUID) -> Bool = { _ in false }
        private var handled: UUID?
        private var waiting: UUID?

        override func loadView() {
            view = UIView(); view.backgroundColor = .clear; view.isUserInteractionEnabled = false
        }
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            restoreWhenUncovered()
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            restoreWhenUncovered()
        }

        func restoreWhenUncovered() {
            guard let request, handled != request, stillCurrent(request),
                  let navigation = navigationController else { return }
            let chain = PhoneToolbarTintRestoration.presenterChain(navigation)
            // Never undim another presentation that has taken over.
            if chain.contains(where: { $0.presentedViewController?.isBeingDismissed == false }) {
                handled = request; return
            }
            if let transition = chain.compactMap({ $0.transitionCoordinator ?? $0.presentedViewController?.transitionCoordinator }).first {
                guard waiting != request else { return }
                waiting = request
                if transition.animate(alongsideTransition: nil, completion: { [weak self] _ in
                    guard let self, self.waiting == request else { return }
                    self.waiting = nil
                    // The actual native transition completed. Recheck once;
                    // viewDidAppear also covers a newly attached presenter.
                    self.finish(request)
                }) { return }
                waiting = nil
            }
            finish(request)
        }

        private func finish(_ dismissal: UUID) {
            guard request == dismissal, handled != dismissal, stillCurrent(dismissal),
                  let navigation = navigationController,
                  PhoneToolbarTintRestoration.isUncovered(navigation) else { return }
            handled = dismissal
            PhoneToolbarTintRestoration.restoreIfNeeded(in: navigation, current: true)
        }
    }
}


struct PhoneToolsView: View {
    enum Destination: Hashable {
        case keypad, callInfo(KeypadCallInfo), activity(PhoneActivity.Identity)

        var activity: PhoneActivity.Identity? {
            if case .activity(let identity) = self { return identity }
            return nil
        }
    }
    private enum Service { case text, fax }
    private struct ComposeDestination: Identifiable {
        let id = UUID()
        let service: Service
        let scope: PrivatePhoneScope
    }
    @Environment(AppState.self) private var state
    @Environment(\.horizontalSizeClass) private var width
    @Binding var number: String
    @State private var recentsPath: [Destination] = []
    @State private var entryDefault = PhoneEntryDefault()
    @State private var entryNavigationRevision: Int?
    @State private var tabReturnRevision: Int?
    @State private var composing: ComposeDestination?
    @State private var composeRevision = 0
    // Only the legacy native sheet lifetime needs this exact dismissed owner.
    @State private var legacyComposeAdmission: ComposeDestination?
    @State private var legacyToolbarDismissal: ComposeDestination?
    private var history: CallHistoryPresentation { state.personalPresentation.callHistory }
    private var activePhone: ForegroundPhone? {
        guard let phone = state.foregroundPhone,
              phone.needsCallPresentation || (!phone.closed && phone.lastDial != nil && state.phoneSystem.hasTelephoneCall) else { return nil }
        return phone
    }
    private var editing: Bool { !number.isEmpty }
    private var showsColumns: Bool { UIDevice.current.userInterfaceIdiom == .pad && width == .regular }
    private var composeScope: PrivatePhoneScope? {
        state.selectedTab == .phone && state.showsPrivatePhoneActivity ? state.phoneActivityPrivateScope : nil
    }
    private var showsComposeMenu: Bool { composeScope != nil && activePhone == nil }

    private func compactRecents(_ recents: AnyView) -> some View {
        recents
            .background(NativeTabReturnOnAppearance {
                guard let revision = tabReturnRevision else { return }
                tabReturnRevision = nil
                guard revision == state.phoneNavigationRevision, state.selectedTab == .phone,
                      state.isAuthenticated, !state.accountPresentationUnavailable,
                      activePhone == nil, state.canChoosePhoneRoute, recentsPath.isEmpty else { return }
                withAnimation { recentsPath = [.keypad] }
            })
            .background {
                if #unavailable(iOS 26) {
                    PhoneLegacyToolbarRestoration(request: legacyToolbarDismissal?.id,
                        stillCurrent: isCurrentLegacyToolbarDismissal)
                }
            }
            .navigationTitle(localized("Phone"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Keep Recents' own item mounted while Keypad covers it.
                if !entryDefault.unresolved && state.canChoosePhoneRoute && activePhone == nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Keypad", systemImage: "circle.grid.3x3.fill") {
                            entryDefault.cancel(); recentsPath.append(.keypad)
                        }
                        .accessibilityIdentifier("phone-keypad-open")
                    }
                }
                if showsComposeMenu {
                    ToolbarItem(placement: .primaryAction) { composeMenu }
                }
            }
            .toolbar(entryDefault.unresolved ? .hidden : .visible, for: .navigationBar)
    }

    var body: some View {
        RecentCallsView(path: $recentsPath, history: history, scope: state.personalPresentationScope,
            entryRevision: entryDefault.revision, navigationEntry: entryNavigationRevision ?? 0,
            composeRevision: composeRevision, resolvingEntry: !showsColumns && entryDefault.unresolved,
            cachedPage: history.page(in: state.personalPresentationScope),
            showsColumns: showsColumns, canOpenKeypad: state.canChoosePhoneRoute && activePhone == nil,
            keypad: { keypad }, compose: { if showsComposeMenu { composeMenu } },
            compactRecents: compactRecents,
            historyLoaded: { revision, empty, idle in
                guard !showsColumns, revision == entryDefault.revision else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if entryDefault.useKeypad(historyRevision: revision, empty: empty,
                        canNavigate: idle && state.selectedTab == .phone && activePhone == nil &&
                            !editing && recentsPath.isEmpty && !state.accountPresentationUnavailable && state.canChoosePhoneRoute) {
                        recentsPath = [.keypad]
                    }
                }
            }, historyFailed: { revision in
                entryDefault.didFail(historyRevision: revision)
            })
        .sheet(item: $composing, onDismiss: composerDismissed) { destination in
            if destination.scope.matchesRead(composeScope) {
                Group {
                    switch destination.service {
                    case .text:
                        NavigationStack { PersonalTextComposerView(closeWorkspace: { closeComposer(destination.id) }) }
                    case .fax:
                        PrivatePhoneFaxComposer(closeWorkspace: { closeComposer(destination.id) })
                    }
                }
                .onAppear {
                    if #unavailable(iOS 26) {
                        guard composing?.id == destination.id, destination.scope.matchesRead(composeScope) else { return }
                        legacyComposeAdmission = destination
                    }
                }
            }
        }
        .onChange(of: composeScope) { _, current in
            if let composing, !composing.scope.matchesRead(current) { closeComposer(composing.id) }
            if let admitted = legacyComposeAdmission, !admitted.scope.matchesRead(current) { legacyComposeAdmission = nil }
            if let dismissed = legacyToolbarDismissal, !dismissed.scope.matchesRead(current) { legacyToolbarDismissal = nil }
        }
        .onAppear { beginOrdinaryEntry() }
        .onChange(of: recentsPath.count) { _, count in
            if count > 0 { entryDefault.cancel() }
        }
        .onChange(of: activePhone != nil) { _, active in
            if active { entryDefault.cancel() }
        }
        .onChange(of: showsColumns) {
            tabReturnRevision = nil
            if recentsPath.first?.activity != nil {
                entryDefault.cancel()
                return
            }
            recentsPath = []
            entryNavigationRevision = nil
            beginOrdinaryEntry()
        }
        .onChange(of: state.phoneNavigationRevision) {
            guard state.selectedTab == .phone, activePhone == nil,
                  !state.accountPresentationUnavailable else { return }
            number = ""
            beginOrdinaryEntry()
        }
        .onChange(of: state.personalPresentationScope) { previous, current in
            if !previous.matchesAccountRead(current) { resetPrivateDraft() }
        }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { resetPrivateDraft() } }
        .onDisappear {
            entryDefault.cancel()
            if !state.isAuthenticated || state.accountPresentationUnavailable { resetPrivateDraft() }
        }
    }

    private func beginOrdinaryEntry() {
        guard entryNavigationRevision != state.phoneNavigationRevision else { return }
        guard state.selectedTab == .phone, activePhone == nil,
              !state.accountPresentationUnavailable else { entryDefault.cancel(); return }
        entryNavigationRevision = state.phoneNavigationRevision
        if showsColumns {
            entryDefault.begin(resolved: true)
            tabReturnRevision = nil
            recentsPath = []
            return
        }
        let known = history.entryEmpty(in: state.personalPresentationScope,
            privateScope: state.phoneActivityPrivateScope, includesTexts: state.showsPrivatePhoneActivity,
            includesFaxes: state.showsPrivatePhoneActivity)
        entryDefault.begin(resolved: known != nil)
        if state.primaryDestinationWasReselected, known == true, state.canChoosePhoneRoute,
           recentsPath == [.keypad] {
            tabReturnRevision = state.phoneNavigationRevision
            withAnimation { recentsPath = [] }
            return
        }
        tabReturnRevision = nil
        // Resolve the destination before showing it. A known empty success is
        // the only proof that Dial is the default; loading/error is not empty.
        var transaction = Transaction(); transaction.disablesAnimations = true
        withTransaction(transaction) {
            recentsPath = known == true && state.canChoosePhoneRoute ? [.keypad] : []
        }
    }

    private var keypad: some View {
        KeypadView(number: $number, history: history, showCallInfo: { recentsPath.append(Destination.callInfo($0)) },
                   centersDial: showsColumns)
        .background(Color(uiColor: .systemBackground))
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color(uiColor: .systemBackground), for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            if showsComposeMenu && !showsColumns {
                ToolbarItem(placement: .primaryAction) { composeMenu }
            }
        }
    }

    // The history filter does not select an outgoing service. Both ordinary
    // Phone screens use this one explicit choice and scoped composer owner.
    private var composeMenu: some View {
        Menu {
            Button(localized("New text message"), systemImage: "message") { openComposer(.text) }
                .accessibilityIdentifier("phone-compose-text")
            Button(localized("Send fax"), systemImage: "faxmachine") { openComposer(.fax) }
                .accessibilityIdentifier("phone-compose-fax")
        } label: {
            SwiftUI.Label(localized("Create"), systemImage: "square.and.pencil")
        }
        .accessibilityIdentifier("phone-compose")
    }

    private func openComposer(_ service: Service) {
        guard showsComposeMenu, let scope = composeScope, composing == nil else { return }
        let destination = ComposeDestination(service: service, scope: scope)
        if #unavailable(iOS 26) {
            // A still-current mounted sheet owns its native dismissal. An
            // unpresented or retired owner must not block another open.
            guard legacyComposeAdmission?.scope.matchesRead(scope) != true else { return }
            legacyComposeAdmission = nil; legacyToolbarDismissal = nil
        }
        entryDefault.cancel()
        composing = destination
    }

    private func composerDismissed() {
        composeRevision &+= 1
        if #unavailable(iOS 26) {
            guard composing == nil else { return }
            let admitted = legacyComposeAdmission
            legacyComposeAdmission = nil
            legacyToolbarDismissal = admitted?.scope.matchesRead(composeScope) == true ? admitted : nil
        }
    }

    private func isCurrentLegacyToolbarDismissal(_ id: UUID) -> Bool {
        guard let dismissed = legacyToolbarDismissal, dismissed.id == id,
              composing == nil, legacyComposeAdmission == nil, activePhone == nil,
              dismissed.scope.matchesRead(composeScope) else { return false }
        return true
    }

    // The native sheet binding is the sole presentation owner. A retired
    // composer callback cannot dismiss a subsequently opened workspace.
    private func closeComposer(_ id: UUID) {
        guard composing?.id == id else { return }
        composing = nil
    }

    private func resetPrivateDraft() {
        tabReturnRevision = nil
        entryDefault.cancel()
        entryNavigationRevision = nil
        composing = nil; legacyComposeAdmission = nil; legacyToolbarDismissal = nil
        recentsPath = []; number = ""
    }
}

struct PhoneDocumentContext<Actions: View>: View {
    var chooseDocument: ((PhoneFaxDocumentPicker) -> Void)? = nil
    var documentEnabled = true
    var usesPersonalAllowance = true
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localized("Send a document to a fax number"))
                .font(.subheadline).accessibilityIdentifier("phone-fax-explanation")
            if let chooseDocument {
                PhoneDocumentMenu(title: "Choose document", choose: chooseDocument)
                    .font(.body).foregroundStyle(.tint).disabled(!documentEnabled)
            }
            Text(localized("A fax delivers a copy of your document to a fax machine or fax service. Nothing is sent until you tap Send Fax."))
                .accessibilityIdentifier("phone-fax-purpose")
            Text(localized(usesPersonalAllowance
                ? "Sending uses your plan’s allowance."
                : "Your phone service’s fax charges apply."))
                .accessibilityIdentifier("phone-fax-charging")
            actions
        }
        .font(.footnote).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("phone-fax-context")
    }
}


struct KeypadView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var number: String
    let history: CallHistoryPresentation
    let showCallInfo: (KeypadCallInfo) -> Void
    private let centersDial: Bool
    @State private var lines: [PrivatePhoneLine] = []
    @State private var sharedLines: [SharedCallingLine] = []
    @State private var selection: PhoneCallSelection?
    private enum LinesPhase: Equatable { case idle, loading, ready, cancelled, failed }
    @State private var linesPhase = LinesPhase.idle
    @State private var linesRead: LinesSelection?
    @State private var callerIDRead: LinesSelection?
    @State private var linesRefresh = UUID()
    @State private var operation: Task<Void, Never>?
    @State private var showsCallError = false
    @State private var showsTrialError = false
    @State private var numberEditor = KeypadNumberEditor()
    @State private var dialViewportHeight: CGFloat = 0
    @State private var preview = PhoneCallPreviewRead()
    @State private var previewRefresh = UUID()
    @State private var previewRead: PreviewSelection?
    @State private var selectedContact: KeypadContactDestination?
    @State private var contactSaving = PrivateContactPickerPresentation()
    @State private var dialFeedback = PhoneDialFeedback()
    @State private var recipientSearch = RecipientSearch()
    @State private var visible = false
    @State private var chosenRecipient: KeypadRecipient?
    @State private var pickedContact: KeypadPickerChoice?
    @State private var originatingTab: AppTab?
    @State private var directorySearch = RecipientSearch()
    @State private var contactQuery = ""
    @State private var showsContactChoices = false
    @State private var contactChoicesOfferedAccess = false
    @State private var matchingContactsAccess = ContactsAccessPresentation()
    @State private var matchingContactsContext: PrivateContactPickerContext?
    private struct LinesSelection: Equatable {
        let scope: PersonalPresentation.Scope
        let authorization: UUID
        let owner: MemberIdentity?
        let verifiedNumber: String?
        let originatingTab: AppTab?
        let active: Bool
        let refresh: UUID
        let reselection: Int
        func sameOwner(as other: Self) -> Bool {
            scope == other.scope && authorization == other.authorization && owner == other.owner &&
                verifiedNumber == other.verifiedNumber && originatingTab == other.originatingTab
        }
    }
    private var linesSelection: LinesSelection {
        .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            owner: state.currentMemberIdentity, verifiedNumber: state.verifiedPhoneNumber, originatingTab: originatingTab,
            active: visible && scenePhase == .active && originatingTab == state.selectedTab &&
                state.isAuthenticated && !state.accountPresentationUnavailable && state.currentMemberIdentity != nil,
            refresh: linesRefresh, reselection: state.phoneReselectionRevision)
    }
    private var linesReady: Bool { linesPhase == .ready && linesRead == linesSelection }
    private var callerIDReady: Bool {
        selection != .managed || !state.canReadCallerIDSelection || callerIDRead == linesSelection
    }
    init(number: Binding<String>, history: CallHistoryPresentation = .init(),
         showCallInfo: @escaping (KeypadCallInfo) -> Void, centersDial: Bool = false) {
        _number = number
        self.history = history
        self.showCallInfo = showCallInfo
        self.centersDial = centersDial
    }
    private struct RecipientRead: Equatable {
        let context: RecipientSearch.Context
        let active: Bool
    }
    private var canShowRecipient: Bool {
        visible && originatingTab == state.selectedTab && scenePhase == .active &&
            state.privateContacts.canRead && !number.isEmpty
    }
    private var recipientRead: RecipientRead {
        .init(context: .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: dialNumber.e164 ?? number, contactsRevision: state.privateContacts.revision, kind: .call),
            active: canShowRecipient && operation == nil)
    }
    private var matchingEntries: [ContactDirectoryEntry] {
        guard recipientRead.active else { return [] }
        let entries = recipientSearch.displayedCallEntries(in: recipientRead.context)
        guard let exact = entries.first(where: { $0.target == .phone(dialNumber.e164 ?? "") }) else { return entries }
        return [exact] + entries.filter { $0.target != exact.target }
    }
    private var showsMoreMatches: Bool {
        // A continuation cursor or an intermediate lookup page is not proof of
        // another matching person. Publish this affordance with actual results.
        recipientRead.active && recipientSearch.hasCurrentCallEntries(in: recipientRead.context) && matchingEntries.count > 1
    }
    private var directoryRead: RecipientRead {
        .init(context: .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: contactQuery, contactsRevision: state.privateContacts.revision, kind: .call),
            active: (visible || showsContactChoices) && originatingTab == state.selectedTab && scenePhase == .active &&
                operation == nil && state.privateContacts.canRead)
    }
    private var directoryEntries: [ContactDirectoryEntry] {
        guard directoryRead.active, directorySearch.context == directoryRead.context else { return [] }
        return directorySearch.entries.filter { entry in
            guard case let .phone(value) = entry.target else { return false }
            return value != state.verifiedPhoneNumber
        }
    }
    private var usesSystemPickerDirectly: Bool {
        directoryRead.active && contactQuery.isEmpty && directorySearch.context == directoryRead.context &&
            !directorySearch.busy && !directorySearch.failed && directorySearch.nextCursor == nil && directoryEntries.isEmpty
    }
    private var exactRecipient: ContactDirectoryEntry? {
        guard canShowRecipient else { return nil }
        return recipientSearch.exactCallRecipient(in: recipientRead.context) ??
            recipientSearch.displayedExactCallRecipient(in: recipientRead.context)
    }
    private var contactNameRead: CallHistoryPresentation.ContactRead {
        .init(context: recipientRead.context, revision: history.contactRefreshRevision,
              entry: state.phoneReselectionRevision, active: recipientRead.active && dialNumber.e164 != nil)
    }
    private var recipient: KeypadRecipient? {
        guard canShowRecipient else { return nil }
        if let pickedContact {
            return pickedContact.recipient(number: dialNumber.e164, saving: contactSaving, state: state)
        }
        if recipientSearch.context == recipientRead.context, recipientSearch.failed,
           recipientSearch.entries.isEmpty, exactRecipient == nil { return nil }
        if let chosenRecipient, chosenRecipient.matches(number: dialNumber.e164, owner: state.currentMemberIdentity) {
            return chosenRecipient
        }
        guard let entry = exactRecipient, let number = dialNumber.e164 else { return nil }
        return .init(number: number, entry: entry)
    }
    private var contact: KeypadContact? {
        guard canShowRecipient else { return nil }
        let selected = recipient
        if pickedContact != nil { return selected.map(KeypadContact.recipient) }
        // The exact private name also covers saved phones with no recipient actions.
        // It supplies presentation only; the chosen destination and call preview keep their own authority.
        let known = dialNumber.e164.flatMap { number in
            history.displayedContact(in: contactNameRead).flatMap { KeypadRecipient(number: number, entry: $0) }
        }
        return .resolve(recipient: chosenRecipient ?? known ?? selected, number: dialNumber.e164,
            owner: state.currentMemberIdentity, verifiedNumber: state.verifiedPhoneNumber)
    }
    private var contactScope: KeypadContactScope {
        .init(scope: state.personalPresentationScope, originatingTab: originatingTab ?? state.selectedTab,
            authorizationID: state.sessionAuthorizationContextID)
    }
    private struct PreviewSelection: Equatable {
        let number: String?
        let line: PhoneCallSelection?
        let context: UUID
        let scope: PersonalPresentation.Scope
        let owner: MemberIdentity?
        let callerID: PhoneCallerIDIntent
        let active: Bool
        let refresh: UUID
        func sameTarget(as other: Self) -> Bool {
            number == other.number && line == other.line && callerID == other.callerID && context == other.context &&
                scope == other.scope && owner == other.owner
        }
    }
    private var savingPickedContact: Bool {
        guard contactSaving.status == .saving, let context = contactSaving.context else { return false }
        return state.privateContacts.isCurrentPrivateContactPicker(context)
    }
    private var previewSelection: PreviewSelection {
        .init(number: dialNumber.e164, line: selection.flatMap { availableSelections.contains($0) ? $0 : nil },
            context: state.sessionAuthorizationContextID, scope: state.personalPresentationScope,
            owner: state.currentMemberIdentity,
            callerID: selection == .managed ? state.managedCallerIDIntent : .automatic,
            // The exact picker save and preview authorization use the same
            // Engine update leases. Its existing completion starts one fresh
            // check of the current dial, including after a failed save.
            active: visible && scenePhase == .active && state.isAuthenticated && !state.accountPresentationUnavailable &&
                linesReady && callerIDReady && !savingPickedContact,
            refresh: previewRefresh)
    }
    private var currentPreview: PhoneCallPreview? {
        guard previewSelection.active, previewRead == previewSelection,
              let value = preview.value, value.number == dialNumber.e164, value.route.selection == selection,
              availableSelections.contains(value.route.selection) else { return nil }
        return value
    }
    private var displayedPreview: PhoneCallPreview? {
        guard previewRead?.sameTarget(as: previewSelection) == true,
              !state.accountPresentationUnavailable, state.isAuthenticated,
              let value = preview.displayedValue, value.number == dialNumber.e164,
              value.route.selection == selection, availableSelections.contains(value.route.selection) else { return nil }
        return value
    }
    private var destinationNotIncluded: Bool {
        let requested = previewSelection
        guard requested.line == .managed, let number = requested.number,
              previewRead?.sameTarget(as: requested) == true,
              state.isAuthenticated, !state.accountPresentationUnavailable else { return false }
        return preview.destinationNotIncluded(number: number)
    }
    private var callerIDUnavailable: Bool {
        let requested = previewSelection
        guard requested.line == .managed, let number = requested.number,
              state.isAuthenticated, !state.accountPresentationUnavailable, linesReady, callerIDReady else { return false }
        return requested.callerID == .unavailable ||
            (previewRead?.sameTarget(as: requested) == true && preview.callerIDUnavailable(number: number))
    }
    private var callInfoAction: (() -> Void)? {
        if let reviewed = displayedPreview { return { openCallInfo(number: reviewed.number, preview: reviewed) } }
        guard linesSelection.active, let number = dialNumber.e164,
              PhoneNumberPresentation(e164: number).hasMetadata, destinationNotIncluded else { return nil }
        return { openCallInfo(number: number, preview: nil) }
    }
    private var canRequestCall: Bool {
        operation == nil && linesSelection.active && !savingPickedContact && !destinationNotIncluded && !callerIDUnavailable &&
            displayedPreview?.available != false &&
            (number.isEmpty || ((callerIDReady || !linesReady) && dialNumber.e164 != nil &&
                (linesPhase == .failed || linesPhase == .cancelled || !availableSelections.isEmpty)))
    }
    private var dialNumber: PhoneDialNumber {
        PhoneDialNumber(number, defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber))
    }
    private var matchingContactsAction: (() -> Void)? {
        guard showsMoreMatches else { return nil }
        return { openMatchingContacts() }
    }

    @ViewBuilder private var callingLinePicker: some View {
        if !lines.isEmpty || !sharedLines.isEmpty {
            Picker("Calling line", selection: Binding(get: { selection }, set: {
                cancelCall(); selection = $0
            })) {
                if state.offersManagedTelephone {
                    Text("Basstok").tag(Optional(PhoneCallSelection.managed))
                }
                ForEach(lines) { line in
                    Text(line.calling?.address ?? "Phone line").tag(Optional(PhoneCallSelection.privateLine(line.id)))
                }
                ForEach(sharedLines) { line in
                    Text(line.address).tag(Optional(PhoneCallSelection.sharedLine(line.id)))
                }
            }.pickerStyle(.menu).disabled(operation != nil)
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                PhoneNumberDial(number: $number, editor: numberEditor,
                    maximumKeySize: 90,
                    fitsAvailableHeight: !centersDial && !dynamicTypeSize.isAccessibilitySize,
                    usesPhoneLayout: true, inlineAccessory: false,
                    showsDefaultPrefixWhenEmpty: false,
                    recipient: contact, recipientScope: contactScope, selectedContact: $selectedContact,
                    callInfo: callInfoAction,
                    destinationNotIncluded: destinationNotIncluded,
                    matches: matchingEntries,
                    matchesSelectable: recipientSearch.hasCurrentCallEntries(in: recipientRead.context), matchQuery: number,
                    hasMoreMatches: recipientSearch.nextCursor != nil,
                    chooseMatch: { chooseContact($0, in: recipientRead.context, search: recipientSearch) },
                    showMatches: matchingContactsAction,
                    keyFeedback: { dialFeedback.play($0) },
                    didEdit: { showsCallError = false }) {
                    EmptyView()
                } identity: {
                    callingLinePicker
                    if let reviewed = displayedPreview {
                        let details = phoneCallQuoteTerms(reviewed)
                        if !details.isEmpty {
                            VStack(spacing: 4) {
                                ForEach(details, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                            }
                            .multilineTextAlignment(.center).accessibilityElement(children: .combine)
                            .accessibilityIdentifier("keypad-call-quote")
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let current = currentPreview, current.trial == .eligible {
                        Button(localized("Try a phone call")) { claimTrial(current) }
                            .font(.subheadline).disabled(operation != nil)
                            .accessibilityIdentifier("phone-trial-claim")
                    }
                    if callerIDUnavailable {
                        VStack(spacing: 4) {
                            Text(localized("The selected caller ID is unavailable for this destination."))
                                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                                .accessibilityIdentifier("calls-caller-id-unavailable")
                            if state.hasPersonalCallerIDPreference {
                                Button(localized("Use Basstok number"), action: useBasstokNumber)
                                    .font(.subheadline).accessibilityIdentifier("calls-use-basstok-number")
                                    .disabled(operation != nil)
                            } else {
                                Button(localized("Refresh status")) { linesRefresh = UUID() }
                                    .font(.subheadline).disabled(operation != nil)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                } action: {
                    Button { openPhone() } label: {
                        Image(systemName: "phone.fill").font(.system(size: 28))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .foregroundStyle(.white).background(.green, in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(localized("Call")).accessibilityIdentifier("calls-continue")
                    .disabled(!canRequestCall)
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: dynamicTypeSize.isAccessibilitySize ? 0 :
                    dialViewportHeight, idealHeight: dynamicTypeSize.isAccessibilitySize ? nil : dialViewportHeight,
                    alignment: centersDial ? .center : .bottom)
            }
            .background {
                // The scroll container supplies its usable height after safe
                // areas. An ideal height gives the shared grid a finite proposal;
                // its own minimum still permits scrolling in shorter viewports.
                Color.clear.containerRelativeFrame(.vertical)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { dialViewportHeight = $0 }
                    .accessibilityHidden(true)
            }
        }
        .accessibilityIdentifier("calls-keypad-scroll")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { contactPicker } }
        .sheet(isPresented: $showsContactChoices, onDismiss: {
            matchingContactsAccess.cancel(); matchingContactsContext = nil; contactQuery = ""
        }) {
            if let captured = matchingContactsContext {
                ContactsAccessView(model: matchingContactsAccess, context: captured, recipient: true,
                    connectImmediately: false) { result in
                    guard state.privateContacts.isCurrentPrivateContactPicker(captured), contactScope.isCurrent(in: state) else {
                        clearContactChoices(); return
                    }
                    switch result {
                    case .cancelled: clearContactChoices()
                    case .connected, .individual:
                        contactChoicesOfferedAccess = true
                        matchingContactsContext = nil
                    }
                }
            } else {
                contactChooser
            }
        }
        .task(id: contactNameRead) {
            let requested = contactNameRead
            await history.readDialName(requested, in: state) { requested == contactNameRead }
        }
        .task(id: recipientRead) {
            let requested = recipientRead
            guard !Task.isCancelled, requested.active else { return }
            if recipientSearch.hasCurrentCallEntries(in: requested.context), recipientSearch.nextCursor == nil { return }
            recipientSearch.pauseCallLookup(requested.context, retainingPresentation: true)
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            await loadRecipients(requested)
        }
        .task(id: directoryRead) {
            guard directoryRead.active else { directorySearch.clear(); return }
            await loadDirectory()
        }
        .onAppear {
            if originatingTab == nil { originatingTab = state.selectedTab }
            visible = true; previewRefresh = UUID(); linesRefresh = UUID()
        }
        .task(id: linesSelection) { await loadLines(linesSelection) }
        .task(id: previewSelection) {
            guard !Task.isCancelled, operation == nil else { return }
            await loadPreview(previewSelection)
        }
        .navigationDestination(item: $selectedContact) { destination in
            KeypadContactCard(destination: destination)
        }
        .alert(localized("Couldn’t start this call. Try again."), isPresented: $showsCallError) {
            Button(localized("OK"), role: .cancel) {}
        }
        .alert(localized("The trial could not be confirmed. Try again."), isPresented: $showsTrialError) {
            Button(localized("OK"), role: .cancel) {}
        }
        .onChange(of: state.sessionAuthorizationContextID) {
            dialFeedback.stop()
            previewRead = nil; preview.clear()
            chosenRecipient = nil; pickedContact = nil; selectedContact = nil
            clearContactChoices()
            number = ""; showsCallError = false; showsTrialError = false; lines = []; sharedLines = []; selection = nil
            linesRead = nil; callerIDRead = nil; linesPhase = .idle; operation?.cancel(); operation = nil
        }
        .onChange(of: state.personalPresentationScope) {
            cancelCall()
            chosenRecipient = nil; pickedContact = nil; selectedContact = nil
            clearContactChoices()
            lines = []; sharedLines = []; selection = nil; linesRead = nil; callerIDRead = nil; linesPhase = .idle
        }
        .onChange(of: state.currentMemberIdentity) { cancelCall() }
        .onChange(of: state.selectedTab) { cancelCall(); chosenRecipient = nil; pickedContact = nil; selectedContact = nil; contactSaving.clear(); clearContactChoices() }
        .onChange(of: state.privateContacts.canRead) { _, allowed in
            if !allowed { recipientSearch.clear(); clearContactChoices(); contactSaving.clear(); selectedContact = nil }
        }
        .onChange(of: contactSaving.context) {
            if pickedContact?.context != contactSaving.context { pickedContact = nil }
        }
        .onChange(of: number) {
            cancelCall()
            if chosenRecipient?.matches(number: dialNumber.e164, owner: state.currentMemberIdentity) != true { chosenRecipient = nil }
            if let pickedContact, !pickedContact.matches(number: dialNumber.e164, saving: contactSaving, state: state) { self.pickedContact = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { dialFeedback.stop() }
            if phase == .background { cancelCall(); clearContactChoices() }
            // A system microphone prompt briefly makes the scene inactive.
            // The deliberate action keeps its captured target through that prompt.
            guard operation == nil else { return }
            if phase == .active { previewRefresh = UUID(); linesRefresh = UUID() }
        }
        .onDisappear { dialFeedback.stop(); visible = false; numberEditor.field?.resignFirstResponder(); operation?.cancel(); operation = nil }
    }

    private var contactPicker: some View {
        systemContactPicker(identifier: "calls-contact-picker", iconOnly: true, chooseExisting: {
            guard !usesSystemPickerDirectly else { return false }
            contactChoicesOfferedAccess = true
            showsContactChoices = true
            return true
        })
    }

    private func openMatchingContacts() {
        guard showsMoreMatches, let captured = state.privateContacts.capturePrivateContactPicker(purpose: .phoneSelection) else { return }
        dialFeedback.stop(); numberEditor.field?.resignFirstResponder()
        contactQuery = recipientRead.context.query
        // Use the same public access/sync screen as the toolbar's Contacts
        // picker. Its one-contact path continues into this filtered directory.
        matchingContactsAccess.cancel()
        matchingContactsContext = captured
        contactChoicesOfferedAccess = false
        showsContactChoices = true
    }

    private func systemContactPicker(identifier: String, iconOnly: Bool, chooseExisting: (() -> Bool)? = nil) -> some View {
        RecipientContactPicker(authorization: state.sessionAuthorizationContextID, saving: contactSaving,
            enabled: operation == nil, iconOnly: iconOnly, purpose: .phoneSelection,
            iconName: "person.crop.circle.fill", title: iconOnly ? "Contacts" : "iPhone Contacts",
            chooseExisting: chooseExisting, offersBookConnection: chooseExisting != nil || !contactChoicesOfferedAccess, identifier: identifier,
            prepare: { dialFeedback.stop(); numberEditor.field?.resignFirstResponder() },
            selected: { selected in
                if let selected, let value = pickedPhoneNumber(selected),
                   PhoneDialNumber(value, defaultRegion: PhoneDialNumber.region(verifiedNumber: state.verifiedPhoneNumber)).e164 != nil,
                   let context = contactSaving.context {
                    chosenRecipient = nil
                    pickedContact = .init(endpoint: .init(kind: .phone, value: selected), context: context,
                        originatingTab: state.selectedTab)
                    number = value; showsCallError = false
                    showsContactChoices = false
                }
            })
            .frame(maxWidth: iconOnly ? 44 : .infinity, minHeight: 44)
    }

    private var contactChooser: some View {
        PhoneContactChooser(query: $contactQuery, search: directorySearch, entries: directoryEntries,
            identifier: "calls", available: { contactScope.isCurrent(in: state) },
            cancel: { showsContactChoices = false },
            choose: { chooseContact($0, in: directoryRead.context, search: directorySearch) },
            load: { await loadDirectory(more: $0) }) {
            systemContactPicker(identifier: "calls-iphone-contacts", iconOnly: false)
        }
        // The sheet is the current directory workspace while it covers the
        // keypad. Continue through its existing scoped read/presentation owner.
        .task(id: directoryRead) {
            guard directoryRead.active else { return }
            await loadDirectory()
        }
    }

    private func chooseContact(_ entry: ContactDirectoryEntry, in context: RecipientSearch.Context, search: RecipientSearch) {
        guard contactScope.isCurrent(in: state), operation == nil,
              search.hasCurrentCallEntries(in: context),
              search.context == context, search.entries.contains(entry),
              context == (search === directorySearch ? directoryRead.context : recipientRead.context),
              entry.isValid, entry.actions.contains(.call), case let .phone(value) = entry.target,
              PhoneCall.validNumber(value), entry.name.source.savedReference.map({ $0.owner == state.currentMemberIdentity }) ?? true else { return }
        // Existing typed provenance opens the same Saved card. Selecting this
        // endpoint neither captures it again nor writes search/selection activity.
        dialFeedback.stop(); numberEditor.field?.resignFirstResponder()
        pickedContact = nil; chosenRecipient = .init(number: value, entry: entry)
        number = value; showsCallError = false; showsContactChoices = false
    }

    private func clearContactChoices() {
        showsContactChoices = false; contactChoicesOfferedAccess = false; contactQuery = ""; directorySearch.clear()
        matchingContactsAccess.cancel(); matchingContactsContext = nil
    }

    private func loadDirectory(more: Bool = false) async {
        let requested = directoryRead
        guard requested.active else { return }
        // Only the deliberate Contacts inventory admits an empty query. Dial
        // lookups still require input and cannot create selection activity.
        await loadPhoneContactChoices(state: state, search: directorySearch, context: requested.context,
            more: more, stillCurrent: { requested == directoryRead })
    }

    private func loadLines(_ requested: LinesSelection) async {
        guard !Task.isCancelled else { return }
        if linesRead.map({ !$0.sameOwner(as: requested) }) == true {
            lines = []; sharedLines = []; selection = nil
        }
        guard requested.active else { linesPhase = .idle; return }
        linesRead = requested; linesPhase = .loading
        do {
            let values = try await state.withPhoneAuthorization { try await $0.privatePhoneLines() }
            guard values.allSatisfy({ $0.owner == .personal(memberID: requested.owner?.memberID ?? "") })
            else { throw BasstokTransportError.invalidResponse }
            let shared: [SharedCallingLine]
            do { shared = try await state.sharedCalling().lines }
            catch let error as BasstokAPIError where error.status == 403 { shared = [] }
            try Task.checkCancellation()
            guard linesRead == requested, requested == linesSelection else { return }
            lines = values.filter { $0.calling != nil }; sharedLines = shared
            if selection.map({ availableSelections.contains($0) }) != true {
                selection = state.offersManagedTelephone ? .managed :
                    lines.first.map { .privateLine($0.id) } ?? sharedLines.first.map { .sharedLine($0.id) }
            }
            linesPhase = .ready
            if state.canReadCallerIDSelection {
                // A connected private/shared line is ready immediately. Only
                // the managed route waits for its current caller-ID capability.
                _ = try? await state.refreshPhoneCallerIDSelection()
                guard !Task.isCancelled, linesRead == requested, requested == linesSelection else { return }
            }
            callerIDRead = requested
        } catch {
            guard linesRead == requested, requested == linesSelection else { return }
            if Task.isCancelled { linesPhase = .idle; return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                linesPhase = .cancelled; return
            }
            if !isTemporaryPhoneReadFailure(error) { lines = []; sharedLines = []; selection = nil }
            linesPhase = .failed
        }
    }

    private func loadRecipients(_ requested: RecipientRead) async {
        await recipientSearch.load(requested.context, stillCurrent: { requested == recipientRead }) { query, cursor, limit in
            let page = try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit)
            return page
        }
    }

    private var availableSelections: [PhoneCallSelection] {
        guard linesRead?.sameOwner(as: linesSelection) == true else { return [] }
        return (state.offersManagedTelephone ? [.managed] : []) +
            lines.map { .privateLine($0.id) } + sharedLines.map { .sharedLine($0.id) }
    }

    private func loadPreview(_ requested: PreviewSelection, forCall: Bool = false) async {
        guard !Task.isCancelled, requested == previewSelection else { return }
        previewRead = requested
        guard requested.active, let number = requested.number, let line = requested.line,
              availableSelections.contains(line) else {
            // Inactive same-owner reads retain their display, never eligibility.
            if requested.number == nil || requested.line == nil { preview.clear() }
            return
        }
        await preview.load(number: number, selection: line, callerIDIntent: requested.callerID) {
            return try await state.previewPhoneCall(number: number, selection: line, callerIDIntent: requested.callerID)
        }
    }

    private func useBasstokNumber() {
        guard operation == nil, callerIDUnavailable, state.hasPersonalCallerIDPreference else { return }
        let context = state.sessionAuthorizationContextID
        operation = Task {
            do { try await state.choosePhoneCallerID(.basstok) }
            catch {
                if !Task.isCancelled, state.sessionAuthorizationContextID == context { showsCallError = true }
            }
            guard !Task.isCancelled, state.sessionAuthorizationContextID == context else { return }
            operation = nil
            previewRefresh = UUID()
            if state.managedCallerIDIntent == .unavailable { linesRefresh = UUID() }
        }
    }

    private func cancelCall() {
        operation?.cancel(); operation = nil; showsCallError = false; showsTrialError = false
    }

    private func openCallInfo(number: String, preview reviewed: PhoneCallPreview?) {
        guard linesSelection.active, number == dialNumber.e164,
              reviewed.map({ displayedPreview == $0 }) ?? destinationNotIncluded else { return }
        numberEditor.field?.resignFirstResponder()
        // Keep the pushed review independent of the live preview, which is
        // retired when the keypad disappears and refreshed when it returns.
        // The owning NavigationStack pushes this captured value.
        showCallInfo(.init(number: number, preview: reviewed, recipient: chosenRecipient, pickedContact: pickedContact,
            scope: contactScope, contactSaving: contactSaving, search: recipientSearch, history: history))
    }

    private func openPhone() {
        guard canRequestCall else { return }
        dialFeedback.stop()
        if number.isEmpty {
            let requested = linesSelection
            previewRefresh = UUID()
            let refresh = previewRefresh
            operation = Task {
                defer { if previewRefresh == refresh { operation = nil } }
                do {
                    let recalled = try await history.lastDialedNumber(in: requested.scope) { cursor in
                        guard !Task.isCancelled, requested == linesSelection, number.isEmpty else { throw CancellationError() }
                        return try await state.callHistory(cursor: cursor)
                    }
                    guard !Task.isCancelled, requested == linesSelection, number.isEmpty else { return }
                    if let recalled { number = recalled }
                } catch { /* A failed history read never starts a call or changes the dial. */ }
            }
            return
        }
        guard state.isAuthenticated else { state.showsAuthentication = true; return }
        numberEditor.field?.resignFirstResponder()
        state.cancelActivityPushNavigation()
        let reviewed = currentPreview
        let selectedRecipient = recipient
        // Retire the background task and use this same preview owner for the
        // deliberate action. A failed read never becomes permission to dial.
        previewRefresh = UUID()
        let refresh = previewRefresh
        let requestedLines = linesSelection
        let requestedNumber = dialNumber.e164
        operation = Task {
            defer { if previewRefresh == refresh { operation = nil } }
            if !linesReady {
                await loadLines(requestedLines)
            }
            guard !Task.isCancelled, requestedLines == linesSelection,
                  requestedNumber == dialNumber.e164 else { return }
            guard linesReady else { showsCallError = true; return }
            let requested = previewSelection
            previewRead = requested
            if reviewed == nil { await loadPreview(requested, forCall: true) }
            guard !Task.isCancelled, requested == previewSelection else { return }
            guard let selectedPreview = currentPreview, selectedPreview.available else {
                showsCallError = !destinationNotIncluded && !callerIDUnavailable && displayedPreview?.available != false
                return
            }
            if reviewed == nil && selectedPreview.needsQuoteReview { return }
            if !state.phoneMicrophoneAllowed { await state.enablePhonePush() }
            guard !Task.isCancelled, requested.sameTarget(as: previewSelection), linesSelection.active,
                  state.phoneMicrophoneAllowed else { return }
            showsCallError = !state.dialPreviewedPhoneCall(selectedPreview, context: requested.context, recipient: selectedRecipient)
        }
    }

    private func claimTrial(_ eligible: PhoneCallPreview) {
        guard operation == nil, currentPreview == eligible, eligible.trial == .eligible else { return }
        let requested = previewSelection
        let refresh = previewRefresh
        operation = Task {
            defer {
                if !Task.isCancelled, previewRefresh == refresh {
                    operation = nil
                    previewRefresh = UUID()
                }
            }
            do {
                try await state.claimPhoneTrial(eligible, context: requested.context)
            } catch {
                if !Task.isCancelled, !(error is CancellationError), requested == previewSelection { showsTrialError = true }
            }
        }
    }
}


func phoneCallQuoteTerms(_ preview: PhoneCallPreview) -> [String] {
    guard case let .basstok(rate, _, maximum, quote) = preview.allowance else { return [] }
    func time(_ seconds: UInt64) -> String {
        Duration.seconds(Int64(seconds)).formatted(.units(allowed: [.hours, .minutes, .seconds],
            width: .abbreviated).locale(AppLocalization.locale))
    }
    if let trial = preview.trial {
        if trial == .active { return [localized("Free trial"), localized("Up to {0} per call", time(maximum))] }
        return [localized("Free trial")]
    }
    guard let quote else { return [] }
    var terms: [String] = []
    if rate.usdMicrosPerMinute > 0 {
        terms.append(localized("{0} per started minute", callingDollars(rate.usdMicrosPerMinute)))
    }
    terms.append(localized("Up to {0} per call", time(maximum)))
    if quote.includedSeconds > 0 {
        terms.append(localized("{0} included with Monthly", time(quote.includedSeconds)))
    }
    return terms
}


// Freeze reviewed call facts. Optional contact reads may finish in this same
// captured workspace; they never refresh or grant call eligibility.
struct KeypadCallInfo: Hashable {
    let id = UUID()
    let number: String
    let preview: PhoneCallPreview?
    let recipient: KeypadRecipient?
    fileprivate let pickedContact: KeypadPickerChoice?
    let scope: KeypadContactScope
    let contactSaving: PrivateContactPickerPresentation
    let search: RecipientSearch
    let history: CallHistoryPresentation
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct KeypadCallInfoView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let info: KeypadCallInfo
    @State private var selectedContact: KeypadContactDestination?
    private var context: RecipientSearch.Context {
        .init(scope: info.scope.scope, authorization: info.scope.authorizationID, query: info.number,
            contactsRevision: state.privateContacts.revision, kind: .call)
    }
    private var active: Bool { scenePhase == .active && info.scope.isCurrent(in: state) }
    private struct ReadIdentity: Equatable {
        let context: RecipientSearch.Context
        let active: Bool
    }
    private var readIdentity: ReadIdentity { .init(context: context, active: active) }
    private var contactNameRead: CallHistoryPresentation.ContactRead {
        .init(context: context, revision: info.history.contactRefreshRevision,
              entry: state.phoneReselectionRevision, active: active && state.privateContacts.canRead)
    }
    private var contact: KeypadContact? {
        guard active else { return nil }
        let number = info.number
        if let choice = info.pickedContact {
            return choice.recipient(number: number, saving: info.contactSaving, state: state).map(KeypadContact.recipient)
        }
        let entry = info.history.displayedContact(in: contactNameRead) ?? info.search.exactCallRecipient(in: context) ??
            info.search.displayedExactCallRecipient(in: context)
        let recipient = info.recipient ?? entry.flatMap {
            KeypadRecipient(number: number, entry: $0)
        }
        return .resolve(recipient: recipient, number: number, owner: state.currentMemberIdentity,
            verifiedNumber: state.verifiedPhoneNumber)
    }

    var body: some View {
        let number = PhoneNumberPresentation(e164: info.number)
        Group {
            if info.scope.isCurrent(in: state) {
                List {
                    Section {
                        if let contact {
                            let name: String = {
                                if case .recipient(let recipient) = contact { return recipient.resolvedDisplayName(in: state) }
                                return contact.displayName
                            }()
                            KeypadContactLink(contact: contact, number: info.number, scope: info.scope,
                                identifier: "call-info-contact", destination: $selectedContact, showsDisclosure: true) {
                                LabeledContent(localized("Contact"), value: name)
                                    .accessibilityIdentifier("call-info-contact-name")
                            }
                        }
                        LabeledContent(localized("To"), value: number.displayNumber ?? info.number)
                            .textSelection(.enabled).accessibilityIdentifier("call-info-number")
                        if let preview = info.preview {
                            LabeledContent(localized("Calling from")) {
                                Text(callingFrom(preview)).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                                    .textSelection(.enabled).accessibilityIdentifier("calls-caller-id")
                            }
                            switch preview.allowance {
                            case let .basstok(_, usage, _, _):
                                let details = phoneCallQuoteTerms(preview)
                                if details.isEmpty {
                                    LabeledContent(localized("Available"), value: usage.callingDescription ?? localized("Not reported"))
                                        .accessibilityIdentifier("call-info-allowance")
                                } else {
                                    ForEach(details, id: \.self) { Text($0) }
                                }
                            case .provider:
                                Text(localized("Your phone service’s charges apply"))
                            }
                        }
                    }
                    if number.hasMetadata {
                        Section {
                            if let country = number.country {
                                LabeledContent(localized("Country"), value: country.flag + " " + country.name)
                            }
                            if let type = number.metadata.numberType { LabeledContent(localized("Type"), value: type) }
                            if let area = number.metadata.numberingArea { LabeledContent(localized("Numbering area"), value: area) }
                            if let carrier = number.metadata.originalCarrier {
                                LabeledContent(localized("Original carrier"), value: carrier)
                                    .accessibilityIdentifier("call-info-original-carrier")
                            }
                        } footer: {
                            Text(PhoneNumberMetadata.allocationExplanation)
                                .accessibilityIdentifier("call-info-allocation-explanation")
                        }
                    }
                }.listStyle(.insetGrouped)
            } else {
                ContentUnavailableView(localized("Account unavailable"), systemImage: "person.crop.circle.badge.exclamationmark")
            }
        }
        .navigationTitle(localized("Call info")).navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $selectedContact) { destination in
            KeypadContactCard(destination: destination)
        }
        .task(id: contactNameRead) {
            let requested = contactNameRead
            await info.history.readDialName(requested, in: state) { requested == contactNameRead }
        }
        .task(id: readIdentity) {
            let requested = readIdentity
            guard requested.active, contact == nil, info.pickedContact == nil else { return }
            let search = info.search
            await search.waitForLookup()
            guard !Task.isCancelled, requested == readIdentity, contact == nil,
                  !search.hasCurrentCallEntries(in: requested.context) || search.nextCursor != nil else { return }
            await search.load(requested.context, stillCurrent: { requested == readIdentity }) { query, cursor, limit in
                return try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, limit: limit)
            }
        }
        .onChange(of: state.selectedTab) { selectedContact = nil }
        .onChange(of: state.personalPresentationScope) { selectedContact = nil }
    }

    private func callingFrom(_ preview: PhoneCallPreview) -> String {
        switch preview.outgoingIdentity {
        case let .number(number, _): PhoneCall.displayNumber(number)
        case .providerControlled: localized("Not confirmed")
        }
    }
}



// Phone, Fax and SMS share the complete Contacts chooser. The source-specific
// picker still owns capture/saving; choosing an existing endpoint is read-only.
private struct PhoneContactChooser<IPhoneContacts: View>: View {
    @Binding var query: String
    let search: RecipientSearch
    let entries: [ContactDirectoryEntry]
    let identifier: String
    let available: () -> Bool
    let cancel: () -> Void
    let choose: (ContactDirectoryEntry) -> Void
    let load: (Bool) async -> Void
    @ViewBuilder var iPhoneContacts: () -> IPhoneContacts

    var body: some View {
        NavigationStack {
            List {
                ForEach(entries) { entry in
                    Button { choose(entry) } label: {
                        PrivateContactDirectoryRow(contact: entry, available: available)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier(identifier + "-choose-" + entry.target.key)
                }
                if search.busy && entries.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                if search.failed {
                    Button(localized("Try again")) { Task { await load(false) } }
                } else if search.nextCursor != nil {
                    Button(localized("More contacts")) { Task { await load(true) } }.disabled(search.busy)
                }
                Section { iPhoneContacts() }
            }
            .listStyle(.plain).accessibilityIdentifier(identifier + "-contact-choices")
            .searchable(text: $query, prompt: localized("Search"))
            .navigationTitle(localized("Contacts")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel"), action: cancel)
            } }
        }
    }
}

@MainActor private func loadPhoneContactChoices(state: AppState, search: RecipientSearch,
    context: RecipientSearch.Context, more: Bool = false, stillCurrent: @escaping @MainActor () -> Bool) async {
    await search.load(context, more: more, allowsEmptyPhoneQuery: true, stillCurrent: stillCurrent) { query, cursor, limit in
        let page = try await state.privateContacts.contactDirectory(query: query, cursor: cursor, view: .recipients, sort: .name, limit: limit)
        return page
    }
}

enum PhoneRecipientAction {
    case call, text, fax

    var searchKind: RecipientSearch.Kind {
        switch self {
        case .call: .call
        case .text: .text
        case .fax: .fax
        }
    }
    var contactAction: ContactAction {
        switch self {
        case .call: .call
        case .text: .sms
        case .fax: .fax
        }
    }
}

struct PhoneRecipientContactPicker: View {
    private struct Read: Equatable {
        let context: RecipientSearch.Context
        let active: Bool
    }
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let authorization: UUID
    let saving: PrivateContactPickerPresentation
    let enabled: Bool
    let action: PhoneRecipientAction
    var iconOnly = false
    var iconName = "person.crop.circle.fill"
    let identifier: String
    let prepare: () -> Void
    let selected: (String?) -> Void
    @State private var search = RecipientSearch()
    @State private var query = ""
    @State private var showsChoices = false
    @State private var visible = false
    @State private var originatingTab: AppTab?

    private var scope: KeypadContactScope {
        .init(scope: state.personalPresentationScope, originatingTab: originatingTab ?? state.selectedTab,
            authorizationID: state.sessionAuthorizationContextID)
    }
    private var read: Read {
        .init(context: .init(scope: state.personalPresentationScope, authorization: state.sessionAuthorizationContextID,
            query: query, contactsRevision: state.privateContacts.revision, kind: action.searchKind),
            active: (visible || showsChoices) && enabled && scope.isCurrent(in: state) && scenePhase == .active)
    }
    private var entries: [ContactDirectoryEntry] {
        guard read.active, search.context == read.context else { return [] }
        // Match Phone's self-only inventory fallback without changing an
        // explicit search or the destination the person deliberately types.
        return search.entries.filter { entry in
            !read.context.query.isEmpty || entry.target != .phone(state.verifiedPhoneNumber ?? "")
        }
    }
    private var usesSystemPickerDirectly: Bool {
        read.active && query.isEmpty && search.context == read.context && !search.busy &&
            !search.failed && search.nextCursor == nil && entries.isEmpty
    }

    var body: some View {
        systemPicker(identifier: identifier, iconOnly: iconOnly, chooseExisting: {
            guard !usesSystemPickerDirectly else { return false }
            showsChoices = true
            return true
        })
        .sheet(isPresented: $showsChoices, onDismiss: { query = "" }) {
            let captured = read
            PhoneContactChooser(query: $query, search: search, entries: entries, identifier: identifier,
                available: { read.active }, cancel: { showsChoices = false },
                choose: { entry in
                    guard captured == read, read.active, search.context == captured.context,
                          search.entries.contains(entry), entry.isValid, entry.actions.contains(action.contactAction),
                          entry.name.source.savedReference.map({ $0.owner == state.currentMemberIdentity }) ?? true,
                          case let .phone(number) = entry.target, PhoneCall.validNumber(number) else { return }
                    prepare(); selected(number); showsChoices = false
                }, load: { await load(more: $0) }) {
                systemPicker(identifier: identifier + "-iphone-contacts", iconOnly: false)
            }
            .task(id: read) { if read.active { await load() } }
        }
        .task(id: read) {
            guard read.active else { search.clear(); return }
            await load()
        }
        .onAppear { originatingTab = state.selectedTab; visible = true }
        .onDisappear { visible = false }
        .onChange(of: authorization) { clear() }
        .onChange(of: state.sessionAuthorizationContextID) { clear() }
        .onChange(of: state.personalPresentationScope) { clear() }
        .onChange(of: state.selectedTab) { clear() }
        .onChange(of: state.privateContacts.canRead) { _, allowed in if !allowed { clear() } }
        .onChange(of: enabled) { _, enabled in if !enabled { clear() } }
    }

    private func systemPicker(identifier: String, iconOnly: Bool, chooseExisting: (() -> Bool)? = nil) -> some View {
        RecipientContactPicker(authorization: authorization, saving: saving, enabled: enabled && scope.isCurrent(in: state),
            iconOnly: iconOnly, iconName: iconName, title: iconOnly ? "Contacts" : "iPhone Contacts",
            chooseExisting: chooseExisting, offersBookConnection: chooseExisting != nil, identifier: identifier, prepare: prepare) { input in
                guard read.active, let input else { return }
                selected(input); showsChoices = false
            }
            .frame(maxWidth: iconOnly ? 44 : .infinity, minHeight: 44)
    }

    private func load(more: Bool = false) async {
        let captured = read
        guard captured.active else { return }
        await loadPhoneContactChoices(state: state, search: search, context: captured.context,
            more: more, stillCurrent: { captured == read })
    }

    private func clear() {
        showsChoices = false; query = ""; search.clear(); saving.clear()
    }
}

func pickedPhoneNumber(_ input: String) -> String? {
    guard input.utf8.count <= 64,
          input.allSatisfy({ ("0123456789+" + PhoneNumberEdit.separators).contains($0) }) else { return nil }
    let value = String(input.filter { !PhoneNumberEdit.separators.contains($0) })
    return value.contains(where: { "0123456789".contains($0) }) ? value : nil
}

enum RecipientContactKind {
    case phone, email, phoneOrEmail
    var keys: [String] {
        switch self {
        case .phone: [CNContactPhoneNumbersKey]
        case .email: [CNContactEmailAddressesKey]
        case .phoneOrEmail: [CNContactPhoneNumbersKey, CNContactEmailAddressesKey]
        }
    }
    var enablingPredicate: String {
        switch self {
        case .phone: "phoneNumbers.@count > 0"
        case .email: "emailAddresses.@count > 0"
        case .phoneOrEmail: "phoneNumbers.@count > 0 OR emailAddresses.@count > 0"
        }
    }

    func choices(in contact: CNContact) throws -> [PickedPrivateContact.SelectedChannel] {
        var details = SavedContactDetails()
        // Use the snapshot mapper's per-contact bounds before allocating. An
        // oversized list is rejected as a unit, never silently truncated.
        if keys.contains(CNContactPhoneNumbersKey), contact.isKeyAvailable(CNContactPhoneNumbersKey) {
            guard contact.phoneNumbers.count <= 64 else { throw PickedPrivateContactError.oversize }
            details.phones = contact.phoneNumbers.map { .init(label: $0.label ?? "", value: $0.value.stringValue) }
        }
        if keys.contains(CNContactEmailAddressesKey), contact.isKeyAvailable(CNContactEmailAddressesKey) {
            guard contact.emailAddresses.count <= 64 else { throw PickedPrivateContactError.oversize }
            details.emails = contact.emailAddresses.map { .init(label: $0.label ?? "", value: $0.value as String) }
        }
        guard details.phones != nil || details.emails != nil else { return [] }
        try details.validate()
        var phones = Set<String>(), emails = Set<String>()
        return (details.phones ?? []).filter { pickedPhoneNumber($0.value) != nil && phones.insert($0.value).inserted }
            .map { PickedPrivateContact.SelectedChannel.phone($0) } +
            (details.emails ?? []).filter { newMessageEmailAddress($0.value) != nil && emails.insert($0.value).inserted }
            .map { PickedPrivateContact.SelectedChannel.email($0) }
    }
}

struct PrivateContactPickerStatus: View {
    @Environment(AppState.self) private var state
    let model: PrivateContactPickerPresentation
    var body: some View {
        // Automatic saving has no presentation;
        // retain the existing scope/session cancellation lifetime.
        EmptyView()
            .onChange(of: state.personalPresentationScope) { if let context = model.context, !state.privateContacts.isCurrentPrivateContactPicker(context) { model.clear() } }
            .onChange(of: state.sessionAuthorizationContextID) { model.clear() }
    }
}

struct RecipientContactPicker: UIViewRepresentable {
    @Environment(AppState.self) private var state
    @Environment(\.isEnabled) private var environmentEnabled
    let authorization: UUID
    let saving: PrivateContactPickerPresentation
    let enabled: Bool
    var iconOnly = false
    var kind: RecipientContactKind = .phone
    var purpose: PrivateContactPickerPurpose? = nil
    var iconName = "person.crop.circle.badge.plus"
    var title = "Contacts"
    var chooseExisting: (() -> Bool)? = nil
    var offersBookConnection = true
    var accessOnly = false
    var prominent = false
    let identifier: String
    let prepare: () -> Void
    let selected: (String?) -> Void

    func makeCoordinator() -> Presenter { Presenter() }

    func makeUIView(context: Context) -> UIButton { context.coordinator.button }

    func updateUIView(_ button: UIButton, context: Context) {
        let controller = context.coordinator
        if controller.authorization != authorization || controller.purpose != purpose ||
            (saving.context == nil && !controller.isOfferingAccess) || !enabled || !environmentEnabled { controller.cancel() }
        if let captured = saving.context, captured.purpose != purpose { saving.clear() }
        if let captured = saving.context, !state.privateContacts.isCurrentPrivateContactPicker(captured) { controller.cancel(); saving.clear() }
        controller.authorization = authorization
        controller.ownerState = state
        controller.saving = saving
        controller.kind = kind
        controller.purpose = purpose
        controller.prepare = prepare
        controller.chooseExisting = chooseExisting
        controller.offersBookConnection = offersBookConnection
        controller.accessOnly = accessOnly
        controller.selected = selected
        controller.button.isEnabled = enabled && environmentEnabled
        controller.button.accessibilityIdentifier = identifier
        controller.button.configuration = prominent ? .filled() : nil
        controller.button.setTitle(iconOnly ? nil : localized(title), for: .normal)
        controller.button.setImage(iconOnly ? UIImage(systemName: iconName) : nil, for: .normal)
        controller.button.contentHorizontalAlignment = iconOnly || prominent ? .center : .leading
        controller.button.accessibilityLabel = localized(title)
        controller.button.accessibilityHint = nil
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        iconOnly ? CGSize(width: 44, height: 44) : context.coordinator.fittingSize(width: proposal.width ?? 320)
    }

    static func dismantleUIView(_ button: UIButton, coordinator: Presenter) {
        coordinator.cancel()
    }

    @MainActor final class Presenter: NSObject, UIAdaptivePresentationControllerDelegate {
        let button = UIButton(type: .system)
        var authorization: UUID?
        weak var ownerState: AppState?
        var saving: PrivateContactPickerPresentation?
        var kind: RecipientContactKind = .phone
        var purpose: PrivateContactPickerPurpose?
        var prepare: (() -> Void)?
        var chooseExisting: (() -> Bool)?
        var offersBookConnection = true
        var accessOnly = false
        var selected: ((String?) -> Void)?
        private var access: UIViewController?
        private var accessModel: ContactsAccessPresentation?
        private var consentRead: Task<Void, Never>?
        var isOfferingAccess: Bool { access != nil || consentRead != nil }
        private var picker: CNContactPickerViewController?
        private var selectionDelegate: SelectionDelegate?
        private var pending: PendingSelection?
        private var choice: UIAlertController?

        override init() {
            super.init()
            button.titleLabel?.font = .preferredFont(forTextStyle: .body)
            button.titleLabel?.adjustsFontForContentSizeCategory = true
            button.titleLabel?.numberOfLines = 0
            button.titleLabel?.lineBreakMode = .byWordWrapping
            button.titleLabel?.textAlignment = .natural
            button.contentHorizontalAlignment = .leading
            button.addAction(UIAction { [weak self] _ in self?.chooseContact() }, for: .touchUpInside)
        }

        func fittingSize(width: CGFloat) -> CGSize {
            let width = width.isFinite ? max(1, width) : 320
            let height = button.titleLabel?.sizeThatFits(
                CGSize(width: width, height: .greatestFiniteMagnitude)).height ?? 44
            return CGSize(width: width, height: max(44, height))
        }

        private var presentingController: UIViewController? {
            // The toolbar owns a button, not a child view controller. Present
            // from its existing local owner so the picker cannot become a
            // navigation destination or replace the keypad's content owner.
            var responder: UIResponder? = button
            while let current = responder {
                if var controller = current as? UIViewController {
                    // A List row can belong to a hosting child beneath the
                    // current SwiftUI sheet. Present above that modal owner,
                    // rather than placing Contacts behind the visible chooser.
                    while let parent = controller.parent { controller = parent }
                    while let presented = controller.presentedViewController {
                        guard !presented.isBeingDismissed else { return nil }
                        controller = presented
                    }
                    return controller.viewIfLoaded?.window === button.window ? controller : nil
                }
                responder = current.next
            }
            return nil
        }

        private func chooseContact() {
            guard consentRead == nil, access == nil, picker == nil, pending == nil, choice == nil, button.window != nil,
                  let host = presentingController, host.presentedViewController == nil,
                  let state = ownerState, saving != nil else { return }
            prepare?()
            guard let captured = state.privateContacts.capturePrivateContactPicker(purpose: purpose) else { return }
            guard offersBookConnection else { continueSelection(captured: captured); return }
            if accessOnly { offerAccess(captured: captured, from: host); return }
            consentRead = Task { [weak self, weak state] in
                let consented = await state?.privateContacts.hasDeviceContactSyncConsent(captured) ?? false
                guard !Task.isCancelled, let self else { return }
                self.consentRead = nil
                guard let state, self.ownerState === state, self.button.window != nil, self.button.isEnabled,
                      self.purpose == captured.purpose, state.privateContacts.isCurrentPrivateContactPicker(captured) else { return }
                if consented { self.continueSelection(captured: captured) }
                else if let host = self.presentingController, host.presentedViewController == nil {
                    self.offerAccess(captured: captured, from: host)
                }
            }
        }

        private func offerAccess(captured: PrivateContactPickerContext, from host: UIViewController) {
            let model = ContactsAccessPresentation()
            if accessOnly && model.permission == .denied { openBasstokSettings(); return }
            guard let state = ownerState else { return }
            let view = ContactsAccessView(model: model, context: captured, recipient: !accessOnly,
                connectImmediately: accessOnly) { [weak self] result in
                    guard let self, let access = self.access else { return }
                    self.accessModel?.cancel()
                    access.dismiss(animated: true) { [weak self, weak access] in
                        guard let self, let access, self.access === access else { return }
                        self.access = nil; self.accessModel = nil
                        guard let state = self.ownerState, self.button.isEnabled,
                              state.privateContacts.isCurrentPrivateContactPicker(captured) else { return }
                        if self.accessOnly { self.selected?(nil) }
                        else if case .cancelled = result { return }
                        else { self.continueSelection(captured: captured) }
                    }
                }
            let controller = UIHostingController(rootView: view.environment(state))
            // Cancellation owns exactly this presented system-style workspace.
            access = controller; accessModel = model
            host.present(controller, animated: true)
            controller.presentationController?.delegate = self
        }

        private func continueSelection(captured: PrivateContactPickerContext) {
            guard let state = ownerState, let saving, button.isEnabled,
                  state.privateContacts.isCurrentPrivateContactPicker(captured), let host = presentingController,
                  host.presentedViewController == nil else { return }
            // Existing endpoints remain read-only and require no sync consent.
            if chooseExisting?() == true { return }
            guard let selection = saving.begin(state: state, purpose: purpose) else { return }
            // Retain Apple's deliberately
            // selected whole snapshot through the separate recipient choice.
            chooseOneOff(captured: selection, from: host)
        }

        private func chooseOneOff(captured: PrivateContactPickerContext, from host: UIViewController) {
            guard picker == nil, let authorization, let state = ownerState, let saving, let selected,
                  state.privateContacts.isCurrentPrivateContactPicker(captured) else { return }
            let picker = CNContactPickerViewController()
            let kind = kind
            let isCurrent = { [weak self, weak state, weak saving] in
                guard let self, let state, let saving else { return false }
                return self.authorization == authorization && self.button.isEnabled &&
                    self.purpose == captured.purpose &&
                    saving.context == captured && state.privateContacts.isCurrentPrivateContactPicker(captured)
            }
            selectionDelegate = SelectionDelegate(kind: kind) { [weak self, weak state, weak saving] contact in
                guard let self else { return }
                guard isCurrent(), let contact, let state, let saving else { self.cancel(animated: true); return }
                do {
                    let pending = try PendingSelection(contact: contact, kind: kind, isCurrent: isCurrent) { [weak state, weak saving] contact, channel in
                        guard let state, let saving else { return }
                        saving.selected(value: channel.labeledValue.value, contact: contact, channel: channel,
                            context: captured, state: state, recipient: selected)
                    }
                    guard !pending.choices.isEmpty else { self.cancel(animated: true); return }
                    self.pending = pending
                    self.picker?.delegate = nil
                    self.picker?.dismiss(animated: true) { [weak self, weak pending] in
                        guard let self, let pending, self.pending === pending else { return }
                        self.picker = nil; self.selectionDelegate = nil
                        guard pending.isCurrent, self.button.window != nil else { self.cancel(); return }
                        if pending.choices.count == 1 { self.finish(pending, index: 0) }
                        else { self.showChoices(pending) }
                    }
                } catch { self.cancel(animated: true) }
            }
            selectionDelegate?.configure(picker)
            // Apple supplies the private-access disclosure; no Contacts Store
            // fetch, permission imitation or extra application search screen.
            picker.view.accessibilityIdentifier = "recipient-native-contact-picker"
            self.picker = picker
            picker.presentationController?.delegate = self
            host.present(picker, animated: true)
        }

        private func showChoices(_ pending: PendingSelection) {
            guard button.window != nil, let host = presentingController, host.presentedViewController == nil else {
                cancel(); return
            }
            let sheet = UIAlertController(title: localized("Choose Recipient"), message: nil, preferredStyle: .actionSheet)
            for (index, channel) in pending.choices.enumerated() {
                let value = channel.labeledValue
                let label = CNLabeledValue<NSString>.localizedString(forLabel: value.label)
                let title = label.isEmpty ? value.value : label + ": " + value.value
                sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self, weak pending] _ in
                    guard let self, let pending else { return }
                    self.finish(pending, index: index)
                })
            }
            sheet.addAction(UIAlertAction(title: localized("Cancel"), style: .cancel) { [weak self, weak pending] _ in
                guard let self, let pending, self.pending === pending else { return }
                pending.cancel(); self.pending = nil; self.choice = nil
            })
            sheet.popoverPresentationController?.sourceView = button
            sheet.popoverPresentationController?.sourceRect = button.bounds
            sheet.presentationController?.delegate = self
            choice = sheet
            host.present(sheet, animated: true)
        }

        private func finish(_ pending: PendingSelection, index: Int) {
            guard self.pending === pending else { return }
            self.pending = nil; choice = nil
            pending.choose(index)
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            if presentationController.presentedViewController === access || presentationController.presentedViewController === picker || presentationController.presentedViewController === choice { cancel() }
        }

        func cancel(animated: Bool = false) {
            consentRead?.cancel(); consentRead = nil
            accessModel?.cancel(); accessModel = nil
            access?.dismiss(animated: animated); access = nil
            pending?.cancel(); pending = nil
            choice?.dismiss(animated: animated); choice = nil
            picker?.delegate = nil
            selectionDelegate?.cancel()
            picker?.dismiss(animated: animated)
            picker = nil
            selectionDelegate = nil
        }
    }

    // Own only one supplied snapshot until a final endpoint is accepted. Both
    // dismissal completions and action handlers can outlive their presentation.
    @MainActor final class PendingSelection {
        private(set) var contact: CNContact?
        private(set) var choices: [PickedPrivateContact.SelectedChannel]
        private var current: (() -> Bool)?
        private var completion: ((CNContact, PickedPrivateContact.SelectedChannel) -> Void)?
        var isCurrent: Bool { completion != nil && current?() == true }

        init(contact: CNContact, kind: RecipientContactKind, isCurrent: @escaping () -> Bool,
             selected: @escaping (CNContact, PickedPrivateContact.SelectedChannel) -> Void) throws {
            choices = try kind.choices(in: contact)
            self.contact = contact; current = isCurrent; completion = selected
        }

        func choose(_ index: Int) {
            guard isCurrent, let contact, choices.indices.contains(index) else { cancel(); return }
            let channel = choices[index], callback = completion
            cancel()
            callback?(contact, channel)
        }

        func cancel() { contact = nil; choices = []; current = nil; completion = nil }
    }

    @MainActor final class SelectionDelegate: NSObject, @preconcurrency CNContactPickerDelegate {
        private var completion: ((CNContact?) -> Void)?
        private let kind: RecipientContactKind

        init(kind: RecipientContactKind = .phone, selected: @escaping (CNContact?) -> Void) {
            self.kind = kind
            completion = selected
        }

        func configure(_ picker: CNContactPickerViewController) {
            picker.delegate = self
            picker.displayedPropertyKeys = nil // Preserve the system's ordinary contact fields.
            picker.predicateForEnablingContact = NSPredicate(format: kind.enablingPredicate)
            picker.predicateForSelectionOfContact = NSPredicate(value: true)
            // False performs the property's default action (including external
            // calling/opening). Any unexpected property callback cancels.
            picker.predicateForSelectionOfProperty = NSPredicate(value: true)
        }

        func cancel() { completion = nil }

        func finish(_ contact: CNContact?) {
            let callback = completion
            completion = nil
            callback?(contact)
        }

        func contactPickerDidCancel(_ picker: CNContactPickerViewController) { finish(nil) }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect contact: CNContact) { finish(contact) }

        func contactPicker(_ picker: CNContactPickerViewController, didSelect property: CNContactProperty) {
            finish(nil)
        }
    }
}

@MainActor
struct CallView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var callScene
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ObservedObject var controller: CallRuntime
    @State private var showsRecordings = false
    @State private var showsRecordingOptions = false
    private let openingID: UUID

    init(controller: CallRuntime) {
        self.controller = controller
        openingID = controller.openingID
    }

    private var isCurrent: Bool { controller.openingID == openingID }


    private func perform(_ action: @escaping @MainActor (CallRuntime) async -> Void) {
        Task {
            guard isCurrent else { return }
            await action(controller)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if controller.isIncoming || (controller.presentationMedia != .video && controller.remoteParticipants.count <= 1) {
                    audioContent
                } else if controller.presentationMedia == .video {
                    activeVideoContent
                } else { participantContent }
            }
            .navigationTitle(controller.title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $showsRecordings) {
                if isCurrent, let call = controller.call, let source = controller.source {
                    CallRecordingsView(target: call.locator, source: source)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Hide call"), systemImage: "chevron.down") {
                        guard isCurrent else { return }
                        controller.presented = false
                    }.labelStyle(.iconOnly)
                }
                if controller.call != nil {
                    ToolbarItem(placement: .secondaryAction) {
                        Button(localized("Call recordings"), systemImage: "waveform") {
                            guard isCurrent else { return }
                            controller.closeRecordingPresentation()
                            showsRecordings = true
                        }
                    }
                }
            }
        }
        .onAppear {
            if isCurrent, !showsRecordings { controller.recordingScreenAppeared() }
        }
        .onChange(of: showsRecordings) { _, showing in
            if isCurrent, !showing { controller.recordingScreenAppeared() }
        }
        .onDisappear {
            if isCurrent { controller.closeRecordingPresentation() }
        }
        .onChange(of: callScene) { previous, phase in
            guard isCurrent else { return }
            if phase == .active, !showsRecordings { controller.recordingScreenAppeared() }
            else { controller.closeRecordingPresentation() }
        }
    }

    // One-to-one audio follows Phone's name/status/controls hierarchy. Video
    // and multiple participants retain their actual media tiles.
    private var audioContent: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        if controller.isIncoming {
                            Text(controller.title).font(.subheadline).foregroundStyle(.secondary)
                                .accessibilityIdentifier("incoming-call-media")
                        }
                        Text((controller.isIncoming ? controller.incomingCaller?.displayName :
                              controller.remoteParticipants.first?.displayName) ?? controller.title)
                            .font(.largeTitle.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("basstok-call-counterpart")
                        Text(controller.status).font(.title3).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .accessibilityIdentifier("call-status")
                        if controller.isIncoming, controller.remoteParticipants.count > 1 {
                            Text(controller.remoteParticipants.filter { $0.member != controller.incomingCaller?.member }
                                .map(\.displayName).joined(separator: ", "))
                                .font(.subheadline).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .accessibilityIdentifier("incoming-call-other-participants")
                        }
                    }
                    .padding(.top, 32)
                    if controller.isIncoming, let caller = controller.incomingCaller {
                        MemberAvatar(name: caller.displayName,
                            memberID: controller.avatarMemberID(for: caller.member, using: state), size: 120)
                            .accessibilityIdentifier("incoming-call-portrait")
                    }
                    Spacer(minLength: 40)
                    if controller.canRetryStart {
                        Button(localized("Retry call")) { if isCurrent { controller.retryStart() } }
                            .buttonStyle(.bordered).accessibilityIdentifier("retry-basstok-call")
                    }
                    if controller.isIncoming {
                        let layout = dynamicTypeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: 24)) : AnyLayout(HStackLayout(spacing: 56))
                        layout {
                            Button(role: .destructive, action: leave) {
                                roundControl("Decline", symbol: "phone.down.fill", color: .red)
                            }.accessibilityIdentifier("decline-call")
                            Button { perform { await $0.answer() } } label: {
                                roundControl("Answer", symbol: controller.call?.media == .video ? "video.fill" : "phone.fill", color: .green)
                            }.accessibilityIdentifier("answer-call")
                        }.buttonStyle(.plain)
                    } else {
                        callControls
                        recordingPanel
                    }
                    SwiftUI.Label(localized("End-to-end encrypted"), systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
                .padding(.horizontal, 24).padding(.bottom, 32)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }.scrollBounceBehavior(.basedOnSize)
        }
    }

    @ViewBuilder private var recordingPanel: some View {
        if recordingNeedsAttention || showsRecordingOptions {
            recordingControls
            recordingExplanation
        } else if controller.call != nil {
            Button(localized("Recording options"), systemImage: "record.circle") {
                showsRecordingOptions = true
            }.font(.subheadline)
        }
    }

    private var recordingNeedsAttention: Bool {
        controller.hasPendingRecording || controller.recordingCleanupFailed ||
            controller.call?.recordingStatus == .awaitingConsent || controller.call?.recordingStatus == .recording
    }

    private var recordingExplanation: some View {
        Text(localized("Records this device’s microphone and visible call screen. Other participants’ audio may be absent. Recording stops when you leave this screen; your call continues."))
            .font(.caption).foregroundStyle(.secondary)
    }

    private var participantContent: some View {
        VStack(spacing: 0) {
            participantGrid
            VStack(spacing: 12) {
                Text(controller.status).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).accessibilityIdentifier("call-status")
                if controller.canRetryStart {
                    Button(localized("Retry call")) { if isCurrent { controller.retryStart() } }
                        .buttonStyle(.bordered).accessibilityIdentifier("retry-basstok-call")
                }
                callControls
                recordingPanel
                SwiftUI.Label(localized("End-to-end encrypted"), systemImage: "lock.fill")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding()
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
    }

    private var activeVideoContent: some View {
        CallVideoCanvas(remoteCount: controller.remoteParticipants.count,
            title: controller.call == nil ? controller.title : controller.remoteParticipants.count == 1
                ? (controller.remoteParticipants.first?.displayName ?? controller.title)
                : localized("{0} people", String(controller.remoteParticipants.count + 1)), status: controller.status) {
            if controller.remoteParticipants.count == 1, let participant = controller.remoteParticipants.first {
                participantTile(participant, aspectRatio: nil, showsLabel: false)
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(controller.remoteParticipants, id: \.member) { participant in
                        participantTile(participant, aspectRatio: 1)
                    }
                }
            }
        } local: {
            localTile(aspectRatio: nil)
        } controls: {
            CallVideoControls(cameraEnabled: controller.cameraEnabled, microphoneEnabled: controller.microphoneEnabled,
                camera: { if isCurrent { controller.toggleCamera() } },
                microphone: { if isCurrent { controller.toggleMicrophone() } },
                recording: { if isCurrent { showsRecordingOptions = true } }, end: leave)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if controller.canRetryStart || recordingNeedsAttention || showsRecordingOptions {
                VStack(spacing: 12) {
                    if controller.canRetryStart {
                        Button(localized("Retry call")) { if isCurrent { controller.retryStart() } }
                            .buttonStyle(.bordered).accessibilityIdentifier("retry-basstok-call")
                    }
                    if recordingNeedsAttention || showsRecordingOptions { recordingPanel }
                }.padding().frame(maxWidth: .infinity).background(.bar)
            }
        }
        .toolbarBackground(.black, for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder private func participantTile(_ participant: CallParticipant, aspectRatio: CGFloat?, showsLabel: Bool = true) -> some View {
        Group {
            if let track = controller.remoteVideos[participant.member] {
                CallVideoTile(track: track, name: participant.displayName, mirrored: false,
                              aspectRatio: aspectRatio, showsLabel: showsLabel)
            } else {
                CallPlaceholderTile(name: participant.displayName,
                    memberID: controller.avatarMemberID(for: participant.member, using: state),
                    status: participant.joined
                        ? (controller.call?.media == .video ? localized("Waiting for video") : nil)
                        : localized("Invited"), aspectRatio: aspectRatio, showsLabel: showsLabel)
            }
        }.accessibilityIdentifier("call-participant-" + participant.member.accountID + "-" + participant.member.memberID)
    }

    @ViewBuilder private func localTile(aspectRatio: CGFloat?) -> some View {
        if let local = controller.localVideo, controller.cameraEnabled {
            CallVideoTile(track: local, name: localized("You"), mirrored: true, aspectRatio: aspectRatio)
                .accessibilityIdentifier("call-local-video")
        } else {
            CallPlaceholderTile(name: localized("You"), memberID: controller.localMember.flatMap {
                controller.avatarMemberID(for: $0, using: state)
            }, status: controller.presentationMedia == .video
                ? (controller.call == nil ? nil : localized(controller.localVideo == nil ? "Camera unavailable" : "Camera off")) : nil,
                aspectRatio: aspectRatio)
                .accessibilityIdentifier("call-local-placeholder")
        }
    }

    private var participantGrid: some View {
        ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10),
                    count: dynamicTypeSize.isAccessibilitySize || controller.remoteParticipants.count <= 1 ? 1 : 2),
                spacing: 10
            ) {
                ForEach(controller.remoteParticipants, id: \.member) { participant in
                    participantTile(participant, aspectRatio: 4 / 3)
                }
                if !controller.isIncoming { localTile(aspectRatio: 4 / 3) }
            }
            .padding()
        }
        .frame(maxHeight: .infinity)
    }

    private var callControls: some View {
        HStack(spacing: 24) {
            callButton(
                enabled: controller.microphoneEnabled,
                enabledIcon: "mic.fill", disabledIcon: "mic.slash.fill",
                label: controller.microphoneEnabled ? localized("Mute") : localized("Unmute")
            ) { if isCurrent { controller.toggleMicrophone() } }

            Button(role: .destructive, action: leave) {
                roundControl("End call", symbol: "phone.down.fill", color: .red)
            }.buttonStyle(.plain).accessibilityLabel(localized("End call"))
                .accessibilityIdentifier("basstok-call-end")
        }
    }

    @ViewBuilder
    private var recordingControls: some View {
        if controller.recordingCleanupFailed {
            Button(localized("Retry recording cleanup")) { perform { await $0.retryRecordingCleanup() } }
                .buttonStyle(.bordered)
        } else if controller.hasPendingRecording {
            VStack(spacing: 8) {
                Text(localized("Your recording is kept on this device until it is saved."))
                    .font(.callout)
                    .multilineTextAlignment(.center)
                Button(localized("Retry Saving")) {
                    perform { await $0.retryPendingRecording() }
                }
                .buttonStyle(.bordered)
                .disabled(controller.savingRecording)
            }
        } else {
            switch controller.call?.recordingStatus {
            case .off:
                Button(localized("Record Call"), systemImage: "record.circle") {
                    perform { await $0.requestRecording() }
                }
                .buttonStyle(.bordered)
                .disabled(!controller.canRecord)
            case .awaitingConsent:
                if controller.hasConsented {
                    SwiftUI.Label(
                        localized("Waiting for everyone to agree"),
                        systemImage: "person.2.badge.gearshape"
                    )
                    .font(.callout)
                } else {
                    VStack(spacing: 8) {
                        Text(localized("A participant wants to record this call. Recording starts only if everyone agrees."))
                            .font(.callout)
                            .multilineTextAlignment(.center)
                        HStack {
                            Button(localized("Decline"), role: .destructive) {
                                perform { await $0.respondToRecording(false) }
                            }
                            .buttonStyle(.bordered)
                            Button(localized("Allow Recording")) {
                                perform { await $0.respondToRecording(true) }
                            }
                            .basstokProminentButton()
                            .disabled(!controller.canRecord)
                        }
                    }
                }
            case .recording:
                Button(localized("Stop Recording"), systemImage: "stop.circle", role: .destructive) {
                    perform { await $0.respondToRecording(false) }
                }
                .buttonStyle(.bordered)
            case .declined:
                SwiftUI.Label(localized("Recording is off"), systemImage: "record.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            case nil:
                EmptyView()
            }
        }
    }

    private func callButton(
        enabled: Bool, enabledIcon: String, disabledIcon: String,
        label: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: enabled ? enabledIcon : disabledIcon)
                    .font(.title2)
                    .frame(width: 76, height: 76)
                    .background(enabled ? Color(uiColor: .secondarySystemBackground) : Color.primary)
                    .foregroundStyle(enabled ? Color.primary : Color(uiColor: .systemBackground))
                    .clipShape(Circle())
                Text(label).font(.subheadline)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func roundControl(_ title: String, symbol: String, color: Color) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.white)
                .frame(width: 76, height: 76).background(color, in: Circle())
            Text(localized(title)).font(.subheadline)
        }
    }

    private func leave() {
        guard isCurrent else { return }
        controller.end()
        // The runtime's presentation binding owns this cover. Also invoking
        // the environment dismiss can dismiss the underlying profile sheet.
        controller.presented = false
    }
}

// The same layout receives real runtime tracks/actions below, or explicit DEBUG
// placeholders in the display-only preview. It owns no Call or media state.
private struct CallVideoCanvas<Remote: View, Local: View, Controls: View>: View {
    let remoteCount: Int
    let title: String
    let status: String
    @ViewBuilder let remote: () -> Remote
    @ViewBuilder let local: () -> Local
    @ViewBuilder let controls: () -> Controls

    var body: some View {
        GeometryReader { geometry in
            let localWidth = min(128, geometry.size.width * 0.3)
            let rows = max(1, (remoteCount + 1) / 2)
            let controlsHeight: CGFloat = 4 * 52 + 3 * 10
            let groupHeight = max(0, geometry.size.height - controlsHeight - 48)
            ZStack(alignment: .top) {
                Color.black
                if remoteCount > 1 {
                    remote()
                        .frame(width: min(max(0, geometry.size.width - 24), max(0, groupHeight / CGFloat(rows) * 2 - 10)))
                        .frame(maxWidth: .infinity, minHeight: groupHeight, maxHeight: groupHeight)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("call-video-remote-region")
                } else {
                    remote().frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("call-video-remote-region")
                }
            }
            .overlay(alignment: .bottomLeading) {
                local().frame(width: localWidth, height: localWidth * 4 / 3)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("call-video-local-preview").padding(16)
            }
            .overlay(alignment: .bottomTrailing) {
                controls().accessibilityElement(children: .contain)
                    .accessibilityIdentifier("call-video-controls").padding(16)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 4) {
                Text(title).font(.headline).accessibilityIdentifier("call-video-counterpart")
                Text(status).font(.callout).accessibilityIdentifier("call-status")
            }
            .multilineTextAlignment(.center).padding(8).frame(maxWidth: .infinity)
        }
        .background(.black).environment(\.colorScheme, .dark)
    }
}

private struct CallVideoControls: View {
    let cameraEnabled: Bool
    let microphoneEnabled: Bool
    let camera: () -> Void
    let microphone: () -> Void
    let recording: () -> Void
    let end: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Button(action: camera) {
                control(cameraEnabled ? "video.fill" : "video.slash.fill", foreground: cameraEnabled ? .green : .black)
            }.accessibilityLabel(localized(cameraEnabled ? "Stop Camera" : "Start Camera"))
                .accessibilityIdentifier("basstok-call-camera")
            Button(action: microphone) {
                control(microphoneEnabled ? "mic.fill" : "mic.slash.fill", foreground: microphoneEnabled ? .orange : .black)
            }.accessibilityLabel(localized(microphoneEnabled ? "Mute" : "Unmute"))
                .accessibilityIdentifier("basstok-call-microphone")
            Menu {
                Button(localized("Recording options"), action: recording)
            } label: { control("ellipsis", foreground: .black) }
                .accessibilityLabel(localized("More"))
                .accessibilityIdentifier("basstok-call-more")
            Button(role: .destructive, action: end) {
                control("xmark", foreground: .white, background: .red)
            }.accessibilityLabel(localized("End call"))
                .accessibilityIdentifier("basstok-call-end")
        }.buttonStyle(.plain)
    }

    private func control(_ symbol: String, foreground: Color, background: Color = .white) -> some View {
        Image(systemName: symbol).font(.system(size: 22, weight: .semibold)).foregroundStyle(foreground)
            .frame(width: 52, height: 52).background(background, in: Circle())
    }
}


private struct CallVideoTile: View {
    let track: RTCVideoTrack
    let name: String
    let mirrored: Bool
    var aspectRatio: CGFloat? = 4 / 3
    var showsLabel = true

    var body: some View {
        Group {
            if let aspectRatio { surface.aspectRatio(aspectRatio, contentMode: .fit) }
            else { surface }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(localized("Video from {0}", name))
    }

    private var surface: some View {
        ZStack(alignment: .bottomLeading) {
            WebRTCVideoRenderer(track: track, mirrored: mirrored)
            if showsLabel {
                Text(name)
                    .font(.callout.weight(.semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(8)
            }
        }
    }
}

private struct CallPlaceholderTile: View {
    let name: String
    let memberID: String?
    var status: String? = nil
    var aspectRatio: CGFloat? = 4 / 3
    var showsLabel = true

    var body: some View {
        Group {
            if let aspectRatio { surface.aspectRatio(aspectRatio, contentMode: .fit) }
            else { surface }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var surface: some View {
        ZStack {
            Color.secondary.opacity(0.14)
            VStack(spacing: showsLabel ? 6 : 8) {
                MemberAvatar(name: name, memberID: memberID, size: showsLabel ? 48 : 96)
                    .accessibilityIdentifier("call-placeholder-avatar-" + name)
                if showsLabel {
                    VStack(spacing: 2) {
                        Text(name).font(.callout.weight(.semibold))
                            .accessibilityIdentifier("call-placeholder-name-" + name)
                        if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
                    }
                } else if let status {
                    Text(status).font(.callout).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center).padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct WebRTCVideoRenderer: UIViewRepresentable {
    let track: RTCVideoTrack
    let mirrored: Bool

    func makeCoordinator() -> Coordinator { Coordinator(track: track) }

    func makeUIView(context: Context) -> RTCMTLVideoView {
        let view = RTCMTLVideoView(frame: .zero)
        view.videoContentMode = .scaleAspectFill
        view.transform = mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity
        track.add(view)
        context.coordinator.renderer = view
        return view
    }

    func updateUIView(_ view: RTCMTLVideoView, context: Context) {
        guard context.coordinator.track !== track else { return }
        context.coordinator.track.remove(view)
        track.add(view)
        context.coordinator.track = track
    }

    static func dismantleUIView(_ view: RTCMTLVideoView, coordinator: Coordinator) {
        coordinator.track.remove(view)
    }

    final class Coordinator {
        var track: RTCVideoTrack
        weak var renderer: RTCMTLVideoView?
        init(track: RTCVideoTrack) { self.track = track }
    }
}

// The scene retains presentation only; AppState owns the endpoint across every
// Chat, sheet and visible Account transition.
struct BasstokCallReturnControl: View {
    @ObservedObject var runtime: CallRuntime
    var body: some View {
        Group {
            if runtime.occupied {
                Button { runtime.presented = true } label: {
                    SwiftUI.Label(localized("Return to call"), systemImage: runtime.call?.media == .video ? "video.fill" : "phone.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 10)
                }.accessibilityIdentifier("return-to-basstok-call")
            }
        }
    }
}

struct BasstokCallPresentation: ViewModifier {
    @ObservedObject var runtime: CallRuntime
    func body(content: Self.Content) -> some View {
        content.fullScreenCover(isPresented: $runtime.presented) {
            CallView(controller: runtime).id(runtime.openingID)
        }
    }
}

// Local retry is independent of a live endpoint. Reading this list never starts
// or joins a Call; each destination captures the original authenticated source.
struct PendingCallRecordingsView: View {
    @Environment(AppState.self) private var state
    @State private var source: CallSession?
    @State private var pending: [PendingMutation] = []
    @State private var failed = false
    @State private var loading = true
    @State private var attempt = UUID()

    var body: some View {
        // Keep the load task on one view lifetime across loading/result changes.
        ZStack {
            if loading { ProgressView() }
            else if failed {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Recordings unavailable"), systemImage: "waveform")
                } actions: { Button(localized("Try again")) { attempt = UUID() } }
            } else if pending.isEmpty {
                ContentUnavailableView(localized("No recordings waiting to save"), systemImage: "waveform")
            } else {
                List(pending) { mutation in
                    if case let .callRecording(recording) = mutation.payload, let source {
                        NavigationLink {
                            CallRecordingsView(target: recording.target.call, source: source)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(localized(recording.target.media == .video ? "Video recording" : "Audio recording"))
                                Text(mutation.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("pending-call-recording-" + mutation.id)
                    }
                }
            }
        }
        .navigationTitle(localized("Recordings waiting to save"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) { await load() }
        .onChange(of: state.personalPresentationScope) {
            source = nil; pending = []; attempt = UUID()
        }
    }

    private func load() async {
        loading = true; failed = false; source = nil; pending = []
        let scope = state.personalPresentationScope
        do {
            let captured = try await state.capturedCallSession()
            let values = try await state.pendingCallRecordings(call: nil, source: captured)
            guard !Task.isCancelled, scope == state.personalPresentationScope else { return }
            source = captured; pending = values; loading = false
        } catch {
            // A saved source can close with CancellationError while this view's
            // task is still current. It must show unavailable, not keep spinning.
            if !Task.isCancelled, scope == state.personalPresentationScope { loading = false; failed = true }
        }
    }
}

// The Call read, not its presenting Chat or a cached row, admits the recording
// detail. Upload and local removal remain explicit actions on exact saved input.
struct CallRecordingsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let target: CallLocator
    let source: CallSession
    @State private var pending: [PendingMutation] = []
    @State private var call: BasstokCall?
    @State private var published: [CallRecordingItem] = []
    @State private var publishedFailed = false
    @State private var failed = false
    @State private var loaded = false
    @State private var attempt = UUID()
    @State private var readID = UUID()
    @State private var visible = false
    @State private var operation: String?
    @State private var actionError: String?
    @State private var discarding: PendingMutation?

    var body: some View {
        List {
            if !loaded { ProgressView() }
            else {
                if failed {
                    Text(localized("This call is unavailable. Check your access and try again."))
                    Button(localized("Try again")) { attempt = UUID() }
                } else {
                    if publishedFailed {
                        Text(localized("Saved recordings couldn’t be loaded."))
                        Button(localized("Try again")) { attempt = UUID() }
                    } else if published.isEmpty && pending.isEmpty { Text(localized("No recordings waiting to save")) }
                    if !published.isEmpty {
                        Section(localized("Saved recordings")) {
                            ForEach(published) { item in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(verbatim: call?.participants.first(where: { $0.member == item.participant })?.displayName ?? localized("Participant"))
                                    if state.isSelectedCallSource(source) {
                                        AttachmentLabel(reference: .init(id: item.asset.id), metadata: item.asset)
                                            .environment(\.assetOwnerAccountID, target.ownerAccountID)
                                            .environment(\.assetMessageSource, nil)
                                    } else {
                                        Text(localized("Open this call’s account to play saved recordings."))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                ForEach(pending) { mutation in
                    if case let .callRecording(recording) = mutation.payload {
                        VStack(alignment: .leading, spacing: 8) {
                            SwiftUI.Label(localized(recording.target.media == .video ? "Video recording" : "Audio recording"),
                                systemImage: recording.target.media == .video ? "video" : "waveform")
                            Text(mutation.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Button(localized("Retry Saving")) { retry(mutation, removing: false) }
                                .disabled(call?.locator != target || operation != nil || state.pendingMutationIDs.contains(mutation.id))
                                .accessibilityIdentifier("retry-pending-recording-" + mutation.id)
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("pending-recording-" + mutation.id)
                        .swipeActions {
                            Button(localized("Remove"), role: .destructive) { discarding = mutation }
                                .disabled(operation != nil || state.pendingMutationIDs.contains(mutation.id))
                        }
                    }
                }
                if operation != nil { ProgressView(localized("Saving changes…")) }
                if let actionError { Text(actionError).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(localized("Call recordings"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) { visible = true; await load() }
        .onChange(of: state.personalPresentationScope) { clear(); dismiss() }
        .onDisappear { clear() }
        .confirmationDialog(localized("Remove this recording from this device?"),
            isPresented: Binding(get: { discarding != nil }, set: { if !$0 { discarding = nil } })) {
            if let mutation = discarding {
                Button(localized("Remove"), role: .destructive) { retry(mutation, removing: true) }
                    .accessibilityIdentifier("recording-remove-confirm")
            }
        } message: { Text(localized("Any recording already saved to the Call stays available.")) }
    }

    private func clear() {
        visible = false; readID = UUID(); call = nil; pending = []; discarding = nil
        published = []; publishedFailed = false
        actionError = nil; operation = nil; loaded = false
    }

    private func load() async {
        guard visible else { return }
        readID = UUID()
        let opening = readID
        loaded = false; failed = false; call = nil; pending = []
        published = []; publishedFailed = false
        do {
            let values = try await state.pendingCallRecordings(call: target, source: source)
            guard !Task.isCancelled, visible, opening == readID, !source.revoked else { return }
            pending = values // local removal needs no renewed server upload authority
            let value = try await source.call(target)
            guard !Task.isCancelled, visible, opening == readID, !source.revoked else { return }
            call = value; loaded = true
            do {
                let recordings = try await source.recordings(for: value)
                guard !Task.isCancelled, visible, opening == readID, !source.revoked else { return }
                published = recordings
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, visible, opening == readID else { return }
                if source.revoked { clear(); dismiss() }
                else { publishedFailed = true }
            }
        } catch is CancellationError {
        } catch {
            if !Task.isCancelled, visible, opening == readID {
                if source.revoked { pending = [] }
                failed = true; loaded = true
            }
        }
    }

    private func retry(_ mutation: PendingMutation, removing: Bool) {
        guard operation == nil, visible, !source.revoked, pending.contains(mutation),
              removing || call?.locator == target else { return }
        let opening = readID
        operation = mutation.id; actionError = nil; discarding = nil
        Task {
            do {
                if removing { try await state.discardCallRecording(mutation, source: source) }
                else { _ = try await state.retryCallRecording(mutation, source: source) }
                guard visible, opening == readID, !source.revoked else { return }
                operation = nil
                await load()
            } catch {
                guard visible, opening == readID, !source.revoked else { return }
                operation = nil
                actionError = localized(removing ? "The recording could not be removed." : "The recording could not be saved.")
            }
        }
    }
}


// Configured lines are not a claim of current carrier registration. The preview
// and actual operation independently reauthorize the selected source/generation.
struct SharedCallingSettingsView: View {
    @Environment(AppState.self) private var state
    @State private var value: SharedCallingState?
    @State private var operation: Task<Void, Never>?
    @State private var opening = UUID()
    @State private var failed = false
    @State private var visible = false

    var body: some View {
        List {
            if let value {
                Section {
                    ForEach(value.lines) { line in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(verbatim: line.address).textSelection(.enabled)
                            if value.canManage {
                                Button(localized("Reconnect")) { perform(.reconnect(lineID: line.id)) }
                                Button(localized("Disconnect"), role: .destructive) { perform(.remove(lineID: line.id)) }
                            }
                        }
                    }
                    if value.lines.isEmpty { Text(localized("No shared phone lines")) }
                } footer: {
                    Text(localized("Team members, moderators and managers can use these lines. Your phone service’s charges apply."))
                }
                if value.canManage {
                    if value.enterprise {
                        NavigationLink(localized("Connect a phone line")) {
                            SharedCallingSetupView(authorizationID: state.sessionAuthorizationContextID)
                        }
                    } else {
                        Text(localized("An Enterprise plan is required to connect a shared phone line."))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if operation != nil { ProgressView() }
            if failed {
                Button(localized("Couldn’t load shared phone lines. Try again.")) { perform(.load) }
            }
        }
        .disabled(operation != nil)
        .navigationTitle(localized("Shared phone lines"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: state.personalPresentationScope) { visible = true; value = nil; perform(.load) }
        .onDisappear { visible = false; opening = UUID(); operation?.cancel(); operation = nil; value = nil }
        .onChange(of: state.sessionAuthorizationContextID) {
            opening = UUID(); operation?.cancel(); operation = nil; value = nil
        }
    }

    private func perform(_ action: SharedCallingAction) {
        guard visible, operation == nil else { return }
        let request = UUID(); opening = request
        let scope = state.personalPresentationScope
        failed = false
        operation = Task {
            defer { if opening == request { operation = nil } }
            do {
                guard !Task.isCancelled, visible, opening == request, scope == state.personalPresentationScope else { return }
                let result = try await state.sharedCalling(action)
                guard !Task.isCancelled, visible, opening == request, scope == state.personalPresentationScope else { return }
                value = result
            } catch {
                guard !Task.isCancelled, visible, opening == request, scope == state.personalPresentationScope else { return }
                failed = true
            }
        }
    }
}

private struct SharedCallingSetupView: View {
    @State private var authorizationID: UUID
    init(authorizationID: UUID) { _authorizationID = State(initialValue: authorizationID) }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var lineID = UUID().uuidString.lowercased()
    @State private var registrar = ""
    @State private var username = ""
    @State private var password = ""
    @State private var port = "5061"
    @State private var realm = ""
    @State private var operation: Task<Void, Never>?
    @State private var opening = UUID()
    @State private var failed = false

    var body: some View {
        Form {
            Section {
                TextField(localized("Registrar"), text: $registrar)
                TextField(localized("Username"), text: $username)
                SecureField(localized("Password"), text: $password)
            } footer: {
                Text(localized("Connect only a phone account you’re authorized to share with your Account’s team. Calls use that provider and may incur charges."))
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            DisclosureGroup(localized("Advanced")) {
                TextField(localized("TLS port"), text: $port).keyboardType(.numberPad)
                TextField(localized("Authentication realm"), text: $realm)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            if failed { Text(localized("Couldn’t connect this line. Check Shared phone lines before trying again.")) }
            if operation != nil { ProgressView() }
        }
        .disabled(operation != nil)
        .navigationTitle(localized("Connect phone line"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) {
            Button(localized("Connect")) { connect() }
                .disabled(operation != nil || authorizationID != state.sessionAuthorizationContextID ||
                    state.sharedCallingState?.canManage != true ||
                    registrar.isEmpty || username.isEmpty || password.isEmpty || (UInt16(port) ?? 0) == 0)
        } }
        .onDisappear { clear() }
        .onChange(of: state.sessionAuthorizationContextID) { clear(); dismiss() }
    }

    private func clear() {
        opening = UUID(); operation?.cancel(); operation = nil
        registrar = ""; username = ""; password = ""; realm = ""; port = "5061"
    }

    private func connect() {
        guard operation == nil, authorizationID == state.sessionAuthorizationContextID,
              state.sharedCallingState?.canManage == true, let port = UInt16(port), port > 0 else { return }
        let input = SharedCallingInput(registrar: registrar, username: username, password: password, port: port, realm: realm)
        password = ""
        let request = UUID(); opening = request
        let scope = state.personalPresentationScope
        failed = false
        operation = Task {
            defer { if opening == request { operation = nil } }
            do {
                guard !Task.isCancelled, opening == request, scope == state.personalPresentationScope,
                      authorizationID == state.sessionAuthorizationContextID else { return }
                _ = try await state.sharedCalling(.connect(lineID: lineID, input))
                guard !Task.isCancelled, opening == request, scope == state.personalPresentationScope else { return }
                dismiss()
            } catch {
                guard !Task.isCancelled, opening == request, scope == state.personalPresentationScope else { return }
                failed = true
            }
        }
    }
}
