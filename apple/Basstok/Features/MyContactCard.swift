import Contacts
import Observation
import SwiftUI
import UniformTypeIdentifiers
import UIKit


// A private, disposable view of this owner, not a saved Contact or public profile.
struct MyContactCardProjection: Equatable {
    let owner: MemberIdentity
    let name: String?
    let mobile: String?
    let email: String?
    let phone: String?
    let fax: String?
    let basstokURL: URL?
    var displayName: String { name ?? PhoneNumberPresentation(e164: mobile).displayNumber ?? localized("My Card") }

    init(owner: MemberIdentity, name: String?, verifiedPhone: MemberPhone.Verified?,
         email: ManagedEmailState?, number: AccountPhoneNumber?, contact: MemberContact?) {
        self.owner = owner
        self.name = name.flatMap { $0.isEmpty ? nil : $0 }
        mobile = verifiedPhone.flatMap { MemberPhone.validNumber($0.phoneNumber) ? $0.phoneNumber : nil }
        let rails = OwnProfileContactRails(email: email, number: number, owner: owner)
        self.email = rails.email.flatMap { newMessageEmailAddress($0) == $0 ? $0 : nil }
        phone = rails.phone; fax = rails.fax
        basstokURL = contact?.member == owner ? contact?.contactURL : nil
    }

    func sharingPayload() throws -> SavedContactSharing.Payload {
        var details = SavedContactDetails()
        // A user-entered display name remains one literal name, never guessed
        // given/family parts. A fallback phone/handle does not become a name.
        if let name { details.name = SavedContactName(given: name) }
        var phones: [SavedContactChannel] = []
        if let mobile { phones.append(.init(label: CNLabelPhoneNumberMobile, value: mobile)) }
        if let phone { phones.append(.init(label: "Basstok", value: phone)) }
        if let fax { phones.append(.init(label: CNLabelPhoneNumberWorkFax, value: fax)) }
        if !phones.isEmpty { details.phones = phones }
        if let email { details.emails = [.init(label: "Basstok", value: email)] }
        if let basstokURL { details.urls = [.init(label: "Basstok", value: basstokURL.absoluteString)] }
        return try SavedContactSharing.payload(details: details, displayLabel: localized("My Card"))
    }
}

@MainActor @Observable
final class MyContactCardPresentation {
    struct Context: Equatable {
        let id = UUID()
        let owner: MemberIdentity
        let scope: PersonalPresentation.Scope
        let authorization: AppState.PresentationPublicationFence
        let originatingTab: AppTab
    }
    enum Read: String, Hashable { case mobile, email, number, basstokLink }
    struct Share: Identifiable {
        let id = UUID()
        let context: Context
        let card: MyContactCardProjection
        let payload: SavedContactSharing.Payload
    }
    private(set) var context: Context?
    private(set) var failed = false
    private(set) var failedReads = Set<Read>()
    var share: Share?
    private(set) var sharingFailed = false

    private func current(_ captured: Context, state: AppState) -> Bool {
        context == captured && state.privateContacts.canRead && state.selectedTab == captured.originatingTab &&
            captured.owner == state.currentMemberIdentity && captured.scope == state.personalPresentationScope &&
            captured.authorization.connection == state.connection && state.canPublishPresentation(captured.authorization)
    }
    func visible(in state: AppState) -> MyContactCardProjection? {
        guard !failed, let context, current(context, state: state) else { return nil }
        return state.myContactCard
    }
    func currentShare(_ request: Share, state: AppState) -> Bool {
        share?.id == request.id && current(request.context, state: state) && visible(in: state) == request.card
    }
    func clear() {
        context = nil; share = nil
        failedReads = []; failed = false; sharingFailed = false
    }
    func invalidateIfNeeded(state: AppState) {
        if let context, !current(context, state: state) { clear() }
    }
    func load(state: AppState, originatingTab: AppTab = .contacts) async {
        clear()
        guard state.privateContacts.canRead, state.selectedTab == originatingTab,
              let owner = state.currentMemberIdentity else { failed = true; return }
        let captured = Context(owner: owner, scope: state.personalPresentationScope,
            authorization: state.presentationPublicationFence(), originatingTab: originatingTab)
        context = captured
        @MainActor func read<Value: Sendable>(_ field: Read, _ operation: @MainActor () async throws -> Value) async -> Value? {
            guard !Task.isCancelled, current(captured, state: state) else { return nil }
            do {
                let value = try await operation()
                guard !Task.isCancelled, current(captured, state: state) else { return nil }
                return value
            } catch {
                guard !Task.isCancelled, current(captured, state: state) else { return nil }
                if let failure = error as? BasstokAPIError,
                   failure.isDefinitivePresentationClosure || failure.status == 401 ||
                    failure.code == "member_admission_required" || failure.isAccountAddressUnavailable {
                    clear(); failed = true
                } else { failedReads.insert(field) }
                return nil
            }
        }
        // Each exact read updates its existing owner as it arrives. The view
        // derives from those facts, including successful empty responses.
        _ = await read(.mobile) { try await state.accountPhone(.load) }
        _ = await read(.email) { try await state.managedEmail() }
        _ = await read(.number) { try await state.accountPhoneNumber(.load) }
        _ = await read(.basstokLink) { try await state.memberContact() }
        guard !Task.isCancelled, current(captured, state: state) else {
            if context == captured { clear() }
            return
        }
    }
    func prepareShare(state: AppState) {
        sharingFailed = false; share = nil
        guard let captured = context, let card = visible(in: state), current(captured, state: state) else { return }
        do {
            let payload = try card.sharingPayload()
            guard current(captured, state: state) else { return }
            share = Share(context: captured, card: card, payload: payload)
        } catch { if current(captured, state: state) { sharingFailed = true } }
    }
}

// Main inserts this visible row at the top of the existing Contacts List.
struct MyCardNavigationRow: View {
    @Environment(AppState.self) private var state
    var body: some View {
        if state.privateContacts.canRead {
            NavigationLink { MyContactCardView() } label: {
                HStack(spacing: 12) {
                    MemberAvatar(name: state.ownProfileName, memberID: state.member?.id,
                        size: AvatarLayout.listSize, fallback: .illustrated)
                    VStack(alignment: .leading) {
                        Text(localized("My Card")).foregroundStyle(Color.primary)
                        Text(state.ownProfileName).font(.subheadline).foregroundStyle(Color.secondary)
                    }
                }
            }.accessibilityIdentifier("my-card-open")
        }
    }
}

struct MyContactCardView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    var originatingTab: AppTab = .contacts
    @State private var model = MyContactCardPresentation()
    @State private var retry = 0
    @State private var visible = false
    @State private var editingName = false
    private struct ReadIdentity: Equatable {
        let scope: PersonalPresentation.Scope
        let name: String?
        let active: Bool
        let retry: Int
    }
    private var identity: ReadIdentity {
        .init(scope: state.personalPresentationScope, name: state.ownDisplayName,
            active: visible && scenePhase == .active && state.selectedTab == originatingTab, retry: retry)
    }
    private var displayedCard: MyContactCardProjection? {
        guard scenePhase != .background, state.selectedTab == originatingTab else { return nil }
        if model.context != nil || model.failed { return model.visible(in: state) }
        // The first body precedes .task; known same-owner fields and bundled
        // artwork already suffice to render the ordinary card synchronously.
        return state.myContactCard
    }
    var body: some View {
        Form {
            if let card = displayedCard {
                ContactCardIdentity(name: card.displayName, identifier: "my-card") {
                    ProfilePhotoPicker(size: 240, fallback: .illustrated)
                } actions: { EmptyView() }
                if let mobile = card.mobile {
                    Section {
                        numberField("Mobile", number: mobile, identifier: "my-card-mobile")
                    } footer: {
                        Text(localized("Calls to your mobile number use your carrier. Verifying it doesn’t move or forward it to Basstok."))
                    }
                }
                if let email = card.email {
                    Section {
                        ContactCardValue(label: localized("Basstok email"), value: email, accented: true)
                            .accessibilityElement(children: .combine).accessibilityLabel(localized("Basstok email") + ", " + email)
                            .accessibilityIdentifier("my-card-email")
                    }
                }
                if let phone = card.phone {
                    Section { numberField("Basstok phone", number: phone, identifier: "my-card-phone") }
                }
                if let fax = card.fax {
                    Section { numberField("Basstok fax", number: fax, identifier: "my-card-fax") }
                }
                if let url = card.basstokURL {
                    Section {
                        ContactCardValue(label: localized("Contact link"), value: url.absoluteString, accented: true)
                            .accessibilityElement(children: .combine).accessibilityLabel(localized("Contact link") + ", " + url.absoluteString)
                            .accessibilityIdentifier("my-card-basstok-link")
                    }
                }
                Section {
                    Button(localized("Share My Card"), systemImage: "square.and.arrow.up") { model.prepareShare(state: state) }
                        .accessibilityIdentifier("my-card-share")
                    if model.sharingFailed {
                        Text(localized("Couldn’t prepare your card for sharing. Try again.")).foregroundStyle(.secondary)
                            .accessibilityIdentifier("my-card-share-failure")
                    }
                } footer: {
                    Text(localized(card.mobile == nil ? "Shares the contact details above. Your profile photo isn’t included." :
                        "Shares the contact details above, including your mobile number. Your profile photo isn’t included."))
                }
                if !model.failedReads.isEmpty {
                    Section {
                        Text(localized("Some contact details couldn’t be refreshed. Try again.")).foregroundStyle(.secondary)
                        Button(localized("Try again")) { retry &+= 1 }
                    }.accessibilityIdentifier("my-card-partial-failure")
                }
                Section {
                    Text(localized("Check the outgoing number in Phone before calling. It may depend on the destination and phone service."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if !model.failed {
                ProgressView(localized("Loading your card…")).accessibilityIdentifier("my-card-loading")
            } else {
                ContentUnavailableView(localized("My Card unavailable"), systemImage: "person.crop.rectangle",
                    description: Text(localized("Check your access and try again.")))
                Button(localized("Try again")) { retry &+= 1 }.accessibilityIdentifier("my-card-retry")
            }
        }
        .listSectionSpacing(8)
        .contentMargins(.top, 0, for: .scrollContent)
        .navigationTitle(localized("My Card")).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(localized("Edit")) { editingName = true }
                    .disabled(displayedCard == nil)
                    .accessibilityIdentifier("my-card-edit")
            }
        }
        .sheet(isPresented: $editingName) {
            NavigationStack { AccountNameEditor().id(state.sessionAuthorizationContextID) }
        }
        .task(id: identity) { if identity.active { await model.load(state: state, originatingTab: originatingTab) } }
        .onAppear { visible = true }
        .onChange(of: state.personalPresentationScope) { _, _ in editingName = false; model.invalidateIfNeeded(state: state) }
        .onChange(of: state.sessionAuthorizationContextID) { editingName = false }
        .onChange(of: state.selectedTab) { _, selected in if selected != originatingTab { editingName = false; model.clear() } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { model.clear() } }
        .onDisappear { editingName = false; visible = false; model.clear() }
        .sheet(item: $model.share) { request in
            MyContactCardShareSheet(request: request, hasAccess: model.currentShare(request, state: state)) {
                if model.share?.id == request.id { model.share = nil }
            }
        }
        .modifier(MediaEditingWorkspace())
    }

    private func numberField(_ title: String, number: String, identifier: String) -> some View {
        let presentation = PhoneNumberPresentation(e164: number)
        return VStack(alignment: .leading, spacing: 6) {
            ContactCardValue(label: localized(title), value: presentation.displayNumber ?? number, accented: true)
                .accessibilityElement(children: .combine).accessibilityLabel(localized(title) + ", " + (presentation.displayNumber ?? number))
                .accessibilityIdentifier(identifier)
            if !presentation.facts(omittingTypeMatching: title).isEmpty {
                PhoneNumberMetadataView(presentation: presentation, omittingTypeMatching: title, identifierPrefix: identifier)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// Contacts.swift's existing wrapper is private. Keep this local platform adapter
// equally small; serialization, fields and validation remain SavedContactSharing's.
private struct MyContactCardShareSheet: UIViewControllerRepresentable {
    let request: MyContactCardPresentation.Share
    let hasAccess: Bool
    let finished: @MainActor @Sendable () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let providers: [NSItemProvider]
        if hasAccess {
            let provider = NSItemProvider(item: request.payload.data as NSData, typeIdentifier: UTType.vCard.identifier)
            provider.suggestedName = request.payload.filename
            providers = [provider]
        } else { providers = [] }
        let controller = UIActivityViewController(activityItemsConfiguration: UIActivityItemsConfiguration(itemProviders: providers))
        let completion = finished
        controller.completionWithItemsHandler = { _, _, _, _ in Task { @MainActor in completion() } }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {
        if !hasAccess {
            controller.activityItemsConfiguration = UIActivityItemsConfiguration(itemProviders: [])
            controller.dismiss(animated: false)
            let completion = finished
            Task { @MainActor in completion() }
        }
    }
    static func dismantleUIViewController(_ controller: UIActivityViewController, coordinator: ()) {
        controller.completionWithItemsHandler = nil
        controller.activityItemsConfiguration = UIActivityItemsConfiguration(itemProviders: [])
    }
}
