import Contacts
import ContactsUI
import CoreLocation
import MapKit
import Observation
import SwiftUI


extension MessageLocation {
    init?(fix: CLLocation, now: Date = Date()) {
        self.init(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
        guard isValid, fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSince(now)) <= 60 else { return nil }
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

struct MessageLocationCard: View {
    let location: MessageLocation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Map(initialPosition: .region(MKCoordinateRegion(
                center: location.coordinate,
                latitudinalMeters: 1000, longitudinalMeters: 1000
            )), interactionModes: []) {
                Marker(localized("Location"), coordinate: location.coordinate)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: 160)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
            Button {
                MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate)).openInMaps()
            } label: {
                SwiftUI.Label(localized("Open in Maps"), systemImage: "map")
            }
            .accessibilityIdentifier("open-message-location")
        }
        .frame(minWidth: 0, maxWidth: 320, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message-location")
    }
}

// Only the deliberate Location action starts
// this foreground acquisition. Authorization alone never creates a send intent.
@MainActor @Observable
final class CurrentMessageLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum Failure: Equatable {
        case denied, restricted, unavailable

        var message: String {
            switch self {
            case .denied: localized("Allow location access in Settings to send your current location.")
            case .restricted: localized("Location access is restricted on this iPhone.")
            case .unavailable: localized("Your current location is unavailable. Try again.")
            }
        }
    }

    private var manager: CLLocationManager?
    private var timeout: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var requestedFix = false
    private var retriedFix = false
    @ObservationIgnored var available: () -> Bool
    @ObservationIgnored private let authorization: (CLLocationManager) -> CLAuthorizationStatus
    @ObservationIgnored private let requestAuthorization: (CLLocationManager) -> Void
    @ObservationIgnored private let requestFix: (CLLocationManager) -> Void
    @ObservationIgnored private var selected: ((MessageLocation) -> Void)?
    private(set) var point: MessageLocation?
    private(set) var waiting = false
    private(set) var failure: Failure?

    init(available: @escaping () -> Bool = { false },
         authorization: @escaping (CLLocationManager) -> CLAuthorizationStatus = { $0.authorizationStatus },
         requestAuthorization: @escaping (CLLocationManager) -> Void = { $0.requestWhenInUseAuthorization() },
         requestFix: @escaping (CLLocationManager) -> Void = { $0.requestLocation() }) {
        self.available = available
        self.authorization = authorization
        self.requestAuthorization = requestAuthorization
        self.requestFix = requestFix
        super.init()
    }

    func request(selected: @escaping (MessageLocation) -> Void) {
        guard available(), !waiting else { return }
        cancel()
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        self.manager = manager
        self.selected = selected
        waiting = true
        manager.delegate = self
        if authorization(manager) == .notDetermined {
            requestAuthorization(manager)
        } else {
            locationManagerDidChangeAuthorization(manager)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard self.manager === manager, waiting else { return }
        guard available() else { cancel(); return }
        switch authorization(manager) {
        case .authorizedWhenInUse, .authorizedAlways:
            guard !requestedFix else { return }
            requestedFix = true
            // Time acquisition, not the person's response to the system prompt.
            timeout = Task { [weak self, weak manager] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, let manager, self.manager === manager, waiting else { return }
                guard available() else { cancel(); return }
                fail(.unavailable)
            }
            acquireFix(manager)
        case .notDetermined:
            break // Wait for the real system permission result.
        case .denied:
            fail(.denied)
        case .restricted:
            fail(.restricted)
        @unknown default:
            fail(.unavailable)
        }
    }

    private func acquireFix(_ manager: CLLocationManager) {
        requestFix(manager)
    }

    func cancel() {
        stop()
        point = nil; failure = nil
    }

    private func stop() {
        waiting = false
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil
        timeout?.cancel(); timeout = nil
        retry?.cancel(); retry = nil
        selected = nil
        requestedFix = false; retriedFix = false
    }

    private func fail(_ reason: Failure) {
        cancel()
        failure = reason
    }

    private func retryFix(_ manager: CLLocationManager) {
        // requestLocation is one-shot even on failure. Give a transient unknown
        // or unusable cached fix one more attempt within the original deadline.
        guard !retriedFix else { fail(.unavailable); return }
        retriedFix = true
        retry = Task { [weak self, weak manager] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self, let manager, self.manager === manager, waiting else { return }
            guard available() else { cancel(); return }
            acquireFix(manager)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard self.manager === manager, waiting, requestedFix else { return }
        guard available() else { cancel(); return }
        // A permission change can precede its authorization delegate callback.
        guard authorization(manager) == .authorizedWhenInUse || authorization(manager) == .authorizedAlways else {
            locationManagerDidChangeAuthorization(manager); return
        }
        guard let value = locations.reversed().lazy.compactMap({ MessageLocation(fix: $0) }).first else {
            retryFix(manager); return
        }
        let selected = selected
        stop()
        point = value
        selected?(value)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard self.manager === manager, waiting else { return }
        guard available() else { cancel(); return }
        switch authorization(manager) {
        case .denied: fail(.denied)
        case .restricted: fail(.restricted)
        case .notDetermined: break // No fix is requested before authorization.
        default:
            if (error as? CLError)?.code == .locationUnknown { retryFix(manager) }
            else { fail(.unavailable) }
        }
    }
}


// Reuse the portable saved-contact serializer. Directory endpoints and Member
// names disclose only the selected directory facts, never private Member data.
enum SharedContact {
    @MainActor static func attachment(_ entry: ContactDirectoryEntry, state: AppState) async throws -> UploadAttachment {
        let details: SavedContactDetails
        if case .savedContact(let reference) = entry.target {
            details = try await state.privateContacts.savedPrivateContact(reference).contact.details
        } else if let reference = entry.name.source.savedReference {
            details = try await state.privateContacts.savedPrivateContact(reference).contact.details
        } else {
            details = directoryDetails(entry)
        }
        let payload = try SavedContactSharing.payload(details: details, displayLabel: entry.displayName)
        return UploadAttachment(id: StableIdentity.uuid(), name: payload.filename, mediaType: payload.mediaType, data: payload.data)
    }

    static func directoryDetails(_ entry: ContactDirectoryEntry) -> SavedContactDetails {
        var details = SavedContactDetails()
        if !entry.displayName.isEmpty { details.name = .init(given: entry.displayName) }
        switch entry.target {
        case .phone(let number): details.phones = [.init(label: "", value: number)]
        case .email(let address): details.emails = [.init(label: "", value: address)]
        case .member, .savedContact: break
        }
        return details
    }
}

struct MessageContactPicker: View {
    let tab: AppTab
    let isCurrent: @MainActor () -> Bool
    let selected: (ContactDirectoryEntry) -> Void
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var contacts = PrivateContactsPresentation()
    @State private var search = ""
    @State private var chosen = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(contacts.items(in: state)) { contact in
                    Button {
                        guard !chosen, isCurrent() else { return }
                        chosen = true
                        selected(contact)
                    } label: {
                        PrivateContactDirectoryRow(contact: contact, available: isCurrent)
                    }
                    .accessibilityIdentifier("message-share-contact-" + contact.target.key)
                }
                if contacts.busy && !contacts.loaded { ProgressView() }
                if contacts.failed {
                    Text("Couldn’t load contacts.").foregroundStyle(.secondary)
                    Button("Try Again") { Task { await load() } }
                }
                if contacts.nextCursor != nil {
                    Button("More Contacts") { Task { await load(more: true) } }.disabled(contacts.busy)
                }
                if contacts.discardedEarlier { Button("Back to start") { Task { await load() } } }
                if contacts.loaded && contacts.items(in: state).isEmpty && contacts.nextCursor == nil {
                    ContentUnavailableView.search(text: search)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Contacts").navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .disabled(chosen || !isCurrent())
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
                await load()
            }
        }
        .onChange(of: isCurrent()) { _, current in if !current { contacts.clear(); dismiss() } }
        .onDisappear { contacts.clear() }
    }

    private func load(more: Bool = false) async {
        guard !Task.isCancelled, isCurrent(), search.utf8.count <= 256 else { return }
        await contacts.load(state: state, query: search, sort: .name, more: more, restarting: !more, tab: tab)
    }
}

struct SharedContactView: UIViewControllerRepresentable {
    let contact: CNContact

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = CNContactViewController(forUnknownContact: contact)
        controller.allowsActions = false
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}

struct ContactAttachmentView: View {
    @Environment(\.assetOwnerAccountID) private var assetOwnerAccountID
    @Environment(\.assetMessageSource) private var assetMessageSource
    @Environment(AppState.self) private var state
    let asset: Asset
    @State private var contact: CNContact?
    @State private var showing = false
    @State private var loading = false
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Button {
            let fence = state.presentationPublicationFence()
            let owner = assetOwnerAccountID
            let source = assetMessageSource
            operation?.cancel()
            loading = true
            operation = Task {
                defer { loading = false }
                guard await state.loadAsset(id: asset.id, ownerAccountID: owner, messageSource: source, includePayload: true),
                      !Task.isCancelled, state.canPublishPresentation(fence), owner == assetOwnerAccountID, source == assetMessageSource,
                      let data = state.assetPayload(asset.id, ownerAccountID: owner, messageSource: source), data.count <= 64 * 1024,
                      let contacts = try? CNContactVCardSerialization.contacts(with: data), contacts.count == 1 else { return }
                contact = contacts[0]
                showing = true
            }
        } label: {
            SwiftUI.Label(localized("Contact"), systemImage: "person.crop.rectangle")
        }
        .disabled(loading)
        .sheet(isPresented: $showing) {
            NavigationStack {
                if let contact {
                    SharedContactView(contact: contact)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button(localized("Done")) { showing = false; self.contact = nil } }
                        }
                }
            }
            .presentationDragIndicator(.visible)
        }
        .onChange(of: assetOwnerAccountID) { clear() }
        .onChange(of: assetMessageSource) { clear() }
        .onChange(of: state.sessionAuthorizationContextID) { clear() }
        .onDisappear { clear() }
        .onChange(of: state.assetPayload(asset.id, ownerAccountID: assetOwnerAccountID, messageSource: assetMessageSource)) { _, data in
            if data == nil { showing = false; contact = nil }
        }
    }

    private func clear() {
        operation?.cancel()
        operation = nil
        showing = false
        contact = nil
        loading = false
    }
}
