import SwiftUI


// One foreground Manager presentation. Never persist these private statistics,
// reuse another Account's snapshot, or publish a response after access closes.
struct ChannelStatisticsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    let scope: AppState.ChannelStatisticsScope
    @State private var snapshot: ChannelStatistics?
    @State private var todayOnly = false
    @State private var failed = false
    @State private var denied = false
    @State private var revision = 0
    @State private var readID: UUID?

    private var permitted: Bool { state.permitsChannelStatistics(scope) }
    private var active: Bool { permitted && !denied && scenePhase == .active }

    var body: some View {
        List {
            if denied || !permitted {
                Text(localized("You no longer have access to this."))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("statistics-denied")
            } else if let snapshot {
                ChannelStatisticsRows(snapshot: snapshot, todayOnly: $todayOnly,
                    refreshFailed: failed, retry: retry)
            } else if failed {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Couldn’t load this page"), systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(localized("Try again"), action: retry)
                        .accessibilityIdentifier("statistics-retry")
                }
            } else {
                ProgressView().accessibilityLabel(localized("Loading"))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(localized("Statistics"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("channel-statistics")
        .task(id: active ? revision : nil) {
            if active { await reload() }
            else if !permitted { closeAccess() }
            else { readID = nil }
        }
        .refreshable { await reload() }
        .onChange(of: permitted) { _, allowed in if !allowed { closeAccess() } }
        .onDisappear {
            readID = nil
            snapshot = nil
            failed = false
        }
    }

    private func retry() { if active { revision &+= 1 } }

    private func closeAccess() {
        snapshot = nil
        readID = nil
        failed = false
        denied = true
    }

    private func reload() async {
        guard permitted else { closeAccess(); return }
        guard active, readID == nil else { return }
        let id = UUID()
        readID = id
        failed = false
        defer { if readID == id { readID = nil } }
        do {
            let value = try await state.channelStatistics(scope: scope)
            guard !Task.isCancelled, readID == id, permitted, !denied else { return }
            snapshot = value // An acknowledged empty result also replaces previous content.
        } catch is CancellationError {
            if !permitted { closeAccess() }
        } catch {
            guard !Task.isCancelled, readID == id else { return }
            if !permitted || (error as? BasstokAPIError).map({ [401, 403, 404, 421].contains($0.status) }) == true {
                closeAccess()
            } else {
                failed = true // Keep the same owner's last successful presentation.
            }
        }
    }
}

private struct ChannelStatisticsRows: View {
    let snapshot: ChannelStatistics
    @Binding var todayOnly: Bool
    let refreshFailed: Bool
    let retry: () -> Void

    private var today: ChannelStatistics.Day? { snapshot.today() }
    private var period: ChannelStatistics.Counts? {
        if todayOnly { return today?.counts }
        return snapshot.days.isEmpty ? nil : snapshot.totals
    }

    var body: some View {
        Section {
            Picker(localized("Statistics"), selection: $todayOnly) {
                Text(localized("Today")).tag(true)
                Text(localized("Recent days (UTC)")).tag(false)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("statistics-period")
            .listRowBackground(Color.clear)
        }
        if !snapshot.historyLoaded {
            Section {
                note("Saved statistics are not available yet. Only recorded live traffic is shown.")
                    .accessibilityIdentifier("statistics-partial")
            }
        }
        if let period {
            overview(period)
            if refreshFailed { refreshError }
            Section {
                clientDisclosure(period)
                resourceDisclosure(period)
                if !todayOnly { recentDays }
            }
            Section {
                DisclosureGroup(localized("Most requested public paths")) {
                    pathRows(period.paths, empty: "No public page views recorded yet.")
                    note("Approximate views by public page path, without query parameters.")
                }
                if let visits = period.details?.visits {
                    DisclosureGroup(localized("Top entry pages")) {
                        pathRows(visits.entryPaths, empty: "No measured entry paths yet.")
                        note("Approximate first measured pages of visits, without query parameters.")
                    }
                    DisclosureGroup(localized("Entry sources")) {
                        breakdown(referralLabels, visits.entryReferrals)
                    }
                }
                DisclosureGroup(localized("Browser referrals")) {
                    breakdown(["Likely browser views", "Known automated views", "Other or unknown views"], period.browsers)
                    breakdown(referralLabels, period.referrals)
                }
                DisclosureGroup(localized("Browser devices")) {
                    breakdown(["Desktop", "Phone", "Tablet", "Unknown"], period.devices)
                }
            } footer: {
                Text(localized("Browser and bot classification is best effort. Traffic counts include yielded response body bytes after compression, not network headers. Statistics may be incomplete and are not for billing or auditing."))
            }
        } else {
            Section {
                Text(localized(snapshot.historyLoaded ? "No traffic statistics recorded yet." : "Not available"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("statistics-empty")
            }
            if refreshFailed { refreshError }
        }
    }

    private func overview(_ counts: ChannelStatistics.Counts) -> some View {
        Section {
            // The original Settings activity screen leads with its main metric.
            // Basstok has daily observations, not hourly samples or device totals.
            VStack(alignment: .leading, spacing: 4) {
                Text(localized("Public page views")).foregroundStyle(.secondary)
                Text(number(counts.pageviews) ?? localized("Not available"))
                    .font(.largeTitle.weight(.semibold)).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("statistics-pageviews")
            if todayOnly {
                metric("Estimated unique visitors today", number(today?.estimatedVisitors), id: "statistics-today-visitors")
            }
            metric("Estimated visits", number(counts.details?.visits.estimatedVisits), id: "statistics-visits")
            metric("Requests", number(counts.requests), id: "statistics-requests")
            notFoundMetrics(counts, identifiers: true)
        } header: {
            Text(localized("Overview"))
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                if !todayOnly {
                    Text(localized("Last 7 days (UTC). Page views cover public Home, Topic and Story pages read without signing in. Requests include other traffic to this Channel."))
                }
                if let details = counts.details {
                    Text(localized("404 shares use classified requests, not older unclassified totals."))
                    if details.classifiedRequests != counts.requests || details.visits.measuredPageviews != counts.browsers[0] {
                        Text(localized("Older saved totals may not include detailed traffic or visit estimates."))
                    }
                }
                if todayOnly { visitorNote }
            }
        }
    }

    private var refreshError: some View {
        Section {
            note("Couldn’t refresh this page. Try again.").accessibilityIdentifier("statistics-refresh-error")
            Button(localized("Try again"), action: retry).accessibilityIdentifier("statistics-retry")
        }
    }

    @ViewBuilder private func notFoundMetrics(_ counts: ChannelStatistics.Counts, identifiers: Bool = false) -> some View {
        let details = counts.details
        let share = details.flatMap(\.notFoundShare)
        metric("404 responses", details.flatMap { $0.classifiedRequests > 0 ? number($0.notFound) : nil },
               id: identifiers ? "statistics-404" : nil)
        metric("404 share", share.map { $0.formatted(.percent.precision(.fractionLength(0...1)).locale(AppLocalization.locale)) },
               id: identifiers ? "statistics-404-share" : nil)
        metric("Classified requests", coverage(details?.classifiedRequests, total: counts.requests),
               id: identifiers ? "statistics-classified" : nil)
    }

    private var recentDays: some View {
        DisclosureGroup(localized("Recent days (UTC)")) {
            ForEach(snapshot.days) { day in
                DisclosureGroup(dateLabel(day.date)) {
                    metric("Public page views", number(day.counts.pageviews))
                    metric("Estimated unique visitors", number(day.estimatedVisitors))
                    metric("Estimated visits", number(day.counts.details?.visits.estimatedVisits))
                    metric("Requests", number(day.counts.requests))
                    notFoundMetrics(day.counts)
                }
            }
            visitorNote
        }
        .accessibilityIdentifier("statistics-recent-days")
    }

    private func clientDisclosure(_ counts: ChannelStatistics.Counts) -> some View {
        DisclosureGroup(localized("Requests by client")) {
            if let details = counts.details, let clients = details.clients {
                metric("Classified requests", coverage(details.clientRequests, total: counts.requests),
                       id: "statistics-client-coverage")
                clientRow("Apple", clients[0], id: "statistics-client-apple")
                clientRow("Android", clients[1], id: "statistics-client-android")
                clientRow(localized("Other"), clients[2], id: "statistics-client-other")
                note("Client classification is approximate and older traffic may not be classified.")
            } else {
                Text(localized("Not available")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("statistics-clients-unavailable")
            }
        }
    }

    private func clientRow(_ name: String, _ counts: ChannelStatistics.Resource, id: String) -> some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: 4) {
                Text(localized("Requests") + ": " + (number(counts.requests) ?? localized("Not available")))
                Text(localized("Outgoing MiB") + ": " + (mib(counts.bodyBytes) ?? localized("Not available")))
                    .font(.footnote)
            }
            .monospacedDigit()
        } label: {
            Text(verbatim: name)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    private func resourceDisclosure(_ counts: ChannelStatistics.Counts) -> some View {
        DisclosureGroup(localized("Resource traffic")) {
            metric("Responses", number(counts.responses))
            metric("Client errors (4xx)", number(counts.clientErrors))
            metric("Server errors (5xx)", number(counts.serverErrors))
            metric("Incomplete requests", number(counts.incomplete))
            metric("Outgoing MiB", mib(counts.bodyBytes))
            if let details = counts.details {
                metric("AI crawler requests blocked", number(details.aiBlocked))
                metric("Measured browser page views", coverage(details.visits.measuredPageviews, total: counts.browsers[0]))
                metric("Visits with 2+ page views", number(details.visits.engagedVisits))
                metric("Page views per estimated visit", details.visits.estimatedVisits > 0 ?
                    decimal(Double(details.visits.measuredPageviews) / Double(details.visits.estimatedVisits)) : nil)
                DisclosureGroup(localized("Why requests returned 404")) {
                    breakdown(["Unresolved public route", "Matched target unavailable", "Asset unavailable",
                               "Static file missing", "API or event target unavailable", "Other 404"], details.notFoundCauses)
                }
                ForEach(resourceLabels.indices, id: \.self) { index in
                    let resource = details.resources[index]
                    if resource.requests > 0 {
                        DisclosureGroup(localized(resourceLabels[index])) {
                            resourceRows(resource)
                        }
                    }
                }
                note("Visits are estimates from a temporary browser signal. Thirty minutes without a measured page starts a new visit. Eviction or restart can split visits. Two observed page views indicate engagement, not time spent.")
            } else {
                note("Detailed statistics will appear as new traffic is recorded.")
            }
        }
        .accessibilityIdentifier("statistics-resources")
    }

    @ViewBuilder private func resourceRows(_ resource: ChannelStatistics.Resource) -> some View {
        metric("Requests", number(resource.requests))
        metric("Responses", number(resource.responses))
        metric("Successful (2xx)", number(resource.successful))
        metric("Redirects (3xx)", number(resource.redirects))
        metric("Client errors (4xx)", number(resource.clientErrors))
        metric("404 responses", number(resource.notFound))
        metric("Server errors (5xx)", number(resource.serverErrors))
        metric("Other status", number(resource.otherStatus))
        metric("Incomplete requests", number(resource.incomplete))
        metric("AI blocks", number(resource.aiBlocked))
        metric("Outgoing MiB", mib(resource.bodyBytes))
    }

    private let referralLabels = ["No referrer", "Same site", "Search engine", "Social media", "Other website"]
    private let resourceLabels = ["Home", "Topics", "Stories and replies", "Assets", "Static files", "API",
                                  "Event streams", "Authentication", "System", "Other web"]

    private var visitorNote: some View {
        note("Daily visitors are approximate, based on likely browsers without cookies. People sharing a device or connection may count together. The same visitor may count again after a restart. Daily estimates cannot be combined into a unique weekly total.")
    }

    private func breakdown(_ labels: [String], _ values: [UInt64]) -> some View {
        ForEach(labels.indices, id: \.self) { index in
            metric(labels[index], number(values[index]))
        }
    }

    @ViewBuilder private func pathRows(_ paths: [ChannelStatistics.Path], empty: String) -> some View {
        if paths.isEmpty { note(snapshot.historyLoaded ? empty : "Not available") }
        ForEach(paths, id: \.path) { path in
            LabeledContent {
                Text(number(path.views) ?? localized("Not available")).monospacedDigit()
            } label: {
                Text(verbatim: path.path).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func metric(_ label: String, _ value: String?, id: String? = nil) -> some View {
        let row = LabeledContent {
            Text(value ?? localized("Not available")).monospacedDigit()
        } label: {
            Text(localized(label))
        }
        .accessibilityElement(children: .combine)
        if let id { row.accessibilityIdentifier(id) } else { row }
    }

    private func note(_ key: String) -> some View {
        Text(localized(key)).font(.footnote).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func rawNumber(_ value: UInt64) -> String { value.formatted(.number.locale(AppLocalization.locale)) }
    private func number(_ value: UInt64?) -> String? {
        guard let value, snapshot.historyLoaded || value > 0 else { return nil }
        return rawNumber(value)
    }
    private func coverage(_ classified: UInt64?, total: UInt64) -> String? {
        guard let classified, snapshot.historyLoaded || total > 0 else { return nil }
        return rawNumber(classified) + " / " + rawNumber(total)
    }
    private func decimal(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(AppLocalization.locale))
    }
    private func mib(_ value: UInt64?) -> String? {
        guard let value, snapshot.historyLoaded || value > 0 else { return nil }
        return decimal(Double(value) / 1_048_576)
    }
    private func dateLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppLocalization.locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }
}
