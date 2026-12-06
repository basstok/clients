import SwiftUI
import Observation
import UIKit
import CoreLocation
import CryptoKit

// Today combines readable channel
// stories with useful participation. Story and Thread keep their own readers.

struct CollectedSourcePost: Decodable, Sendable, Identifiable {
    let website: LinkedWebsite
    var reference: WebsiteReaderReference
    var hasReadOriginal = false
    var id: String { website.id + ":" + website.generation + ":" + (reference.resource?.value ?? "") }
    private enum CodingKeys: String, CodingKey { case website, reference }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        website = try values.decode(LinkedWebsite.self, forKey: .website)
        reference = try values.decode(WebsiteReaderReference.self, forKey: .reference)
        guard website.hasSavedWebsiteSession, case .thread? = reference.resource,
              website.id.count == 64, website.generation.count == 64,
              websiteReaderAddress(reference.url, baseURL: website.base_url) == reference.url,
              validWebsitePresentationText(reference.label, maximum: 256),
              reference.post == nil, reference.alert == nil, reference.unread == nil
        else { throw BasstokTransportError.invalidResponse }
    }
}

struct CollectedSourcePostsPage: Decodable, Sendable {
    let owner: MemberIdentity
    let items: [CollectedSourcePost]
    let nextCursor: String?
    private enum CodingKeys: String, CodingKey { case owner, items; case nextCursor = "next_cursor" }
}

enum SourcePostsSection: String, Sendable { case channel, participation, watched }

struct PostsNativeSource: Sendable {
    let connection: AccountConnection
    let channel: Channel
    var readContext: StoryReadContext = .membership
    var name: String { channel.name }
    var id: String { Self.id(connection: connection, readContext: readContext) }
    static func id(connection: AccountConnection, readContext: StoryReadContext = .membership) -> String {
        connection.baseURL.absoluteString + ":" + connection.accountID + (readContext.isMembership ? ":member" : ":public")
    }
}
struct CollectedNativePost: Sendable, Identifiable {
    let source: PostsNativeSource
    let content: StorySummary
    var id: String { source.connection.baseURL.absoluteString + ":" + source.connection.accountID + ":" + content.id }
}

enum PostsCollectionDestination: Hashable { case all, official, home, details, join }
struct CollectedWebsitePostRoute: Hashable {
    let website: LinkedWebsite
    let thread: XenForoThreadID
    let url: String
    let context: WebsiteReaderContext
    static func == (left: Self, right: Self) -> Bool {
        left.website == right.website && left.website.base_url == right.website.base_url &&
            left.thread == right.thread && left.url == right.url && left.context.fence == right.context.fence &&
            left.context.scope == right.context.scope && left.context.tab == right.context.tab
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(website); hasher.combine(thread); hasher.combine(url)
        hasher.combine(context.fence.sessionAuthorizationContextID); hasher.combine(context.scope.revision); hasher.combine(context.tab)
    }
}

enum CollectedPostRow: Identifiable {
    case native(CollectedNativePost), xenforo(CollectedSourcePost)
    var id: String { switch self { case .native(let post): "native:" + post.id; case .xenforo(let post): "xenforo:" + post.id } }
}

// Nearby is a disposable
// foreground presentation of the current human's existing Today window.
struct NearbyNewsScope: Equatable {
    let owner: MemberIdentity
    let origin: URL
    let generation: UInt64
    let session: UUID
    let privacyRevision: UInt64
    let blockedMembers: [MemberIdentity]

    @MainActor static func current(in state: AppState) -> Self? {
        guard state.selectedTab == .communities, state.isAuthenticated,
              !state.phoneVerificationRequired,
              !state.accountPresentationUnavailable, !state.accountAddressUnavailable,
              state.memberSafety?.deletionRequestedAt == nil,
              let owner = state.currentMemberIdentity, let connection = state.connection,
              connection.accountID == owner.accountID else { return nil }
        let fence = state.presentationPublicationFence()
        return .init(owner: owner, origin: connection.baseURL, generation: fence.generation,
                     session: fence.sessionAuthorizationContextID,
                     privacyRevision: state.personalPresentation.revision,
                     blockedMembers: state.memberSafety?.blockedMembers ?? [])
    }

    // Only a local boolean is saved. No device coordinate or new identifier
    // enters Account preferences, snapshots, requests or diagnostics.
    var preferenceKey: String {
        let bytes = Data([origin.absoluteString, owner.accountID, owner.memberID].joined(separator: "\n").utf8)
        return "basstok.nearby-news." + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

// Non-Codable and never an API DTO. Even a previously granted full-accuracy
// Messaging permission yields only an approximately 11 km grid here.
struct NearbyNewsPoint: Equatable {
    let latitude: Double
    let longitude: Double

    init?(fix: CLLocation, now: Date = .now) {
        let value = fix.coordinate
        let age = now.timeIntervalSince(fix.timestamp)
        guard CLLocationCoordinate2DIsValid(value), value.latitude.isFinite, value.longitude.isFinite,
              fix.horizontalAccuracy.isFinite, (0...50_000).contains(fix.horizontalAccuracy),
              (-5...120).contains(age) else { return nil }
        latitude = (value.latitude * 10).rounded() / 10
        longitude = (value.longitude * 10).rounded() / 10
    }

    func isNear(_ location: TopicLocation) -> Bool {
        guard location.isValid else { return false }
        let radians = Double.pi / 180
        let a = latitude * radians, b = location.latitude * radians
        let dLat = (location.latitude - latitude) * radians / 2
        let dLon = (location.longitude - longitude) * radians / 2
        let sinLat = sin(dLat), sinLon = sin(dLon)
        let haversine: Double = sinLat * sinLat + cos(a) * cos(b) * sinLon * sinLon
        let clamped = min(1.0, max(0.0, haversine))
        let kilometres = 2.0 * 6371.0 * asin(sqrt(clamped))
        return kilometres <= 75
    }
}

enum NearbyNewsRanking {
    static func promoted(_ rows: [CollectedPostRow], labels: [Label], scope: NearbyNewsScope,
                         point: NearbyNewsPoint) -> [CollectedPostRow] {
        // Topic IDs are tenant-local. A duplicate is ambiguous, not a second
        // source of authority. The ordinary Topic inventory is already loaded.
        var seen: Set<String> = [], locations: [String: TopicLocation] = [:]
        for label in labels {
            if !seen.insert(label.id).inserted { locations[label.id] = nil }
            else if let value = label.location, value.isValid { locations[label.id] = value }
        }
        guard !locations.isEmpty, rows.count > 6 else { return rows }
        // Never move the first six cards or any selected featured card.
        // Preserve other source slots and all relative order beyond the
        // at-most-two nearby promotions in the first bounded Today window.
        let candidates = rows.indices.prefix(20).dropFirst(6).filter { index in
            guard case let .native(post) = rows[index] else { return false }
            return post.source.readContext.isMembership &&
                post.source.connection.baseURL == scope.origin &&
                post.source.connection.accountID == scope.owner.accountID &&
                post.source.channel.accountID == scope.owner.accountID &&
                !post.content.systemLabels.contains(.featured)
        }
        let promoted = candidates.filter { index in
            guard case let .native(post) = rows[index] else { return false }
            return post.content.labels.contains { ref in locations[ref.id].map { point.isNear($0) } == true }
        }.prefix(2)
        guard !promoted.isEmpty else { return rows }
        let chosen = Set(promoted)
        let order = Array(promoted) + candidates.filter { !chosen.contains($0) }
        var result = rows
        for (destination, source) in zip(candidates, order) { result[destination] = rows[source] }
        return result
    }
}

@MainActor @Observable
final class NearbyNewsLocation: NSObject, @preconcurrency CLLocationManagerDelegate {
    enum Phase: Equatable { case idle, permission, locating, ready, unavailable }

    private var scope: NearbyNewsScope?
    private var manager: CLLocationManager?
    private var timeout: Task<Void, Never>?
    @ObservationIgnored private var currentScope: (@MainActor () -> NearbyNewsScope?)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let authorization: (CLLocationManager) -> CLAuthorizationStatus
    @ObservationIgnored private let requestAuthorization: (CLLocationManager) -> Void
    @ObservationIgnored private let requestFix: (CLLocationManager) -> Void
    private var coarsePoint: NearbyNewsPoint?
    private(set) var enabled = false
    private(set) var phase = Phase.idle

    init(defaults: UserDefaults? = nil,
         authorization: @escaping (CLLocationManager) -> CLAuthorizationStatus = { $0.authorizationStatus },
         requestAuthorization: @escaping (CLLocationManager) -> Void = { $0.requestWhenInUseAuthorization() },
         requestFix: @escaping (CLLocationManager) -> Void = { $0.requestLocation() }) {
        self.defaults = defaults ?? .standard
        self.authorization = authorization
        self.requestAuthorization = requestAuthorization
        self.requestFix = requestFix
        super.init()
    }

    private func permits(_ current: NearbyNewsScope?) -> Bool {
        guard let current, scope == current else { return false }
        return currentScope?() == current
    }

    func isEnabled(in current: NearbyNewsScope?) -> Bool { permits(current) && enabled }
    func isUnavailable(in current: NearbyNewsScope?) -> Bool { permits(current) && phase == .unavailable }
    func point(in current: NearbyNewsScope?) -> NearbyNewsPoint? {
        guard permits(current), enabled, phase == .ready, let manager,
              authorized(authorization(manager)) else { return nil }
        return coarsePoint
    }

    // A saved deliberate opt-in can acquire again while foreground and
    // already authorized. It never prompts on a later visit/relaunch.
    func focus(_ current: NearbyNewsScope?, stillCurrent: @escaping @MainActor () -> NearbyNewsScope?) {
        guard let current, stillCurrent() == current else { retire(); return }
        if scope == current {
            currentScope = stillCurrent
            if let manager { locationManagerDidChangeAuthorization(manager) }
            return
        }
        retire()
        scope = current; currentScope = stillCurrent
        enabled = defaults.bool(forKey: current.preferenceKey)
        if enabled { start(allowPrompt: false) }
    }

    func change(_ desired: Bool, in current: NearbyNewsScope?) {
        guard let current, permits(current) else { retire(); return }
        guard desired != enabled else { return }
        enabled = desired
        if desired {
            defaults.set(true, forKey: current.preferenceKey)
            start(allowPrompt: true)
        } else {
            defaults.removeObject(forKey: current.preferenceKey)
            stop(); phase = .idle
        }
    }

    func retire() {
        stop(); scope = nil; currentScope = nil; enabled = false; phase = .idle
    }

    private func stop() {
        timeout?.cancel(); timeout = nil
        manager?.delegate = nil
        manager?.stopUpdatingLocation()
        manager = nil; coarsePoint = nil
    }

    private func authorized(_ value: CLAuthorizationStatus) -> Bool {
        value == .authorizedWhenInUse || value == .authorizedAlways
    }

    private func fail(permissionClosed: Bool) {
        guard let scope, permits(scope) else { retire(); return }
        stop()
        if permissionClosed {
            defaults.removeObject(forKey: scope.preferenceKey)
            enabled = false
        }
        phase = .unavailable
    }

    private func start(allowPrompt: Bool) {
        guard enabled, permits(scope) else { retire(); return }
        stop()
        let manager = CLLocationManager()
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        self.manager = manager; phase = .permission
        manager.delegate = self
        if authorization(manager) == .notDetermined {
            if allowPrompt { requestAuthorization(manager) }
            else { fail(permissionClosed: true) }
        } else { locationManagerDidChangeAuthorization(manager) }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard self.manager === manager else { return }
        guard permits(scope), enabled else { retire(); return }
        switch authorization(manager) {
        case .authorizedWhenInUse, .authorizedAlways:
            guard phase == .permission else { return }
            phase = .locating
            // Bound a fix, not the time a person takes to answer Apple's prompt.
            timeout = Task { [weak self, weak manager] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, let manager, self.manager === manager,
                      phase == .locating else { return }
                fail(permissionClosed: false)
            }
            requestFix(manager)
        case .notDetermined:
            if phase != .permission { fail(permissionClosed: true) }
        case .denied, .restricted: fail(permissionClosed: true)
        @unknown default: fail(permissionClosed: true)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard self.manager === manager, phase == .locating else { return }
        guard permits(scope), enabled else { retire(); return }
        guard authorized(authorization(manager)) else { fail(permissionClosed: true); return }
        guard let approximate = locations.reversed().lazy.compactMap({ NearbyNewsPoint(fix: $0) }).first
        else { fail(permissionClosed: false); return }
        timeout?.cancel(); timeout = nil
        // Keep the foreground manager solely to observe permission revocation;
        // it is a one-shot request and receives no continuous updates.
        manager.stopUpdatingLocation()
        coarsePoint = approximate; phase = .ready
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard self.manager === manager, phase == .locating else { return }
        guard permits(scope), enabled else { retire(); return }
        fail(permissionClosed: !authorized(authorization(manager)))
    }
}


@MainActor @Observable
final class TodayPresentation {
    private struct Context {
        let scope: PersonalPresentation.Scope
        let fence: AppState.PresentationPublicationFence
        let owner: MemberIdentity
    }
    private var context: Context?
    private var generation = UUID()
    private var operation: Task<Void, Never>?
    private var nativeRows: [String: [CollectedNativePost]] = [:]
    private var nativeNext: [String: UInt64] = [:]
    private var sourceRows: [String: [CollectedSourcePost]] = [:]
    private var sourceNext: [String: String] = [:]
    private var officialSource: OfficialPostsSource?
    private(set) var officialFollowing: Bool?
    private(set) var changingOfficialFollow = false
    private var officialNativeSource: PostsNativeSource? {
        officialSource.map { .init(connection: $0.connection,
            channel: .init(accountID: $0.accountID, name: OfficialPostsSource.displayName), readContext: .officialPublic($0)) }
    }
    private var failures: Set<String> = []
    private static let officialFailure = "official"
    private let sourceSections: [SourcePostsSection] = [.channel, .watched]
    private func sourceKey(_ link: LinkedWebsite, _ section: SourcePostsSection) -> String {
        link.id + ":" + link.generation + ":" + section.rawValue
    }
    private(set) var loaded = false
    private var confirmedEmpty = false
    private(set) var busy = false
    private(set) var links: [LinkedWebsite] = []
    func failed(officialOnly: Bool) -> Bool {
        officialOnly ? failures.contains(Self.officialFailure) : failures.contains { $0 != Self.officialFailure }
    }
    func hasLoaded(officialOnly: Bool) -> Bool {
        if officialOnly { return officialNativeSource.map { nativeRows[$0.id] != nil } ?? false }
        return loaded
    }
    func confirmsEmpty(in state: AppState) -> Bool {
        current(state, generation) && confirmedEmpty && items(in: state).isEmpty
    }
    func hasMore(officialOnly: Bool) -> Bool {
        if officialOnly { return officialNativeSource.map { nativeNext[$0.id] != nil } ?? false }
        let officialID = officialNativeSource?.id
        return nativeNext.keys.contains { $0 != officialID || officialFollowing == true } || !sourceNext.isEmpty
    }
    private let window = 400

    private func current(_ state: AppState, _ attempt: UUID) -> Bool {
        guard let context else { return false }
        return generation == attempt && state.isAuthenticated && !state.phoneVerificationRequired &&
            !state.accountPresentationUnavailable && state.currentMemberIdentity == context.owner &&
            state.personalPresentationScope.revision == context.scope.revision &&
            state.personalPresentationScope.read.blockedMembers == context.scope.read.blockedMembers &&
            state.connection?.baseURL == context.fence.connection?.baseURL &&
            state.connection?.accountID == context.fence.connection?.accountID && state.canPublishPresentation(context.fence)
    }
    func reconcile(in state: AppState) {
        if context != nil && !current(state, generation) { clear() }
    }
    func items(in state: AppState, officialOnly: Bool = false) -> [CollectedPostRow] {
        guard current(state, generation) else { return [] }
        let officialID = officialNativeSource?.id
        let nativeKeys = nativeRows.keys.sorted().filter {
            if $0 == officialID { return officialOnly || officialFollowing == true }
            return !officialOnly
        }
        // Prefer the current channel's supplied preview when a watched or
        // participated Thread also appears in that channel's root stories.
        var groups = nativeKeys.map { nativeRows[$0, default: []].map(CollectedPostRow.native) }
        if LinkedWebsiteAvailability.enabled, !officialOnly {
            let sourceKeys = links.sorted { $0.id < $1.id }.flatMap { link in
                sourceSections.map { sourceKey(link, $0) }
            } + ["participation"]
            groups += sourceKeys.map { key in
                sourceRows[key, default: []].map { CollectedPostRow.xenforo(retainingExcerpt(on: $0)) }
            }
        }
        // Source activity dates are unknown. A bounded round-robin gives each
        // current source room without fabricating a global chronology.
        var result: [CollectedPostRow] = [], seen: Set<String> = []
        for index in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where index < group.count {
                let row = group[index]
                if seen.insert(row.id).inserted { result.append(row) }
                if result.count == window { return result }
            }
        }
        return result
    }
    func suspend() { generation = UUID(); operation?.cancel(); operation = nil; busy = false; changingOfficialFollow = false }
    func clear() {
        suspend(); context = nil; nativeRows = [:]; sourceRows = [:]; nativeNext = [:]; sourceNext = [:]
        failures = []; links = []; loaded = false
        confirmedEmpty = false
        officialSource = nil; officialFollowing = nil; changingOfficialFollow = false
    }
    func reconcileReaderExcerpts(_ readers: [String: WebsiteReaderOwner], in state: AppState) {
        guard current(state, generation) else { return }
        for key in sourceRows.keys {
            guard var posts = sourceRows[key] else { continue }
            for index in posts.indices {
                let post = posts[index]
                guard let reader = readers[post.website.id], !reader.retired,
                      reader.context?.permitsRetention(in: state) == true,
                      reader.link == post.website, reader.link.base_url == post.website.base_url,
                      reader.link.source_name == post.website.source_name else { continue }
                if let reference = reader.originalPostPreview(for: post.reference) {
                    posts[index].reference = reference
                    posts[index].hasReadOriginal = true
                } else if !post.hasReadOriginal, let reference = reader.listedPostPreview(for: post.reference) {
                    posts[index].reference = reference
                }
            }
            sourceRows[key] = posts
        }
    }

    // Reuse only the same collected Thread under the exact current source.
    // Refreshing its index is not a reason to forget its original excerpt.
    private func retainingExcerpt(on incoming: CollectedSourcePost) -> CollectedSourcePost {
        let matching = sourceRows.values.lazy.flatMap({ $0 }).filter {
            $0.id == incoming.id && $0.website.base_url == incoming.website.base_url &&
                $0.website.source_name == incoming.website.source_name
        }
        guard let retained = matching.first(where: \.hasReadOriginal) ?? matching.first(where: {
                  $0.reference.presentation?.preview != nil
              }), retained.hasReadOriginal || incoming.reference.presentation?.preview == nil else { return incoming }
        var value = incoming
        value.hasReadOriginal = retained.hasReadOriginal
        if case .thread(var details)? = value.reference.presentation {
            details.preview = retained.reference.presentation?.preview
            value.reference.presentation = .thread(details)
        } else { value.reference.presentation = retained.reference.presentation }
        return value
    }

    private func loadExcerpts(state: AppState, expected: Context, attempt: UUID, key: String,
                              link: LinkedWebsite, section: SourcePostsSection, cursor: String?,
                              posts: [CollectedSourcePost]) async {
        var attempted: Set<String> = []
        while current(state, attempt), !Task.isCancelled {
            let missing = posts.compactMap { original -> CollectedSourcePost? in
                guard !attempted.contains(original.id),
                      let post = sourceRows[key]?.first(where: { $0.id == original.id }),
                      !post.hasReadOriginal, post.reference.presentation?.preview == nil, post.reference.excerpt == nil,
                      case .thread(let details)? = post.reference.presentation, details.has_preview == true else { return nil }
                return post
            }.prefix(12)
            guard !missing.isEmpty else { return }
            let targets = missing.compactMap { post -> WebsiteThreadPreviewTarget? in
                guard case .thread(let thread)? = post.reference.resource else { return nil }
                return .thread(post.reference.url, thread)
            }
            attempted.formUnion(missing.map(\.id))
            do {
                let page = try await state.withCurrentMemberSession(admittedUnder: expected.fence) {
                    try await $0.collectedSourcePosts(section: section, link: link, cursor: cursor, previewThreads: targets)
                }
                guard current(state, attempt), !Task.isCancelled, page.owner == expected.owner else { return }
                // Only enrich the exact displayed references; this optional read
                // cannot append or reorder the ordinary discovery page.
                for post in page.items where missing.contains(where: {
                    $0.id == post.id && $0.reference.url == post.reference.url
                }) {
                    if let index = sourceRows[key]?.firstIndex(where: { $0.id == post.id }) {
                        let enriched = retainingExcerpt(on: post)
                        sourceRows[key]?[index] = enriched
                    }
                }
            } catch {
                guard current(state, attempt), !Task.isCancelled else { return }
                if lostAccess(error) {
                    for group in sourceRows.keys {
                        sourceRows[group]?.removeAll { $0.website.id == link.id && $0.website.generation == link.generation }
                    }
                }
                return
            }
        }
    }

    private func trimWindow() {
        let share = max(1, window / max(1, nativeRows.count + sourceRows.count))
        for key in nativeRows.keys { nativeRows[key] = Array(nativeRows[key, default: []].suffix(share)) }
        for key in sourceRows.keys { sourceRows[key] = Array(sourceRows[key, default: []].suffix(share)) }
    }
    private func sources(in state: AppState) -> [AccountConnection] {
        guard let connection = state.connection else { return [] }
        var sources = [connection]
        for saved in state.accountLinks(for: .community) {
            guard let url = URL(string: saved.origin),
                  !sources.contains(where: { $0.baseURL == url && $0.accountID == saved.accountID }) else { continue }
            sources.append(.init(baseURL: url, accountID: saved.accountID, account: nil))
        }
        return sources
    }
    private func lostAccess(_ error: Error) -> Bool {
        guard let error = error as? BasstokAPIError else { return false }
        return error.isSessionExpired || error.status == 403 || error.status == 404
    }
    private func removeOfficialRows() {
        if let source = officialNativeSource { nativeRows[source.id] = nil; nativeNext[source.id] = nil }
    }

    private func loadOfficial(state: AppState, expected: Context, attempt: UUID, more: Bool,
                              officialOnly: Bool = false) async {
        do {
            if !officialOnly {
                let preference = try await state.withCurrentMemberSession(admittedUnder: expected.fence) {
                    try await $0.officialPostsFollow()
                }
                guard current(state, attempt), !Task.isCancelled else { return }
                guard preference.owner == expected.owner else {
                    removeOfficialRows(); officialFollowing = nil
                    throw BasstokTransportError.invalidResponse
                }
                officialFollowing = preference.following
                // Unfollow excludes this source from Posts, not from deliberate
                // public browsing. Its one bounded window stays with this owner.
                guard preference.following else { return }
            }
            if more, let source = officialNativeSource, nativeNext[source.id] == nil { return }
            let captured = try await BasstokAPI.officialPostsSession()
            let discovered = try await captured.officialPostsSource()
            guard current(state, attempt), !Task.isCancelled else { return }
            if officialSource != discovered { removeOfficialRows(); officialSource = discovered }
            guard let source = officialNativeSource else { return }
            let offset = more ? nativeNext[source.id] ?? 0 : 0
            let page = try await captured.contents(offset: offset, limit: 20, featuredOnly: true)
            guard current(state, attempt), !Task.isCancelled else { return }
            guard page.items.count <= 20, page.nextOffset == nil || page.nextOffset! > offset,
                  Set(page.items.map(\.id)).count == page.items.count,
                  page.items.allSatisfy({ $0.systemLabels.contains(.featured) &&
                      !$0.systemLabels.contains(where: { [.membersOnly, .supportersOnly, .teamOnly, .hidden, .needsReview].contains($0) }) })
            else { throw BasstokTransportError.invalidResponse }
            var rows = more ? nativeRows[source.id, default: []] : []
            for content in page.items {
                let post = CollectedNativePost(source: source, content: content)
                rows.removeAll { $0.id == post.id }; rows.append(post)
            }
            nativeRows[source.id] = Array(rows.suffix(window)); nativeNext[source.id] = page.nextOffset
            trimWindow(); failures.remove(Self.officialFailure)
        } catch {
            guard current(state, attempt), !Task.isCancelled else { return }
            failures.insert(Self.officialFailure)
            // Optional company publishing never gates this person's own Posts.
            // Keep the last authorized presentation through a transient failure.
            if error is OfficialPostsSourceChanged || lostAccess(error) || (error as? BasstokAPIError)?.isAccountAddressUnavailable == true {
                removeOfficialRows()
            }
        }
    }

    func setOfficialFollowing(_ following: Bool, state: AppState) async {
        reconcile(in: state)
        guard let expected = context, current(state, generation), !changingOfficialFollow else { return }
        suspend()
        let attempt = generation
        changingOfficialFollow = true
        defer { if generation == attempt { changingOfficialFollow = false } }
        do {
            let value = try await state.withCurrentMemberSession(admittedUnder: expected.fence) {
                try await $0.setOfficialPostsFollow(following)
            }
            guard current(state, attempt), !Task.isCancelled else { return }
            guard value.owner == expected.owner, value.following == following else { throw BasstokTransportError.invalidResponse }
            officialFollowing = value.following
            if following { await loadOfficial(state: state, expected: expected, attempt: attempt, more: false) }
        } catch {
            guard current(state, attempt), !Task.isCancelled else { return }
            state.notice = AppNotice(style: .error, title: "Couldn’t update Basstok follow status",
                message: "Try again when you’re connected.", retryable: true)
        }
    }

    func load(state: AppState, more: Bool = false, officialOnly: Bool = false,
              readers: [String: WebsiteReaderOwner] = [:]) async {
        guard state.isAuthenticated, !state.phoneVerificationRequired, !state.accountPresentationUnavailable,
              let owner = state.currentMemberIdentity else { clear(); return }
        let expected = Context(scope: state.personalPresentationScope, fence: state.presentationPublicationFence(), owner: owner)
        if !current(state, generation) { clear(); context = expected }
        guard !changingOfficialFollow, !Task.isCancelled else { return }
        // Deliberate source navigation takes over an unfinished aggregate read.
        if officialOnly && busy { suspend() }
        guard !busy else { return }
        let attempt = generation
        let sources = officialOnly ? [] : sources(in: state)
        if !officialOnly {
            let keys = Set(sources.map { PostsNativeSource.id(connection: $0) } + [officialNativeSource?.id].compactMap { $0 })
            nativeRows = nativeRows.filter { keys.contains($0.key) }; nativeNext = nativeNext.filter { keys.contains($0.key) }
        }
        busy = true
        let task = Task { @MainActor in
            var receivedPosts = false
            defer {
                if generation == attempt {
                    // An empty early source is not an empty combined feed.
                    // Publish first-load success only after this read finishes.
                    if receivedPosts && !Task.isCancelled {
                        loaded = true
                        if !officialOnly, failures.isEmpty {
                            confirmedEmpty = !hasMore(officialOnly: false) && items(in: state).isEmpty
                        }
                    }
                    busy = false; operation = nil
                }
            }
            if officialOnly {
                await loadOfficial(state: state, expected: expected, attempt: attempt, more: more, officialOnly: true)
                return
            }
            async let officialRead: Void = loadOfficial(state: state, expected: expected, attempt: attempt, more: more)
            for connection in sources {
                let key = PostsNativeSource.id(connection: connection)
                guard current(state, attempt), !Task.isCancelled else { return }
                if more && nativeNext[key] == nil { continue }
                do {
                    let offset = more ? nativeNext[key] ?? 0 : 0
                    let page = try await state.withPostsSession(connection: connection, admittedUnder: expected.fence) {
                        try await $0.today(offset: offset)
                    }
                    guard current(state, attempt), !Task.isCancelled else { return }
                    if connection.accountID == owner.accountID { guard page.owner == owner else { throw BasstokTransportError.invalidResponse } }
                    let source = PostsNativeSource(connection: connection, channel: page.channel)
                    let incoming = page.items.map { CollectedNativePost(source: source, content: $0) }
                    var rows = more ? nativeRows[key, default: []].map { CollectedNativePost(source: source, content: $0.content) } : []
                    for post in incoming { rows.removeAll { $0.id == post.id }; rows.append(post) }
                    nativeRows[key] = Array(rows.suffix(window)); trimWindow()
                    nativeNext[key] = page.nextOffset
                    failures.remove(key); receivedPosts = true
                } catch is CancellationError {
                    if !current(state, attempt) || Task.isCancelled { return }
                    // The outer owner is still current: this exact saved
                    // membership lost its credential/link while being read.
                    // Tab/task cancellation above keeps valid presentation.
                    nativeRows[key] = nil; nativeNext[key] = nil
                    failures.insert(key)
                }
                catch {
                    guard current(state, attempt), !Task.isCancelled else { return }
                    failures.insert(key)
                    if lostAccess(error) { nativeRows[key] = nil; nativeNext[key] = nil }
                }
            }
            await officialRead
            guard LinkedWebsiteAvailability.enabled, current(state, attempt), !Task.isCancelled else { return }
            do {
                let currentLinks = try await state.withCurrentMemberSession(admittedUnder: expected.fence) { try await $0.linkedWebsites() }
                guard current(state, attempt), !Task.isCancelled else { return }
                links = currentLinks.filter(\.hasSavedWebsiteSession)
                let valid = Set(links.flatMap { link in sourceSections.map { sourceKey(link, $0) } })
                let identities = Set(links.map { $0.id + ":" + $0.generation })
                for key in sourceRows.keys {
                    sourceRows[key]?.removeAll { !identities.contains($0.website.id + ":" + $0.website.generation) }
                }
                sourceNext = sourceNext.filter { $0.key == "participation" || valid.contains($0.key) }
                failures.remove("websites")
            } catch {
                guard current(state, attempt), !Task.isCancelled else { return }
                failures.insert("websites")
                if lostAccess(error) { links = []; sourceRows = [:]; sourceNext = [:] }
                return
            }
            let reads: [(String, LinkedWebsite?, SourcePostsSection)] = links.flatMap { link in
                sourceSections.map { (sourceKey(link, $0), link as LinkedWebsite?, $0) }
            } + [("participation", nil, .participation)]
            for (key, link, section) in reads {
                guard current(state, attempt), !Task.isCancelled else { return }
                if more && sourceNext[key] == nil { continue }
                do {
                    let cursor = more ? sourceNext[key] : nil
                    let page = try await state.withCurrentMemberSession(admittedUnder: expected.fence) {
                        try await $0.collectedSourcePosts(section: section, link: link, cursor: cursor)
                    }
                    guard current(state, attempt), !Task.isCancelled else { return }
                    guard page.owner == owner else { throw BasstokTransportError.invalidResponse }
                    var rows = more ? sourceRows[key, default: []] : []
                    for post in page.items { rows.removeAll { $0.id == post.id }; rows.append(retainingExcerpt(on: post)) }
                    sourceRows[key] = Array(rows.suffix(window)); trimWindow(); sourceNext[key] = page.nextCursor
                    failures.remove(key); receivedPosts = true
                    reconcileReaderExcerpts(readers, in: state)
                    if let link, section != .participation {
                        await loadExcerpts(state: state, expected: expected, attempt: attempt, key: key,
                            link: link, section: section, cursor: cursor, posts: page.items)
                    }
                } catch {
                    guard current(state, attempt), !Task.isCancelled else { return }
                    failures.insert(key)
                    if lostAccess(error) {
                        sourceRows[key] = nil; sourceNext[key] = nil
                        if let link {
                            for group in sourceRows.keys {
                                sourceRows[group]?.removeAll { $0.website.id == link.id && $0.website.generation == link.generation }
                            }
                        }
                    }
                }
            }
        }
        operation = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }
}

struct CollectedPostsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let model: TodayPresentation
    var websiteReaders: [String: WebsiteReaderOwner] = [:]
    let openNative: (CollectedNativePost) -> Void
    let openWebsite: (CollectedWebsitePostRoute) -> Void
    var officialOnly = false
    @State private var feedPlayback = PostFeedPlayback()
    @State private var nearby = NearbyNewsLocation()
    @State private var visible = false
    private var nearbyScope: NearbyNewsScope? {
        guard !officialOnly, visible, scenePhase != .background else { return nil }
        return NearbyNewsScope.current(in: state)
    }

    private var presentedRows: [CollectedPostRow] {
        let rows = model.items(in: state, officialOnly: officialOnly)
        guard let scope = nearbyScope, let point = nearby.point(in: scope) else { return rows }
        return NearbyNewsRanking.promoted(rows, labels: state.labels, scope: scope, point: point)
    }

    private var nearbyOptions: some View {
        Menu {
            Section {
                Toggle(localized("Nearby news"), isOn: Binding(
                    get: { nearby.isEnabled(in: nearbyScope) },
                    set: { nearby.change($0, in: nearbyScope) }
                ))
                if nearby.isUnavailable(in: nearbyScope) {
                    Text(localized("Your current location is unavailable. Try again."))
                }
            } header: {
                Text(localized("Uses approximate location on this device only."))
            }
        } label: {
            MoreActionsLabel(title: localized("More options"))
        }
        .accessibilityIdentifier("nearby-news-options")
    }

    var body: some View {
        let rows = presentedRows
        let failed = model.failed(officialOnly: officialOnly)
        let loaded = model.hasLoaded(officialOnly: officialOnly)
        let sectionSpacing: ListSectionSpacing = officialOnly ? .default : .custom(10)
        let feedTint: Color? = officialOnly ? nil : .primary
        List {
            if !officialOnly, !rows.isEmpty {
                Section {
                    Text("Top Stories").font(.title.bold()).foregroundStyle(Color(uiColor: .systemPink))
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .listRowBackground(Color.clear)
                }
                .listRowInsets(EdgeInsets(top: 16, leading: 0, bottom: 0, trailing: 0))
                .listRowSeparator(.hidden)
            }
            if officialOnly {
                ForEach(rows) { row in
                    storyRow(row, style: row.id == rows.first?.id ? .channelLead : .channelSecondary)
                }
            } else if !dynamicTypeSize.isAccessibilitySize, let range = NewsStoryHighlights.range(in: rows, compatible: { row in
                guard case .native(let post) = row, post.source.readContext.isMembership else { return false }
                // Source threads and public inline disclosures keep their
                // existing vertical reader and exact independent actions.
                return NewsStoryHighlights.isCompatible(post.content)
            }) {
                todayRows(rows[..<range.lowerBound])
                Section {
                    NewsStoryShelf(rows: rows[range]) { row in
                        storyRow(row, style: .todayCard, compactLeadPhoto: true)
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                } header: {
                    Text(localized("Highlights"))
                }
                todayRows(rows[range.upperBound...])
            } else {
                todayRows(rows[...])
            }
            if rows.isEmpty {
                if failed {
                    ContentUnavailableView("Couldn’t load posts", systemImage: "wifi.exclamationmark")
                } else if loaded && !model.hasMore(officialOnly: officialOnly) {
                    ContentUnavailableView("No posts yet", systemImage: "text.bubble")
                        .listRowSeparator(.hidden)
                }
            }
            if failed && !rows.isEmpty { Text("Some posts couldn’t update.").font(.footnote).foregroundStyle(.secondary) }
            if model.hasMore(officialOnly: officialOnly) { Button("Load More") { Task { await model.load(state: state, more: true, officialOnly: officialOnly, readers: websiteReaders) } } }
            if failed { Button("Try Again") { Task { await model.load(state: state, officialOnly: officialOnly, readers: websiteReaders) } } }
        }
        .modifier(PostFeedPlaybackScope(playback: feedPlayback))
        .modifier(CollectedPostsListStyle(officialOnly: officialOnly))
        .listSectionSpacing(sectionSpacing)
        .tint(feedTint)
        .navigationTitle(officialOnly ? OfficialPostsSource.displayName : localized("Today"))
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            if !officialOnly {
                NewsPageTitle(subtitle: Date.now.formatted(.dateTime.day().month(.wide)))
                if nearbyScope != nil {
                    ToolbarItem(placement: .topBarTrailing) { nearbyOptions }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                CommunityParticipationAction(state: state, accountPosts: !state.isCommunityContext)
            }
        }
        .accessibilityIdentifier("collected-posts")
        .refreshable {
            model.reconcileReaderExcerpts(websiteReaders, in: state)
            await model.load(state: state, officialOnly: officialOnly, readers: websiteReaders)
        }
        .task {
            model.reconcileReaderExcerpts(websiteReaders, in: state)
            await model.load(state: state, officialOnly: officialOnly, readers: websiteReaders)
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            nearby.retire()
            model.suspend()
        }
        .onChange(of: nearbyScope, initial: true) { _, scope in
            nearby.focus(scope, stillCurrent: { [weak state] in
                guard let state, UIApplication.shared.applicationState != .background else { return nil }
                return NearbyNewsScope.current(in: state)
            })
        }
        .onChange(of: state.presentationPublicationFence()) { model.reconcile(in: state) }
        .onChange(of: state.personalPresentationScope) { model.reconcile(in: state) }
        .onChange(of: state.accountPresentationUnavailable) { if state.accountPresentationUnavailable { model.clear() } }
    }

    private func todayRows(_ rows: ArraySlice<CollectedPostRow>) -> some View {
        ForEach(rows) { row in
            Section {
                storyRow(row, style: .todayCard)
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
        }
    }

    @ViewBuilder private func storyRow(_ row: CollectedPostRow, style: ContentRow.Style, compactLeadPhoto: Bool = false) -> some View {
        switch row {
        case .native(let post):
            ContentRow(content: post.content, source: post.source, usesTodayPresentation: true, style: style, compactLeadPhoto: compactLeadPhoto,
                identifier: "collected-native-" + post.content.id) { openNative(post) }
        case .xenforo(let post):
            Button {
                guard case .thread(let thread)? = post.reference.resource else { return }
                openWebsite(.init(website: post.website, thread: thread, url: post.reference.url, context: .init(state: state)))
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        AvatarView(name: post.website.name, identity: "website:" + post.website.id,
                            size: 24, shape: .roundedSquare, fallback: .forum)
                        Text(verbatim: post.website.name).font(.caption).fontWeight(.semibold)
                    }
                    WebsiteThreadHeading(title: post.reference.label,
                        excerpt: post.reference.presentation?.preview ?? post.reference.excerpt)
                    if let author = post.reference.presentation?.author {
                        Text(verbatim: author).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .padding(14)
            }.buttonStyle(.plain).accessibilityIdentifier("collected-xenforo-" + post.id)
        }
    }
}

private struct CollectedPostsListStyle: ViewModifier {
    let officialOnly: Bool

    func body(content: Content) -> some View {
        if officialOnly {
            content.listStyle(.plain).background(Color(uiColor: .systemBackground))
        } else {
            content.listStyle(.insetGrouped)
        }
    }
}
