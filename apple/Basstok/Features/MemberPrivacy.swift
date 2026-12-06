import AVFoundation
import PhotosUI
import SwiftUI
import UIKit


struct ProfilePhotoPicker: View {
    @Environment(AppState.self) private var state
    var size: CGFloat = 44
    var fallback: AvatarFallback = .initials
    var showsEditLabel = false
    @State private var photoEditing = MediaLibraryEditing()
    @State private var cameraFence: AppState.PresentationPublicationFence?
    @State private var operation: Task<Void, Never>?
    @State private var operationID = UUID()
    @State private var failed = false
    @State private var takesPhoto = false
    @State private var cameraDenied = false
    @State private var photoPreview: CGImage?
    @State private var removesPhoto = false

    var body: some View {
        Menu {
            Button(localized("Photo Library"), systemImage: "photo.on.rectangle") { photoEditing.choose(state: state, purpose: .avatar) }
                .accessibilityIdentifier("profile-photo-library")
            Button(localized("Take Photo"), systemImage: "camera") { openCamera() }
                .disabled(!UIImagePickerController.isSourceTypeAvailable(.camera))
                .accessibilityIdentifier("profile-photo-camera")
            if state.member?.avatar != nil {
                Button(localized("Remove photo"), systemImage: "trash", role: .destructive) { update(nil) }
            }
        } label: {
            VStack(spacing: 6) {
                if photoPreview != nil || removesPhoto {
                    AvatarView(name: state.ownProfileName, identity: state.member?.id ?? "", size: size,
                        image: photoPreview, fallback: fallback)
                } else {
                    MemberAvatar(name: state.ownProfileName, memberID: state.member?.id, size: size, fallback: fallback)
                }
                if showsEditLabel { Text(localized("Edit")).font(.subheadline) }
            }
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(localized("Change photo"))
        .accessibilityIdentifier("profile-photo-picker")
        .allowsHitTesting(operation == nil && photoEditing.operation == nil)
        .modifier(MediaLibraryEditor(editor: photoEditing, purpose: .avatar) { media, fence in
            guard case .photo(let data) = media else { return }
            await upload(data, fence: fence)
        })
        .sheet(isPresented: $takesPhoto) {
            CameraMoviePicker(photoOnly: true, photoPurpose: .avatar, capturedPhoto: { data in
                guard let cameraFence, state.canPublishPresentation(cameraFence) else { return }
                update(data, fence: cameraFence)
            }, captured: { _ in }).ignoresSafeArea()
        }
        .onChange(of: state.personalPresentationScope) {
            operationID = UUID(); operation?.cancel(); operation = nil
            photoEditing.cancel(); takesPhoto = false; cameraDenied = false; cameraFence = nil
            photoPreview = nil; removesPhoto = false
        }
        .onDisappear { operationID = UUID(); operation?.cancel(); operation = nil }
        .alert(localized("Couldn’t update your photo. Try again."), isPresented: $failed) {
            Button(localized("OK"), role: .cancel) {}
        }
        .alert(localized("Allow camera access in Settings"), isPresented: $cameraDenied) {
            Button(localized("Open Settings"), action: openBasstokSettings)
            Button(localized("Cancel"), role: .cancel) {}
        }
    }

    private func openCamera() {
        let fence = state.presentationPublicationFence()
        Task {
            do {
                let allowed = try await requestMessageCameraAccess(
                    available: UIImagePickerController.isSourceTypeAvailable(.camera),
                    status: AVCaptureDevice.authorizationStatus(for: .video),
                    request: { await AVCaptureDevice.requestAccess(for: .video) })
                guard !Task.isCancelled, state.canPublishPresentation(fence), state.isAuthenticated,
                      !state.accountPresentationUnavailable else { return }
                if allowed { cameraFence = fence; takesPhoto = true } else { cameraDenied = true }
            } catch {}
        }
    }

    private func update(_ data: Data?, fence: AppState.PresentationPublicationFence? = nil) {
        guard operation == nil else { return }
        let fence = fence ?? state.presentationPublicationFence()
        let attempt = UUID()
        operationID = attempt
        operation = Task {
            defer { if operationID == attempt { operation = nil } }
            await upload(data, fence: fence)
        }
    }

    private func upload(_ data: Data?, fence: AppState.PresentationPublicationFence) async {
        guard !Task.isCancelled, state.canPublishPresentation(fence), state.isAuthenticated,
              !state.accountPresentationUnavailable else { return }
        let previous = photoPreview, previouslyRemoved = removesPhoto
        photoPreview = data.flatMap { attachmentThumbnail($0, maximumPixelSize: 1024) }
        removesPhoto = data == nil
        do {
            try await state.updateProfilePhoto(data)
            guard state.canPublishPresentation(fence), !Task.isCancelled else { return }
            if let photoPreview, let member = state.member, let asset = member.avatar {
                state.personalPresentation.storeAvatar(photoPreview, owner: .member(member.id), assetID: asset.id,
                    maximumPixels: max(photoPreview.width, photoPreview.height), scope: state.personalPresentationScope)
            }
        } catch {
            guard state.canPublishPresentation(fence) else { return }
            photoPreview = previous; removesPhoto = previouslyRemoved
            if !(error is CancellationError) { failed = true }
        }
    }
}



struct MemberPrivacyView: View {
    @Environment(AppState.self) private var state
    @State private var privacy: MemberPrivacy?
    @State private var saving = false
    @State private var failed = false
    @State private var revision = 0
    @State private var requestID = UUID()

    private var presentedPrivacy: MemberPrivacy? {
        guard state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable,
              !state.accountAddressUnavailable else { return nil }
        return privacy ?? state.cachedMemberPrivacy
    }

    var body: some View {
        Form {
            Section {
                if presentedPrivacy != nil {
                    Toggle(localized("Profile photo"), isOn: Binding(get: { self.presentedPrivacy?.shareProfilePhoto ?? false }, set: { value in
                        guard let current = presentedPrivacy else { return }
                        save(MemberPrivacy(shareProfilePhoto: value, shareReadReceipts: current.shareReadReceipts,
                                           shareLastActivity: current.shareLastActivity))
                    })).accessibilityIdentifier("privacy-profile-photo")
                    Toggle(localized("Send Read Receipts"), isOn: Binding(get: { self.presentedPrivacy?.shareReadReceipts ?? false }, set: { value in
                        guard let current = presentedPrivacy else { return }
                        save(MemberPrivacy(shareProfilePhoto: current.shareProfilePhoto, shareReadReceipts: value,
                                           shareLastActivity: current.shareLastActivity))
                    })).accessibilityIdentifier("privacy-read-receipts")
                    Toggle(localized("Last activity"), isOn: Binding(get: { self.presentedPrivacy?.shareLastActivity ?? false }, set: { value in
                        guard var current = presentedPrivacy else { return }
                        current.shareLastActivity = value
                        save(current)
                    })).accessibilityIdentifier("privacy-last-activity")
                } else if !failed { ProgressView() }
                if failed {
                    Text(localized("Couldn’t confirm privacy settings. Try again.")).foregroundStyle(.secondary)
                    Button(localized("Try again")) { revision &+= 1 }
                }
            } footer: {
                Text(localized("Only people you’re connected with can see what you share. Last activity is approximate and doesn’t show whether you’re online."))
            }
            .allowsHitTesting(!saving)
        }
        .navigationTitle(localized("Privacy")).navigationBarTitleDisplayMode(.inline)
        .task(id: "\(state.sessionAuthorizationContextID)-\(revision)") {
            guard !saving else { return }
            let authorization = state.sessionAuthorizationContextID
            let attempt = UUID(); requestID = attempt
            failed = false
            do {
                let value = try await state.memberPrivacy()
                guard !Task.isCancelled, requestID == attempt, authorization == state.sessionAuthorizationContextID else { return }
                privacy = value
            } catch {
                guard !Task.isCancelled, requestID == attempt, authorization == state.sessionAuthorizationContextID else { return }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { privacy = nil }
                if !(error is CancellationError) { failed = true }
            }
        }
        .onChange(of: state.sessionAuthorizationContextID) { requestID = UUID(); privacy = nil; saving = false; failed = false }
        .onDisappear { requestID = UUID() }
    }

    private func save(_ value: MemberPrivacy) {
        guard !saving else { return }
        let previous = presentedPrivacy
        let authorization = state.sessionAuthorizationContextID
        requestID = UUID()
        privacy = value
        saving = true
        failed = false
        Task {
            defer { if authorization == state.sessionAuthorizationContextID { saving = false } }
            do {
                let updated = try await state.setMemberPrivacy(value)
                guard authorization == state.sessionAuthorizationContextID else { return }
                privacy = updated
            } catch {
                guard authorization == state.sessionAuthorizationContextID else { return }
                if let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) { privacy = nil }
                else { privacy = previous }
                failed = !(error is CancellationError)
            }
        }
    }
}
