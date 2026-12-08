import Foundation


struct AccountUsage: Decodable, Sendable, Equatable {
    enum Source: String, Decodable, Sendable { case trial, monthly }

    struct Allowance: Decodable, Sendable, Equatable {
        // A sponsored preview adds its covered retail value to the saved allowance.
        private static let maximumBudgetUSDMicros: UInt64 = 1_000_000_000 +
            (PhoneCall.maximumDurationSeconds / 60) * 1_000_000_000
        private static let maximumCallSeconds: UInt64 = 1_000_000_000_000 + PhoneCall.maximumDurationSeconds
        let budgetUSDMicros: UInt64
        let callSeconds: UInt64?
        let messages: UInt64?
        let faxes: UInt64?

        enum CodingKeys: String, CodingKey {
            case budgetUSDMicros = "budget_usd_micros", callSeconds = "call_seconds", messages, faxes
        }

        var valid: Bool {
            budgetUSDMicros <= Self.maximumBudgetUSDMicros && (callSeconds.map { $0 <= Self.maximumCallSeconds } ?? true) &&
                (messages.map { $0 <= 100_000 } ?? true) && (faxes.map { $0 <= 100_000 } ?? true)
        }
    }

    struct Spend: Decodable, Sendable, Equatable {
        let usdMicros: UInt64
        let callSeconds: UInt64
        let messages: UInt64
        let faxes: UInt64

        enum CodingKeys: String, CodingKey {
            case usdMicros = "usd_micros", callSeconds = "call_seconds", messages, faxes
        }

        var valid: Bool { [usdMicros, callSeconds, messages, faxes].allSatisfy { $0 <= 1_000_000_000_000 } }
        var isZero: Bool { usdMicros == 0 && callSeconds == 0 && messages == 0 && faxes == 0 }
    }

    struct Balance: Decodable, Sendable, Equatable {
        let granted: Allowance
        let spent: Spend
        let reserved: Spend
        let remaining: Allowance
        let startsAtMs: Int64
        let endsAtMs: Int64?
        let pendingOperations: UInt64
        let messagesSubmitted: UInt64
        let callingMinutesAvailable: UInt64?

        enum CodingKeys: String, CodingKey {
            case granted, spent, reserved, remaining, startsAtMs = "starts_at_ms", endsAtMs = "ends_at_ms"
            case pendingOperations = "pending_operations", messagesSubmitted = "messages_submitted"
            case callingMinutesAvailable = "calling_minutes_available"
        }

        var valid: Bool {
            guard granted.valid, spent.valid, reserved.valid, remaining.valid,
                  AccountUsage.validDate(startsAtMs), pendingOperations <= 128,
                  callingMinutesAvailable.map({ $0 <= remaining.budgetUSDMicros }) ?? true,
                  endsAtMs.map({ AccountUsage.validDate($0) && $0 > startsAtMs }) ?? true,
                  pendingOperations > 0 || reserved.isZero,
                  messagesSubmitted == spent.messages + reserved.messages else { return false }
            func matches(_ limit: UInt64?, _ available: UInt64?, _ used: UInt64, _ held: UInt64) -> Bool {
                guard (limit == nil) == (available == nil) else { return false }
                return limit.map { used + held + available! == $0 } ?? true
            }
            return spent.usdMicros + reserved.usdMicros + remaining.budgetUSDMicros == granted.budgetUSDMicros &&
                matches(granted.callSeconds, remaining.callSeconds, spent.callSeconds, reserved.callSeconds) &&
                matches(granted.messages, remaining.messages, spent.messages, reserved.messages) &&
                matches(granted.faxes, remaining.faxes, spent.faxes, reserved.faxes)
        }
    }

    struct Units: Decodable, Sendable, Equatable {
        let calls: UInt64
        let callSeconds: UInt64
        let messages: UInt64
        let faxes: UInt64
        let faxPages: UInt64

        enum CodingKeys: String, CodingKey { case calls, callSeconds = "call_seconds", messages, faxes, faxPages = "fax_pages" }

        var valid: Bool {
            [calls, callSeconds, messages, faxes, faxPages].allSatisfy { $0 <= 1_000_000_000_000 } &&
                (callSeconds == 0 || calls > 0) && faxPages >= faxes && faxPages <= faxes * 20
        }
    }

    struct Limits: Decodable, Sendable, Equatable {
        let calls: UInt64?
        let callSeconds: UInt64?
        let messages: UInt64?
        let faxes: UInt64?
        let faxPages: UInt64?

        enum CodingKeys: String, CodingKey { case calls, callSeconds = "call_seconds", messages, faxes, faxPages = "fax_pages" }

        var values: [UInt64?] { [calls, callSeconds, messages, faxes, faxPages] }
        var valid: Bool { values.allSatisfy { $0.map { $0 <= 1_000_000_000_000 } ?? true } }
        var hasLimit: Bool { values.contains { $0 != nil } }
    }

    struct Month: Decodable, Sendable, Equatable {
        let startsAtMs: Int64
        let endsAtMs: Int64
        let incoming: Units
        let outgoing: Units
        let pendingIncomingCallSeconds: UInt64
        let pendingOutgoingCallSeconds: UInt64
        let earlierPendingCallSeconds: UInt64
        let earlierPendingOperations: UInt64
        let outgoingLimits: Limits
        let outgoingRemaining: Limits
        let billedCallMinutes: UInt64?

        enum CodingKeys: String, CodingKey {
            case startsAtMs = "starts_at_ms", endsAtMs = "ends_at_ms", incoming, outgoing
            case pendingIncomingCallSeconds = "pending_incoming_call_seconds"
            case pendingOutgoingCallSeconds = "pending_outgoing_call_seconds"
            case earlierPendingCallSeconds = "earlier_pending_call_seconds"
            case earlierPendingOperations = "earlier_pending_operations"
            case outgoingLimits = "outgoing_limits", outgoingRemaining = "outgoing_remaining"
            case billedCallMinutes = "billed_call_minutes"
        }

        var valid: Bool {
            guard AccountUsage.validDate(startsAtMs), endsAtMs > startsAtMs, endsAtMs <= 253_402_300_800_000,
                  endsAtMs - startsAtMs <= 31 * 86_400_000,
                  incoming.valid, outgoing.valid, outgoingLimits.valid, outgoingRemaining.valid,
                  earlierPendingOperations <= 128,
                  [pendingIncomingCallSeconds, pendingOutgoingCallSeconds, earlierPendingCallSeconds]
                    .allSatisfy({ $0 <= 128 * PhoneCall.maximumDurationSeconds }) else { return false }
            if let billedCallMinutes {
                let seconds = incoming.callSeconds + outgoing.callSeconds
                let calls = incoming.calls + outgoing.calls
                // Each answered call can bill its first minute even at zero
                // measured seconds. Its second minute starts after 60 seconds.
                let maximum = calls + (seconds == 0 ? 0 : (seconds - 1) / 60)
                guard billedCallMinutes <= 1_000_000_000_000, billedCallMinutes <= maximum else { return false }
            }
            let admitted = [outgoing.calls, outgoing.callSeconds + pendingOutgoingCallSeconds,
                            outgoing.messages, outgoing.faxes, outgoing.faxPages]
            return zip(zip(outgoingLimits.values, outgoingRemaining.values), admitted).allSatisfy { entry in
                let ((limit, remaining), used) = entry
                guard (limit == nil) == (remaining == nil) else { return false }
                return limit.map { remaining == ($0 > used ? $0 - used : 0) } ?? true
            }
        }
    }

    struct EarlierActivity: Decodable, Sendable, Equatable {
        let month: String
        let incomingCalls: UInt64
        let outgoingCalls: UInt64
        let connectedSeconds: UInt64

        enum CodingKeys: String, CodingKey {
            case month, incomingCalls = "incoming_calls", outgoingCalls = "outgoing_calls", connectedSeconds = "connected_seconds"
        }

        var date: Date? {
            let parts = month.split(separator: "-")
            guard month.utf8.count == 7, parts.count == 2, parts[0].count == 4, parts[1].count == 2,
                  let year = Int(parts[0]), let index = Int(parts[1]), (1...12).contains(index) else { return nil }
            return Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: index, day: 15))
        }
    }

    let sponsoredCalling: Bool
    let previousCallActivity: [EarlierActivity]
    let asOfMs: Int64
    let subscriptionCheckedAtMs: Int64?
    let currentSource: Source?
    let reconciliationRequired: Bool
    let callAllowanceAvailable: Bool
    let faxAllowanceAvailable: Bool
    let callingSecondsAvailable: UInt64?
    let introductoryBillableMinutesAvailable: UInt64?
    let starter: Balance
    let monthly: Balance?
    let month: Month

    enum CodingKeys: String, CodingKey {
        case sponsoredCalling = "sponsored_calling", previousCallActivity = "previous_call_activity"
        case asOfMs = "as_of_ms", subscriptionCheckedAtMs = "subscription_checked_at_ms", currentSource = "current_source"
        case reconciliationRequired = "reconciliation_required", callAllowanceAvailable = "call_allowance_available"
        case faxAllowanceAvailable = "fax_allowance_available", starter, monthly, month
        case callingSecondsAvailable = "calling_seconds_available"
        case introductoryBillableMinutesAvailable = "introductory_billable_minutes_available"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sponsoredCalling = try values.decodeIfPresent(Bool.self, forKey: .sponsoredCalling) ?? false
        previousCallActivity = try values.decodeIfPresent([EarlierActivity].self, forKey: .previousCallActivity) ?? []
        asOfMs = try values.decode(Int64.self, forKey: .asOfMs)
        subscriptionCheckedAtMs = try values.decodeIfPresent(Int64.self, forKey: .subscriptionCheckedAtMs)
        currentSource = try values.decodeIfPresent(Source.self, forKey: .currentSource)
        reconciliationRequired = try values.decode(Bool.self, forKey: .reconciliationRequired)
        callAllowanceAvailable = try values.decode(Bool.self, forKey: .callAllowanceAvailable)
        faxAllowanceAvailable = try values.decode(Bool.self, forKey: .faxAllowanceAvailable)
        callingSecondsAvailable = try values.decodeIfPresent(UInt64.self, forKey: .callingSecondsAvailable)
        introductoryBillableMinutesAvailable = try values.decodeIfPresent(UInt64.self, forKey: .introductoryBillableMinutesAvailable)
        starter = try values.decode(Balance.self, forKey: .starter)
        monthly = try values.decodeIfPresent(Balance.self, forKey: .monthly)
        month = try values.decode(Month.self, forKey: .month)
        guard previousCallActivity.allSatisfy({ $0.date != nil && $0.connectedSeconds <= 2_000_000_000_000 &&
                  $0.incomingCalls <= 1_000_000_000_000 && $0.outgoingCalls <= 1_000_000_000_000 }),
              zip(previousCallActivity, previousCallActivity.dropFirst()).allSatisfy({ $0.0.month < $0.1.month }),
              Self.validDate(asOfMs), starter.valid, starter.endsAtMs == nil,
              monthly.map({ $0.valid && $0.endsAtMs != nil }) ?? true,
              subscriptionCheckedAtMs.map(Self.validDate) ?? true,
              month.valid, month.startsAtMs <= asOfMs, asOfMs < month.endsAtMs,
              reconciliationRequired == (currentSource == nil),
              introductoryBillableMinutesAvailable.map({ currentSource == .trial && $0 <= 10 }) ?? true,
              !reconciliationRequired || (!callAllowanceAvailable && !faxAllowanceAvailable),
              (callingSecondsAvailable == nil) == (currentSource == nil),
              callingSecondsAvailable.map({ seconds in
                  seconds <= PhoneCall.maximumDurationSeconds && (seconds == 0 || callAllowanceAvailable) &&
                      (current?.remaining.callSeconds.map { seconds <= $0 } ?? true) &&
                      (month.outgoingRemaining.callSeconds.map { seconds <= $0 } ?? true) &&
                      (month.outgoingRemaining.calls != 0 || seconds == 0)
              }) ?? true,
              currentSource != .monthly || (monthly != nil && subscriptionCheckedAtMs != nil),
              current.map({ $0.startsAtMs <= asOfMs && ($0.endsAtMs.map { $0 > asOfMs } ?? true) }) ?? true
        else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid usage summary")) }
    }

    var current: Balance? {
        switch currentSource {
        case .trial: starter
        case .monthly: monthly
        case nil: nil
        }
    }

    static func validDate(_ value: Int64) -> Bool { value > 0 && value <= 253_402_300_799_000 }

    static func minutes(_ value: UInt64) -> String {
        value == 1 ? localized("1 minute") : localized("{0} minutes", String(value))
    }

    static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1_000) }
}
