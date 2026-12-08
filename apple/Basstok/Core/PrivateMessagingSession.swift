import CryptoKit
import Foundation

struct PrivateMessagingSession: Sendable {
    enum Failure: Error, Equatable, Sendable {
        case busy, unavailable, firstDeviceUnavailable, credentialUnconfirmed([String])
        case differentDevice, verificationMismatch, earlierSubmission
    }

    enum Trust: Equatable, Sendable {
        case firstUse, remembered, verified
    }

    struct Line: Identifiable, Sendable {
        let id: String
        let stamp: Date
        let mine: Bool
        let body: String?
    }

    struct Submission: Sendable {
        let result: SendResult
        let line: Line?
    }

    struct Page: Sendable {
        let attribution: String?
        let lines: [Line]
        let before: String?
        let forwardMore: Bool
        let newest: Bool
        let trust: Trust
        let binding: String?
        let pending: Bool
    }

    struct Fingerprints: Sendable {
        let own: String
        let current: String
        let remembered: String?
    }

    enum Opening: Sendable {
        case ready(Page)
        case waitingForPeer(Page)
        case changed(Page, Fingerprints)
        case previousInstallation(Page)
    }

    enum SendResult: Equatable, Sendable { case accepted, pending, previousPending }

    private struct Remote: Sendable {
        let identity: PrivateMessagingDeviceIdentity
        let bundle: PrivateMessagingBundle
    }

    private typealias Connection = PrivateMessagingInstallation.Connection
    private let installation: PrivateMessagingInstallation
    private let recipient: PrivateMessagingRecipient
    private let contact: PersonalContactTarget?
    private let state: PrivateMessagingState
    private let authorize: @Sendable () async throws -> Void
    private var api: BasstokAPI { installation.api }
    private var owner: PrivateMessagingOwner { installation.owner }

    init(installation: PrivateMessagingInstallation, recipient: PrivateMessagingRecipient, contact: PersonalContactTarget?,
         state: PrivateMessagingState, authorize: @escaping @Sendable () async throws -> Void) throws {
        guard recipient.valid, recipient.jid != installation.owner.jid, recipient.identity != installation.owner.member
        else { throw Failure.unavailable }
        self.installation = installation
        self.recipient = recipient
        self.contact = contact
        self.state = state
        self.authorize = authorize
    }

    /// Only an explicit exact-recipient journey can remember a first
    /// inbound key, and only after it authenticates and decrypts an envelope.
    func open(retryCredentialSetup: Bool = false, revoking id: String? = nil) async throws -> Opening {
        try await authorizedRead(retryCredentialSetup: retryCredentialSetup, revoking: id) { connection, availability in
            try await show(connection, availability: availability, position: .before(nil), deliberate: true)
        }
    }

    func loadEarlier(before: String) async throws -> Opening {
        try await authorizedRead { connection, availability in
            try await show(connection, availability: availability, position: .before(before), deliberate: true)
        }
    }

    func refresh() async throws -> Opening {
        try await authorizedRead { connection, availability in
            let position: PrivateMessagingWire.ArchivePosition
            if availability == .ready, connection.wire.profile.archiveInbox == true,
               let saved = try await state.snapshot().peer?.catchUp {
                position = .after(saved)
            } else {
                position = .before(nil)
            }
            return try await show(connection, availability: availability, position: position, deliberate: false)
        }
    }

    private func show(_ connection: Connection, availability: PrivateMessagingInstallation.ReadAvailability,
                      position: PrivateMessagingWire.ArchivePosition,
                      deliberate: Bool) async throws -> Opening {
        if availability != .ready {
            let page = try await read(connection, remote: nil, position: position, rememberOnReceive: false)
            return availability == .peerUnavailable ? .waitingForPeer(page) : .previousInstallation(page)
        }
        guard let remote = try await peer(connection.wire) else {
            let page = try await read(connection, remote: nil, position: position, rememberOnReceive: false)
            return .waitingForPeer(page)
        }
        if let current = try await state.snapshot().peer?.trust, current.device != remote.identity {
            let page = try await read(connection, remote: nil, position: position, rememberOnReceive: false)
            return .changed(page, fingerprints(connection, remote, current))
        }
        return .ready(try await read(connection, remote: remote, position: position, rememberOnReceive: deliberate))
    }

    func fingerprint() async throws -> Fingerprints {
        try await authorizedExchange { connection in
            guard let remote = try await peer(connection.wire) else { throw Failure.firstDeviceUnavailable }
            return fingerprints(connection, remote, try await state.snapshot().peer?.trust)
        }
    }

    func verify(_ compared: String) async throws -> Page {
        guard compared.utf8.count <= 128 else { throw Failure.verificationMismatch }
        return try await authorizedExchange { connection in
            guard let remote = try await peer(connection.wire) else { throw Failure.firstDeviceUnavailable }
            let expected = PrivateMessagingBundle.fingerprint(remote.identity.identityKey).filter { !$0.isWhitespace }
            guard compared.filter({ !$0.isWhitespace }).lowercased() == expected else { throw Failure.verificationMismatch }
            let previous = try await state.snapshot().peer
            if let previous, previous.trust.device != remote.identity,
               let pending = previous.pending {
                // A confirmation for the old key can be read. Sending a new
                // copy to a changed device needs an independent user decision.
                guard let receipt = try await api.privateMessagingStored(destination: recipient.jid, origin: pending.originID,
                                                                         content: pending.envelope)
                else { throw Failure.earlierSubmission }
                try await confirm(pending, receipt: receipt)
            }
            try await check()
            try await state.update { current in
                if var existing = current.peer, existing.trust.device == remote.identity {
                    existing.trust = try existing.trust.recognizing(remote.identity, independentlyVerified: true)
                    current.peer = existing
                } else {
                    guard current.peer?.pending == nil else { throw Failure.earlierSubmission }
                    current.peer = .init(trust: .init(device: remote.identity, status: .verified),
                                         ratchet: Data(), pending: nil, heartbeat: nil, catchUp: current.peer?.catchUp)
                }
                if let name = recipient.displayName.nilIfEmpty { current.attribution = name }
                return .init(result: ())
            }
            return try await read(connection, remote: remote, position: .before(nil), rememberOnReceive: false)
        }
    }

    /// A retry supplies no draft. This never consumes unrelated text while a
    /// previously staged submission is still waiting for exact confirmation.
    func send(_ draft: String?, displayedBinding: String?) async throws -> Submission {
        try await authorizedExchange { connection in
            guard let remote = try await peer(connection.wire) else { throw Failure.firstDeviceUnavailable }
            let latest = try await state.snapshot()
            if let pinned = latest.peer?.trust.device, pinned != remote.identity { throw Failure.differentDevice }
            if let draft {
                guard displayedBinding == remote.identity.binding else { throw Failure.differentDevice }
                if latest.peer?.pending != nil { return .init(result: .previousPending, line: nil) }
                guard try await flushHeartbeat(connection, remote: remote, staged: latest.peer?.heartbeat)
                else { throw Failure.earlierSubmission }
                try await check()
                let pending = try await state.update { current in
                    guard let local = current.device else { throw PrivateMessagingStateError.unavailable }
                    var peer = current.peer ?? .init(trust: .init(device: remote.identity, status: .remembered),
                                                     ratchet: Data(), pending: nil, heartbeat: nil)
                    guard peer.trust.device == remote.identity else { throw Failure.differentDevice }
                    guard peer.pending == nil, peer.heartbeat == nil else { throw Failure.earlierSubmission }
                    let crypto = try PrivateMessagingCrypto(keys: local.keys, ratchet: peer.ratchet)
                    let envelope = try crypto.encrypt(draft, sender: local.id, peer: remote.identity, bundle: remote.bundle)
                    let pending = PrivateMessagingPendingSend(origin: UUID(), body: draft, envelope: envelope)
                    peer.ratchet = try crypto.snapshot(device: false)
                    peer.pending = pending
                    current.peer = peer
                    if let name = recipient.displayName.nilIfEmpty { current.attribution = name }
                    return .init(result: pending)
                }
                return try await submit(pending, connection: connection)
            }
            guard let pending = latest.peer?.pending else { return .init(result: .accepted, line: nil) }
            return try await submit(pending, connection: connection)
        }
    }

    private func submit(_ pending: PrivateMessagingPendingSend, connection: Connection) async throws -> Submission {
        do {
            guard let receipt = try await transmit(connection, origin: pending.originID, envelope: pending.envelope)
            else { return .init(result: .pending, line: nil) }
            try await confirm(pending, receipt: receipt)
            let time = receipt.recordedAtMS.flatMap(PrivateMessagingRecovery.decimal)
                .map { Date(timeIntervalSince1970: Double($0) / 1000) } ?? Date()
            let line = Line(id: receipt.archiveID, stamp: time, mine: true, body: pending.body)
            return .init(result: .accepted, line: line)
        } catch {
            try await check()
            return .init(result: .pending, line: nil)
        }
    }

    private func confirm(_ pending: PrivateMessagingPendingSend, receipt: PrivateMessagingSentReceipt,
                         portable: PrivateMessagingRecovery.Row? = nil) async throws {
        let saved = try portable ?? receipt.recordedAtMS.map { value in
            guard let stamp = PrivateMessagingRecovery.decimal(value) else { throw PrivateMessagingRecovery.Failure.invalidSegment }
            return try PrivateMessagingRecovery.archiveEvidence(owner: owner, peer: recipient, archive: receipt.archiveID,
                origin: receipt.originID, direction: .outgoing, stamp: stamp, content: receipt.content).text(pending.body)
        }
        try await check()
        try await state.update { current in
            guard var peer = current.peer, peer.pending == pending else { throw Failure.earlierSubmission }
            peer.pending = nil
            current.peer = peer
            let value = try PrivateMessagingState.History(body: pending.body, envelope: pending.envelope, portable: saved)
            return .init(result: (), archive: .init(id: receipt.archiveID, value: value))
        }
    }

    private func read(_ connection: Connection, remote: Remote?, position: PrivateMessagingWire.ArchivePosition,
                      rememberOnReceive: Bool) async throws -> Page {
        let current = try await state.snapshot()
        var canReceive = false
        if let remote { canReceive = try await tryHeartbeat(connection, remote: remote, staged: current.peer?.heartbeat) }
        let page = try await connection.wire.archive(with: recipient.jid, position: position)
        let advances: Bool = switch position {
        case .before(nil), .after: connection.wire.profile.archiveInbox == true
        case .before(.some): false
        }
        var cursorBlocked = false
        var committedThrough: String?
        var lines: [Line] = []
        var pendingSend = current.peer?.pending
        for row in page.rows {
            let mine = row.from == owner.jid
            let control = row.envelope.ciphertext == nil
            if let saved = try await state.history(id: row.id) {
                guard try saved.matches(row.envelope), control == (saved.body == nil)
                else { throw PrivateMessagingStateError.identityChanged }
                if let body = saved.body {
                    if saved.portable == nil {
                        try await recordPortableHistory(row, saved: saved, body: body)
                    }
                    lines.append(.init(id: row.id, stamp: row.stamp, mine: mine, body: body))
                }
                if !cursorBlocked { committedThrough = row.id }
                continue
            }
            if mine, let staged = pendingSend, staged.originID == row.origin {
                guard staged.envelope == row.envelope else { throw PrivateMessagingStateError.identityChanged }
                let receipt = PrivateMessagingSentReceipt(archiveID: row.id, originID: row.origin,
                    to: recipient.jid, content: row.envelope)
                let evidence = try PrivateMessagingRecovery.archiveEvidence(row, owner: owner, peer: recipient)
                try await confirm(staged, receipt: receipt, portable: evidence.text(staged.body))
                pendingSend = nil
                lines.append(.init(id: row.id, stamp: row.stamp, mine: true, body: staged.body))
                if !cursorBlocked { committedThrough = row.id }
                continue
            }
            if !control {
                let evidence = try PrivateMessagingRecovery.archiveEvidence(row, owner: owner, peer: recipient)
                if let recovered = try await state.recoveredHistory(evidence) {
                    guard evidence.authenticates(recovered) else { throw PrivateMessagingRecovery.Failure.conflictingHistory }
                    lines.append(.init(id: row.id, stamp: row.stamp, mine: mine, body: recovered.body))
                    if !cursorBlocked { committedThrough = row.id }
                    continue
                }
            }
            var body: String?
            let targetsCurrentDevice = !mine && row.envelope.keys.contains(where: { $0.device == connection.local.id })
            if let remote, canReceive, targetsCurrentDevice, row.envelope.senderDevice == remote.identity.device {
                if let received = try await receive(row, remote: remote, remember: rememberOnReceive) {
                    body = received.body
                    canReceive = try await tryHeartbeat(connection, remote: remote, staged: received.heartbeat)
                    if !cursorBlocked { committedThrough = row.id }
                } else if current.peer == nil && !rememberOnReceive {
                    cursorBlocked = true
                } else if !cursorBlocked {
                    // An invalid body is rejected without consuming its key.
                    // An eventual valid copy has its own archive identity.
                    committedThrough = row.id
                }
            } else if targetsCurrentDevice {
                cursorBlocked = true
            } else if !cursorBlocked {
                committedThrough = row.id
            }
            if !control { lines.append(.init(id: row.id, stamp: row.stamp, mine: mine, body: body)) }
        }
        let updated = try await state.snapshot()
        if let local = updated.device, local.keys != connection.local.keys,
           !connection.wire.profile.supportsBoundCredentials || connection.boundActive {
            try await check()
            let bundle = try PrivateMessagingCrypto(keys: local.keys).bundle()
            do {
                try await connection.wire.publish(bundle, device: local.id, previouslyPublished: local.published)
            } catch {
                // The authentic incoming result already has local custody.
                // Retry publication before opening another command.
                try await check()
            }
        }
        if advances, let committedThrough, let remote, updated.peer != nil {
            try await check()
            let next = committedThrough
            try await state.update { current in
                guard var peer = current.peer, peer.trust.device == remote.identity else { throw Failure.differentDevice }
                if case .before(nil) = position, peer.catchUp != nil { return .init(result: ()) }
                peer.catchUp = next
                current.peer = peer
                return .init(result: ())
            }
        }
        let trust: Trust = switch updated.peer?.trust.status {
        case .none: .firstUse
        case .remembered: .remembered
        case .verified: .verified
        }
        let earlier: String?, forwardMore: Bool, newest: Bool
        switch position {
        case .before(nil): (earlier, forwardMore, newest) = (page.continuation, false, true)
        case .before(.some): (earlier, forwardMore, newest) = (page.continuation, false, false)
        case .after: (earlier, forwardMore, newest) = (nil, !cursorBlocked && page.continuation != nil, false)
        }
        return .init(attribution: recipient.displayName.nilIfEmpty ?? updated.attribution, lines: lines,
                     before: earlier, forwardMore: forwardMore && updated.peer != nil, newest: newest,
                     trust: trust, binding: remote?.identity.binding,
                     pending: updated.peer?.pending != nil)
    }

    private func recordPortableHistory(_ row: PrivateMessagingWire.ArchiveRow, saved: PrivateMessagingState.History,
                                       body: String) async throws {
        let evidence = try PrivateMessagingRecovery.archiveEvidence(row, owner: owner, peer: recipient)
        var enriched = saved
        enriched.portable = evidence.text(body)
        let value = enriched
        try await check()
        try? await state.update { _ in .init(result: (), archive: .init(id: row.id, value: value)) }
        try await check()
    }

    private typealias Received = (body: String?, heartbeat: PrivateMessagingState.Heartbeat?)

    private func receive(_ row: PrivateMessagingWire.ArchiveRow, remote: Remote, remember: Bool) async throws -> Received? {
        let snapshot = try await state.snapshot()
        guard snapshot.peer != nil || remember else { return nil }
        guard snapshot.peer != nil || row.envelope.ciphertext != nil else { return nil }
        try await check()
        do {
            return try await state.update { current in
                guard var local = current.device else { throw PrivateMessagingStateError.unavailable }
                var peer = current.peer ?? .init(trust: .init(device: remote.identity, status: .remembered),
                                                 ratchet: Data(), pending: nil, heartbeat: nil)
                guard peer.trust.device == remote.identity, peer.heartbeat == nil else { throw Failure.differentDevice }
                let native = try PrivateMessagingCrypto(keys: local.keys, ratchet: peer.ratchet)
                let decoded = try native.decrypt(row.envelope, receiver: local.id, peer: remote.identity)
                peer.ratchet = try native.snapshot(device: false)
                let heartbeat = decoded.heartbeat.map { PrivateMessagingState.Heartbeat(incoming: row.id, envelope: $0) }
                peer.heartbeat = heartbeat
                local.keys = try native.snapshot(device: true)
                current.device = local
                current.peer = peer
                if let name = recipient.displayName.nilIfEmpty { current.attribution = name }
                let portable: PrivateMessagingRecovery.Row?
                if let body = decoded.body {
                    portable = try PrivateMessagingRecovery.archiveEvidence(row, owner: owner, peer: recipient).text(body)
                } else {
                    portable = nil
                }
                let history = try PrivateMessagingState.History(body: decoded.body, envelope: row.envelope, portable: portable)
                let result: Received = (decoded.body, heartbeat)
                return .init(result: result, archive: .init(id: row.id, value: history))
            }
        } catch PrivateMessagingCrypto.Failure.cannotDecrypt {
            return nil
        }
    }

    private func flushHeartbeat(_ connection: Connection, remote: Remote,
                                staged: PrivateMessagingState.Heartbeat?) async throws -> Bool {
        guard let staged else { return true }
        guard staged.envelope.keys.first?.device == remote.identity.device,
              try await transmit(connection, origin: staged.origin, envelope: staged.envelope) != nil
        else { return false }
        try await check()
        try await state.update { current in
            guard var peer = current.peer, peer.trust.device == remote.identity, peer.heartbeat == staged
            else { throw Failure.differentDevice }
            peer.heartbeat = nil
            current.peer = peer
            return .init(result: ())
        }
        return true
    }

    private func tryHeartbeat(_ connection: Connection, remote: Remote,
                              staged: PrivateMessagingState.Heartbeat?) async throws -> Bool {
        do { return try await flushHeartbeat(connection, remote: remote, staged: staged) }
        catch {
            try await check()
            return false
        }
    }

    private func transmit(_ connection: Connection, origin: String, envelope: PrivateMessagingEnvelope) async throws -> PrivateMessagingSentReceipt? {
        try await sendPrivateMessagingEnvelope(api, connection.wire, recipient.jid, origin, envelope, authorize: check)
    }

    private func check() async throws {
        try Task.checkCancellation()
        try await authorize()
    }

    private func authorizedExchange<Result: Sendable>(retryCredentialSetup: Bool = false,
        _ action: @escaping @Sendable (Connection) async throws -> Result
    ) async throws -> Result {
        try await installation.exchange(retryCredentialSetup: retryCredentialSetup, admitPeer: admitPeer, operation: action)
    }

    private func authorizedRead(retryCredentialSetup: Bool = false, revoking id: String? = nil,
        _ action: @escaping @Sendable (Connection, PrivateMessagingInstallation.ReadAvailability) async throws -> Opening
    ) async throws -> Opening {
        try await installation.readArchive(retryCredentialSetup: retryCredentialSetup, revoking: id,
            admitPeer: {
                do { try await admitPeer() }
                catch let error as BasstokAPIError where error.status == 404 {
                    // A saved, exact conversation can still read its local
                    // archive while a former recipient no longer resolves.
                    guard try await state.snapshot().peer != nil else { throw error }
                    return false
                }
                return true
            }, operation: action)
    }

    private func admitPeer() async throws {
        try await check()
        if let contact {
            let exact = try await api.privateMessagingRecipient(contact)
            guard exact.jid == recipient.jid, exact.identity == recipient.identity else { throw Failure.differentDevice }
        }
    }

    private func peer(_ wire: PrivateMessagingWire) async throws -> Remote? {
        do {
            return try await currentPeer(wire)
        } catch PrivateMessagingTransportError.peerUnavailable {
            return nil
        }
    }

    private func currentPeer(_ wire: PrivateMessagingWire) async throws -> Remote? {
        let devices = try await wire.devices(for: recipient.jid)
        if devices.isEmpty { return nil }
        guard devices.count == 1, let id = devices.first,
              let bundle = try await wire.bundle(for: recipient.jid, device: id)
        else { throw Failure.firstDeviceUnavailable }
        let identity = PrivateMessagingDeviceIdentity(recipient: recipient.identity, jid: recipient.jid,
            device: id, identityKey: bundle.identity)
        guard identity.valid else { throw Failure.firstDeviceUnavailable }
        return .init(identity: identity, bundle: bundle)
    }

    private func fingerprints(_ connection: Connection, _ remote: Remote, _ remembered: PrivateMessagingTrust?) -> Fingerprints {
        .init(own: PrivateMessagingBundle.fingerprint(connection.bundle.identity),
              current: PrivateMessagingBundle.fingerprint(remote.identity.identityKey),
              remembered: remembered.flatMap {
                  $0.device == remote.identity ? nil : PrivateMessagingBundle.fingerprint($0.device.identityKey)
              })
    }
}

private func sendPrivateMessagingEnvelope(_ api: BasstokAPI, _ wire: PrivateMessagingWire, _ destination: String,
                                          _ origin: String, _ envelope: PrivateMessagingEnvelope,
                                          authorize: @Sendable () async throws -> Void) async throws -> PrivateMessagingSentReceipt? {
    if let receipt = try await api.privateMessagingStored(destination: destination, origin: origin, content: envelope) {
        return receipt
    }
    try await authorize()
    try await wire.send(to: destination, origin: origin, envelope: envelope)
    return try await api.privateMessagingStored(destination: destination, origin: origin, content: envelope)
}


struct PrivateMessagingRoomSession: Sendable {
    enum Failure: Error, Sendable { case membershipChanged, devicesChanged, roomUnavailable }
    enum SendResult: Equatable, Sendable { case accepted, pending, previousPending, membershipChanged, devicesChanged }

    struct Line: Identifiable, Sendable {
        let id: String
        let stamp: Date
        let sender: MemberIdentity?
        let mine: Bool
        let text: String?
    }

    struct Page: Sendable {
        let room: PrivateMessagingRoom
        let lines: [Line]
        let earlier: String?
        let later: String?
        let through: String?
        let pending: Bool
        let draft: String?
        let reviews: [PrivateMessagingState.RoomReview]
    }

    let installation: PrivateMessagingInstallation
    let id: PrivateMessagingRoomLocator
    private var api: BasstokAPI { installation.api }
    private var profile: PrivateMessagingProfile { installation.profile }
    private var owner: PrivateMessagingOwner { installation.owner }
    private var state: PrivateMessagingState { installation.state }

    func metadata() async throws -> PrivateMessagingRoom {
        try await check()
        let room = try await api.privateMessagingRoom(owner: owner.member, profile: profile, id: id)
        try await check()
        return room
    }

    func accept(invitation: String) async throws -> PrivateMessagingRoom {
        let selected = try await metadata()
        guard selected.invited, selected.invitationID == invitation else { throw Failure.membershipChanged }
        let accepted = try await api.acceptPrivateMessagingRoom(owner: owner.member, profile: profile, room: selected)
        try await check()
        return accepted
    }

    func changeMember(_ member: MemberIdentity, remove: Bool) async throws -> PrivateMessagingRoom {
        let selected = try await metadata()
        let updated = try await api.changePrivateMessagingRoomMember(owner: owner.member, profile: profile,
            room: selected, member: member, remove: remove)
        try await check()
        return updated
    }

    func refresh(after: String? = nil, approved: Set<String> = []) async throws -> Page {
        try await read(after: after, before: nil, older: false, approved: approved)
    }

    func earlier(before: String? = nil, approved: Set<String> = []) async throws -> Page {
        try await read(after: nil, before: before, older: true, approved: approved)
    }

    private func read(after: String?, before: String?, older: Bool, approved: Set<String>) async throws -> Page {
        let requested = try await metadata()
        if requested.invited {
            return .init(room: requested, lines: [], earlier: nil, later: nil, through: nil,
                         pending: false, draft: nil, reviews: [])
        }
        return try await installation.exchange { connection in
            guard connection.boundActive else { throw Failure.roomUnavailable }
            let status = try await state.roomStatus(id)
            if let pending = status.pending { _ = try await attempt { try await confirm(pending) } }
            let selected = try await metadata()
            guard selected.membershipRevision == requested.membershipRevision else { throw Failure.membershipChanged }
            let participants = selected.memberJIDs ?? []
            try await state.rememberRoomMembers(id, members: participants)
            let cursor = after ?? status.after
            let from: PrivateMessagingWire.ArchivePosition? = older ? .before(before) : cursor.map { .after($0) }
            let archive: PrivateMessagingWire.ArchivePage
            do { archive = try await connection.wire.roomArchive(selected, position: from) }
            catch PrivateMessagingTransportError.invalidExchange where !older && after == nil && cursor != nil {
                // A deliberate rejoin can replace the archive floor.
                archive = try await connection.wire.roomArchive(selected)
            }
            var lines: [Line] = []
            var reviews: [PrivateMessagingState.RoomReview] = []
            var through: String?
            var unresolved = false
            for row in archive.rows {
                try await check()
                let member = participants.first(where: { $0.jid == row.from })?.member
                let mine = row.from == owner.jid
                var text = try await state.roomBody(id, row: row)
                if text == nil, !(mine && row.envelope.senderDevice == connection.local.id),
                   row.envelope.keys.contains(where: { $0.device == connection.local.id }) {
                    var peer: PrivateMessagingDeviceIdentity?
                    if let member { peer = try await currentPeer(connection.wire, member, row.from, row.envelope.senderDevice) }
                    if peer == nil { peer = try await state.roomPeerIdentity(id, jid: row.from, device: row.envelope.senderDevice) }
                    if let peer {
                        do {
                            if try await flushHeartbeat(connection.wire, peer) {
                                text = try await state.receiveRoom(id, row: row, identity: peer, approved: approved)
                            } else { unresolved = true }
                        } catch let change as PrivateMessagingState.RoomReviewRequired {
                            reviews += change.devices.filter { review in !reviews.contains { $0.binding == review.binding } }
                            unresolved = true
                        } catch PrivateMessagingTransportError.invalidExchange {
                            unresolved = true
                        } catch is BasstokAPIError {
                            unresolved = true
                        }
                    }
                }
                if !unresolved { through = row.id }
                lines.append(.init(id: row.id, stamp: row.stamp, sender: member, mine: mine, text: text))
            }
            do { try await installation.republishRoomPrekeys(connection) }
            catch { try await check() }
            let latest = try await metadata()
            guard latest.membershipRevision == selected.membershipRevision else { throw Failure.membershipChanged }
            if !older, after == nil || after == status.after, let through {
                try await state.saveRoomPosition(id, after: through)
            }
            let retained = try await state.roomStatus(id)
            return .init(room: latest, lines: lines, earlier: older ? archive.continuation : nil,
                         later: older ? nil : archive.continuation, through: through, pending: retained.pending != nil,
                         draft: retained.draft, reviews: reviews)
        }
    }

    func send(_ text: String?, authored: PrivateMessagingRoom, approved: Set<String> = []) async throws -> SendResult {
        guard authored.id == id, !authored.invited else { throw Failure.membershipChanged }
        try await check()
        return try await installation.exchange { connection in
            guard connection.boundActive else { throw Failure.roomUnavailable }
            let earlier = try await state.roomStatus(id).pending
            if let earlier {
                let receipt = try await attempt { try await confirm(earlier) }
                if receipt == true { return text == nil ? .accepted : .previousPending }
                if receipt == nil || text != nil { return text == nil ? .pending : .previousPending }
            }
            let selected = try await metadata()
            let revision = earlier?.revision ?? authored.membershipRevision
            if selected.membershipRevision != revision || selected.members.count < 2 || selected.invitations?.isEmpty == false {
                if let earlier, let new = PrivateMessagingRecovery.decimal(selected.membershipRevision),
                   let old = PrivateMessagingRecovery.decimal(revision), new > old {
                    switch try await attempt({ try await confirm(earlier) }) {
                    case true?: return .accepted
                    case false?: try await state.finishRoomSend(id, selected: earlier, archive: nil)
                    case nil: return .pending
                    }
                }
                return .membershipChanged
            }
            let targets = try await completeDevices(connection, selected)
            let sender = PrivateMessagingDeviceIdentity(recipient: owner.member, jid: owner.jid,
                device: connection.local.id, identityKey: connection.bundle.identity)
            let deviceSet = try privateMessagingRoomDeviceSetDigest(targets.map(\.identity) + [sender], host: profile.host)
            if let earlier, earlier.devicesSHA256 != deviceSet {
                if try await attempt({ try await confirm(earlier) }) == true { return .accepted }
                return .devicesChanged
            }
            let reviews = try await state.roomReviews(id, targets: targets, approved: approved)
            guard reviews.isEmpty else { throw PrivateMessagingState.RoomReviewRequired(devices: reviews) }
            if earlier == nil {
                for target in targets {
                    guard try await flushHeartbeat(connection.wire, target.identity)
                    else { throw PrivateMessagingSession.Failure.earlierSubmission }
                }
            }
            guard try await metadata() == selected else { return .membershipChanged }
            let pending: PrivateMessagingState.RoomSend
            if let earlier { pending = earlier }
            else if let text {
                pending = try await state.stageRoomSend(id, revision: revision, targets: targets, approved: approved, body: text)
            } else { return .accepted }
            let sent = try await attempt {
                try await check()
                try await connection.wire.joinRoom(selected, nick: pending.nick)
                try await connection.wire.sendRoom(selected, origin: pending.originID, revision: pending.revision,
                                                   devicesSHA256: pending.devicesSHA256,
                                                   envelope: pending.envelope)
                return try await confirm(pending)
            }
            return sent == true ? .accepted : .pending
        }
    }

    private func confirm(_ pending: PrivateMessagingState.RoomSend) async throws -> Bool {
        try await check()
        guard let receipt = try await api.privateMessagingRoomReceipt(profile: profile, id: id,
            origin: pending.originID, revision: pending.revision, devicesSHA256: pending.devicesSHA256,
            expected: pending.envelope) else { return false }
        try await check()
        try await state.finishRoomSend(id, selected: pending, archive: receipt.archiveID)
        return true
    }

    private func attempt(_ action: () async throws -> Bool) async throws -> Bool? {
        do { return try await action() }
        catch { try await check(); return nil }
    }

    private func completeDevices(_ connection: PrivateMessagingInstallation.Connection, _ room: PrivateMessagingRoom)
        async throws -> [PrivateMessagingState.RoomTarget] {
        var selected = Set<UInt32>()
        var result: [PrivateMessagingState.RoomTarget] = []
        for member in room.memberJIDs ?? [] {
            let announced = try await connection.wire.devices(for: member.jid)
            guard !announced.isEmpty else { throw PrivateMessagingSession.Failure.firstDeviceUnavailable }
            for id in announced {
                guard selected.insert(id).inserted else { throw Failure.devicesChanged }
                guard let bundle = try await connection.wire.bundle(for: member.jid, device: id)
                else { throw PrivateMessagingSession.Failure.firstDeviceUnavailable }
                if id == connection.local.id {
                    guard member.member == owner.member, member.jid == owner.jid, bundle.identity == connection.bundle.identity
                    else { throw PrivateMessagingStateError.identityChanged }
                } else {
                    result.append(.init(identity: .init(recipient: member.member, jid: member.jid,
                                          device: id, identityKey: bundle.identity), bundle: bundle))
                }
            }
        }
        guard selected.contains(connection.local.id), !result.isEmpty
        else { throw PrivateMessagingSession.Failure.firstDeviceUnavailable }
        return result.sorted { $0.identity.device < $1.identity.device }
    }

    private func currentPeer(_ wire: PrivateMessagingWire, _ owner: MemberIdentity, _ jid: String, _ device: UInt32)
        async throws -> PrivateMessagingDeviceIdentity? {
        guard try await wire.devices(for: jid).contains(device), let bundle = try await wire.bundle(for: jid, device: device)
        else { return nil }
        return .init(recipient: owner, jid: jid, device: device, identityKey: bundle.identity)
    }

    private func flushHeartbeat(_ wire: PrivateMessagingWire, _ peer: PrivateMessagingDeviceIdentity) async throws -> Bool {
        guard let staged = try await state.roomHeartbeat(id, peer: peer) else { return true }
        guard try await sendPrivateMessagingEnvelope(api, wire, peer.jid, staged.origin, staged.envelope,
                                                     authorize: check) != nil else { return false }
        try await check()
        try await state.finishRoomHeartbeat(id, identity: peer, sent: staged)
        return true
    }

    private func check() async throws {
        try Task.checkCancellation()
        guard id.valid, profile.supportsEncryptedRooms else { throw Failure.roomUnavailable }
        try await installation.authorize()
    }
}

func privateMessagingRoomDeviceSetDigest(_ devices: [PrivateMessagingDeviceIdentity], host: String) throws -> String {
    guard (1...PrivateMessagingEnvelope.maximumRoomDevices).contains(devices.count),
          Set(devices.map(\.device)).count == devices.count
    else { throw PrivateMessagingTransportError.invalidExchange }
    var transcript = "basstok-xmpp-room-device-set-v1\n"
    for device in devices.sorted(by: { $0.device < $1.device }) {
        guard device.valid, PrivateMessagingProfile.validJID(device.jid, domain: host),
              let localpart = device.jid.split(separator: "@").first
        else { throw PrivateMessagingTransportError.invalidExchange }
        transcript += "\(device.device)\t\(localpart)\t\(device.identityKey.base64EncodedString())\n"
    }
    return SHA256.hash(data: Data(transcript.utf8)).map { String(format: "%02x", $0) }.joined()
}

// An authenticated local installation can enroll when Messages opens, before
// a person or any encrypted body has been selected.
struct PrivateMessagingInstallation: Sendable {
    private typealias Failure = PrivateMessagingSession.Failure

    enum Enrollment: Sendable {
        case ready
        case previousInstallation(PrivateMessagingWire.OwnDevice, replacementAvailable: Bool)
    }

    enum ReadAvailability: Equatable, Sendable { case ready, peerUnavailable, previousInstallation }

    struct Connection: Sendable {
        let wire: PrivateMessagingWire
        let local: PrivateMessagingState.Device
        let bundle: PrivateMessagingBundle
        let boundActive: Bool

        init(wire: PrivateMessagingWire, local: PrivateMessagingState.Device, bundle: PrivateMessagingBundle,
             boundActive: Bool = false) {
            self.wire = wire
            self.local = local
            self.bundle = bundle
            self.boundActive = boundActive
        }
    }

    private struct SelectedInstallation: Error {
        let device: PrivateMessagingWire.OwnDevice
        let replacementAvailable: Bool
    }

    private struct GateKey: Hashable, Sendable {
        let origin: URL
        let member: MemberIdentity
    }

    private actor Gate {
        private var active: Set<GateKey> = []
        private var automatic: Set<GateKey> = []
        private var retirements: Set<GateKey> = []

        func acquire(_ key: GateKey) throws {
            guard active.insert(key).inserted else { throw Failure.busy }
        }
        func release(_ key: GateKey) { active.remove(key) }

        func beginAutomatic(_ key: GateKey) -> Bool {
            !active.contains(key) && automatic.insert(key).inserted
        }
        func acquireRecovery(_ key: GateKey) async throws {
            let deadline = ContinuousClock.now + .seconds(15)
            while automatic.contains(key) {
                guard ContinuousClock.now < deadline else { throw Failure.busy }
                try await Task.sleep(for: .milliseconds(100))
            }
            try Task.checkCancellation()
            try acquire(key)
        }
        func endAutomatic(_ key: GateKey) { _ = automatic.remove(key) }

        func beginRetirement(_ key: GateKey) -> Bool { retirements.insert(key).inserted }
        func endRetirement(_ key: GateKey) { _ = retirements.remove(key) }
    }

    private static let gate = Gate()
    let api: BasstokAPI
    let owner: PrivateMessagingOwner
    let profile: PrivateMessagingProfile
    let state: PrivateMessagingState
    let authorize: @Sendable () async throws -> Void

    private var supportsFixtureReplacement: Bool {
        // The current guarded publication selects a PEP device. First-party
        // credential fencing is a separate serving requirement for replacement.
        return false
    }

    func enroll(retryCredentialSetup: Bool = false, replacing: PrivateMessagingWire.OwnDevice? = nil,
                revoking id: String? = nil) async throws -> Enrollment {
        if profile.supportsBoundCredentials {
            do {
                try await withConnection(retryCredentialSetup: retryCredentialSetup, revoking: id,
                    replacing: replacing) { connection in
                    guard connection.boundActive else { throw Failure.unavailable }
                }
            } catch let selection as SelectedInstallation {
                return .previousInstallation(selection.device, replacementAvailable: selection.replacementAvailable)
            }
            return .ready
        }
        guard replacing == nil || supportsFixtureReplacement else { throw Failure.unavailable }
        return try await withConnection(retryCredentialSetup: retryCredentialSetup, revoking: id) { connection in
            if let previous = try await previousInstallation(connection), previous != replacing {
                return .previousInstallation(previous, replacementAvailable: replacementAvailable(connection))
            }
            do {
                _ = try await publish(connection, replacing: replacing)
                return .ready
            } catch PrivateMessagingStateError.existingInstallation {
                guard let winner = try await previousInstallation(connection)
                else { throw PrivateMessagingStateError.existingInstallation }
                return .previousInstallation(winner, replacementAvailable: replacementAvailable(connection))
            }
        }
    }

    func refreshDisplacedCredential() async {
        guard profile.supportsBoundCredentials else { return }
        let key = GateKey(origin: owner.origin, member: owner.member)
        guard await Self.gate.beginRetirement(key) else { return }
        // Enrolling and sending use the confirmed installation while a failed
        // cleanup keeps the bound vault entry for the next ordinary open.
        try? await retireDisplacedCredential()
        await Self.gate.endRetirement(key)
    }

    func recoveryStep(key text: String, restoring: Bool) async throws -> PrivateMessagingRecovery.Progress {
        let recoveryKey = try PrivateMessagingRecovery.key(text)
        return try await withRecovery { operation in
            if restoring { return try await operation.restoreStep(key: recoveryKey) }
            return try await operation.backupStep(key: recoveryKey, login: recoveryLogin())
        }
    }

    func backupRecoveryStep() async throws -> PrivateMessagingRecovery.Progress {
        try await withRecovery { operation in
            let automatic = try await state.automaticRecoveryEnabled()
            return try await operation.backupStep(login: recoveryLogin(), saveWithPlatform: automatic)
        }
    }

    func automaticRecoveryStep() async throws -> PrivateMessagingRecovery.Progress {
        guard profile.supportsReadableHistoryRecovery, try await state.automaticRecoveryNeedsWork() else { return .empty }
        let key = GateKey(origin: owner.origin, member: owner.member)
        guard await Self.gate.beginAutomatic(key) else { return .more }
        let operation = PrivateMessagingRecovery.Operation(api: api, owner: owner, state: state, authorize: {
            try await check()
            guard try await state.automaticRecoveryEnabled() else { throw CancellationError() }
        })
        do {
            let progress = try await operation.backupStep(login: recoveryLogin(), saveWithPlatform: true, automatic: true)
            await Self.gate.endAutomatic(key)
            return progress
        } catch {
            await Self.gate.endAutomatic(key)
            throw error
        }
    }

    func restoreRecoveryStep() async throws -> PrivateMessagingRecovery.Progress {
        try await withRecovery { operation in try await operation.restoreStep() }
    }

    func restoreRecoveryFromKeychain() async throws -> PrivateMessagingRecovery.Progress {
        try await withRecovery { operation in
            try await operation.restoreStep(from: state.recoveryKeychain)
        }
    }

    func recoveryCode() async throws -> String {
        try await withRecovery { operation in try await operation.recoveryCode() }
    }

    func saveRecoveryKeyToKeychain(_ text: String? = nil) async throws {
        let key = try text.map(PrivateMessagingRecovery.key)
        let keychain = state.recoveryKeychain
        try await withRecovery { operation in
            try await operation.rememberKey(key, in: keychain)
        }
    }

    func recoverySelection() async throws -> PrivateMessagingRecovery.Head {
        try await withRecovery { operation in try await operation.inspect() }
    }

    func recoveryStatus() async throws -> PrivateMessagingRecovery.Status {
        try await withRecovery { operation in try await operation.status() }
    }

    func recoveryOffer() async throws -> PrivateMessagingRecovery.Head? {
        guard try await state.automaticRecoveryPreference() == nil else { return nil }
        let status = try await recoveryStatus()
        let head = status.selection
        guard status.automatic == nil, head.revision == "0", head.pendingRequestID == nil,
              head.retirementPending != true else { return nil }
        return head
    }

    func setAutomaticRecovery(enablingAt selection: PrivateMessagingRecovery.Head?) async throws {
        try await withRecovery { operation in
            if let selection { try await operation.enableAutomatic(expected: selection) }
            else { try await operation.disableAutomatic() }
        }
    }

    func maintainRecovery(_ action: PrivateMessagingRecovery.Maintenance, expected: PrivateMessagingRecovery.Head,
        progress: @escaping @Sendable (PrivateMessagingRecovery.Head) async -> Void) async throws -> PrivateMessagingRecovery.Head {
        var current = try await maintainRecoveryStep(action, expected: expected)
        await progress(current)
        while action != .discard, current.retirementPending == true {
            try await Task.sleep(for: .seconds(1))
            current = try await maintainRecoveryStep(.retire, expected: current)
            await progress(current)
        }
        return current
    }

    private func maintainRecoveryStep(_ action: PrivateMessagingRecovery.Maintenance,
        expected: PrivateMessagingRecovery.Head) async throws -> PrivateMessagingRecovery.Head {
        try await withRecovery { operation in
            try await operation.maintain(action, expected: expected, login: recoveryLogin())
        }
    }

    private func recoveryLogin() async throws -> PrivateMessagingCredential {
        guard let login = try await state.snapshot().device?.boundLogin, login.confirmed, let credential = login.credential
        else { throw PrivateMessagingRecovery.Failure.unavailable }
        return credential
    }

    private func withRecovery<Result: Sendable>(
        _ operation: @Sendable (PrivateMessagingRecovery.Operation) async throws -> Result
    ) async throws -> Result {
        guard profile.supportsReadableHistoryRecovery else { throw PrivateMessagingRecovery.Failure.unavailable }
        let key = GateKey(origin: owner.origin, member: owner.member)
        try await Self.gate.acquireRecovery(key)
        do {
            let result = try await operation(.init(api: api, owner: owner, state: state, authorize: check))
            try await check()
            await Self.gate.release(key)
            return result
        } catch {
            await Self.gate.release(key)
            throw error
        }
    }

    private func previousInstallation(_ connection: Connection) async throws -> PrivateMessagingWire.OwnDevice? {
        try await announcedInstallation(connection.wire, excluding: connection.local.id)
    }

    private func announcedInstallation(_ wire: PrivateMessagingWire, excluding localID: UInt32? = nil)
            async throws -> PrivateMessagingWire.OwnDevice? {
        let announced = try await wire.devices(for: owner.jid)
        if announced.isEmpty || (announced.count == 1 && announced.first == localID) { return nil }
        guard announced.count == 1, let previous = announced.first,
              let bundle = try await wire.bundle(for: owner.jid, device: previous)
        else { throw PrivateMessagingStateError.existingInstallation }
        return .init(id: previous, key: bundle.identity)
    }

    private func replacementAvailable(_ connection: Connection) -> Bool {
        supportsFixtureReplacement && !connection.local.published
    }


    func createRoom(title: String, members: [MemberIdentity]) async throws -> PrivateMessagingRoom {
        guard profile.supportsEncryptedRooms, PrivateMessagingRoom.validTitle(title),
              !title.unicodeScalars.contains(where: { $0 == "\u{fffe}" || $0 == "\u{ffff}" }),
              (2..<PrivateMessagingRoom.maximumMembers).contains(members.count),
              Set(members).count == members.count,
              members.allSatisfy({ $0.accountID != owner.member.accountID &&
                  ActivityPush.validReference($0.accountID) && ActivityPush.validReference($0.memberID) })
        else { throw PrivateMessagingRoomSession.Failure.roomUnavailable }
        let intent = PrivateMessagingOwner.digest([title] + members.sorted().flatMap { [$0.accountID, $0.memberID] })
        let (address, attempt) = try await withConnection(retryCredentialSetup: false) { connection in
            guard connection.boundActive else { throw Failure.unavailable }
            try await check()
            // Persist before the first room stanza so a fresh stream can resume.
            let attempt = try await state.prepareRoomCreation(intent: intent)
            let address = try await connection.wire.createRoom(requestID: attempt.requestID, title: title)
            return (address, attempt)
        }
        var room = try await createdRoom(address: address, title: title)
        for member in members {
            try await check()
            if room.members.contains(member) || room.invitations?.contains(where: { $0.member == member }) == true {
                continue
            }
            room = try await api.changePrivateMessagingRoomMember(owner: owner.member,
                profile: profile, room: room, member: member, remove: false)
        }
        try await check()
        try await state.finishRoomCreation(attempt)
        return room
    }

    private func createdRoom(address: String, title: String) async throws -> PrivateMessagingRoom {
        var cursor: String?
        repeat {
            try await check()
            let page = try await api.privateMessagingRooms(owner: owner.member, profile: profile, cursor: cursor)
            let matches = page.items.filter { $0.jid == address }
            if !matches.isEmpty {
                guard matches.count == 1, let room = matches.first, !room.invited,
                      room.founder == owner.member, room.title.utf8.elementsEqual(title.utf8)
                else { throw PrivateMessagingRoomSession.Failure.roomUnavailable }
                return room
            }
            cursor = page.nextCursor
        } while cursor != nil
        throw PrivateMessagingRoomSession.Failure.roomUnavailable
    }

    func exchange<Result: Sendable>(retryCredentialSetup: Bool = false,
        admitPeer: @escaping @Sendable () async throws -> Void = {},
        operation: @escaping @Sendable (Connection) async throws -> Result
    ) async throws -> Result {
        try await withConnection(retryCredentialSetup: retryCredentialSetup, admitPeer: admitPeer) { connection in
            let published = try await publish(connection)
            return try await operation(published)
        }
    }

    func readArchive<Result: Sendable>(retryCredentialSetup: Bool, revoking id: String?,
        admitPeer: @escaping @Sendable () async throws -> Bool,
        operation: @escaping @Sendable (Connection, ReadAvailability) async throws -> Result
    ) async throws -> Result {
        let peerCurrent = try await admitPeer()
        return try await withConnection(retryCredentialSetup: retryCredentialSetup, revoking: id,
                                        allowLegacyRead: true) { connection in
            guard peerCurrent else { return try await operation(connection, .peerUnavailable) }
            if profile.supportsBoundCredentials && !connection.boundActive {
                return try await operation(connection, .previousInstallation)
            }
            let published: Connection
            do {
                published = try await publish(connection)
            } catch PrivateMessagingStateError.existingInstallation {
                return try await operation(connection, .previousInstallation)
            }
            return try await operation(published, .ready)
        }
    }

    private func withConnection<Result: Sendable>(retryCredentialSetup: Bool, revoking id: String? = nil,
        replacing: PrivateMessagingWire.OwnDevice? = nil, allowLegacyRead: Bool = false,
        admitPeer: @escaping @Sendable () async throws -> Void = {},
        operation: @escaping @Sendable (Connection) async throws -> Result
    ) async throws -> Result {
        guard owner.valid, profile.jid == owner.jid, profile.supportsFirstParty
        else { throw Failure.unavailable }
        let key = GateKey(origin: owner.origin, member: owner.member)
        try await Self.gate.acquire(key)
        do {
            try await check()
            guard let current = try await api.privateMessagingProfile(), current.jid == profile.jid,
                  current.host == profile.host, current.port == profile.port, current.supportsFirstParty,
                  profile.archiveInbox != true || current.archiveInbox == true,
                  !profile.supportsEncryptedRooms || current.supportsEncryptedRooms,
                  profile.guardedDeviceEnrollment != true || current.guardedDeviceEnrollment == true,
                  current.supportsBoundCredentials == profile.supportsBoundCredentials
            else { throw Failure.unavailable }
            try await admitPeer()
            let local = try await installation()
            let bundle = try PrivateMessagingCrypto(keys: local.keys).bundle()
            let result: Result
            if profile.supportsBoundCredentials {
                result = try await withBoundConnection(local: local, bundle: bundle, retrySetup: retryCredentialSetup,
                    replacing: replacing, revoking: id, allowLegacyRead: allowLegacyRead, operation: operation)
            } else {
                guard local.boundLogin == nil else { throw Failure.unavailable }
                let login = try await credential(local, retrySetup: retryCredentialSetup, revoking: id)
                result = try await connected(login) { wire in
                    try await operation(.init(wire: wire, local: local, bundle: bundle))
                }
            }
            try await check()
            await Self.gate.release(key)
            return result
        } catch {
            await Self.gate.release(key)
            throw error
        }
    }

    private func publish(_ connection: Connection, replacing: PrivateMessagingWire.OwnDevice? = nil) async throws -> Connection {
        let local = connection.local
        try await check()
        guard !profile.supportsBoundCredentials || connection.boundActive else { throw Failure.unavailable }
        try await connection.wire.publish(connection.bundle, device: local.id, previouslyPublished: local.published,
                                          replacing: replacing)
        guard !local.published else { return connection }
        try await check()
        let updated = try await state.update { current in
            guard var device = current.device, device.id == local.id else { throw Failure.unavailable }
            device.published = true
            current.device = device
            return .init(result: device)
        }
        return .init(wire: connection.wire, local: updated, bundle: connection.bundle, boundActive: connection.boundActive)
    }

    func republishRoomPrekeys(_ connection: Connection) async throws {
        guard profile.supportsEncryptedRooms, connection.boundActive,
              let saved = try await state.snapshot().device, saved.id == connection.local.id
        else { throw Failure.unavailable }
        if saved.keys != connection.local.keys {
            let current = try PrivateMessagingCrypto(keys: saved.keys).bundle()
            try await check()
            try await connection.wire.publish(current, device: saved.id, previouslyPublished: true)
        }
    }

    private func connected<Result: Sendable>(_ login: PrivateMessagingCredential,
        _ operation: @escaping @Sendable (PrivateMessagingWire) async throws -> Result
    ) async throws -> Result {
        try await check()
        return try await PrivateMessagingStream.authenticated(profile: profile, login: login) { stream in
            try await check()
            return try await operation(.init(stream: stream, profile: profile, authorize: check))
        }
    }

    private func check() async throws {
        try Task.checkCancellation()
        try await authorize()
    }

    private func installation() async throws -> PrivateMessagingState.Device {
        if let saved = try await state.snapshot().device { return saved }
        try await check()
        let owner = owner
        return try await state.update { current in
            if let saved = current.device { return .init(result: saved) }
            let created = try PrivateMessagingState.Device.fresh(for: owner)
            current.device = created
            return .init(result: created)
        }
    }

    private func credential(_ local: PrivateMessagingState.Device, retrySetup: Bool,
                            revoking id: String?) async throws -> PrivateMessagingCredential {
        var active = try await api.privateMessagingCredentials().ids
        if let login = local.login {
            guard id == nil, active.contains(login.id) else { throw Failure.unavailable }
            return login
        }
        if let before = local.credentialInventoryBeforeIssue {
            active = try await reconcileIssue(before: before, credentials: active, retrySetup: retrySetup, revoking: id)
        } else if id != nil {
            throw Failure.unavailable
        }
        guard active.count < PrivateMessagingCredential.maximumActive else { throw Failure.unavailable }
        try await check()
        let observed = active
        try await state.update { current in
            guard var device = current.device, device.login == nil, device.id == local.id else { throw Failure.unavailable }
            device.credentialInventoryBeforeIssue = observed
            current.device = device
            return .init(result: ())
        }
        try await check()
        let issued: PrivateMessagingCredential
        do {
            issued = try await api.issuePrivateMessagingCredential()
        } catch {
            try await check()
            let latest = try await api.privateMessagingCredentials().ids
            throw Failure.credentialUnconfirmed(latest.subtracting(observed).sorted())
        }
        do {
            try await check()
            try await state.update { current in
                guard var device = current.device, device.login == nil, device.id == local.id,
                      device.credentialInventoryBeforeIssue == observed else { throw Failure.unavailable }
                device.login = issued
                device.credentialInventoryBeforeIssue = nil
                current.device = device
                return .init(result: ())
            }
            return issued
        } catch {
            if (try? await state.snapshot().device?.login?.id) != issued.id {
                try? await api.revokePrivateMessagingCredential(issued.id)
            }
            throw error
        }
    }

    private func reconcileIssue(before: Set<String>, credentials: Set<String>, retrySetup: Bool,
                                revoking id: String?, protecting: String? = nil) async throws -> Set<String> {
        var active = credentials
        let reviewed = active.subtracting(before).filter { $0 != protecting }
        if !retrySetup {
            throw Failure.credentialUnconfirmed(reviewed.sorted())
        }
        if let id {
            guard id != protecting, !before.contains(id), PrivateMessagingCredential.validHex(id) else {
                throw Failure.credentialUnconfirmed(reviewed.sorted())
            }
            if active.contains(id) {
                try await check()
                let current = try await api.privateMessagingCredentials()
                guard current.selected?.id == protecting else { throw Failure.unavailable }
                try await api.revokePrivateMessagingCredential(id)
                active = try await api.privateMessagingCredentials().ids
            }
        }
        let unreviewed = active.subtracting(before).filter { $0 != protecting }.sorted()
        guard unreviewed.isEmpty else { throw Failure.credentialUnconfirmed(unreviewed) }
        return active
    }

    private func differentInstallation(_ item: PrivateMessagingCredentials.Item, local: PrivateMessagingState.Device,
        proposed: PrivateMessagingWire.OwnDevice) throws -> SelectedInstallation {
        guard let selected = item.activeInstallation else { throw Failure.unavailable }
        return .init(device: selected, replacementAvailable: !local.published &&
            selected.id != proposed.id && selected.key != proposed.key)
    }

    private func stageBoundLogin(local: PrivateMessagingState.Device, device: PrivateMessagingWire.OwnDevice,
        previous: PrivateMessagingWire.OwnDevice?, previousID: String?,
        inventory: Set<String>) async throws -> PrivateMessagingState.BoundLogin {
        let login = PrivateMessagingState.BoundLogin(proposal: .init(device: device, previous: previous),
            previousCredentialID: previousID, credential: nil, inventoryBeforeIssue: inventory)
        guard login.valid else { throw Failure.unavailable }
        try await check()
        return try await state.update { current in
            guard var saved = current.device, saved.id == local.id, saved.boundLogin?.credential == nil
            else { throw Failure.unavailable }
            saved.boundLogin = login
            current.device = saved
            return .init(result: login)
        }
    }

    private func issueBoundLogin(_ staged: PrivateMessagingState.BoundLogin, local: PrivateMessagingState.Device)
            async throws -> PrivateMessagingState.BoundLogin {
        guard let before = staged.inventoryBeforeIssue, before.count < PrivateMessagingCredential.maximumActive
        else { throw Failure.unavailable }
        try await check()
        let issued: PrivateMessagingCredential
        do {
            issued = try await api.issuePrivateMessagingCredential(installation: staged.proposal)
        } catch let error as BasstokAPIError where error.status == 409 && error.code == "xmpp_conflict" {
            try await clearBoundLogin(staged)
            if let selected = try await api.privateMessagingCredentials().selected,
               selected.id != staged.previousCredentialID {
                throw try differentInstallation(selected, local: local, proposed: staged.proposal.device)
            }
            throw Failure.unavailable
        } catch {
            try await check()
            let latest = try await api.privateMessagingCredentials()
            throw Failure.credentialUnconfirmed(latest.ids.subtracting(before).filter { $0 != latest.selected?.id }.sorted())
        }
        do {
            try await check()
            return try await state.update { current in
                guard var saved = current.device, var login = saved.boundLogin, login.proposal == staged.proposal,
                      login.credential == nil, login.inventoryBeforeIssue == before else { throw Failure.unavailable }
                login.credential = issued
                login.inventoryBeforeIssue = nil
                saved.boundLogin = login
                current.device = saved
                return .init(result: login)
            }
        } catch {
            if (try? await state.snapshot().device?.boundLogin?.credential?.id) != issued.id {
                try? await api.revokePrivateMessagingCredential(issued.id)
            }
            throw error
        }
    }

    private func clearBoundLogin(_ bound: PrivateMessagingState.BoundLogin) async throws {
        try await check()
        try await state.update { current in
            guard var saved = current.device, let pending = saved.boundLogin,
                  !pending.confirmed, pending.proposal == bound.proposal,
                  pending.credential?.id == bound.credential?.id else { throw Failure.unavailable }
            saved.boundLogin = nil
            current.device = saved
            return .init(result: ())
        }
    }

    private func confirmBoundLogin(_ bound: PrivateMessagingState.BoundLogin, credential: PrivateMessagingCredential,
        local: PrivateMessagingState.Device) async throws -> PrivateMessagingState.Device {
        let list = try await api.privateMessagingCredentials()
        guard list.selected?.id == credential.id, list.selected?.activeInstallation == bound.proposal.device
        else { throw PrivateMessagingStateError.existingInstallation }
        try await check()
        if bound.confirmed, local.login == nil { return local }
        let device = try await state.update { current in
            guard var saved = current.device, var selected = saved.boundLogin,
                  selected.credential?.id == credential.id, selected.proposal == bound.proposal
            else { throw Failure.unavailable }
            if !selected.confirmed, selected.proposal.previous != selected.proposal.device,
               let displaced = selected.previousCredentialID {
                saved.displacedCredentialID = displaced
            }
            selected.confirmed = true
            saved.boundLogin = selected
            saved.published = true
            current.device = saved
            return .init(result: saved)
        }
        if let original = device.login, original.id != credential.id {
            try await check()
            if list.ids.contains(original.id) {
                try await api.revokePrivateMessagingCredential(original.id)
                let latest = try await api.privateMessagingCredentials()
                guard !latest.ids.contains(original.id), latest.selected?.id == credential.id,
                      latest.selected?.activeInstallation == bound.proposal.device else { throw Failure.unavailable }
            }
            return try await state.update { current in
                guard var saved = current.device, saved.boundLogin?.credential?.id == credential.id,
                      saved.login?.id == original.id else { throw Failure.unavailable }
                saved.login = nil
                current.device = saved
                return .init(result: saved)
            }
        }
        return device
    }

    private func retireDisplacedCredential() async throws {
        try await check()
        guard let local = try await state.snapshot().device, let displaced = local.displacedCredentialID,
              let selected = local.boundLogin, selected.confirmed, let successor = selected.credential?.id
        else { return }
        let installation = selected.proposal.device
        var inventory = try await api.privateMessagingCredentials()
        switch inventory.displacedCredentialStatus(displaced, successor: successor, installation: installation) {
        case .unconfirmed: return
        case .present:
            try await deleteDisplacedCredential(displaced)
            try await check()
            inventory = try await api.privateMessagingCredentials()
            guard inventory.displacedCredentialStatus(displaced, successor: successor, installation: installation)
                    == .absent else { return }
        case .absent: break
        }
        try await check()
        try await state.update { current in
            guard var saved = current.device, saved.displacedCredentialID == displaced,
                  let bound = saved.boundLogin, bound.confirmed, bound.credential?.id == successor,
                  bound.proposal.device == installation else { throw Failure.unavailable }
            saved.displacedCredentialID = nil
            current.device = saved
            return .init(result: ())
        }
    }

    private func deleteDisplacedCredential(_ id: String) async throws {
        try await check()
        try await api.revokePrivateMessagingCredential(id)
    }

    private func withBoundConnection<Result: Sendable>(local: PrivateMessagingState.Device,
        bundle: PrivateMessagingBundle, retrySetup: Bool, replacing: PrivateMessagingWire.OwnDevice?,
        revoking id: String?, allowLegacyRead: Bool,
        operation: @escaping @Sendable (Connection) async throws -> Result
    ) async throws -> Result {
        let proposed = PrivateMessagingWire.OwnDevice(id: local.id, key: bundle.identity)
        let bound = try await prepareBoundLogin(local: local, proposed: proposed, retrySetup: retrySetup,
            replacing: replacing, revoking: id, allowLegacyRead: allowLegacyRead)
        let credential: PrivateMessagingCredential
        let checked: PrivateMessagingState.Device
        switch bound {
        case let .legacy(login):
            return try await connected(login) { wire in
                try await operation(.init(wire: wire, local: local, bundle: bundle))
            }
        case let .active(saved):
            guard let login = saved.credential else { throw Failure.unavailable }
            credential = login
            checked = saved.confirmed && local.login == nil ? local :
                try await confirmBoundLogin(saved, credential: login, local: local)
        case let .pending(staged):
            let actual = staged.credential == nil ? try await issueBoundLogin(staged, local: local) : staged
            guard let login = actual.credential else { throw Failure.unavailable }
            return try await connected(login) { wire in
                do {
                    try await wire.activate(actual.proposal, bundle: bundle)
                } catch PrivateMessagingStateError.existingInstallation {
                    try await check()
                    let winner = try await api.privateMessagingCredentials()
                    if let selection = winner.selected, selection.id != login.id,
                       selection.id != actual.previousCredentialID {
                        try await abandonBoundLogin(actual, inventory: winner)
                        throw try differentInstallation(selection, local: local, proposed: proposed)
                    }
                    throw PrivateMessagingStateError.existingInstallation
                }
                let ready = try await confirmBoundLogin(actual, credential: login, local: local)
                return try await operation(.init(wire: wire, local: ready, bundle: bundle, boundActive: true))
            }
        }
        return try await connected(credential) { wire in
            try await operation(.init(wire: wire, local: checked, bundle: bundle, boundActive: true))
        }
    }

    private enum BoundPreparation {
        case active(PrivateMessagingState.BoundLogin)
        case pending(PrivateMessagingState.BoundLogin)
        case legacy(PrivateMessagingCredential)
    }

    private func prepareBoundLogin(local: PrivateMessagingState.Device, proposed: PrivateMessagingWire.OwnDevice,
        retrySetup: Bool, replacing: PrivateMessagingWire.OwnDevice?, revoking id: String?,
        allowLegacyRead: Bool
    ) async throws -> BoundPreparation {
        var inventory = try await api.privateMessagingCredentials()
        var bound = local.boundLogin
        if let saved = bound {
            guard saved.proposal.device == proposed else { throw Failure.unavailable }
            // A lost activation is read back by exact credential, device and key.
            let active = saved.credential.map { inventory.selected?.id == $0.id &&
                inventory.selected?.activeInstallation == proposed } ?? false
            if active {
                guard id == nil, replacing == nil || saved.proposal.previous == replacing else { throw Failure.unavailable }
                return .active(saved)
            }
            if saved.confirmed {
                if let selected = inventory.selected, selected.activeInstallation != proposed {
                    throw try differentInstallation(selected, local: local, proposed: proposed)
                }
                guard let previous = saved.credential, !inventory.ids.contains(previous.id), inventory.selected == nil,
                      replacing == nil, id == nil else { throw Failure.unavailable }
                try await check()
                try await state.update { current in
                    guard var saved = current.device, saved.boundLogin?.credential?.id == previous.id,
                          saved.boundLogin?.confirmed == true else { throw Failure.unavailable }
                    saved.boundLogin = nil
                    current.device = saved
                    return .init(result: ())
                }
                bound = nil
            } else if let selected = inventory.selected, selected.id != saved.previousCredentialID {
                if let before = saved.inventoryBeforeIssue {
                    let unreviewed = inventory.ids.subtracting(before).subtracting([selected.id])
                    guard retrySetup || unreviewed.isEmpty else {
                        throw Failure.credentialUnconfirmed(unreviewed.sorted())
                    }
                    _ = try await reconcileIssue(before: before, credentials: inventory.ids, retrySetup: true,
                        revoking: id, protecting: selected.id)
                    try await clearBoundLogin(saved)
                } else {
                    try await abandonBoundLogin(saved, inventory: inventory)
                }
                throw try differentInstallation(selected, local: local, proposed: proposed)
            } else if let pending = saved.credential, !inventory.ids.contains(pending.id) {
                try await clearBoundLogin(saved)
                bound = nil
            } else if saved.previousCredentialID != nil, inventory.selected == nil {
                // An unselected inventory cannot distinguish revocation
                // from a changed PEP list. Keep the exact proposal for review.
                throw Failure.unavailable
            }
        }
        if allowLegacyRead, let selected = inventory.selected, selected.activeInstallation != proposed,
           let legacy = local.login, inventory.ids.contains(legacy.id), id == nil, replacing == nil {
            return .legacy(legacy)
        }
        if bound == nil {
            if let before = local.credentialInventoryBeforeIssue {
                _ = try await reconcileIssue(before: before, credentials: inventory.ids, retrySetup: retrySetup,
                    revoking: id, protecting: inventory.selected?.id)
                try await check()
                try await state.update { current in
                    guard var saved = current.device, saved.id == local.id, saved.login == nil,
                          saved.credentialInventoryBeforeIssue == before else { throw Failure.unavailable }
                    saved.credentialInventoryBeforeIssue = nil
                    current.device = saved
                    return .init(result: ())
                }
                inventory = try await api.privateMessagingCredentials()
            } else if id != nil {
                throw Failure.unavailable
            }
            let previous: PrivateMessagingWire.OwnDevice?
            if let selection = inventory.selected {
                guard let selected = selection.activeInstallation else { throw Failure.unavailable }
                guard selected == replacing, !local.published, selected.id != proposed.id, selected.key != proposed.key
                else { throw try differentInstallation(selection, local: local, proposed: proposed) }
                previous = selected
            } else if replacing != nil {
                throw Failure.unavailable
            } else if local.published {
                previous = proposed
            } else if let legacy = local.login, inventory.ids.contains(legacy.id) {
                let remote = try await connected(legacy) { wire in
                    try await announcedInstallation(wire)
                }
                if let remote, remote != proposed {
                    if allowLegacyRead { return .legacy(legacy) }
                    throw SelectedInstallation(device: remote, replacementAvailable: false)
                }
                previous = remote
            } else {
                previous = nil
            }
            bound = try await stageBoundLogin(local: local, device: proposed, previous: previous,
                previousID: inventory.selected?.id, inventory: inventory.ids)
        } else if let pending = bound, let before = pending.inventoryBeforeIssue {
            guard replacing == nil || replacing == pending.proposal.previous else { throw Failure.unavailable }
            let reconciled = try await reconcileIssue(before: before, credentials: inventory.ids, retrySetup: retrySetup,
                revoking: id, protecting: inventory.selected?.id)
            bound = try await stageBoundLogin(local: local, device: proposed, previous: pending.proposal.previous,
                previousID: pending.previousCredentialID, inventory: reconciled)
        } else if id != nil {
            throw Failure.unavailable
        }
        guard let staged = bound else { throw Failure.unavailable }
        guard replacing == nil || replacing == staged.proposal.previous else { throw Failure.unavailable }
        return .pending(staged)
    }

    private func abandonBoundLogin(_ bound: PrivateMessagingState.BoundLogin,
        inventory: PrivateMessagingCredentials) async throws {
        if let pending = bound.credential, inventory.ids.contains(pending.id) {
            try await check()
            try await api.revokePrivateMessagingCredential(pending.id)
        }
        try await clearBoundLogin(bound)
    }

}
