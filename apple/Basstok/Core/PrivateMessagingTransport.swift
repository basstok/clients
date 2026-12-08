import CommonCrypto
import CryptoKit
import Foundation
import Network
import Security

enum PrivateMessagingTransportError: Error, Equatable, Sendable { case unavailable, peerUnavailable, invalidExchange }

// A command owns one TLS connection. All waits share its cancellation and deadline.
final class PrivateMessagingTLS: Sendable {
    private static let exporterLabel = "EXPORTER-Channel-Binding"
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.basstok.private-messaging.tls")

    init(profile: PrivateMessagingProfile) throws {
        guard profile.valid, let advertisedPort = NWEndpoint.Port(rawValue: profile.port)
        else { throw PrivateMessagingTransportError.unavailable }
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        profile.host.withCString { sec_protocol_options_set_tls_server_name(options, $0) }
        sec_protocol_options_set_verify_block(options, { _, value, complete in
            let trust = sec_trust_copy_ref(value).takeRetainedValue()
            let policy = SecPolicyCreateSSL(true, profile.host as CFString)
            guard SecTrustSetPolicies(trust, policy) == errSecSuccess else { complete(false); return }
            complete(SecTrustEvaluateWithError(trust, nil))
        }, queue)
        var destination = NWEndpoint.Host(profile.host)
        var port = advertisedPort
        connection = NWConnection(host: destination, port: port,
                                  using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    }

    func withConnection<Result: Sendable>(
        _ exchange: @escaping @Sendable (PrivateMessagingTLS, Data) async throws -> Result
    ) async throws -> Result {
        defer { connection.cancel() }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Result.self) { tasks in
                tasks.addTask {
                    try Task.checkCancellation()
                    let binding = try await self.start()
                    return try await exchange(self, binding)
                }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(20))
                    self.connection.cancel()
                    throw PrivateMessagingTransportError.unavailable
                }
                defer { tasks.cancelAll() }
                guard let result = try await tasks.next() else { throw CancellationError() }
                return result
            }
        } onCancel: {
            self.connection.cancel()
        }
    }

    private func start() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready:
                    connection.stateUpdateHandler = nil
                    guard let metadata = connection.metadata(definition: NWProtocolTLS.definition)
                            as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_protocol_version(metadata.securityProtocolMetadata) == .TLSv13,
                          let exporter = Self.exporterLabel.withCString({
                              sec_protocol_metadata_create_secret(metadata.securityProtocolMetadata, Self.exporterLabel.utf8.count, $0, 32)
                          })
                    else { continuation.resume(throwing: PrivateMessagingTransportError.unavailable); return }
                    let binding = exporter as DispatchData
                    guard binding.count == 32 else {
                        continuation.resume(throwing: PrivateMessagingTransportError.unavailable)
                        return
                    }
                    continuation.resume(returning: Data(binding))
                case .failed, .cancelled, .waiting:
                    connection.stateUpdateHandler = nil
                    continuation.resume(throwing: PrivateMessagingTransportError.unavailable)
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
    }

    func send(_ text: String) async throws {
        try Task.checkCancellation()
        let bytes = Data(text.utf8)
        guard !bytes.isEmpty, bytes.count <= 256 * 1024 else { throw PrivateMessagingTransportError.invalidExchange }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if error == nil { continuation.resume() }
                else { continuation.resume(throwing: PrivateMessagingTransportError.unavailable) }
            })
        }
    }

    func receive() async throws -> Data {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, error in
                if error == nil, let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: PrivateMessagingTransportError.unavailable) }
            }
        }
    }
}


/// The Basstok endpoint accepts opaque ASCII credentials and requires RFC 9266 binding.
struct PrivateMessagingSCRAM {
    static let mechanism = "SCRAM-SHA-256-PLUS"
    private static let header = "p=tls-exporter,,"
    private let nonce: String
    private let bare: String
    private let exporter: Data
    private var expected: (key: SymmetricKey, transcript: Data)?
    var first: String { Self.header + bare }

    init(user: String, exporter: Data) throws {
        var random = [UInt8](repeating: 0, count: 24)
        guard PrivateMessagingCredential.validHex(user), exporter.count == 32,
              SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess
        else { throw PrivateMessagingTransportError.unavailable }
        self.exporter = exporter
        nonce = Data(random).base64EncodedString()
        bare = "n=\(user),r=\(nonce)"
    }

    mutating func respond(to challenge: String, password: String) throws -> String {
        let fields = challenge.split(separator: ",", omittingEmptySubsequences: false)
        guard expected == nil, challenge.utf8.count <= 512, fields.count == 3,
              fields[0].hasPrefix("r="), fields[1].hasPrefix("s="), fields[2].hasPrefix("i="),
              PrivateMessagingCredential.validHex(password)
        else { throw PrivateMessagingTransportError.invalidExchange }
        let fullNonce = fields[0].dropFirst(2)
        guard fullNonce.hasPrefix(nonce), fullNonce.utf8.count > nonce.utf8.count,
              fullNonce.utf8.count <= 192, fullNonce.utf8.allSatisfy({ (33...126).contains($0) && $0 != 44 }),
              let salt = PrivateMessagingEnvelope.base64(String(fields[1].dropFirst(2)), count: 32...32),
              let iterations = UInt32(fields[2].dropFirst(2)), (4096...65536).contains(iterations)
        else { throw PrivateMessagingTransportError.invalidExchange }
        var salted = [UInt8](repeating: 0, count: 32)
        defer {
            salted.withUnsafeMutableBytes { bytes in
                if let base = bytes.baseAddress { _ = memset_s(base, bytes.count, 0, bytes.count) }
            }
        }
        let result = salt.withUnsafeBytes { bytes in
            guard let input = bytes.bindMemory(to: UInt8.self).baseAddress else { return Int32(kCCParamError) }
            return password.withCString {
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0, password.utf8.count, input, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &salted, 32)
            }
        }
        guard result == kCCSuccess else { throw PrivateMessagingTransportError.unavailable }
        let saltedKey = SymmetricKey(data: salted)
        let clientKey = HMAC<SHA256>.authenticationCode(for: Data("Client Key".utf8), using: saltedKey)
        let storedKey = SymmetricKey(data: SHA256.hash(data: Data(clientKey)))
        let serverKey = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Data("Server Key".utf8), using: saltedKey))
        let proofPrefix = "c=\((Data(Self.header.utf8) + exporter).base64EncodedString()),r=\(fullNonce)"
        let transcript = Data("\(bare),\(challenge),\(proofPrefix)".utf8)
        let signature = HMAC<SHA256>.authenticationCode(for: transcript, using: storedKey)
        expected = (serverKey, transcript)
        let proof = Data(zip(clientKey, signature).map { $0 ^ $1 }).base64EncodedString()
        return "\(proofPrefix),p=\(proof)"
    }

    mutating func confirm(_ message: String) throws {
        defer { expected = nil }
        guard message.hasPrefix("v="), let expected,
              let signature = PrivateMessagingEnvelope.base64(String(message.dropFirst(2)), count: 32...32),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: expected.transcript, using: expected.key)
        else { throw PrivateMessagingTransportError.invalidExchange }
    }
}

final class PrivateMessagingXML: NSObject, XMLParserDelegate {
    struct Node: Sendable {
        let namespace: String
        let name: String
        let attributes: [String: String]
        var text = ""
        var children: [Node] = []

        func isNamed(_ namespace: String, _ name: String) -> Bool {
            self.namespace == namespace && self.name == name
        }
        func one(_ namespace: String, _ name: String) throws -> Node {
            let found = children.filter { $0.isNamed(namespace, name) }
            guard found.count == 1 else { throw PrivateMessagingTransportError.invalidExchange }
            return found[0]
        }
    }

    private var stack: [Node] = []
    private var result: Node?
    private var elements = 0

    static func parse(_ document: Data) throws -> Node {
        let delegate = Self()
        let parser = XMLParser(data: document)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), parser.parserError == nil, delegate.stack.isEmpty, let result = delegate.result
        else { throw PrivateMessagingTransportError.invalidExchange }
        return result
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        elements += 1
        guard elements <= 512, stack.count < 10, attributes.count <= 12,
              attributes.allSatisfy({ $0.value.utf8.count <= 1024 && (!$0.key.contains(":") || $0.key == "xml:lang") })
        else { parser.abortParsing(); return }
        stack.append(.init(namespace: namespaceURI ?? "", name: name, attributes: attributes))
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].text.append(string)
    }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard let node = stack.popLast() else { parser.abortParsing(); return }
        if stack.isEmpty { result = node }
        else { stack[stack.count - 1].children.append(node) }
    }
}

actor PrivateMessagingStream {
    typealias Node = PrivateMessagingXML.Node
    static let client = "jabber:client"
    private static let streams = "http://etherx.jabber.org/streams"
    private static let sasl = "urn:ietf:params:xml:ns:xmpp-sasl"
    private static let bindings = "urn:xmpp:sasl-cb:0"
    private static let bind = "urn:ietf:params:xml:ns:xmpp-bind"
    private let transport: PrivateMessagingTLS
    private let profile: PrivateMessagingProfile
    private var buffer = Data()
    private(set) var boundAddress = ""

    private init(transport: PrivateMessagingTLS, profile: PrivateMessagingProfile) {
        self.transport = transport
        self.profile = profile
    }

    static func authenticated<Result: Sendable>(profile: PrivateMessagingProfile, login: PrivateMessagingCredential,
        _ operation: @escaping @Sendable (PrivateMessagingStream) async throws -> Result
    ) async throws -> Result {
        guard profile.jid.split(separator: "@").last == Substring(profile.host)
        else { throw PrivateMessagingTransportError.unavailable }
        return try await PrivateMessagingTLS(profile: profile).withConnection { transport, binding in
            let stream = Self(transport: transport, profile: profile)
            try await stream.signIn(login, binding: binding)
            return try await operation(stream)
        }
    }

    func send(_ stanza: String) async throws { try await transport.send(stanza) }

    func next() async throws -> Node {
        var scan = 0
        var depth = 0
        while true {
            let tag = try await nextTag(from: scan)
            scan = tag.end + 1
            depth += tag.closing ? -1 : (tag.empty ? 0 : 1)
            guard depth >= 0, depth <= 9 else { throw PrivateMessagingTransportError.invalidExchange }
            if depth == 0 {
                var document = Data("<stream:stream xmlns='\(Self.client)' xmlns:stream='\(Self.streams)'>".utf8)
                document.append(buffer.prefix(scan))
                document.append(Data("</stream:stream>".utf8))
                buffer.removeFirst(scan)
                let wrapper = try PrivateMessagingXML.parse(document)
                guard wrapper.children.count == 1, wrapper.text.utf8.allSatisfy(Self.whitespace)
                else { throw PrivateMessagingTransportError.invalidExchange }
                return wrapper.children[0]
            }
        }
    }

    private struct Tag {
        let start: Int
        let end: Int
        let closing: Bool
        let empty: Bool
    }

    private func nextTag(from offset: Int) async throws -> Tag {
        // XMLParser provides namespace, attribute and entity validation. This
        // framer only finds balanced element boundaries on the open stream.
        var cursor = offset
        var start: Int?
        var quote: UInt8?
        while true {
            while cursor < buffer.count {
                let base = buffer.startIndex
                let value = buffer[base + cursor]
                if let opening = start {
                    if let active = quote {
                        if value == active { quote = nil }
                    } else if value == 34 || value == 39 {
                        quote = value
                    } else if value == 62 {
                        return .init(start: opening, end: cursor, closing: buffer[base + opening + 1] == 47,
                                     empty: buffer[base + cursor - 1] == 47)
                    } else if value == 60 || (cursor == opening + 1 && (value == 33 || value == 63)) {
                        throw PrivateMessagingTransportError.invalidExchange
                    }
                } else if value == 60 {
                    start = cursor
                }
                cursor += 1
            }
            let fragment = try await transport.receive()
            guard buffer.count + fragment.count <= 256 * 1024 else { throw PrivateMessagingTransportError.invalidExchange }
            buffer.append(fragment)
        }
    }

    private static func whitespace(_ value: UInt8) -> Bool { value == 32 || value == 9 || value == 10 || value == 13 }

    private func restart() async throws -> Node {
        guard buffer.allSatisfy(Self.whitespace) else { throw PrivateMessagingTransportError.invalidExchange }
        buffer.removeAll(keepingCapacity: true)
        try await send("<stream:stream xmlns='\(Self.client)' xmlns:stream='\(Self.streams)' to='\(profile.host)' version='1.0'>")
        let declaration = Data("<?xml version='1.0'?>".utf8)
        while buffer.count < declaration.count && declaration.starts(with: buffer) {
            buffer.append(try await transport.receive())
        }
        if buffer.starts(with: declaration) { buffer.removeFirst(declaration.count) }
        let tag = try await nextTag(from: 0)
        guard !tag.closing, !tag.empty, tag.end < 2048,
              buffer.prefix(tag.start).allSatisfy(Self.whitespace)
        else { throw PrivateMessagingTransportError.invalidExchange }
        var document = Data(buffer.prefix(tag.end + 1))
        document.append(Data("</stream:stream>".utf8))
        buffer.removeFirst(tag.end + 1)
        let root = try PrivateMessagingXML.parse(document)
        guard root.isNamed(Self.streams, "stream"), root.attributes["from"] == profile.host else {
            throw PrivateMessagingTransportError.invalidExchange
        }
        let features = try await next()
        guard features.isNamed(Self.streams, "features") else { throw PrivateMessagingTransportError.invalidExchange }
        return features
    }

    private func signIn(_ login: PrivateMessagingCredential, binding: Data) async throws {
        let features = try await restart()
        let mechanisms = try features.one(Self.sasl, "mechanisms")
        let bindings = try features.one(Self.bindings, "sasl-channel-binding")
        guard mechanisms.children.contains(where: { $0.isNamed(Self.sasl, "mechanism") && $0.text == PrivateMessagingSCRAM.mechanism }),
              bindings.children.contains(where: { $0.isNamed(Self.bindings, "channel-binding") && $0.attributes["type"] == "tls-exporter" }),
              let user = profile.jid.split(separator: "@").first
        else { throw PrivateMessagingTransportError.invalidExchange }
        var scram = try PrivateMessagingSCRAM(user: String(user), exporter: binding)
        let first = Data(scram.first.utf8).base64EncodedString()
        try await send("<auth xmlns='\(Self.sasl)' mechanism='\(PrivateMessagingSCRAM.mechanism)'>\(first)</auth>")
        let challenge = try await next()
        guard challenge.isNamed(Self.sasl, "challenge"), challenge.children.isEmpty,
              let bytes = PrivateMessagingEnvelope.base64(challenge.text, count: 1...512),
              let message = String(data: bytes, encoding: .utf8) else { throw PrivateMessagingTransportError.invalidExchange }
        let proof = try scram.respond(to: message, password: login.password)
        try await send("<response xmlns='\(Self.sasl)'>\(Data(proof.utf8).base64EncodedString())</response>")
        let success = try await next()
        guard success.isNamed(Self.sasl, "success"), success.children.isEmpty,
              let final = PrivateMessagingEnvelope.base64(success.text, count: 1...128),
              let proof = String(data: final, encoding: .utf8) else { throw PrivateMessagingTransportError.invalidExchange }
        try scram.confirm(proof)

        _ = try await restart().one(Self.bind, "bind")
        let id = UUID().uuidString.lowercased()
        try await send("<iq type='set' id='\(id)'><bind xmlns='\(Self.bind)'/></iq>")
        let reply = try await next()
        let bound = try reply.one(Self.bind, "bind").one(Self.bind, "jid").text
        let address = bound.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard reply.isNamed(Self.client, "iq"), reply.attributes["type"] == "result",
              reply.attributes["id"] == id, reply.attributes["from"] == profile.host,
              address.count == 2, address[0] == Substring(profile.jid), !address[1].isEmpty
        else { throw PrivateMessagingTransportError.invalidExchange }
        boundAddress = bound
    }
}
