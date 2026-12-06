import Foundation
import Observation


protocol PhoneHistoryRecord: Decodable, Identifiable, Sendable where ID == String {
    var lineID: String? { get }
    func isValid(for owner: MemberIdentity) -> Bool
}

struct PhoneHistoryPage<Record: Decodable & Sendable>: Decodable, Sendable {
    let items: [Record]
    let nextBefore: UInt64?
    enum CodingKeys: String, CodingKey { case items, nextBefore = "next_before" }

    init(items: [Record], nextBefore: UInt64? = nil) {
        self.items = items; self.nextBefore = nextBefore
    }

    func isValid(beforeSequence: UInt64, limit: Int) -> Bool {
        (1...100).contains(limit) && items.count <= limit &&
            (nextBefore.map { $0 > 0 && (beforeSequence == 0 || $0 < beforeSequence) } ?? true)
    }
}

struct ExternalSMSRecord: PhoneHistoryRecord, Equatable {
    struct Owner: Decodable, Equatable, Sendable {
        enum Kind: String, Decodable, Sendable { case personal }
        let type: Kind
        let memberID: String
        enum CodingKeys: String, CodingKey { case type, memberID = "member_id" }
    }
    struct Receipt: Decodable, Equatable, Sendable {
        enum Direction: String, Decodable, Sendable { case incoming, outgoing }
        enum Status: String, Decodable, Sendable { case received, unconfirmed, accepted, sent, delivered, failed }
        enum Service: String, Decodable, Sendable { case basstok, connected }
        let from: String
        let to: String
        let direction: Direction
        let status: Status
        let text: String
        let service: Service
    }
    let id: String
    let owner: Owner
    let lineID: String?
    let createdAt: String
    let sms: Receipt
    enum CodingKeys: String, CodingKey { case id, owner, sms, lineID = "line_id", createdAt = "created_at" }

    func isValid(for memberID: String) -> Bool {
        externalSMSIdentity(id) && owner.memberID == memberID && !memberID.isEmpty &&
            lineID.map(externalSMSIdentity) != false && createdAt.basstokDate != nil &&
            !sms.from.trimmingCharacters(in: .whitespaces).isEmpty && sms.from.utf8.count <= 16 &&
            sms.from.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value < 127 } &&
            PhoneCall.validNumber(sms.to) && ExternalSMSInput.validText(sms.text) &&
            (sms.direction == .incoming ? sms.status == .received : sms.status != .received) &&
            (lineID == nil ? sms.service == .basstok : sms.service == .connected)
    }

    func isValid(for owner: MemberIdentity) -> Bool { isValid(for: owner.memberID) }
}

struct ExternalSMSInput: Encodable, Equatable, Sendable {
    let recipient: String
    let text: String

    var isValid: Bool { PhoneCall.validNumber(recipient) && Self.validText(text) }

    static func validText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 6400 && text.unicodeScalars.count <= 1600 &&
            text.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 || [9, 10, 13].contains($0.value) }
    }
}

private func externalSMSIdentity(_ value: String) -> Bool {
    UUID(uuidString: value)?.uuidString.lowercased() == value
}

struct ExternalSMSAttempt: Equatable, Sendable {
    let id: String
    let input: ExternalSMSInput
    let lineID: String?

    init?(recipient: String, text: String, lineID: String? = nil) {
        guard let number = newMessagePhoneNumber(recipient), lineID.map(externalSMSIdentity) != false else { return nil }
        let input = ExternalSMSInput(recipient: number, text: text)
        guard input.isValid else { return nil }
        self.id = StableIdentity.uuid()
        self.input = input
        self.lineID = lineID
    }

    func matches(_ record: ExternalSMSRecord) -> Bool {
        record.lineID == lineID && record.sms.direction == .outgoing && record.sms.to == input.recipient &&
            record.sms.text == input.text && record.sms.status != .received
    }
}

extension BasstokAPI {
    func externalSMSText(id: String, owner: MemberIdentity) async throws -> ExternalSMSRecord {
        guard accountID == owner.accountID, externalSMSIdentity(id) else { throw BasstokTransportError.invalidResponse }
        let bytes = try await requestPhone("api/v1/phone-texts/\(id)", maximumBytes: 32768)
        let record: ExternalSMSRecord
        do { record = try JSONDecoder().decode(ExternalSMSRecord.self, from: bytes) }
        catch { throw BasstokTransportError.invalidResponse }
        guard record.id == id, record.isValid(for: owner.memberID) else { throw BasstokTransportError.invalidResponse }
        return record
    }

    func externalSMSTexts(owner: MemberIdentity, lineID: String? = nil, beforeSequence: UInt64 = 0,
                          limit: Int = 50) async throws -> PhoneHistoryPage<ExternalSMSRecord> {
        guard accountID == owner.accountID, (1...100).contains(limit),
              lineID.map(externalSMSIdentity) != false else { throw BasstokTransportError.invalidResponse }
        let path = lineID.map { "api/v1/phone-lines/\($0)/texts" } ?? "api/v1/phone-texts"
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if beforeSequence != 0 { query.append(.init(name: "before_sequence", value: String(beforeSequence))) }
        let bytes = try await requestPhone(path, query: query, maximumBytes: 8 * 1024 * 1024)
        let page: PhoneHistoryPage<ExternalSMSRecord>
        do { page = try JSONDecoder().decode(PhoneHistoryPage<ExternalSMSRecord>.self, from: bytes) }
        catch { throw BasstokTransportError.invalidResponse }
        guard page.isValid(beforeSequence: beforeSequence, limit: limit),
              Set(page.items.map(\.id)).count == page.items.count,
              page.items.allSatisfy({ $0.isValid(for: owner) && (lineID == nil || $0.lineID == lineID) }) else {
            throw BasstokTransportError.invalidResponse
        }
        return page
    }

    func submitExternalSMS(_ attempt: ExternalSMSAttempt, owner: MemberIdentity) async throws -> ExternalSMSRecord {
        guard accountID == owner.accountID, attempt.input.isValid, SMSInput.validRequestID(attempt.id) else {
            throw BasstokTransportError.invalidResponse
        }
        let path = attempt.lineID.map { "api/v1/phone-lines/\($0)/texts" } ?? "api/v1/phone-texts"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try await requestPhone(path, method: "POST", body: encoder.encode(attempt.input),
            idempotencyKey: attempt.id, maximumBytes: 32768)
        let record: ExternalSMSRecord
        do { record = try JSONDecoder().decode(ExternalSMSRecord.self, from: bytes) }
        catch { throw BasstokTransportError.invalidResponse }
        guard record.isValid(for: owner.memberID), attempt.matches(record) else { throw BasstokTransportError.invalidResponse }
        return record
    }
}

struct PrivatePhoneScope: Equatable, Sendable {
    let publication: AppState.PresentationPublicationFence
    let owner: MemberIdentity
    let privacyRevision: UInt64

    // Read-only presentation survives incidental Account metadata refresh,
    // never a changed credential, owner, origin or privacy generation.
    func matchesRead(_ other: Self?) -> Bool {
        guard let other else { return false }
        return owner == other.owner && privacyRevision == other.privacyRevision &&
            publication.generation == other.publication.generation &&
            publication.sessionAuthorizationContextID == other.publication.sessionAuthorizationContextID &&
            publication.connection?.baseURL == other.publication.connection?.baseURL &&
            publication.connection?.accountID == other.publication.connection?.accountID
    }
}

extension PrivatePhoneScope {
    @MainActor init?(state: AppState) {
        guard state.isAuthenticated, !state.accountPresentationUnavailable,
              let owner = state.currentMemberIdentity else { return nil }
        publication = state.presentationPublicationFence()
        self.owner = owner
        privacyRevision = state.personalPresentation.revision
    }
}

private func isPhoneHistoryContention(_ error: Error) -> Bool {
    guard let failure = error as? BasstokAPIError else { return false }
    return failure.status == 409 && failure.code == "update_in_progress" && failure.retryable
}

// Only this exact temporary
// contention, like a transient network failure, is quiet with known rows.
func shouldPresentPhoneHistoryRefreshFailure(_ error: Error, hasSavedData: Bool,
                                             explicitlyRequested: Bool) -> Bool {
    if hasSavedData, !explicitlyRequested, isPhoneHistoryContention(error) { return false }
    return shouldPresentReadRefreshFailure(error, hasSavedData: hasSavedData,
        explicitlyRequested: explicitlyRequested)
}

// These are bounded, nonmutating history reads. The Engine may temporarily
// hold the same Account's phone authorization fence for another operation.
// Retry only its explicit contention response once, with the original cursor.
@MainActor
func readPhoneHistoryWithContentionRetry<Value>(
    stillCurrent: @MainActor () -> Bool, read: @MainActor () async throws -> Value
) async throws -> Value {
    guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
    do { return try await read() }
    catch let error as BasstokAPIError {
        let delay = error.retryAfter ?? 1
        guard isPhoneHistoryContention(error), delay.isFinite, (0...2).contains(delay) else { throw error }
        try await Task.sleep(for: .seconds(delay))
        guard !Task.isCancelled, stillCurrent() else { throw CancellationError() }
        return try await read()
    }
}

@MainActor @Observable
final class PhoneHistoryWindow<Record: PhoneHistoryRecord> {
    static var pageSize: Int { 50 }
    static var maximumRecords: Int { 200 }
    private(set) var scope: PrivatePhoneScope?
    private var records: [Record] = []
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private(set) var nextBefore: UInt64?
    private(set) var hasDiscardedNewer = false
    private(set) var busy = false
    private(set) var failed = false
    private(set) var retryEarlier = false
    private(set) var loaded = false

    func items(in current: PrivatePhoneScope?) -> [Record] {
        scope?.matchesRead(current) == true ? records : []
    }

    func clear() {
        cancel()
        scope = nil
        records = []
        nextBefore = nil
        hasDiscardedNewer = false
        failed = false
        retryEarlier = false
        loaded = false
    }

    func cancel() {
        generation = UUID()
        operation?.cancel(); operation = nil; busy = false
    }

    func load(in current: PrivatePhoneScope, earlier: Bool = false, explicitlyRequested: Bool = true,
              stillCurrent: @escaping @MainActor () -> Bool,
              read: @escaping @MainActor (UInt64, Int) async throws -> PhoneHistoryPage<Record>) async {
        guard !Task.isCancelled, stillCurrent() else { return }
        if scope?.matchesRead(current) != true { clear() }
        guard !busy, !earlier || loaded && nextBefore != nil else { return }
        scope = current
        let before = earlier ? nextBefore! : 0
        let attempt = UUID()
        let previousFailure = failed
        let previousEarlierFailure = retryEarlier
        generation = attempt
        busy = true
        if explicitlyRequested || earlier { failed = false; retryEarlier = false }
        let task = Task {
            defer { if generation == attempt { busy = false } }
            do {
                let page = try await readPhoneHistoryWithContentionRetry(stillCurrent: {
                    generation == attempt && scope == current && stillCurrent()
                }) { try await read(before, Self.pageSize) }
                guard !Task.isCancelled, generation == attempt, scope == current, stillCurrent() else { return }
                guard page.isValid(beforeSequence: before, limit: Self.pageSize),
                      Set(page.items.map(\.id)).count == page.items.count,
                      page.items.allSatisfy({ $0.isValid(for: current.owner) }) else {
                    throw BasstokTransportError.invalidResponse
                }
                if earlier {
                    let existing = Set(records.map(\.id))
                    records.append(contentsOf: page.items.filter { !existing.contains($0.id) })
                } else { records = page.items; hasDiscardedNewer = false }
                if records.count > Self.maximumRecords {
                    records.removeFirst(records.count - Self.maximumRecords)
                    hasDiscardedNewer = true
                }
                nextBefore = page.nextBefore
                loaded = true; failed = false; retryEarlier = false
            } catch {
                guard !Task.isCancelled, generation == attempt, scope == current, stillCurrent() else { return }
                if let closure = error as? BasstokAPIError, [401, 403, 404, 421].contains(closure.status) {
                    records = []; loaded = false; nextBefore = nil; hasDiscardedNewer = false
                    failed = true; retryEarlier = false
                } else if shouldPresentPhoneHistoryRefreshFailure(error, hasSavedData: loaded,
                    explicitlyRequested: explicitlyRequested || earlier) {
                    failed = true; retryEarlier = earlier && loaded && nextBefore != nil
                } else if !explicitlyRequested, !earlier {
                    // A quiet failed refresh does not settle a previously
                    // visible retry. Only a fresh success/closure can.
                    failed = previousFailure
                    retryEarlier = previousEarlierFailure && loaded && nextBefore != nil
                } else {
                    failed = false; retryEarlier = false
                }
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}


@MainActor @Observable
final class ExternalSMSComposer {
    enum Submission: Equatable {
        case editing
        case sending(ExternalSMSAttempt)
        case uncertain(ExternalSMSAttempt)
        case recorded(ExternalSMSAttempt, ExternalSMSRecord)
        case unavailable
    }
    var recipient: String
    var text = ""
    private(set) var lineID: String?
    private(set) var submission = Submission.editing
    private(set) var failure: String?
    private var scope: PrivatePhoneScope?
    private var generation = UUID()
    private var hasSelectedScope = false

    init(recipient: String = "", lineID: String? = nil) { self.recipient = recipient; self.lineID = lineID }

    var isEditing: Bool { submission == .editing }
    var busy: Bool { if case .sending = submission { return true }; return false }
    var exactRetry: ExternalSMSAttempt? {
        switch submission {
        case let .uncertain(attempt): attempt
        case let .recorded(attempt, record) where record.sms.status == .unconfirmed: attempt
        default: nil
        }
    }
    var canSend: Bool {
        guard isEditing, let number = newMessagePhoneNumber(recipient), lineID.map(externalSMSIdentity) != false else { return false }
        return ExternalSMSInput(recipient: number, text: text).isValid
    }

    func selectLine(_ lineID: String?) {
        guard isEditing, lineID.map(externalSMSIdentity) != false else { return }
        self.lineID = lineID
    }

    func select(_ current: PrivatePhoneScope?) {
        guard current != scope else { return }
        if !hasSelectedScope, let current {
            hasSelectedScope = true
            scope = current
            return
        }
        hasSelectedScope = true
        clear()
        scope = current
    }

    func clear() {
        generation = UUID()
        scope = nil
        recipient = ""
        text = ""
        lineID = nil
        submission = .editing
        failure = nil
    }

    func send(in current: PrivatePhoneScope, retry: Bool = false, stillCurrent: () -> Bool,
              submit: (ExternalSMSAttempt) async throws -> ExternalSMSRecord) async {
        guard scope == current, stillCurrent(), !busy else { return }
        let attempt: ExternalSMSAttempt
        if retry, let existing = exactRetry { attempt = existing }
        else if !retry, isEditing, let created = ExternalSMSAttempt(recipient: recipient, text: text, lineID: lineID) { attempt = created }
        else { return }
        let admitted = generation
        submission = .sending(attempt)
        failure = nil
        do {
            let record = try await submit(attempt)
            guard generation == admitted, scope == current, stillCurrent() else { return }
            guard record.isValid(for: current.owner.memberID), attempt.matches(record) else { throw BasstokTransportError.invalidResponse }
            submission = .recorded(attempt, record)
        } catch {
            guard generation == admitted, scope == current, stillCurrent() else { return }
            if let error = error as? BasstokAPIError, [401, 403, 404, 421].contains(error.status) {
                clear()
                submission = .unavailable
                failure = localized("Text messages are no longer available.")
                return
            }
            submission = .uncertain(attempt)
            failure = (error as? BasstokAPIError)?.message ?? localized("Couldn’t confirm sending. Check the status before starting another text.")
        }
    }
}

@MainActor @Observable
final class ExternalSMSSendingOptions {
    private(set) var lines: [PrivatePhoneLine] = []
    private(set) var managed: ManagedSMSState?
    private(set) var busy = false
    private(set) var linesUnavailable = false
    private var scope: PrivatePhoneScope?
    private var generation = UUID()

    func canSend(lineID: String?, in current: PrivatePhoneScope?) -> Bool {
        guard let current, current == scope, !busy else { return false }
        if let lineID { return lines.contains { $0.id == lineID && $0.texting != nil } }
        return managed?.canSend == true
    }

    func clear() {
        generation = UUID(); scope = nil; lines = []; managed = nil; busy = false; linesUnavailable = false
    }

    func load(in current: PrivatePhoneScope, stillCurrent: () -> Bool,
              readLines: () async throws -> [PrivatePhoneLine],
              readManaged: () async throws -> ManagedSMSState) async {
        guard stillCurrent(), !busy else { return }
        clear(); scope = current; busy = true
        let admitted = generation
        defer { if admitted == generation { busy = false } }
        do {
            let values = try await readLines()
            guard !Task.isCancelled, admitted == generation, stillCurrent() else { return }
            guard values.count <= 32, values.allSatisfy({ $0.isValid && $0.owner == .personal(memberID: current.owner.memberID) }),
                  Set(values.map(\.id)).count == values.count else { throw BasstokTransportError.invalidResponse }
            lines = values.filter { $0.texting != nil }
        } catch {
            guard !Task.isCancelled, admitted == generation, stillCurrent() else { return }
            linesUnavailable = true
        }
        do {
            let value = try await readManaged()
            guard !Task.isCancelled, admitted == generation, stillCurrent() else { return }
            guard value.isValid else { throw BasstokTransportError.invalidResponse }
            managed = value
        } catch {}
    }
}
