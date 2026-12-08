import Foundation

// The private Engine listener selects PEP and the admitted MAM conversation.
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
    private static let muc = "http://jabber.org/protocol/muc"
    private static let mucUser = muc + "#user"
    private static let mucOwner = muc + "#owner"
    private static let mucConfig = muc + "#roomconfig"
    private static let dataForm = "jabber:x:data"
    private static let discoInfo = "http://jabber.org/protocol/disco#info"
    private static let roomNamespace = "urn:basstok:xmpp:rooms:0"
    private static let maximumArchiveRows = 8
    private static let roomTrafficLimit = 64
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
        try await stream.send(encryptedMessage(type: "chat", to: jid, origin: origin, envelope: envelope))
        // The listener completes the append before it answers the next IQ.
        let id = Self.id()
        try await stream.send("<iq type='get' id='\(id)'><ping xmlns='urn:xmpp:ping'/></iq>")
        let acknowledgement = try await stream.next()
        try verifyIQ(acknowledgement, id: id, from: profile.host)
        guard acknowledgement.attributes["type"] == "result" else { throw PrivateMessagingTransportError.invalidExchange }
    }

    private func encryptedMessage(type: String, to: String, origin: String, envelope: PrivateMessagingEnvelope,
                                  roomAssertion: (revision: String, devicesSHA256: String)? = nil) -> String {
        let keys = envelope.keys.map {
            "<key rid='\($0.device)'\($0.prekey ? " prekey='true'" : "")>\($0.ciphertext)</key>"
        }.joined()
        let payload = envelope.ciphertext.map { "<payload>\($0)</payload>" } ?? ""
        let revision = roomAssertion.map {
            "<membership-revision xmlns='\(Self.roomNamespace)' value='\($0.revision)' devices-sha256='\($0.devicesSHA256)'/>"
        } ?? ""
        return """
            <message type='\(type)' to='\(to)' id='\(origin)'><origin-id xmlns='\(Self.stanzaIDs)' id='\(origin)'/>\(revision)<encrypted xmlns='\(Self.omemo)'><header sid='\(envelope.senderDevice)'>\(keys)<iv>\(envelope.initializationVector)</iv></header>\(payload)</encrypted></message>
            """
    }


    func joinRoom(_ room: PrivateMessagingRoom, nick: String) async throws {
        let created = try await joinRoom(address: roomAddress(room), nick: nick, requireOwner: false)
        guard !created else { throw PrivateMessagingTransportError.invalidExchange }
    }

    func createRoom(requestID: String, title: String) async throws -> String {
        guard profile.supportsEncryptedRooms, PrivateMessagingRoomLocator.validID(requestID),
              PrivateMessagingRoom.validTitle(title)
        else { throw PrivateMessagingTransportError.invalidExchange }
        let service = Self.id()
        try await authorize()
        try await stream.send("<iq type='get' to='\(profile.host)' id='\(service)'><query xmlns='\(Self.discoInfo)'/></iq>")
        let discovered = try await stream.next()
        try verifyIQ(discovered, id: service, from: profile.host)
        guard discovered.attributes["type"] == "result" else { throw PrivateMessagingTransportError.invalidExchange }
        let identities = try discovered.one(Self.discoInfo, "query").children
        guard identities.contains(where: {
            $0.isNamed(Self.discoInfo, "identity") && $0.attributes["category"] == "conference" &&
                $0.attributes["type"] == "text"
        }), identities.contains(where: {
            $0.isNamed(Self.discoInfo, "feature") && $0.attributes["var"] == Self.muc
        }) else { throw PrivateMessagingTransportError.unavailable }

        let room = "b-\(requestID)@\(profile.host)"
        try await authorize()
        let created = try await joinRoom(address: room, nick: "basstok-\(Self.id().replacingOccurrences(of: "-", with: ""))",
                                         requireOwner: true)
        let configuration = try await roomOwnerIQ(address: room, type: "get")
        let form = try configuration.one(Self.mucOwner, "query").one(Self.dataForm, "x")
        func value(_ variable: String) throws -> String {
            let fields = form.children.filter {
                $0.isNamed(Self.dataForm, "field") && $0.attributes["var"] == variable
            }
            guard fields.count == 1 else { throw PrivateMessagingTransportError.invalidExchange }
            return try fields[0].one(Self.dataForm, "value").text
        }
        let selectedTitle = try value("muc#roomconfig_roomname")
        guard form.attributes["type"] == "form", try value("FORM_TYPE") == Self.mucConfig,
              try ["1", "true"].contains(value("muc#roomconfig_persistentroom")),
              try ["1", "true"].contains(value("muc#roomconfig_membersonly")),
              try ["0", "false"].contains(value("muc#roomconfig_publicroom")),
              try value("muc#roomconfig_whois") == "anyone"
        else { throw PrivateMessagingTransportError.invalidExchange }
        if created {
            let escapedTitle = title.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            let submit = """
                <x xmlns='\(Self.dataForm)' type='submit'><field var='FORM_TYPE' type='hidden'><value>\(Self.mucConfig)</value></field><field var='muc#roomconfig_roomname'><value>\(escapedTitle)</value></field><field var='muc#roomconfig_persistentroom'><value>1</value></field><field var='muc#roomconfig_membersonly'><value>1</value></field><field var='muc#roomconfig_publicroom'><value>0</value></field><field var='muc#roomconfig_whois'><value>anyone</value></field></x>
                """
            _ = try await roomOwnerIQ(address: room, type: "set", form: submit)
        } else {
            guard selectedTitle.utf8.elementsEqual(title.utf8) else { throw PrivateMessagingTransportError.invalidExchange }
        }
        return room
    }

    private func joinRoom(address: String, nick: String, requireOwner: Bool) async throws -> Bool {
        guard nick.hasPrefix("basstok-"), nick.utf8.count == 40,
              nick.utf8.dropFirst(8).allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw PrivateMessagingTransportError.invalidExchange }
        let occupant = "\(address)/\(nick)"
        let binding = await stream.boundAddress
        try await stream.send("<presence to='\(occupant)'><x xmlns='\(Self.muc)'><history maxstanzas='0'/></x></presence>")
        for _ in 0..<Self.roomTrafficLimit {
            let response = try await stream.next()
            if response.isNamed(PrivateMessagingStream.client, "presence"), response.attributes["from"] == occupant {
                let user = try response.one(Self.mucUser, "x")
                let codes = user.children.filter { $0.isNamed(Self.mucUser, "status") }.compactMap { $0.attributes["code"] }
                if codes.contains("110") {
                    let item = try user.one(Self.mucUser, "item")
                    let affiliation = item.attributes["affiliation"] ?? ""
                    guard response.attributes["to"] == binding, response.attributes["type"] == nil,
                          item.attributes["jid"] == binding,
                          affiliation == "owner" || (!requireOwner && affiliation == "member"),
                          !codes.contains("321")
                    else { throw PrivateMessagingTransportError.invalidExchange }
                    return codes.contains("201")
                }
            }
            guard try roomTraffic(response, address: address, binding: binding)
            else { throw PrivateMessagingTransportError.invalidExchange }
        }
        throw PrivateMessagingTransportError.invalidExchange
    }

    private func roomOwnerIQ(address: String, type: String, form: String = "") async throws -> Node {
        try await authorize()
        let id = Self.id()
        let binding = await stream.boundAddress
        try await stream.send("<iq type='\(type)' to='\(address)' id='\(id)'><query xmlns='\(Self.mucOwner)'>\(form)</query></iq>")
        for _ in 0..<Self.roomTrafficLimit {
            let response = try await stream.next()
            if response.isNamed(PrivateMessagingStream.client, "iq") {
                try verifyIQ(response, id: id, from: address)
                guard response.attributes["type"] == "result", response.attributes["to"] == binding
                else { throw PrivateMessagingTransportError.invalidExchange }
                return response
            }
            guard try roomTraffic(response, address: address, binding: binding)
            else { throw PrivateMessagingTransportError.invalidExchange }
        }
        throw PrivateMessagingTransportError.invalidExchange
    }

    func sendRoom(_ room: PrivateMessagingRoom, origin: String, revision: String, devicesSHA256: String,
                  envelope: PrivateMessagingEnvelope) async throws {
        guard PrivateMessagingRoomLocator.validID(origin),
              PrivateMessagingRecovery.decimal(revision).map({ $0 > 0 }) == true,
              PrivateMessagingCredential.validHex(devicesSHA256), envelope.validForRoom
        else { throw PrivateMessagingTransportError.invalidExchange }
        let address = try roomAddress(room)
        let binding = await stream.boundAddress
        try await stream.send(encryptedMessage(type: "groupchat", to: address, origin: origin,
            envelope: envelope, roomAssertion: (revision, devicesSHA256)))
        let id = Self.id()
        try await stream.send("<iq type='get' id='\(id)'><ping xmlns='urn:xmpp:ping'/></iq>")
        for _ in 0..<Self.roomTrafficLimit {
            let response = try await stream.next()
            if response.isNamed(PrivateMessagingStream.client, "iq") {
                try verifyIQ(response, id: id, from: profile.host)
                guard response.attributes["type"] == "result" else { throw PrivateMessagingTransportError.invalidExchange }
                return
            }
            guard try roomTraffic(response, address: address, binding: binding)
            else { throw PrivateMessagingTransportError.invalidExchange }
        }
        throw PrivateMessagingTransportError.invalidExchange
    }

    func archive(with jid: String, position: ArchivePosition) async throws -> ArchivePage {
        guard PrivateMessagingProfile.validJID(jid, domain: profile.host)
        else { throw PrivateMessagingTransportError.invalidExchange }
        return try await archive(address: profile.jid, peer: jid, position: position)
    }

    func roomArchive(_ room: PrivateMessagingRoom, position: ArchivePosition? = nil) async throws -> ArchivePage {
        try await archive(address: roomAddress(room), peer: nil, position: position)
    }

    private func roomAddress(_ room: PrivateMessagingRoom) throws -> String {
        guard profile.supportsEncryptedRooms, room.id.valid, !room.invited,
              let address = room.jid, room.id.admitsJID(address, host: profile.host)
        else { throw PrivateMessagingTransportError.invalidExchange }
        return address
    }

    private func archive(address: String, peer: String?, position: ArchivePosition?) async throws -> ArchivePage {
        let cursor: String?, range: String, backward: Bool
        switch position {
        case let .before(before):
            (cursor, range, backward) = (before, "<before>\(before ?? "")</before>", true)
        case let .after(after):
            guard profile.archiveInbox == true else { throw PrivateMessagingTransportError.unavailable }
            (cursor, range, backward) = (after, "<after>\(after)</after>", false)
        case nil:
            (cursor, range, backward) = (nil, "", false)
        }
        guard cursor.map(PrivateMessagingCredential.validHex) ?? true else { throw PrivateMessagingTransportError.invalidExchange }
        let id = Self.id()
        let binding = await stream.boundAddress
        let withPeer = peer.map { "<field var='with'><value>\($0)</value></field>" } ?? ""
        try await stream.send("""
            <iq type='set' to='\(address)' id='\(id)'><query xmlns='\(Self.archive)' queryid='\(id)'><x xmlns='jabber:x:data' type='submit'><field var='FORM_TYPE' type='hidden'><value>\(Self.archive)</value></field>\(withPeer)</x><set xmlns='\(Self.rsm)'><max>\(Self.maximumArchiveRows)</max>\(range)</set></query></iq>
            """)
        var rows: [ArchiveRow] = []
        for _ in 0..<(peer == nil ? Self.roomTrafficLimit : Self.maximumArchiveRows + 1) {
            let stanza = try await stream.next()
            if stanza.isNamed(PrivateMessagingStream.client, "iq") {
                try verifyIQ(stanza, id: id, from: address)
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
                let edge = backward ? rows.first : rows.last
                guard fin.attributes["complete"] == "false", let next = edge?.id, next != cursor
                else { throw PrivateMessagingTransportError.invalidExchange }
                return .init(rows: rows, continuation: next)
            }
            if peer == nil, !stanza.children.contains(where: { $0.isNamed(Self.archive, "result") }) {
                guard try roomTraffic(stanza, address: address, binding: binding)
                else { throw PrivateMessagingTransportError.invalidExchange }
                continue
            }
            guard rows.count < Self.maximumArchiveRows else { throw PrivateMessagingTransportError.invalidExchange }
            let archived = try readArchive(stanza, query: id, address: address, peer: peer, binding: binding)
            guard !rows.contains(where: { $0.id == archived.id }) else { throw PrivateMessagingTransportError.invalidExchange }
            rows.append(archived)
        }
        throw PrivateMessagingTransportError.invalidExchange
    }

    private func roomTraffic(_ stanza: Node, address: String, binding: String) throws -> Bool {
        guard let from = stanza.attributes["from"], from.hasPrefix(address + "/"),
              from.utf8.count > address.utf8.count + 1, stanza.attributes["to"] == binding
        else { return false }
        if stanza.isNamed(PrivateMessagingStream.client, "message") { return stanza.attributes["type"] == "groupchat" }
        guard stanza.isNamed(PrivateMessagingStream.client, "presence"), stanza.attributes["type"] != "error"
        else { return false }
        let user = try stanza.one(Self.mucUser, "x")
        return !user.children.contains {
            $0.isNamed(Self.mucUser, "status") && ["110", "321"].contains($0.attributes["code"] ?? "")
        }
    }

    private func readArchive(_ stanza: Node, query: String, address: String, peer: String?, binding: String) throws -> ArchiveRow {
        guard stanza.isNamed(PrivateMessagingStream.client, "message"), stanza.attributes["from"] == address
        else { throw PrivateMessagingTransportError.invalidExchange }
        let result = try stanza.one(Self.archive, "result")
        guard let id = result.attributes["id"], PrivateMessagingCredential.validHex(id),
              result.attributes["queryid"] == query else { throw PrivateMessagingTransportError.invalidExchange }
        let copy = try result.one("urn:xmpp:forward:0", "forwarded")
        guard let timestamp = try copy.one("urn:xmpp:delay", "delay").attributes["stamp"],
              timestamp.utf8.count <= 32, timestamp.hasSuffix("Z"), let stamp = timestamp.basstokDate
        else { throw PrivateMessagingTransportError.invalidExchange }
        let original = try copy.one(PrivateMessagingStream.client, "message")
        guard let from = original.attributes["from"], let to = original.attributes["to"],
              !original.children.contains(where: { $0.isNamed(PrivateMessagingStream.client, "body") }),
              let origin = try original.one(Self.stanzaIDs, "origin-id").attributes["id"],
              (1...128).contains(origin.utf8.count), origin.utf8.allSatisfy({ (33...126).contains($0) }),
              origin == original.attributes["id"]
        else { throw PrivateMessagingTransportError.invalidExchange }
        let sender: String
        if let peer {
            guard original.attributes["type"] == "chat",
                  (from == profile.jid && to == peer) || (from == peer && to == profile.jid)
            else { throw PrivateMessagingTransportError.invalidExchange }
            sender = from
        } else {
            guard original.attributes["type"] == "groupchat", from.hasPrefix(address + "/"),
                  from.utf8.count > address.utf8.count + 1, to == binding,
                  let hosted = try original.one(Self.mucUser, "x").one(Self.mucUser, "item").attributes["jid"],
                  PrivateMessagingProfile.validJID(hosted, domain: profile.host)
            else { throw PrivateMessagingTransportError.invalidExchange }
            sender = hosted
        }
        let archiveID = try original.one(Self.stanzaIDs, "stanza-id")
        guard archiveID.attributes["by"] == address, archiveID.attributes["id"] == id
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
        guard (peer == nil ? envelope.validForRoom : envelope.valid) else { throw PrivateMessagingTransportError.invalidExchange }
        return .init(id: id, origin: origin, from: sender, stamp: stamp, envelope: envelope)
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
