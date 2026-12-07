import Foundation


struct PrivateMessagingBundle: Equatable, Sendable {
    struct PreKey: Equatable, Sendable {
        let id: UInt32
        let bytes: Data

        var valid: Bool { id > 0 && PrivateMessagingBundle.keyShape(bytes) }
    }

    let identity: Data
    let signed: PreKey
    let signature: Data
    let prekeys: [PreKey]

    var valid: Bool {
        Self.keyShape(identity) && signed.valid && signature.count == Int(BasstokOmemoSignature) &&
            (1...Int(BasstokOmemoPreKeys)).contains(prekeys.count) && prekeys.allSatisfy(\.valid) &&
            Set(prekeys.map(\.id)).count == prekeys.count
    }

    static func keyShape(_ data: Data) -> Bool {
        data.count == Int(BasstokOmemoPublicKey) && data.first == 5
    }

    static func fingerprint(_ identity: Data) -> String {
        let groups = stride(from: 1, to: identity.count, by: 4)
        return groups.map { start in
            identity.dropFirst(start).prefix(4).map { String(format: "%02x", $0) }.joined()
        }.joined(separator: " ")
    }
}

// A C handle is one synchronous candidate. The owner commits its snapshots
// together with the durable envelope or the authenticated incoming result.
final class PrivateMessagingCrypto {
    enum Failure: Error, Equatable { case invalidState, cannotEncrypt, cannotDecrypt }

    struct Incoming {
        let body: String?
        let heartbeat: PrivateMessagingEnvelope?
    }

    private let handle: OpaquePointer

    init(keys: Data = Data(), ratchet: Data = Data()) throws {
        let handle = keys.withUnsafeBytes { device in
            ratchet.withUnsafeBytes { peer in
                basstok_omemo_open(device.bindMemory(to: UInt8.self).baseAddress, device.count,
                                  peer.bindMemory(to: UInt8.self).baseAddress, peer.count)
            }
        }
        guard let handle else { throw Failure.invalidState }
        self.handle = handle
    }

    deinit { basstok_omemo_close(handle) }

    func snapshot(device: Bool) throws -> Data {
        let size = device ? basstok_omemo_save_store(handle, nil, 0) : basstok_omemo_save_peer(handle, nil, 0)
        guard (0...Int(BasstokOmemoMaxState)).contains(size), !device || size > 0 else { throw Failure.invalidState }
        var result = Data(count: size)
        let written = result.withUnsafeMutableBytes { bytes in
            let output = bytes.bindMemory(to: UInt8.self).baseAddress
            return device ? basstok_omemo_save_store(handle, output, size) : basstok_omemo_save_peer(handle, output, size)
        }
        guard written == size else { throw Failure.invalidState }
        return result
    }

    func bundle() throws -> PrivateMessagingBundle {
        var output = BasstokOmemoBundleRecord()
        guard basstok_omemo_bundle(handle, &output) == 0 else { throw Failure.invalidState }
        let ids = withUnsafeBytes(of: output.prekey_ids) { Array($0.bindMemory(to: UInt32.self)) }
        let width = Int(BasstokOmemoPublicKey)
        let prekeys = withUnsafeBytes(of: output.prekeys) { bytes in
            ids.enumerated().map { offset, id in
                PrivateMessagingBundle.PreKey(id: id, bytes: Data(bytes[offset * width..<(offset + 1) * width]))
            }
        }
        let result = PrivateMessagingBundle(identity: bytes(output.identity),
            signed: .init(id: output.signed_id, bytes: bytes(output.signed_key)),
            signature: bytes(output.signature), prekeys: prekeys)
        guard result.valid else { throw Failure.invalidState }
        return result
    }

    func encrypt(_ text: String, sender: UInt32, peer: PrivateMessagingDeviceIdentity,
                 bundle: PrivateMessagingBundle) throws -> PrivateMessagingEnvelope {
        guard peer.valid, bundle.valid, bundle.identity == peer.identityKey,
              (1...PrivateMessagingEnvelope.maximumBodyBytes).contains(text.utf8.count),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let prekey = bundle.prekeys.randomElement()
        else { throw Failure.cannotEncrypt }
        var body = Data(text.utf8)
        defer { body.resetBytes(in: body.indices) }
        var first = basstok_omemo_bob()
        first.signed_id = bundle.signed.id
        first.prekey_id = prekey.id
        fill(&first.signed_key, with: bundle.signed.bytes)
        fill(&first.signature, with: bundle.signature)
        fill(&first.prekey, with: prekey.bytes)
        var iv = [UInt8](repeating: 0, count: Int(BasstokOmemoIv))
        var payload = Data(count: body.count)
        var key = basstok_omemo_key()
        let status = peer.identityKey.withUnsafeBytes { identity in
            body.withUnsafeBytes { input in
                payload.withUnsafeMutableBytes { output in
                    basstok_omemo_encrypt(handle, identity.bindMemory(to: UInt8.self).baseAddress, &first,
                        input.bindMemory(to: UInt8.self).baseAddress, input.count,
                        output.bindMemory(to: UInt8.self).baseAddress, &iv, &key)
                }
            }
        }
        guard status == 0 else { throw Failure.cannotEncrypt }
        return try envelope(sender: sender, recipient: peer.device, iv: Data(iv), key: key, payload: payload)
    }

    func decrypt(_ message: PrivateMessagingEnvelope, receiver: UInt32,
                 peer: PrivateMessagingDeviceIdentity) throws -> Incoming {
        guard peer.valid, message.valid, message.senderDevice == peer.device,
              let target = message.keys.first(where: { $0.device == receiver }),
              let encoded = PrivateMessagingEnvelope.base64(target.ciphertext, count: 1...Int(BasstokOmemoMaxKey)),
              let iv = PrivateMessagingEnvelope.base64(message.initializationVector, count: 12...16)
        else { throw Failure.cannotDecrypt }
        let payload = message.ciphertext.flatMap { Data(base64Encoded: $0) } ?? Data()
        var key = basstok_omemo_key()
        key.size = encoded.count
        key.prekey = target.prekey
        fill(&key.bytes, with: encoded)
        var heartbeat = basstok_omemo_key()
        var body = Data(count: payload.count)
        defer { body.resetBytes(in: body.indices) }
        let status = peer.identityKey.withUnsafeBytes { identity in
            payload.withUnsafeBytes { ciphertext in
                iv.withUnsafeBytes { iv in
                    body.withUnsafeMutableBytes { clear in
                        basstok_omemo_decrypt(handle, identity.bindMemory(to: UInt8.self).baseAddress,
                            ciphertext.bindMemory(to: UInt8.self).baseAddress, ciphertext.count,
                            iv.bindMemory(to: UInt8.self).baseAddress, iv.count, &key,
                            clear.bindMemory(to: UInt8.self).baseAddress, &heartbeat)
                    }
                }
            }
        }
        guard status == 0 else { throw Failure.cannotDecrypt }
        let text = String(data: body, encoding: .utf8)
        guard let text else { throw Failure.cannotDecrypt }
        if heartbeat.size == 0 {
            return .init(body: body.isEmpty ? nil : text, heartbeat: nil)
        }
        var random = SystemRandomNumberGenerator()
        let replyIV = Data((0..<Int(BasstokOmemoIv)).map { _ in UInt8.random(in: .min ... .max, using: &random) })
        let reply = try envelope(sender: receiver, recipient: peer.device, iv: replyIV, key: heartbeat, payload: nil)
        return .init(body: text, heartbeat: reply)
    }

    private func envelope(sender: UInt32, recipient: UInt32, iv: Data, key: basstok_omemo_key,
                          payload: Data?) throws -> PrivateMessagingEnvelope {
        guard (1...Int(BasstokOmemoMaxKey)).contains(key.size) else { throw Failure.invalidState }
        let result = PrivateMessagingEnvelope(senderDevice: sender, initializationVector: iv.base64EncodedString(),
            keys: [.init(device: recipient, prekey: key.prekey,
                         ciphertext: bytes(key.bytes).prefix(key.size).base64EncodedString())],
            ciphertext: payload?.base64EncodedString())
        guard result.valid else { throw Failure.invalidState }
        return result
    }

    private func bytes<Value>(_ storage: Value) -> Data { withUnsafeBytes(of: storage) { Data($0) } }

    private func fill<Value>(_ storage: inout Value, with value: Data) {
        withUnsafeMutableBytes(of: &storage) { output in
            value.withUnsafeBytes { output.copyMemory(from: $0) }
        }
    }
}
