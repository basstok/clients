import Foundation

// The private Engine listener selects PEP and one owner-local MAM conversation.
struct PrivateMessagingWire: Sendable {
    typealias OwnDevice = PrivateMessagingInstallationIdentity

    struct ArchiveRow: Sendable {
        let id: String
        let origin: String
        let from: String
        let stamp: Date
        let envelope: PrivateMessagingEnvelope
    }

    struct ArchivePage: Sendable {
        let rows: [ArchiveRow]
        let continuation: String?
    }

    enum ArchivePosition: Sendable {
        case before(String?)
        case after(String)
    }

    private static let omemo = "eu.siacs.conversations.axolotl"
    private static let deviceList = omemo + ".devicelist"
    private static let bundlePrefix = omemo + ".bundles:"
    private static let ownDevice = "urn:basstok:xmpp:own-device:0"
    private static let pubsub = "http://jabber.org/protocol/pubsub"
    private static let archive = "urn:xmpp:mam:2"
    private static let rsm = "http://jabber.org/protocol/rsm"
    private static let stanzaIDs = "urn:xmpp:sid:0"
    private static let maximumArchiveRows = 8
    private typealias Node = PrivateMessagingXML.Node

    let stream: PrivateMessagingStream
    let profile: PrivateMessagingProfile
    let authorize: @Sendable () async throws -> Void

    func devices(for jid: String) async throws -> [UInt32] {
        guard let item = try await readPEP(jid: jid, node: Self.deviceList) else { return [] }
        let list = try item.one(Self.omemo, "list")
        guard list.children.count <= PrivateMessagingEnvelope.maximumDevicesPerOwner else {
            throw PrivateMessagingTransportError.invalidExchange
        }
        let devices = try list.children.map { node in
            guard node.isNamed(Self.omemo, "device") else { throw PrivateMessagingTransportError.invalidExchange }
            return try number(node, "id")
        }
        guard Set(devices).count == devices.count else { throw PrivateMessagingTransportError.invalidExchange }
        return devices
    }

    func bundle(for jid: String, device: UInt32) async throws -> PrivateMessagingBundle? {
        guard device > 0 else { throw PrivateMessagingTransportError.invalidExchange }
        guard let item = try await readPEP(jid: jid, node: Self.bundlePrefix + String(device)) else { return nil }
        let bundle = try item.one(Self.omemo, "bundle")
        let signed = try bundle.one(Self.omemo, "signedPreKeyPublic")
        let prekeys = try bundle.one(Self.omemo, "prekeys").children
        guard let signature = PrivateMessagingEnvelope.base64(try bundle.one(Self.omemo, "signedPreKeySignature").text,
                                                               count: 64...64),
              (1...Int(BasstokOmemoPreKeys)).contains(prekeys.count)
        else { throw PrivateMessagingTransportError.invalidExchange }
        let result = try PrivateMessagingBundle(identity: publicKey(bundle.one(Self.omemo, "identityKey")),
            signed: .init(id: number(signed, "signedPreKeyId"), bytes: publicKey(signed)), signature: signature,
            prekeys: prekeys.map {
                guard $0.isNamed(Self.omemo, "preKeyPublic") else { throw PrivateMessagingTransportError.invalidExchange }
                return .init(id: try number($0, "preKeyId"), bytes: try publicKey($0))
            })
        guard result.valid else { throw PrivateMessagingTransportError.invalidExchange }
        return result
    }

    func publish(_ local: PrivateMessagingBundle, device: UInt32, previouslyPublished: Bool,
                 replacing expected: OwnDevice? = nil) async throws {
        guard local.valid, device > 0 else { throw PrivateMessagingTransportError.invalidExchange }
        let existing = try await devices(for: profile.jid)
        if let expected {
            guard !previouslyPublished, profile.guardedDeviceEnrollment == true, expected.id != device,
                  expected.id > 0, PrivateMessagingBundle.keyShape(expected.key)
            else { throw PrivateMessagingStateError.existingInstallation }
            try await guardedPublish(local, device: device, replacing: expected)
            try await verifyGuardedIdentity(local, device: device)
            return
        }
        if !existing.isEmpty, existing != [device] { throw PrivateMessagingStateError.existingInstallation }
        guard !existing.isEmpty || !previouslyPublished else { throw PrivateMessagingStateError.unavailable }
        if existing == [device], profile.guardedDeviceEnrollment == true, !previouslyPublished {
            // The previous result may have been lost after commit.
            try await verifyGuardedIdentity(local, device: device)
            return
        }
        if existing.isEmpty, profile.guardedDeviceEnrollment == true {
            try await guardedPublish(local, device: device, replacing: nil)
            try await verifyGuardedIdentity(local, device: device)
            return
        }
        guard profile.supportsFirstParty else { throw PrivateMessagingTransportError.unavailable }
        let remote = try await bundle(for: profile.jid, device: device)
        guard remote.map({ $0.identity == local.identity }) ?? true else { throw PrivateMessagingStateError.identityChanged }
        if remote != local {
            try await publishPEP(node: Self.bundlePrefix + String(device), payload: encodedBundle(local))
        }
        if existing != [device] {
            guard try await devices(for: profile.jid) == existing else { throw PrivateMessagingStateError.existingInstallation }
            try await publishPEP(node: Self.deviceList, payload: "<list xmlns='\(Self.omemo)'><device id='\(device)'/></list>")
        }
        try await verifyPublication(local, device: device)
    }

    func activate(_ proposal: PrivateMessagingInstallationProposal, bundle: PrivateMessagingBundle) async throws {
        guard profile.supportsBoundCredentials, proposal.valid, bundle.valid,
              proposal.device.key == bundle.identity else { throw PrivateMessagingTransportError.invalidExchange }
        try await guardedPublish(bundle, device: proposal.device.id, replacing: proposal.previous)
        try await verifyGuardedIdentity(bundle, device: proposal.device.id)
    }

    private func verifyPublication(_ local: PrivateMessagingBundle, device: UInt32) async throws {
        guard try await devices(for: profile.jid) == [device],
              try await bundle(for: profile.jid, device: device) == local
        else { throw PrivateMessagingTransportError.invalidExchange }
    }

    private func verifyGuardedIdentity(_ local: PrivateMessagingBundle, device: UInt32) async throws {
        guard try await devices(for: profile.jid) == [device] else { throw PrivateMessagingStateError.existingInstallation }
        // An accepted replay preserves any refreshed bundle for the same key.
        guard try await bundle(for: profile.jid, device: device)?.identity == local.identity
        else { throw PrivateMessagingStateError.identityChanged }
    }

    private func encodedBundle(_ local: PrivateMessagingBundle) -> String {
        let keys = local.prekeys.map {
            "<preKeyPublic preKeyId='\($0.id)'>\($0.bytes.base64EncodedString())</preKeyPublic>"
        }.joined()
        return """
            <bundle xmlns='\(Self.omemo)'><signedPreKeyPublic signedPreKeyId='\(local.signed.id)'>\(local.signed.bytes.base64EncodedString())</signedPreKeyPublic><signedPreKeySignature>\(local.signature.base64EncodedString())</signedPreKeySignature><identityKey>\(local.identity.base64EncodedString())</identityKey><prekeys>\(keys)</prekeys></bundle>
            """
    }

    private func guardedPublish(_ local: PrivateMessagingBundle, device: UInt32, replacing expected: OwnDevice?) async throws {
        try await authorize()
        let id = Self.id()
        let previous = expected.map { " previous-device='\($0.id)' previous-key='\($0.key.base64EncodedString())'" } ?? ""
        try await stream.send("""
            <iq type='set' id='\(id)' to='\(profile.jid)'><publish xmlns='\(Self.ownDevice)' device='\(device)'\(previous)>\(encodedBundle(local))</publish></iq>
            """)
        let result = try await stream.next()
        try verifyIQ(result, id: id, from: profile.jid)
        if result.attributes["type"] == "error" {
            let error = try result.one(PrivateMessagingStream.client, "error")
            guard error.children.count == 1, let condition = error.children.first,
                  condition.namespace == "urn:ietf:params:xml:ns:xmpp-stanzas"
            else { throw PrivateMessagingTransportError.invalidExchange }
            switch (error.attributes["type"], condition.name) {
            case ("cancel", "conflict"): throw PrivateMessagingStateError.existingInstallation
            case ("wait", "resource-constraint"): throw PrivateMessagingSession.Failure.busy
            default: throw PrivateMessagingTransportError.invalidExchange
            }
        }
        guard result.attributes["type"] == "result", result.children.isEmpty
        else { throw PrivateMessagingTransportError.invalidExchange }
    }

    func send(to jid: String, origin: String, envelope: PrivateMessagingEnvelope) async throws {
        guard PrivateMessagingProfile.validJID(jid, domain: profile.host),
              PrivateMessagingEnvelope.validClientOrigin(origin), envelope.valid
        else { throw PrivateMessagingTransportError.invalidExchange }
        let keys = envelope.keys.map {
            "<key rid='\($0.device)'\($0.prekey ? " prekey='true'" : "")>\($0.ciphertext)</key>"
        }.joined()
        let payload = envelope.ciphertext.map { "<payload>\($0)</payload>" } ?? ""
        try await stream.send("""
            <message type='chat' to='\(jid)' id='\(origin)'><origin-id xmlns='\(Self.stanzaIDs)' id='\(origin)'/><encrypted xmlns='\(Self.omemo)'><header sid='\(envelope.senderDevice)'>\(keys)<iv>\(envelope.initializationVector)</iv></header>\(payload)</encrypted></message>
            """)
        // The listener completes the append before it answers the next IQ.
        let id = Self.id()
        try await stream.send("<iq type='get' id='\(id)'><ping xmlns='urn:xmpp:ping'/></iq>")
        let acknowledgement = try await stream.next()
        try verifyIQ(acknowledgement, id: id, from: profile.host)
        guard acknowledgement.attributes["type"] == "result" else { throw PrivateMessagingTransportError.invalidExchange }
    }

    func archive(with jid: String, position: ArchivePosition) async throws -> ArchivePage {
        guard PrivateMessagingProfile.validJID(jid, domain: profile.host)
        else { throw PrivateMessagingTransportError.invalidExchange }
        let cursor: String?, element: String, marker: String
        switch position {
        case let .before(before):
            (cursor, element, marker) = (before, "before", "first")
        case let .after(after):
            guard profile.archiveInbox == true else { throw PrivateMessagingTransportError.unavailable }
            (cursor, element, marker) = (after, "after", "last")
        }
        guard cursor.map(PrivateMessagingCredential.validHex) ?? true else { throw PrivateMessagingTransportError.invalidExchange }
        let id = Self.id()
        try await stream.send("""
            <iq type='set' to='\(profile.jid)' id='\(id)'><query xmlns='\(Self.archive)' queryid='\(id)'><x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'><value>\(Self.archive)</value></field><field var='with'><value>\(jid)</value></field></x><set xmlns='\(Self.rsm)'><max>\(Self.maximumArchiveRows)</max><\(element)>\(cursor ?? "")</\(element)></set></query></iq>
            """)
        var rows: [ArchiveRow] = []
        while true {
            let stanza = try await stream.next()
            if stanza.isNamed(PrivateMessagingStream.client, "iq") {
                try verifyIQ(stanza, id: id, from: profile.jid)
                guard stanza.attributes["type"] == "result" else { throw PrivateMessagingTransportError.invalidExchange }
                let fin = try stanza.one(Self.archive, "fin")
                let markers = try fin.one(Self.rsm, "set").children
                let first = markers.filter { $0.isNamed(Self.rsm, "first") }
                let last = markers.filter { $0.isNamed(Self.rsm, "last") }
                if rows.isEmpty {
                    guard fin.attributes["complete"] == "true", first.isEmpty, last.isEmpty
                    else { throw PrivateMessagingTransportError.invalidExchange }
                    return .init(rows: [], continuation: nil)
                }
                guard first.count == 1, first[0].text == rows.first?.id,
                      last.count == 1, last[0].text == rows.last?.id
                else { throw PrivateMessagingTransportError.invalidExchange }
                if fin.attributes["complete"] == "true" { return .init(rows: rows, continuation: nil) }
                let edge = marker == "first" ? rows.first : rows.last
                guard fin.attributes["complete"] == "false", let next = edge?.id, next != cursor
                else { throw PrivateMessagingTransportError.invalidExchange }
                return .init(rows: rows, continuation: next)
            }
            guard rows.count < Self.maximumArchiveRows else { throw PrivateMessagingTransportError.invalidExchange }
            let archived = try readArchive(stanza, query: id, peer: jid)
            guard !rows.contains(where: { $0.id == archived.id }) else { throw PrivateMessagingTransportError.invalidExchange }
            rows.append(archived)
        }
    }

    private func readArchive(_ stanza: Node, query: String, peer: String) throws -> ArchiveRow {
        guard stanza.isNamed(PrivateMessagingStream.client, "message"), stanza.attributes["from"] == profile.jid
        else { throw PrivateMessagingTransportError.invalidExchange }
        let result = try stanza.one(Self.archive, "result")
        guard let id = result.attributes["id"], PrivateMessagingCredential.validHex(id),
              result.attributes["queryid"] == query else { throw PrivateMessagingTransportError.invalidExchange }
        let copy = try result.one("urn:xmpp:forward:0", "forwarded")
        guard let timestamp = try copy.one("urn:xmpp:delay", "delay").attributes["stamp"],
              timestamp.utf8.count <= 32, timestamp.hasSuffix("Z"), let stamp = timestamp.basstokDate
        else { throw PrivateMessagingTransportError.invalidExchange }
        let original = try copy.one(PrivateMessagingStream.client, "message")
        guard original.attributes["type"] == "chat", let from = original.attributes["from"], let to = original.attributes["to"],
              (from == profile.jid && to == peer) || (from == peer && to == profile.jid),
              !original.children.contains(where: { $0.isNamed(PrivateMessagingStream.client, "body") }),
              let origin = try original.one(Self.stanzaIDs, "origin-id").attributes["id"],
              (1...128).contains(origin.utf8.count), origin.utf8.allSatisfy({ (33...126).contains($0) }),
              origin == original.attributes["id"]
        else { throw PrivateMessagingTransportError.invalidExchange }
        let archiveID = try original.one(Self.stanzaIDs, "stanza-id")
        guard archiveID.attributes["by"] == profile.jid, archiveID.attributes["id"] == id
        else { throw PrivateMessagingTransportError.invalidExchange }
        let encrypted = try original.one(Self.omemo, "encrypted")
        let header = try encrypted.one(Self.omemo, "header")
        let payloads = encrypted.children.filter { $0.isNamed(Self.omemo, "payload") }
        guard payloads.count <= 1 else { throw PrivateMessagingTransportError.invalidExchange }
        let keys = try header.children.filter { $0.isNamed(Self.omemo, "key") }.map { key in
            let prekey = key.attributes["prekey"]
            guard [nil, "true", "1", "false", "0"].contains(prekey) else { throw PrivateMessagingTransportError.invalidExchange }
            return PrivateMessagingEnvelope.Key(device: try number(key, "rid"), prekey: prekey == "true" || prekey == "1",
                                                ciphertext: key.text)
        }
        let envelope = PrivateMessagingEnvelope(senderDevice: try number(header, "sid"),
            initializationVector: try header.one(Self.omemo, "iv").text, keys: keys, ciphertext: payloads.first?.text)
        guard envelope.valid else { throw PrivateMessagingTransportError.invalidExchange }
        return .init(id: id, origin: origin, from: from, stamp: stamp, envelope: envelope)
    }

    private func readPEP(jid: String, node: String) async throws -> Node? {
        guard PrivateMessagingProfile.validJID(jid, domain: profile.host)
        else { throw PrivateMessagingTransportError.invalidExchange }
        let id = Self.id()
        try await stream.send("<iq to='\(jid)' type='get' id='\(id)'><pubsub xmlns='\(Self.pubsub)'><items node='\(node)'/></pubsub></iq>")
        let result = try await stream.next()
        try verifyIQ(result, id: id, from: jid)
        if result.attributes["type"] == "error" {
            let error = try result.one(PrivateMessagingStream.client, "error")
            guard error.children.count == 1, let condition = error.children.first,
                  condition.namespace == "urn:ietf:params:xml:ns:xmpp-stanzas"
            else { throw PrivateMessagingTransportError.invalidExchange }
            if condition.name == "item-not-found" { return nil }
            if jid != profile.jid, ["service-unavailable", "forbidden"].contains(condition.name) {
                throw PrivateMessagingTransportError.peerUnavailable
            }
            throw PrivateMessagingTransportError.invalidExchange
        }
        let items = try result.one(Self.pubsub, "pubsub").one(Self.pubsub, "items")
        guard items.attributes["node"] == node, items.children.count <= 1 else { throw PrivateMessagingTransportError.invalidExchange }
        guard let item = items.children.first else { return nil }
        guard item.isNamed(Self.pubsub, "item"), item.attributes["id"] == "current"
        else { throw PrivateMessagingTransportError.invalidExchange }
        return item
    }

    private func publishPEP(node: String, payload: String) async throws {
        try await authorize()
        let id = Self.id()
        try await stream.send("<iq type='set' id='\(id)'><pubsub xmlns='\(Self.pubsub)'><publish node='\(node)'><item id='current'>\(payload)</item></publish></pubsub></iq>")
        let result = try await stream.next()
        try verifyIQ(result, id: id, from: profile.jid)
        guard result.attributes["type"] == "result",
              try result.one(Self.pubsub, "pubsub").one(Self.pubsub, "publish").attributes["node"] == node
        else { throw PrivateMessagingTransportError.invalidExchange }
    }

    private func verifyIQ(_ stanza: Node, id: String, from: String) throws {
        guard stanza.isNamed(PrivateMessagingStream.client, "iq"), stanza.attributes["id"] == id,
              stanza.attributes["from"] == from, ["result", "error"].contains(stanza.attributes["type"] ?? "")
        else { throw PrivateMessagingTransportError.invalidExchange }
    }

    private func number(_ node: Node, _ name: String) throws -> UInt32 {
        guard let text = node.attributes[name], let value = UInt32(text), value > 0, String(value) == text
        else { throw PrivateMessagingTransportError.invalidExchange }
        return value
    }

    private func publicKey(_ node: Node) throws -> Data {
        guard let key = PrivateMessagingEnvelope.base64(node.text, count: 33...33), key.first == 5
        else { throw PrivateMessagingTransportError.invalidExchange }
        return key
    }

    private static func id() -> String { UUID().uuidString.lowercased() }
}
