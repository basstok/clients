import Foundation


struct PrivatePhoneProviderInput: Encodable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let registrar: String
    let username: String
    let password: String
    let port: UInt16
    let realm: String
    var description: String { "PrivatePhoneProviderInput(redacted)" }
    var debugDescription: String { description }
}

enum PrivatePhoneSetupSelection: Hashable, Sendable {
    case automatic, newLine, line(String)
}

struct PrivatePhoneSetup: Sendable {
    let lines: [PrivatePhoneLine]
    let line: PrivatePhoneLine?
    let plan: AccountPlan?
    let faxSendingAvailable: Bool?
    var callingLines: [PrivatePhoneLine] { lines.filter { $0.texting == nil } }
    var entitled: Bool { plan?.enterprise == true && plan?.isPaid == true }
    var permitsConnection: Bool { plan == nil || entitled }

    static func owned(_ lines: [PrivatePhoneLine], memberID: String) throws {
        guard !memberID.isEmpty, memberID.utf8.count <= 128,
              lines.allSatisfy({ $0.isValid && $0.owner == .personal(memberID: memberID) }) else {
            throw BasstokTransportError.invalidResponse
        }
    }
}

extension BasstokAPI {
    func privatePhoneSetup(memberID: String, selection: PrivatePhoneSetupSelection = .automatic) async throws -> PrivatePhoneSetup {
        let captured = try capturedSession()
        let lines = try await captured.privatePhoneLines()
        try PrivatePhoneSetup.owned(lines, memberID: memberID)
        let line: PrivatePhoneLine?
        switch selection {
        case .automatic:
            line = lines.first(where: { $0.texting == nil && $0.calling != nil }) ?? lines.first(where: { $0.texting == nil })
        case .newLine: line = nil
        case let .line(identity):
            guard let selected = lines.first(where: { $0.id == identity }) else {
                throw BasstokTransportError.invalidResponse
            }
            line = selected.texting == nil ? selected : nil
        }
        let plan: AccountPlan?
        do { plan = try await captured.accountPlan() }
        catch let error as BasstokAPIError where error.status == 403 && error.code == "access_denied" { plan = nil }
        let faxSending: Bool?
        if let line, let connection = line.calling, plan?.enterprise == true, plan?.isPaid == true {
            let sending = try await captured.privatePhoneFaxSending(lineID: line.id)
            guard sending.connectionID == connection.connectionID else { throw BasstokTransportError.invalidResponse }
            faxSending = sending.available
        } else { faxSending = nil }
        return PrivatePhoneSetup(lines: lines, line: line, plan: plan, faxSendingAvailable: faxSending)
    }

    func setPrivatePhoneProvider(memberID: String, lineID: String, expectedConnectionID: String?,
                                 input: PrivatePhoneProviderInput?) async throws -> PrivatePhoneLine {
        guard UUID(uuidString: lineID)?.uuidString.lowercased() == lineID,
              expectedConnectionID.map(PrivatePhoneLine.connection) ?? true else { throw BasstokTransportError.invalidResponse }
        let captured = try capturedSession()
        let lines = try await captured.privatePhoneLines()
        try PrivatePhoneSetup.owned(lines, memberID: memberID)
        let current = lines.first(where: { $0.id == lineID })
        guard current?.texting == nil, current?.calling?.connectionID == expectedConnectionID,
              current != nil || input != nil else { throw BasstokTransportError.invalidResponse }
        struct Input: Encodable {
            let calling: PrivatePhoneProviderInput?
            let expectedConnectionID: String?
            enum CodingKeys: String, CodingKey { case calling, texting, textingNumber = "texting_number", callingOnly = "calling_only" }
            enum ConditionKeys: String, CodingKey { case expectedConnectionID = "expected_connection_id" }
            func encode(to encoder: Encoder) throws {
                var values = encoder.container(keyedBy: CodingKeys.self)
                try values.encode(calling, forKey: .calling)
                try values.encodeNil(forKey: .texting)
                try values.encode("", forKey: .textingNumber)
                var condition = values.nestedContainer(keyedBy: ConditionKeys.self, forKey: .callingOnly)
                try condition.encode(expectedConnectionID, forKey: .expectedConnectionID)
            }
        }
        let data = try await captured.requestPhone("api/v1/phone-lines/\(lineID)", method: "PUT",
            body: JSONEncoder().encode(Input(calling: input, expectedConnectionID: expectedConnectionID)), maximumBytes: 16384)
        let result = try JSONDecoder().decode(PrivatePhoneLine.self, from: data)
        try PrivatePhoneSetup.owned([result], memberID: memberID)
        guard result.id == lineID, result.texting == nil, (result.calling != nil) == (input != nil) else {
            throw BasstokTransportError.invalidResponse
        }
        return result
    }

    func setPrivatePhoneFaxReceiving(memberID: String, lineID: String, connectionID: String, enabled: Bool) async throws {
        guard UUID(uuidString: lineID)?.uuidString.lowercased() == lineID, PrivatePhoneLine.connection(connectionID) else {
            throw BasstokTransportError.invalidResponse
        }
        let captured = try capturedSession()
        let lines = try await captured.privatePhoneLines()
        try PrivatePhoneSetup.owned(lines, memberID: memberID)
        guard lines.contains(where: { $0.id == lineID && $0.calling?.connectionID == connectionID }) else {
            throw BasstokTransportError.invalidResponse
        }
        struct Input: Encodable { let connection_id: String; let enabled: Bool }
        _ = try await captured.requestPhone("api/v1/phone-lines/\(lineID)/fax-receiving", method: "PUT",
            body: JSONEncoder().encode(Input(connection_id: connectionID, enabled: enabled)), maximumBytes: 4096)
    }
}
