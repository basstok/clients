import Foundation


// A bounded response, not a client-side traffic collector or a weekly visitor estimate.
struct ChannelStatistics: Decodable, Sendable, Equatable {
    struct Path: Decodable, Sendable, Equatable {
        let path: String
        let views: UInt64

        func valid(maximumBytes: Int) -> Bool {
            path.hasPrefix("/") && !path.hasPrefix("//") && path.utf8.count <= maximumBytes &&
                views > 0 && path.utf8.allSatisfy { (33...126).contains($0) && ![35, 63, 92].contains($0) }
        }
    }

    struct Resource: Decodable, Sendable, Equatable {
        let requests, responses, successful, redirects, clientErrors, serverErrors, otherStatus: UInt64
        let notFound, incomplete, bodyBytes, aiBlocked: UInt64

        enum CodingKeys: String, CodingKey {
            case requests, responses, successful, redirects, incomplete
            case clientErrors = "client_errors", serverErrors = "server_errors", otherStatus = "other_status"
            case notFound = "not_found", bodyBytes = "body_bytes", aiBlocked = "ai_blocked"
        }
        var valid: Bool {
            responses <= requests && incomplete <= requests &&
                ChannelStatistics.sum([successful, redirects, clientErrors, serverErrors, otherStatus]) == responses &&
                notFound <= clientErrors && aiBlocked <= clientErrors - notFound
        }
    }

    struct Visits: Decodable, Sendable, Equatable {
        let measuredPageviews, estimatedVisits, engagedVisits: UInt64
        let entryReferrals: [UInt64]
        let entryPaths: [Path]

        enum CodingKeys: String, CodingKey {
            case measuredPageviews = "measured_pageviews", estimatedVisits = "estimated_visits"
            case engagedVisits = "engaged_visits", entryReferrals = "entry_referrals", entryPaths = "entry_paths"
        }
        var valid: Bool {
            estimatedVisits <= measuredPageviews && engagedVisits <= estimatedVisits &&
                entryReferrals.count == 5 && ChannelStatistics.sum(entryReferrals) == estimatedVisits &&
                ChannelStatistics.validPaths(entryPaths, count: 8, bytes: 256, total: estimatedVisits)
        }
    }

    struct Details: Decodable, Sendable, Equatable {
        // Fixed wire order: Home, Topic, Story, Asset, static, API, events,
        // authentication, system, other web; six closed 404 outcomes.
        let resources: [Resource]
        let notFoundCauses: [UInt64]
        let visits: Visits
        // Optional historical coverage: Apple, Android, other.
        let clients: [Resource]?

        enum CodingKeys: String, CodingKey {
            case resources, visits, clients, notFoundCauses = "not_found_causes"
        }

        private func sum(_ key: KeyPath<Resource, UInt64>) -> UInt64 {
            ChannelStatistics.sum(resources.map { $0[keyPath: key] })
        }
        var classifiedRequests: UInt64 { sum(\.requests) }
        var notFound: UInt64 { sum(\.notFound) }
        var aiBlocked: UInt64 { sum(\.aiBlocked) }
        var clientRequests: UInt64? { clients.map { ChannelStatistics.sum($0.map(\.requests)) } }
        // Never divide by all historical requests: coverage can be partial.
        var notFoundShare: Double? {
            classifiedRequests == 0 ? nil : Double(notFound) / Double(classifiedRequests)
        }

        func valid(with counts: Counts) -> Bool {
            resources.count == 10 && resources.allSatisfy(\.valid) && notFoundCauses.count == 6 &&
                ChannelStatistics.sum(notFoundCauses) == notFound &&
                classifiedRequests <= counts.requests && sum(\.responses) <= counts.responses &&
                sum(\.clientErrors) <= counts.clientErrors && sum(\.serverErrors) <= counts.serverErrors &&
                sum(\.incomplete) <= counts.incomplete && sum(\.bodyBytes) <= counts.bodyBytes &&
                visits.valid && visits.measuredPageviews <= counts.browsers[0] &&
                visits.measuredPageviews <= sum(\.successful) && validClients
        }

        private var validClients: Bool {
            guard let clients else { return true }
            guard clients.count == 3, clients.allSatisfy(\.valid) else { return false }
            let fields: [KeyPath<Resource, UInt64>] = [\.requests, \.responses, \.successful, \.redirects,
                \.clientErrors, \.serverErrors, \.otherStatus, \.notFound, \.incomplete, \.bodyBytes, \.aiBlocked]
            // Older traffic may have resource detail but not client detail.
            return fields.allSatisfy { key in
                ChannelStatistics.sum(clients.map { $0[keyPath: key] }) <= sum(key)
            }
        }
    }

    struct Counts: Decodable, Sendable, Equatable {
        let requests, responses, clientErrors, serverErrors, incomplete, bodyBytes, pageviews: UInt64
        // Fixed count order: likely/automated/unknown; desktop/phone/tablet/unknown;
        // none/same site/search/social/other.
        let browsers, devices, referrals: [UInt64]
        let paths: [Path]
        let details: Details?

        enum CodingKeys: String, CodingKey {
            case requests, responses, incomplete, pageviews, browsers, devices, referrals, paths, details
            case clientErrors = "client_errors", serverErrors = "server_errors", bodyBytes = "body_bytes"
        }
        var valid: Bool {
            responses <= requests && incomplete <= requests && clientErrors <= responses &&
                serverErrors <= responses - clientErrors && pageviews <= responses &&
                browsers.count == 3 && devices.count == 4 && referrals.count == 5 &&
                ChannelStatistics.sum(browsers) == pageviews && ChannelStatistics.sum(devices) == browsers[0] &&
                ChannelStatistics.sum(referrals) == browsers[0] &&
                ChannelStatistics.validPaths(paths, count: 16, bytes: 512, total: pageviews) &&
                (details?.valid(with: self) ?? true)
        }
    }

    struct Day: Decodable, Sendable, Equatable, Identifiable {
        let day: Int64 // UTC days since Unix epoch, not a local day.
        let estimatedVisitors: UInt64
        let counts: Counts
        var id: Int64 { day }
        var date: Date { Date(timeIntervalSince1970: Double(day) * 86_400) }

        enum CodingKeys: String, CodingKey {
            case day, estimatedVisitors = "estimated_visitors"
        }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            day = try values.decode(Int64.self, forKey: .day)
            estimatedVisitors = try values.decode(UInt64.self, forKey: .estimatedVisitors)
            counts = try Counts(from: decoder)
        }
        var valid: Bool {
            (0...2_932_896).contains(day) && counts.valid && estimatedVisitors <= counts.browsers[0]
        }
    }

    let historyLoaded: Bool
    let totals: Counts
    let days: [Day]

    enum CodingKeys: String, CodingKey {
        case historyLoaded = "history_loaded", totals, days
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        historyLoaded = try values.decode(Bool.self, forKey: .historyLoaded)
        totals = try values.decode(Counts.self, forKey: .totals)
        let records = try values.decode([Day].self, forKey: .days)
        // The server selects the current UTC seven-day window. Do not infer a
        // missing day is empty or substitute the most recent recorded day for today.
        guard totals.valid, records.count <= 7, records.allSatisfy(\.valid),
              Set(records.map(\.day)).count == records.count,
              (records.map(\.day).max() ?? 0) - (records.map(\.day).min() ?? 0) <= 6 else {
            throw DecodingError.dataCorruptedError(forKey: .days, in: values,
                debugDescription: "Invalid channel statistics window or counts")
        }
        days = records.sorted { $0.day > $1.day }
    }

    static func utcDay(at date: Date = .now) -> Int64 {
        Int64(floor(date.timeIntervalSince1970 / 86_400))
    }

    func today(at date: Date = .now) -> Day? {
        days.first { $0.day == Self.utcDay(at: date) }
    }

    private static func sum(_ values: [UInt64]) -> UInt64 {
        // The server saturates its bounded counters rather than overflowing.
        values.reduce(0) { total, value in total + min(value, UInt64.max - total) }
    }

    private static func validPaths(_ paths: [Path], count: Int, bytes: Int, total: UInt64) -> Bool {
        guard paths.count <= count, Set(paths.map(\.path)).count == paths.count else { return false }
        var remaining = total
        for path in paths {
            guard path.valid(maximumBytes: bytes), path.views <= remaining else { return false }
            remaining -= path.views
        }
        return true
    }
}
