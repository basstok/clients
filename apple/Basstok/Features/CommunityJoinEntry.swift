import AVFoundation
import CoreImage
import CoreTransferable
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import VisionKit


// QR and typed input select an existing destination, never credentials or a new Account.
enum CommunityJoinDestination {
    case address(URL)
    case invitation(GroupInvitationLink)

    static func parse(_ text: String) throws -> Self {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 2048,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw BasstokTransportError.invalidCommunityAddress
        }
        if let url = URL(string: value),
           URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "invitation_token" }) == true {
            return .invitation(try GroupInvitationLink.parse(url))
        }
        let address = value.hasSuffix("/account") ? String(value.dropLast("/account".count)) : value
        let origin = try BasstokAPI.normalizeCommunityAddress(address, allowLocalHTTP: false)
        guard origin.host != "basstok.com" else { throw BasstokTransportError.invalidCommunityAddress }
        return .address(origin)
    }
}

// The existing native phone form, with the destination visible and no personal services.
struct CommunityMembershipAdmissionView: View {
    @Environment(AppState.self) private var state
    let target: AccountConnection

    var body: some View {
        let authorizationID = state.sessionAuthorizationContextID
        NavigationStack {
            Form {
                Section {
                    LabeledContent(localized("Community"), value: target.account?.name ?? target.baseURL.host ?? "")
                    Text(verbatim: target.baseURL.absoluteString).foregroundStyle(.secondary)
                        .textSelection(.enabled).accessibilityIdentifier("community-admission-target")
                }
                Section {
                    AccountPhoneSection(perform: { action in
                        guard state.sessionAuthorizationContextID == authorizationID,
                              state.connection?.baseURL == target.baseURL, state.connection?.accountID == target.accountID else { throw CancellationError() }
                        return try await state.accountPhone(action)
                    }, required: true).id(state.sessionAuthorizationContextID)
                }
            }
            .navigationTitle(localized("Verify your number")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        NavigationLink(localized("Privacy Policy")) { BasstokPolicyView(policy: .privacy) }
                        NavigationLink(localized("Support")) { BasstokPolicyView(policy: .support) }
                        Button(localized("Remove from this device")) { Task { await state.signOut() } }
                    } label: { MoreActionsLabel(title: localized("More options")) }
                }
            }
            .accessibilityIdentifier("community-phone-admission")
        }
    }
}

struct CommunityJoinEntryView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        NavigationStack {
            CommunitySearchView(selectCommunity: state.joinCommunityFromEntry,
                selectInvitation: { state.openGroupInvitation($0.url) })
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(localized("Cancel")) { state.showsCommunityJoin = false }
                            .disabled(state.phase == .connecting)
                            .accessibilityIdentifier("community-entry-cancel")
                    }
                }
        }
        .interactiveDismissDisabled(state.phase == .connecting)
    }
}


// Apple's Add Account provider picker is the reference. Each supported choice
// opens its existing, separately authorized entry; there is no generic connector.
struct CommunityJoinOptionsView: View {
    @Environment(AppState.self) private var state
    let createGroup: () -> Void

    var body: some View {
        List {
            Section {
                NavigationLink {
                    CommunitySearchView()
                } label: {
                    Text("Basstok")
                }.accessibilityIdentifier("community-entry-basstok")
                if LinkedWebsiteAvailability.enabled {
                    NavigationLink {
                        LinkedWebsiteEntryView(admittedScope: state.personalPresentationScope)
                    } label: {
                        Text("XenForo")
                    }.accessibilityIdentifier("open-linked-website")
                }
            } footer: {
                Text("Choose the service your community uses.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Join a community")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("community-join-options")
    }
}

// The same native QR task serves initial entry and the Posts Join form.
// Only a Basstok address or invitation is supported; website addresses stay typed.
struct CommunityQRScanButton: View {
    @Environment(AppState.self) private var state
    let selected: (CommunityJoinDestination) -> Void
    let failed: (String) -> Void
    @State private var showsScanner = false
    @State private var scanned: CommunityJoinDestination?
    @State private var scanScope: PersonalPresentation.Scope?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Button(localized("Scan QR Code"), systemImage: "qrcode.viewfinder", action: scan)
        .accessibilityIdentifier("community-entry-scan")
        .sheet(isPresented: $showsScanner, onDismiss: openScannedDestination) {
            QRCodeScannerView(purpose: .communityInvitation) { text in
                guard scanScope == state.personalPresentationScope else { showsScanner = false; return }
                do { scanned = try CommunityJoinDestination.parse(text) }
                catch { failed(localized("Scan a Basstok home address or invitation, or enter its address.")) }
                showsScanner = false
            } cancelled: { showsScanner = false }
        }
        .onDisappear { operation?.cancel() }
    }

    private func scan() {
        scanned = nil; scanScope = state.personalPresentationScope
        operation = Task {
            await QRCodeScannerView.requestCameraAccess()
            guard !Task.isCancelled, scanScope == state.personalPresentationScope else { return }
            showsScanner = true
        }
    }

    private func openScannedDestination() {
        guard let destination = scanned, scanScope == state.personalPresentationScope else { return }
        scanned = nil
        selected(destination)
    }
}

enum QRCodeScannerPurpose {
    case communityInvitation, browserSignIn, appApproval

    var unavailableDescription: String {
        switch self {
        case .communityInvitation: localized("Enter the Basstok home address or open its invitation link.")
        case .browserSignIn:
            localized("Copy the sign-in QR code or a screenshot of it, then tap Paste. To scan, allow camera access in Settings.")
        case .appApproval: localized("Allow camera access in Settings to scan the App’s QR code.")
        }
    }

}

struct QRCodeScannerView<UnavailableActions: View>: View {
    let purpose: QRCodeScannerPurpose
    let received: (String) -> Void
    let cancelled: () -> Void
    private let unavailableActions: () -> UnavailableActions

    init(purpose: QRCodeScannerPurpose, received: @escaping (String) -> Void,
         cancelled: @escaping () -> Void, @ViewBuilder unavailableActions: @escaping () -> UnavailableActions = { EmptyView() }) {
        self.purpose = purpose
        self.received = received
        self.cancelled = cancelled
        self.unavailableActions = unavailableActions
    }

    var body: some View {
        scanner
    }


    @ViewBuilder private var scanner: some View {
        if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            ZStack {
                QRCodeScannerController(received: received, cancelled: cancelled).ignoresSafeArea()
                QRFramingGuide()
            }
        } else {
            cameraUnavailable
        }
    }

    private var cameraUnavailable: some View {
        NavigationStack {
            ContentUnavailableView {
                SwiftUI.Label(localized("Camera unavailable"), systemImage: "qrcode.viewfinder")
            } description: {
                Text(purpose.unavailableDescription)
            } actions: {
                unavailableActions()
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(localized("Cancel"), action: cancelled) } }
        }
    }
}

extension QRCodeScannerView where UnavailableActions == EmptyView {
    static func requestCameraAccess() async {
        if DataScannerViewController.isSupported, AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
    }
}

private struct QRFramingGuide: View {
    var body: some View {
        GeometryReader { geometry in
            let side = min(geometry.size.width, geometry.size.height) * 0.65
            Image(systemName: "viewfinder")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.white)
                .shadow(color: .black, radius: 3)
                .frame(width: side, height: side)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// VisionKit owns camera presentation, guidance and recognition. UIKit supplies Cancel.
private struct QRCodeScannerController: UIViewControllerRepresentable {
    let received: (String) -> Void
    let cancelled: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(received: received, cancelled: cancelled) }
    func makeUIViewController(context: Context) -> ScannerNavigation {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced, recognizesMultipleItems: false, isGuidanceEnabled: true, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .cancel,
            target: context.coordinator, action: #selector(Coordinator.cancel))
        scanner.navigationItem.title = localized("Scan QR Code")
        return ScannerNavigation(rootViewController: scanner)
    }
    func updateUIViewController(_ controller: ScannerNavigation, context: Context) {}
    static func dismantleUIViewController(_ controller: ScannerNavigation, coordinator: Coordinator) {
        (controller.viewControllers.first as? DataScannerViewController)?.stopScanning()
    }

    final class ScannerNavigation: UINavigationController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            try? (viewControllers.first as? DataScannerViewController)?.startScanning()
        }
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let received: (String) -> Void
        let cancelled: () -> Void
        private enum State { case scanning, received, cancelled }
        private var state: State = .scanning

        init(received: @escaping (String) -> Void, cancelled: @escaping () -> Void) {
            self.received = received; self.cancelled = cancelled
        }

        @objc func cancel() {
            guard state != .cancelled else { return }
            state = .cancelled
            cancelled()
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard state == .scanning else { return }
            for case .barcode(let barcode) in addedItems {
                guard let value = barcode.payloadStringValue else { continue }
                state = .received
                dataScanner.stopScanning()
                received(value)
                return
            }
        }
    }
}


// The scanner and approval share
// one workspace entered by a currently admitted app Member.
struct BrowserSignInButton: View {
    @Environment(AppState.self) private var state
    @State private var entry: AppState.PresentationPublicationFence?
    @State private var preparingCamera: Task<Void, Never>?

    var body: some View {
        Button {
            guard preparingCamera == nil, state.canSignInOnWeb else { return }
            let fence = state.presentationPublicationFence()
            preparingCamera = Task {
                defer { preparingCamera = nil }
                await QRCodeScannerView.requestCameraAccess()
                guard !Task.isCancelled, state.canSignInOnWeb, state.canPublishPresentation(fence) else { return }
                entry = fence
            }
        } label: {
            SettingsLabel(title: localized("Sign in on the web"), symbol: "qrcode.viewfinder", color: .blue)
        }
        .accessibilityIdentifier("sign-in-on-web")
        .disabled(!state.canSignInOnWeb)
        .sheet(isPresented: Binding(get: { entry != nil }, set: { if !$0 { entry = nil } })) {
            if let entry {
                BrowserSignInView(fence: entry)
            }
        }
        .onDisappear { preparingCamera?.cancel() }
    }
}

private struct BrowserSignInView: View {
    private enum Stage {
        case scanning, inspecting
        case review(AppState.BrowserSignInApproval), approving(AppState.BrowserSignInApproval)
        case failed(String)
    }

    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let fence: AppState.PresentationPublicationFence
    @State private var stage: Stage = .scanning
    @State private var operation: Task<Void, Never>?

    private var permitted: Bool { state.canSignInOnWeb && state.canPublishPresentation(fence) }

    private var showsScanner: Bool {
        switch stage {
        case .scanning, .inspecting: true
        default: false
        }
    }

    private var approving: Bool {
        if case .approving = stage { return true }
        return false
    }

    private var approval: AppState.BrowserSignInApproval? {
        switch stage {
        case .review(let approval), .approving(let approval): approval
        default: nil
        }
    }

    var body: some View {
        Group {
            if showsScanner {
                QRCodeScannerView(purpose: .browserSignIn,
                    received: { text in inspect { text } }, cancelled: { dismiss() }) {
                    PasteButton(payloadType: BrowserSignInPaste.self) { pasted($0) }
                        .accessibilityLabel(localized("Paste sign-in QR code"))
                        .accessibilityIdentifier("browser-sign-in-paste")
                }
            } else {
                NavigationStack {
                    Form {
                        if let approval {
                            Section {
                                LabeledContent(localized("Account"), value: approval.accountName)
                                    .accessibilityIdentifier("browser-sign-in-account")
                                LabeledContent(localized("Website")) {
                                    Text(verbatim: approval.destinationOrigin.absoluteString)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .accessibilityIdentifier("browser-sign-in-website")
                            }
                        } else if case .failed(let message) = stage {
                            Section {
                                Text(message).accessibilityIdentifier("browser-sign-in-error")
                                if permitted {
                                    Button(localized("Try again")) { stage = .scanning }
                                        .accessibilityIdentifier("browser-sign-in-rescan")
                                }
                            }
                        }
                    }
                    .navigationTitle(localized("Sign in on the web"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(localized("Cancel")) { dismiss() }
                                .disabled(approving)
                                .accessibilityIdentifier("browser-sign-in-cancel")
                        }
                        if let approval {
                            ToolbarItem(placement: .confirmationAction) {
                                Button { approve(approval) } label: {
                                    InlineActionProgressLabel(localized("Approve"), isRunning: approving)
                                }
                                .disabled(approving || !permitted || scenePhase != .active)
                                .accessibilityIdentifier("browser-sign-in-approve")
                            }
                        }
                    }
                }
            }
        }
        .interactiveDismissDisabled(approving)
        .onChange(of: permitted, initial: true) { _, permitted in
            if !permitted {
                operation?.cancel()
                stage = .failed(localized("Your account access changed. Open Account and start again."))
            }
        }
        .onDisappear { operation?.cancel() }
    }

    private func pasted(_ values: [BrowserSignInPaste]) {
        inspect {
            guard values.count == 1, let value = values.first else { throw BrowserSignInCommand.Failure.invalidCode }
            return try await value.qrPayload()
        }
    }

    private func inspect(_ payload: @escaping () async throws -> String) {
        guard case .scanning = stage, permitted else { return }
        stage = .inspecting
        operation = Task {
            do {
                let text = try await payload()
                guard !Task.isCancelled, permitted else { return }
                let command = try BrowserSignInCommand.parse(text)
                let review = try await state.inspectBrowserSignIn(command, fence: fence)
                guard !Task.isCancelled, permitted else { return }
                stage = .review(review)
            } catch {
                if !Task.isCancelled, permitted { stage = .failed(message(for: error, duringApproval: false)) }
            }
        }
    }

    private func approve(_ approval: AppState.BrowserSignInApproval) {
        guard case .review = stage, permitted, scenePhase == .active else { return }
        stage = .approving(approval)
        operation = Task {
            do {
                try await state.approveBrowserSignIn(approval)
                guard !Task.isCancelled, permitted else { return }
                dismiss()
            } catch {
                if !Task.isCancelled, permitted { stage = .failed(message(for: error, duringApproval: true)) }
            }
        }
    }

    private func message(for error: Error, duringApproval: Bool) -> String {
        switch error {
        case BrowserSignInCommand.Failure.invalidCode:
            localized("Use the sign-in QR code shown in your Basstok browser window.")
        case BrowserSignInCommand.Failure.accountUnavailable:
            localized("Sign in to that account on this device, then use a new code.")
        case let failure as BasstokAPIError where failure.code == "browser_link_unavailable":
            localized("This sign-in request is no longer available. Show a new QR code in your browser and try again.")
        case let failure as BasstokAPIError where failure.isSessionExpired || failure.code == "member_admission_required":
            localized("Sign in to that account on this device, then use a new code.")
        default:
            duringApproval
                ? localized("Couldn’t confirm sign-in. Check your browser before trying again.")
                : localized("Couldn’t check the QR code. Try again.")
        }
    }
}

private enum BrowserSignInPaste: Transferable {
    case text(String)
    case image(Data)

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .image) { Self.image($0) }
        ProxyRepresentation(importing: { (text: String) in Self.text(text) })
    }

    @concurrent nonisolated func qrPayload() async throws -> String {
        switch self {
        case .text(let text):
            return text
        case .image(let data):
            // Check the image bounds before decoding clipboard bytes.
            guard data.count <= 32 * 1024 * 1024,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) == 1,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height),
                  width * height <= 16 * 1024 * 1024,
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else {
                throw BrowserSignInCommand.Failure.invalidCode
            }
            // Vision's barcode detector could not initialize on the iOS Simulator.
            let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            let codes = detector.features(in: CIImage(cgImage: image),
                                          options: [CIDetectorImageOrientation: orientation])
            guard codes.count == 1, let text = (codes.first as? CIQRCodeFeature)?.messageString else {
                throw BrowserSignInCommand.Failure.invalidCode
            }
            return text
        }
    }
}
