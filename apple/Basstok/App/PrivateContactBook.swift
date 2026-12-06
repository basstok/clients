import Contacts
import CoreGraphics
import CryptoKit
import Foundation
import Observation

// The server owns the address book. This owner
// holds only the current Member's bounded reads and runs their contact operations.
@MainActor @Observable
final class PrivateContactBook {
    @ObservationIgnored private weak var state: AppState?
    private let vault: SessionVault
    private let contactReader = DevicePhoneContactsReader()
    private var savedContacts: [(scope: PersonalPresentation.Scope, reference: SavedContactReference, value: SavedPrivateContactResult)] = []
    // Each admitted record already has the existing 32-KiB details bound.
    private static let maximumSavedContacts = 64
    private(set) var revision: UInt64 = 0

    init(vault: SessionVault) { self.vault = vault }

    func bind(to state: AppState) { self.state = state }

    func clear() { savedContacts.removeAll() }

    func contactsChanged() { revision &+= 1 }

    var canRead: Bool { canSave && state?.isCommunityContext == false }

    var canSave: Bool {
        guard let state else { return false }
        return state.isAuthenticated && !state.phoneVerificationRequired &&
            !state.accountPresentationUnavailable && state.currentMemberIdentity != nil
    }

    func capturePrivateContactPicker(purpose: PrivateContactPickerPurpose? = nil) -> PrivateContactPickerContext? {
        guard canSave, let state else { return nil }
        return .init(scope: state.personalPresentationScope, originatingTab: state.selectedTab, purpose: purpose)
    }

    func isCurrentPrivateContactPicker(_ captured: PrivateContactPickerContext) -> Bool {
        canSave && captured.scope == state?.personalPresentationScope && captured.originatingTab == state?.selectedTab
    }

    private func checkCurrentPicker(_ context: PrivateContactPickerContext) throws {
        guard !Task.isCancelled, isCurrentPrivateContactPicker(context) else { throw CancellationError() }
    }


    // Read presentation only: editors still load a fresh exact revision.
    private func savedContact(_ reference: SavedContactReference, scope: PersonalPresentation.Scope) -> SavedPrivateContactResult? {
        savedContacts.first { $0.reference == reference && $0.scope.matchesAccountRead(scope) }?.value
    }

    func storeSavedContact(_ value: SavedPrivateContactResult, reference: SavedContactReference, scope: PersonalPresentation.Scope) {
        guard let state, scope == state.personalPresentationScope, reference.isValid, reference.owner == state.currentMemberIdentity,
              value.contact.id == reference.contactID,
              value.contact.isValid, (savedContact(reference, scope: scope)?.revision ?? 0) <= value.revision else { return }
        savedContacts.removeAll { $0.reference == reference }
        if savedContacts.count >= Self.maximumSavedContacts { savedContacts.removeFirst() }
        savedContacts.append((scope, reference, value))
        let assetID: String?
        if case .asset(let asset)? = value.contact.details.photo { assetID = asset.id } else { assetID = nil }
        state.personalPresentation.discardAvatar(.savedContact(reference), retaining: assetID)
    }

    private func discardSavedContact(_ reference: SavedContactReference) {
        savedContacts.removeAll { $0.reference == reference }
        state?.personalPresentation.discardAvatar(.savedContact(reference))
        state?.personalPresentation.callHistory.retireContact(reference)
    }

    // Explicit sync consent lives in the
    // device namespace. One-off selection leaves readAllowed false.
    func hasDeviceContactSyncConsent(_ captured: PrivateContactPickerContext) async -> Bool {
        let access = CNContactStore.authorizationStatus(for: .contacts)
        guard !Task.isCancelled, selectedContactReadAllowed(access), isCurrentPrivateContactPicker(captured),
              let connection = captured.authorization.connection, let owner = state?.currentMemberIdentity else { return false }
        let source = try? await vault.deviceContactSource(for: connection, memberID: owner.memberID)
        guard !Task.isCancelled, isCurrentPrivateContactPicker(captured), state?.currentMemberIdentity == owner,
              access == CNContactStore.authorizationStatus(for: .contacts) else { return false }
        return source?.readAllowed == true
    }


    func privateContactLists(cursor: String? = nil) async throws -> PrivateContactListPage {
        try await withContactAuthorization { try await $0.privateContactLists(cursor: cursor) }
    }
    func savePrivateContactList(name: String, revision: UInt64, id: String? = nil) async throws -> PrivateContactListResult {
        let result = try await withContactAuthorization { try await $0.savePrivateContactList(name: name, revision: revision, id: id) }
        contactsChanged()
        return result
    }
    func deletePrivateContactList(id: String, revision: UInt64) async throws {
        try await withContactAuthorization { try await $0.deletePrivateContactList(id: id, revision: revision) }
        contactsChanged()
    }
    func setPrivateContactListMembership(id: String, target: ContactTarget, included: Bool, revision: UInt64) async throws -> PrivateContactListResult {
        if case .savedContact(let reference) = target, reference.owner != state?.currentMemberIdentity { throw BasstokTransportError.invalidResponse }
        let result = try await withContactAuthorization {
            try await $0.setPrivateContactListMembership(id: id, target: target, included: included, revision: revision)
        }
        contactsChanged()
        return result
    }

    func contactDirectory(query: String = "", cursor: String? = nil, hidden: Bool = false,
                          view: ContactDirectoryView = .contacts, sort: ContactDirectorySort = .recent,
                          list: ContactDirectoryList = .all,
                          customList: String? = nil,
                          limit: Int = 50, exactPhone: Bool = false) async throws -> ContactDirectoryPage {
        guard let owner = state?.currentMemberIdentity else { throw CancellationError() }
        return try await withContactAuthorization(exactPhone ? .exactPhoneRead : .directory) { captured in
            try await captured.contactDirectory(expectedOwner: owner, query: query, cursor: cursor, hidden: hidden,
                limit: limit, view: view, sort: sort, list: list, customList: customList, exactPhone: exactPhone)
        }
    }

    func contactActivity(target: ContactTarget, cursor: String? = nil, source: ContactActivitySource? = nil) async throws -> ContactActivityPage {
        guard let owner = state?.currentMemberIdentity else { throw CancellationError() }
        return try await withContactAuthorization { captured in
            try await captured.contactActivity(expectedOwner: owner, target: target, cursor: cursor, source: source)
        }
    }

    func contactDraftOpen(target: ContactTarget, activity: ContactActivity) async throws -> ContactDraftOpen {
        guard let state, let owner = state.currentMemberIdentity else { throw CancellationError() }
        let mailboxRevision = state.personalPresentation.mailbox.mailboxAccessRevision
        let result = try await withContactAuthorization { captured in
            try await captured.contactDraftOpen(expectedOwner: owner, target: target, activity: activity)
        }
        guard mailboxRevision == state.personalPresentation.mailbox.mailboxAccessRevision else { throw CancellationError() }
        return result
    }

    func savedContactEmailPhotos(_ addresses: [String]) async throws -> SavedContactEmailPhotos {
        guard let state, let owner = state.currentMemberIdentity else { throw CancellationError() }
        let revision = self.revision
        let mailboxRevision = state.personalPresentation.mailbox.mailboxAccessRevision
        let result = try await withContactAuthorization { captured in
            try await captured.savedContactEmailPhotos(addresses, owner: owner)
        }
        guard revision == self.revision,
              mailboxRevision == state.personalPresentation.mailbox.mailboxAccessRevision else { throw CancellationError() }
        return result
    }

    func savedPrivateContact(_ reference: SavedContactReference) async throws -> SavedPrivateContactResult {
        guard let state, reference.isValid, reference.owner == state.currentMemberIdentity else {
            throw BasstokTransportError.invalidResponse
        }
        let scope = state.personalPresentationScope, revision = self.revision
        do {
            let result = try await withContactAuthorization(scope: scope) { captured in
                try await captured.savedPrivateContact(id: reference.contactID)
            }
            guard canRead, scope == state.personalPresentationScope, revision == self.revision,
                  !Task.isCancelled else { throw CancellationError() }
            storeSavedContact(result, reference: reference, scope: scope)
            return result
        } catch {
            if scope == state.personalPresentationScope, revision == self.revision,
               let denial = error as? BasstokAPIError, [401, 403, 404, 421].contains(denial.status) {
                discardSavedContact(reference)
            }
            throw error
        }
    }

    func cachedSavedPrivateContact(_ reference: SavedContactReference) -> SavedPrivateContactResult? {
        guard canRead, let state, reference.owner == state.currentMemberIdentity else { return nil }
        return savedContact(reference, scope: state.personalPresentationScope)
    }

    func cachedSavedContactAvatar(_ reference: SavedContactReference, photo: SavedContactPhoto?) -> CGImage? {
        guard canRead, let state, reference.owner == state.currentMemberIdentity,
              case .asset(let asset)? = photo else { return nil }
        // A list thumbnail remains useful while the same exact photo loads at
        // detail size. Explicit no-photo never selects an earlier image.
        return state.personalPresentation.avatar(owner: .savedContact(reference), assetID: asset.id,
            maximumPixels: 1, scope: state.personalPresentationScope)
    }

    func loadSavedContactAvatar(_ reference: SavedContactReference, photo: SavedContactPhoto?, maximumPixels: Int, quiet: Bool = false) async {
        guard reference.isValid, canRead, let state, reference.owner == state.currentMemberIdentity,
              (1...1000).contains(maximumPixels), case .asset(let asset)? = photo else { return }
        let scope = state.personalPresentationScope, revision = self.revision
        let current = { self.canRead && scope == state.personalPresentationScope &&
            revision == self.revision && !Task.isCancelled }
        if state.personalPresentation.avatar(owner: .savedContact(reference), assetID: asset.id,
            maximumPixels: maximumPixels, scope: scope) != nil { return }
        guard await state.loadAsset(id: asset.id, ownerAccountID: reference.owner.accountID, reportFailure: !quiet), current(),
              let metadata = state.assetMetadata(asset.id, ownerAccountID: reference.owner.accountID),
              metadata.memberImage == .privateContact(reference.contactID), metadata.size <= 8 * 1024 * 1024,
              metadata.mediaType.hasPrefix("image/") else { return }
        guard await state.loadAsset(id: asset.id, ownerAccountID: reference.owner.accountID, includePayload: true, reportFailure: !quiet), current(),
              let bytes = state.assetPayload(asset.id, ownerAccountID: reference.owner.accountID), bytes.count <= 8 * 1024 * 1024,
              let image = attachmentThumbnail(bytes, maximumPixelSize: maximumPixels) else { return }
        state.personalPresentation.storeAvatar(image, owner: .savedContact(reference), assetID: asset.id,
            maximumPixels: maximumPixels, scope: scope)
    }

    private func retainPrivateContactPhoto(_ asset: Asset, image: PickedContactImage, reference: SavedContactReference) {
        guard canRead, let state, reference.owner == state.currentMemberIdentity,
              asset.memberImage == .privateContact(reference.contactID), asset.size == UInt64(image.data.count),
              let thumbnail = attachmentThumbnail(image.data, maximumPixelSize: 1000) else { return }
        state.personalPresentation.storeAvatar(thumbnail, owner: .savedContact(reference), assetID: asset.id,
            maximumPixels: 1000, scope: state.personalPresentationScope)
    }

    // Current human and publication fences also apply after I/O.
    func replacePrivateContact(_ reference: SavedContactReference, original: SavedPrivateContact,
                               details: SavedContactDetails, revision: UInt64) async throws -> SavedPrivateContactResult {
        guard let state, reference.isValid, reference.owner == state.currentMemberIdentity, reference.contactID == original.id else {
            throw BasstokTransportError.invalidResponse
        }
        let scope = state.personalPresentationScope
        let result = try await withContactAuthorization(scope: scope) { captured in
            try await captured.replacePrivateContact(original, details: details, revision: revision)
        }
        storeSavedContact(result, reference: reference, scope: scope)
        contactsChanged()
        return result
    }

    // A deliberate editor photo change uses the exact-record image purpose
    // and the same photo-only PUT as picker capture.
    func changePrivateContactPhoto(_ reference: SavedContactReference, original: SavedPrivateContact,
                                   change: SavedContactPhotoChange, revision: UInt64,
                                   available: @escaping @MainActor @Sendable () -> Bool) async throws -> SavedPrivateContactResult {
        guard let state, reference.isValid, reference.owner == state.currentMemberIdentity,
              reference.contactID == original.id, change != .unchanged else { throw BasstokTransportError.invalidResponse }
        guard available() else { throw CancellationError() }
        let scope = state.personalPresentationScope
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && available() && self.canRead && scope == state.personalPresentationScope
        }
        let (result, uploaded) = try await withContactAuthorization(scope: scope) { captured in
            guard current() else { throw CancellationError() }
            let photo: SavedContactPhoto
            var uploaded: Asset?
            switch change {
            case .unchanged: throw BasstokTransportError.invalidResponse
            case .remove: photo = .none
            case .replace(let image):
                let asset = try await captured.uploadPrivateContactPhoto(image,
                    contactID: reference.contactID, memberID: reference.owner.memberID)
                uploaded = asset
                photo = .asset(.init(id: asset.id))
            }
            guard current() else { throw CancellationError() }
            var expected = original.details; expected.photo = photo
            let updated: SavedPrivateContactResult
            do {
                updated = try await captured.savePrivateContact(.init(photo: photo), revision: revision, id: reference.contactID)
            } catch {
                guard current() else { throw CancellationError() }
                if let error = error as? BasstokAPIError, (400...499).contains(error.status) { throw error }
                // One read can establish the exact accepted replacement after a
                // lost reply. No upload or mutation is automatically repeated.
                let current = try await captured.savedPrivateContact(id: reference.contactID)
                guard current.revision > revision, current.contact.details == expected,
                      current.contact.source == original.source, current.contact.selectionSource == original.selectionSource else { throw error }
                updated = current
            }
            guard updated.contact.id == reference.contactID, updated.contact.details == expected,
                  updated.contact.source == original.source, updated.contact.selectionSource == original.selectionSource else {
                throw BasstokTransportError.invalidResponse
            }
            return (updated, uploaded)
        }
        guard current() else { throw CancellationError() }
        storeSavedContact(result, reference: reference, scope: scope)
        if let uploaded, case .replace(let image) = change { retainPrivateContactPhoto(uploaded, image: image, reference: reference) }
        contactsChanged()
        return result
    }

    func deletePrivateContact(_ reference: SavedContactReference, revision: UInt64) async throws {
        guard reference.isValid, reference.owner == state?.currentMemberIdentity else { throw BasstokTransportError.invalidResponse }
        try await withContactAuthorization { captured in
            try await captured.deletePrivateContact(id: reference.contactID, revision: revision)
        }
        discardSavedContact(reference)
        contactsChanged()
    }


    func savedPrivateContacts(callID: String, cursor: String? = nil, limit: Int = 20) async throws -> SavedPrivateContactPage {
        try await withContactAuthorization { captured in
            try await captured.savedPrivateContacts(callID: callID, cursor: cursor, limit: limit)
        }
    }

    func setContactHidden(_ hidden: Bool, target: ContactTarget) async throws {
        if case .savedContact(let reference) = target, reference.owner != state?.currentMemberIdentity { throw BasstokTransportError.invalidResponse }
        try await withContactAuthorization { captured in
            try await captured.setContactHidden(hidden, target: target)
        }
        contactsChanged()
    }

    func contactName(number: String, selection: ContactNameSelection) async throws -> PrivateContactName {
        try await withContactAuthorization { captured in
            try await captured.contactName(number: number, selection: selection)
        }
    }

    func saveContactName(_ name: String, number: String, revision: UInt64, selection: ContactNameSelection) async throws -> PrivateContactName {
        try await withContactAuthorization { captured in
            try await captured.saveContactName(name, number: number, revision: revision, selection: selection)
        }
    }

    private func privateContactSelectionSource(_ picked: PickedPrivateContact, context: PrivateContactPickerContext) async throws -> SavedContactSource {
        guard isCurrentPrivateContactPicker(context), let owner = state?.currentMemberIdentity,
              let recordID = picked.sourceRecordID, let connection = context.authorization.connection else { throw CancellationError() }
        var namespace = try await vault.deviceContactSource(for: connection, memberID: owner.memberID)
        try checkCurrentPicker(context)
        if namespace == nil {
            let created = DeviceContactSource(sourceID: UUID().uuidString.lowercased(), readAllowed: false)
            do {
                try await vault.saveDeviceContactSource(created, replacing: nil, for: connection, memberID: owner.memberID)
                namespace = created
            } catch {
                try checkCurrentPicker(context)
                // A concurrent preparation may win the existing local compare-and-set.
                namespace = try await vault.deviceContactSource(for: connection, memberID: owner.memberID)
                guard namespace != nil else { throw error }
            }
        }
        try checkCurrentPicker(context)
        guard let namespace else { throw CancellationError() }
        return .init(sourceID: namespace.sourceID, recordID: recordID)
    }

    func selectedContactResolution(_ picked: PickedPrivateContact, context: PrivateContactPickerContext) async throws -> SavedPrivateContactPage {
        let source = try await privateContactSelectionSource(picked, context: context)
        return try await withContactAuthorization(.owner, scope: context.scope) { captured in
            try self.checkCurrentPicker(context)
            let result = try await captured.savedPrivateContacts(source: source)
            try self.checkCurrentPicker(context)
            return result
        }
    }

    func savedPrivateContacts(cursor: String? = nil) async throws -> SavedPrivateContactPage {
        try await withContactAuthorization { try await $0.savedPrivateContacts(cursor: cursor) }
    }

    func savePickedPrivateContact(_ picked: PickedPrivateContact, context: PrivateContactPickerContext,
                                  adopting: SavedContactReference? = nil, selectedRecord: PermittedContactSelection? = nil,
                                  selection: SavedContactSelection? = nil) async throws -> PickedPrivateContactSaveResult {
        let purpose = context.capturePurpose
        let phoneSelection = purpose == nil ? nil : picked.selection
        guard isCurrentPrivateContactPicker(context), let owner = state?.currentMemberIdentity,
              adopting.map({ $0.isValid && $0.owner == owner }) ?? true,
              selection.map({ $0 == picked.selection && $0.isPresent(in: picked.details) && adopting == nil && selectedRecord == nil }) ?? true,
              purpose == nil || (phoneSelection?.kind == .phone && phoneSelection?.isPresent(in: picked.details) == true && adopting == nil)
        else { throw CancellationError() }
        // An access-free snapshot does not create a source namespace or consult
        // Contacts Store. Engine resolves its exact supplied endpoints in this book.
        let source: SavedContactSource?
        if selection == nil { source = try await privateContactSelectionSource(picked, context: context) }
        else { source = nil }
        let result: PickedPrivateContactSaveResult = try await withContactAuthorization(.owner, scope: context.scope) { captured in
            try self.checkCurrentPicker(context)
            @MainActor func capture(revision: UInt64, source: SavedContactSource? = nil) async throws -> SavedPrivateContactResult {
                do {
                    return try await captured.savePrivateContact(picked.details, revision: revision, source: source,
                        selection: selection ?? phoneSelection, purpose: purpose)
                } catch {
                    try self.checkCurrentPicker(context)
                    guard let purpose else { throw error }
                    if let failure = error as? BasstokAPIError, (400...499).contains(failure.status) { throw error }
                    // One exact owner-private receipt read can confirm a lost
                    // response. Never recut a revision or repeat the write.
                    let page = try await captured.savedPrivateContacts(selectionRequestID: purpose.requestID)
                    try self.checkCurrentPicker(context)
                    guard page.revision > revision, let contact = page.items.first,
                          contact.lastPhoneSelection?.requestID == purpose.requestID,
                          contact.lastPhoneSelection?.phone == phoneSelection?.value else { throw error }
                    return .init(revision: page.revision, contact: contact)
                }
            }
            let saved: SavedPrivateContactResult
            if selection != nil {
                let book = try await captured.memberContacts()
                try self.checkCurrentPicker(context)
                // Only an exact receipt read may confirm a lost response;
                // never recut its revision or retry the mutation.
                saved = try await capture(revision: book.revision)
            } else {
                guard let source else { throw CancellationError() }
                let resolution = try await captured.savedPrivateContacts(source: source)
                var previous = resolution.items.first
                if let adopting, previous?.id != adopting.contactID {
                    let target = try await captured.savedPrivateContact(id: adopting.contactID)
                    guard target.revision == resolution.revision else { throw CancellationError() }
                    previous = target.contact
                }
                try self.checkCurrentPicker(context)
                if let selectedRecord {
                    try await SelectedContactReader().verify(selectedRecord)
                    try self.checkCurrentPicker(context)
                    guard selectedRecord.picked?.sourceRecordID == picked.sourceRecordID,
                          selectedRecord.picked?.details == picked.details, selectedRecord.picked?.photo == picked.photo else { throw CancellationError() }
                }
                let expectedID = adopting?.contactID ?? previous?.id ?? savedContactCreationID(owner, source: source)
                do {
                    if let adopting {
                        saved = try await captured.adoptPrivateContact(adopting, source: source, details: picked.details, revision: resolution.revision)
                    } else { saved = try await capture(revision: resolution.revision, source: source) }
                } catch {
                    try self.checkCurrentPicker(context)
                    guard purpose == nil else { throw error }
                    if let apiError = error as? BasstokAPIError, (400...499).contains(apiError.status) { throw error }
                    // One exact read may confirm an ambiguous publication; never retry a mutation.
                    let page = try await captured.savedPrivateContacts(source: source)
                    try self.checkCurrentPicker(context)
                    guard let current = page.items.first,
                          page.revision > resolution.revision, current.id == expectedID,
                          current.details.confirmsEnrichment(of: picked.details, retaining: previous?.details) else { throw error }
                    saved = .init(revision: page.revision, contact: current)
                }
            }
            try self.checkCurrentPicker(context)
            self.contactsChanged()
            // Existing accepted photos belong to this record; capture does not replace them.
            if saved.contact.details.photo != nil { return .init(saved: saved, photo: .notSupplied) }
            switch picked.photo {
            case .unavailable, .none: return .init(saved: saved, photo: .notSupplied)
            case .unusable(let issue): return .init(saved: saved, photo: .notSaved(issue))
            case .image(let image):
                var uploaded: Asset?
                do {
                    let asset = try await captured.uploadPrivateContactPhoto(image, contactID: saved.contact.id, memberID: owner.memberID)
                    uploaded = asset
                    try self.checkCurrentPicker(context)
                    let result = try await captured.savePrivateContact(.init(photo: .asset(.init(id: asset.id))),
                        revision: saved.revision, id: saved.contact.id)
                    guard result.contact.lastPhoneSelection == saved.contact.lastPhoneSelection else { throw BasstokTransportError.invalidResponse }
                    try self.checkCurrentPicker(context)
                    self.contactsChanged()
                    self.retainPrivateContactPhoto(asset, image: image,
                        reference: .init(owner: owner, contactID: result.contact.id))
                    return .init(saved: result, photo: .saved)
                } catch {
                    try self.checkCurrentPicker(context)
                    if let error = error as? BasstokAPIError, error.status == 401 || error.status == 403 { throw error }
                    if let uploaded {
                        do {
                            let current = try await captured.savedPrivateContact(id: saved.contact.id)
                            try self.checkCurrentPicker(context)
                            if current.contact.details.photo == .asset(.init(id: uploaded.id)), current.revision > saved.revision {
                                self.contactsChanged()
                                self.retainPrivateContactPhoto(uploaded, image: image,
                                    reference: .init(owner: owner, contactID: current.contact.id))
                                return .init(saved: current, photo: .saved)
                            }
                        } catch {
                            try self.checkCurrentPicker(context)
                            if let error = error as? BasstokAPIError, error.status == 401 || error.status == 403 { throw error }
                        }
                        return .init(saved: saved, photo: .unconfirmed)
                    }
                    return .init(saved: saved, photo: .notSaved(.saveFailed))
                }
            }
        }
        try checkCurrentPicker(context)
        storeSavedContact(result.saved,
            reference: .init(owner: owner, contactID: result.saved.contact.id), scope: context.scope)
        return result
    }

    private enum Access: Sendable { case directory, exactPhoneRead, owner }

    private func withContactAuthorization<Value: Sendable>(
        _ access: Access = .directory, scope expectedScope: PersonalPresentation.Scope? = nil,
        _ operation: @MainActor @Sendable (BasstokAPI) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        guard let state else { throw CancellationError() }
        let scope = expectedScope ?? state.personalPresentationScope
        let owner = state.currentMemberIdentity
        let current: @MainActor @Sendable () -> Bool = {
            let currentScope = state.personalPresentationScope
            switch access {
            case .directory:
                return self.canRead && scope == currentScope
            case .exactPhoneRead:
                return self.canRead && owner == state.currentMemberIdentity && scope.matchesAccountRead(currentScope)
            case .owner:
                return self.canSave && scope == currentScope
            }
        }
        guard current() else { throw CancellationError() }
        do {
            let result = try await state.withCurrentMemberSession(admittedUnder: scope.read.publication) { captured in
                guard current() else { throw CancellationError() }
                return try await operation(captured)
            }
            guard current() else { throw CancellationError() }
            return result
        } catch {
            guard current() else { throw CancellationError() }
            throw error
        }
    }

    func loadContacts(connectDeviceSource: Bool = false) async throws -> ContactsSnapshot {
        guard let state, state.isAuthenticated, let connection = state.connection,
              let memberID = state.currentMemberIdentity?.memberID else { throw CancellationError() }
        let fence = state.presentationPublicationFence()
        let previousSource = try await vault.deviceContactSource(for: connection, memberID: memberID)
        let access = CNContactStore.authorizationStatus(for: .contacts)
        return try await state.withCurrentMemberSession(admittedUnder: fence) { captured in
            let current: @MainActor () -> Bool = {
                !Task.isCancelled && state.isAuthenticated && !state.accountPresentationUnavailable &&
                    state.canPublishPresentation(fence) && access == CNContactStore.authorizationStatus(for: .contacts)
            }
            return try await self.refreshDeviceContacts(captured, connection: connection, memberID: memberID,
                previousSource: previousSource, access: access, explicitConnect: connectDeviceSource, current: current)
        }
    }

    private func refreshDeviceContacts(_ api: BasstokAPI, connection: AccountConnection, memberID: String,
                                       previousSource: DeviceContactSource?, access: CNAuthorizationStatus,
                                       explicitConnect: Bool, current: @MainActor () -> Bool) async throws -> ContactsSnapshot {
        let permitted = selectedContactReadAllowed(access)
        var deviceSource = previousSource
        var local: [AccountContact] = []
        var truncated = false
        var book = MemberContacts(revision: 0, sources: [])
        var failed = false
        do {
            book = try await api.memberContacts()
            guard current() else { throw CancellationError() }
            // The published source records connection intent. OS permission
            // and a namespace created by a one-off selection are insufficient.
            if deviceContactSyncAllowed(access, sourceID: previousSource?.sourceID, book: book, explicitConnect: explicitConnect) {
                let source = DeviceContactSource(sourceID: previousSource?.sourceID ?? UUID().uuidString.lowercased(), readAllowed: true)
                if source != previousSource {
                    try await vault.saveDeviceContactSource(source, replacing: previousSource, for: connection, memberID: memberID)
                    guard current() else { throw CancellationError() }
                }
                deviceSource = source
                let snapshot = try await contactReader.read()
                local = snapshot.contacts
                truncated = snapshot.truncated
                guard source == (try await vault.deviceContactSource(for: connection, memberID: memberID)), current() else {
                    throw CancellationError()
                }
                if truncated { failed = true }
                else if book.sources.first(where: { $0.id == source.sourceID })?.contacts != local {
                    book = try await api.setContactSource(source.sourceID, revision: book.revision, contacts: local)
                }
            } else if !permitted, let previousSource {
                if book.sources.contains(where: { $0.id == previousSource.sourceID }) {
                    book = try await api.setContactSource(previousSource.sourceID, revision: book.revision, contacts: nil)
                    guard current() else { throw CancellationError() }
                }
                if previousSource.readAllowed {
                    let withdrawn = DeviceContactSource(sourceID: previousSource.sourceID, readAllowed: false)
                    try await vault.saveDeviceContactSource(withdrawn, replacing: previousSource, for: connection, memberID: memberID)
                    deviceSource = withdrawn
                }
            }
        } catch {
            if error is CancellationError || (error as? BasstokAPIError)?.isSessionExpired == true { throw error }
            failed = true
        }
        guard deviceSource == (try await vault.deviceContactSource(for: connection, memberID: memberID)), current() else {
            throw CancellationError()
        }
        if let deviceSource, !permitted {
            book = MemberContacts(revision: book.revision, sources: book.sources.filter { $0.id != deviceSource.sourceID })
        }
        return ContactsSnapshot(contacts: book.combined(with: local), truncated: truncated, syncFailed: failed)
    }
}

extension AccountContact {
    init?(_ contact: CNContact) {
        var numbers: [String] = []
        for phone in contact.phoneNumbers.prefix(16) {
            if let number = pickedPhoneNumber(phone.value.stringValue), number.utf8.count <= 32,
               number.dropFirst().allSatisfy({ $0 != "+" }), !numbers.contains(number) { numbers.append(number) }
        }
        var emails: [String] = []
        for email in contact.emailAddresses.prefix(16) {
            if let address = newMessageEmailAddress(email.value as String)?.lowercased(),
               address.utf8.count <= 254, !emails.contains(address) { emails.append(address) }
        }
        guard let first = numbers.first ?? emails.first else { return nil }
        id = SHA256.hash(data: Data(contact.identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        let name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
        self.name = name.isEmpty || name.utf8.count > 512 || name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
            ? first : name
        self.numbers = numbers.sorted()
        self.emails = emails.sorted()
    }
}

private actor DevicePhoneContactsReader {
    func read() throws -> (contacts: [AccountContact], truncated: Bool) {
        let request = CNContactFetchRequest(keysToFetch: [CNContactIdentifierKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor, CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactFormatter.descriptorForRequiredKeys(for: .fullName)])
        request.sortOrder = .userDefault
        var contacts: [AccountContact] = []
        var scanned = 0
        var bytes = 0
        var truncated = false
        try CNContactStore().enumerateContacts(with: request) { contact, stop in
            if Task.isCancelled || contacts.count == 2000 || scanned == 10000 {
                stop.pointee = true
                truncated = true
                return
            }
            scanned += 1
            if let value = AccountContact(contact) {
                bytes += value.id.utf8.count + value.name.utf8.count + value.recipients.reduce(0) { $0 + $1.utf8.count }
                if bytes > 512 * 1024 { stop.pointee = true; truncated = true; return }
                contacts.append(value)
            }
        }
        try Task.checkCancellation()
        return (contacts, truncated)
    }
}
