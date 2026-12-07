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
            let line = Line(id: receipt.archiveID, stamp: Date(), mine: true, body: pending.body)
            return .init(result: .accepted, line: line)
        } catch {
            try await check()
            return .init(result: .pending, line: nil)
        }
    }

    private func confirm(_ pending: PrivateMessagingPendingSend, receipt: PrivateMessagingSentReceipt) async throws {
        try await check()
        try await state.update { current in
            guard var peer = current.peer, peer.pending == pending else { throw Failure.earlierSubmission }
            peer.pending = nil
            current.peer = peer
            let value = try PrivateMessagingState.History(body: pending.body, envelope: pending.envelope)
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
                if !control { lines.append(.init(id: row.id, stamp: row.stamp, mine: mine, body: saved.body)) }
                if !cursorBlocked { committedThrough = row.id }
                continue
            }
            if mine, let staged = pendingSend, staged.originID == row.origin {
                guard staged.envelope == row.envelope else { throw PrivateMessagingStateError.identityChanged }
                let receipt = PrivateMessagingSentReceipt(archiveID: row.id, originID: row.origin,
                    to: recipient.jid, content: row.envelope)
                try await confirm(staged, receipt: receipt)
                pendingSend = nil
                lines.append(.init(id: row.id, stamp: row.stamp, mine: true, body: staged.body))
                if !cursorBlocked { committedThrough = row.id }
                continue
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
        if let local = updated.device, local.keys != connection.local.keys {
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
                let history = try PrivateMessagingState.History(body: decoded.body, envelope: row.envelope)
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
        if let receipt = try await api.privateMessagingStored(destination: recipient.jid, origin: origin, content: envelope) {
            return receipt
        }
        try await check()
        try await connection.wire.send(to: recipient.jid, origin: origin, envelope: envelope)
        return try await api.privateMessagingStored(destination: recipient.jid, origin: origin, content: envelope)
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
    }

    private struct GateKey: Hashable, Sendable {
        let origin: URL
        let member: MemberIdentity
    }

    private actor Gate {
        private var active: Set<GateKey> = []
        func acquire(_ key: GateKey) throws {
            guard active.insert(key).inserted else { throw Failure.busy }
        }
        func release(_ key: GateKey) { active.remove(key) }
    }

    private static let gate = Gate()
    let api: BasstokAPI
    let owner: PrivateMessagingOwner
    let profile: PrivateMessagingProfile
    let state: PrivateMessagingState
    let authorize: @Sendable () async throws -> Void

    private var supportsReplacement: Bool {
        // The current guarded publication selects a PEP device. First-party
        // credential fencing is a separate serving requirement for replacement.
        return false
    }

    func enroll(retryCredentialSetup: Bool = false, replacing: PrivateMessagingWire.OwnDevice? = nil,
                revoking id: String? = nil) async throws -> Enrollment {
        guard replacing == nil || supportsReplacement else { throw Failure.unavailable }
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

    private func previousInstallation(_ connection: Connection) async throws -> PrivateMessagingWire.OwnDevice? {
        let announced = try await connection.wire.devices(for: owner.jid)
        if announced.isEmpty || announced == [connection.local.id] { return nil }
        guard announced.count == 1, let previous = announced.first,
              let bundle = try await connection.wire.bundle(for: owner.jid, device: previous)
        else { throw PrivateMessagingStateError.existingInstallation }
        return .init(id: previous, key: bundle.identity)
    }

    private func replacementAvailable(_ connection: Connection) -> Bool {
        supportsReplacement && !connection.local.published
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
        return try await withConnection(retryCredentialSetup: retryCredentialSetup, revoking: id) { connection in
            guard peerCurrent else { return try await operation(connection, .peerUnavailable) }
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
                  profile.guardedDeviceEnrollment != true || current.guardedDeviceEnrollment == true
            else { throw Failure.unavailable }
            try await admitPeer()
            let local = try await installation()
            let login = try await credential(local, retrySetup: retryCredentialSetup, revoking: id)
            let bundle = try PrivateMessagingCrypto(keys: local.keys).bundle()
            try await check()
            let result = try await PrivateMessagingStream.authenticated(profile: profile, login: login) { stream in
                let wire = PrivateMessagingWire(stream: stream, profile: profile, authorize: check)
                try await check()
                return try await operation(.init(wire: wire, local: local, bundle: bundle))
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
        return .init(wire: connection.wire, local: updated, bundle: connection.bundle)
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
            let native = try PrivateMessagingCrypto()
            let created = try PrivateMessagingState.Device(owner: owner, id: .random(in: 1...UInt32(Int32.max)),
                keys: native.snapshot(device: true), login: nil, credentialInventoryBeforeIssue: nil, published: false)
            current.device = created
            return .init(result: created)
        }
    }

    private func credential(_ local: PrivateMessagingState.Device, retrySetup: Bool,
                            revoking id: String?) async throws -> PrivateMessagingCredential {
        var active = try await api.privateMessagingCredentialIDs()
        if let login = local.login {
            guard id == nil, active.contains(login.id) else { throw Failure.unavailable }
            return login
        }
        if let before = local.credentialInventoryBeforeIssue {
            if let id {
                guard retrySetup, !before.contains(id), PrivateMessagingCredential.validHex(id) else {
                    throw Failure.credentialUnconfirmed(active.subtracting(before).sorted())
                }
                if active.contains(id) {
                    try await check()
                    try await api.revokePrivateMessagingCredential(id)
                    active = try await api.privateMessagingCredentialIDs()
                }
            }
            let unreviewed = active.subtracting(before).sorted()
            guard retrySetup, unreviewed.isEmpty else { throw Failure.credentialUnconfirmed(unreviewed) }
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
            let latest = try await api.privateMessagingCredentialIDs()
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

}
