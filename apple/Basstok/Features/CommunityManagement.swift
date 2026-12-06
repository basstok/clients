import SwiftUI

struct DomainAvailabilityResult: View {
    let availability: DomainAvailability

    var body: some View {
        Group {
            Text(localized(availability.available ? "Available to register" : "Unavailable to register"))
                .font(.headline)
                .accessibilityIdentifier("domain-availability")
            if availability.premium != .no {
                Text(localized(availability.premium == .yes ? "Premium domain" : "Premium status unknown"))
            }
            ForEach(availability.prices, id: \.years) { price in
                Text(price.years == 1 ? localized("1 year") : localized("{0} years", price.years))
                    .font(.subheadline.bold())
                LabeledContent(localized("Registration"), value: price.currency + " " + price.registrationPrice)
                LabeledContent(localized("Renewal"), value: price.currency + " " + price.renewalPrice)
            }
            Text(localized("Indicative prices only. Nothing is reserved or purchased."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}


struct DNSManagementView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var claims: [DNSClaim] = []
    @State private var saved: DNSZones?
    @State private var draft: DNSDraft?
    @State private var apex = ""
    @State private var availability: DomainAvailability?
    @FocusState private var editingDomain: Bool
    @State private var error: String?
    @State private var admitted = false
    @State private var readID = UUID()
    @State private var operation: Task<Void, Never>?
    @State private var editing: DNSRecordEdit?
    @State private var confirmPublish = false
    @State private var confirmDiscard = false
    @State private var cancellation: DNSClaim?

    var body: some View {
        ZStack {
            if let item = editing {
                DNSRecordEditor(record: item.record, apex: draft?.apex ?? "", close: { editing = nil }) { record in
                    guard admitted, var value = draft, !value.requiresReload else { return false }
                    if let index = item.index {
                        guard value.records.indices.contains(index), value.records[index] == item.record else { return false }
                        value.records[index] = record
                    }
                    else { value.records.append(record) }
                    guard value.bounded else { return false }
                    draft = value
                    return true
                }
                .id(item.id)
            } else {
                domainsForm
            }
        }
        .confirmationDialog(localized("Review complete record set"), isPresented: $confirmPublish,
                            titleVisibility: .visible) {
            Button(localized("Save DNS records")) {
                guard let value = draft else { return }
                mutate {
                    _ = try await state.saveDNSDraft(value)
                    draft = nil
                }
            }
        } message: {
            Text(localized("This replaces the complete record set. Missing records will be removed. Website and mail routing change only through the records you supply."))
        }
        .confirmationDialog(localized("Discard local DNS changes?"), isPresented: $confirmDiscard,
                            titleVisibility: .visible) {
            Button(localized("Discard and reload"), role: .destructive) { draft = nil; startRead() }
        }
        .confirmationDialog(localized("Cancel DNS setup"), isPresented: Binding(
            get: { cancellation != nil }, set: { if !$0 { cancellation = nil } }),
            titleVisibility: .visible, presenting: cancellation) { claim in
            Button(localized("Cancel DNS setup"), role: .destructive) {
                mutate { _ = try await state.cancelDNSClaim(claim) }
            }
        } message: { claim in
            Text(claim.apex + "\n\n" + localized("This removes the unused DNS request, not your domain or provider records. Prepared or active DNS stays protected."))
        }
        .task(id: state.sessionAuthorizationContextID) {
            operation?.cancel(); operation = nil; editing = nil; draft = nil
            availability = nil; cancellation = nil
            claims = []; saved = nil; admitted = false; error = nil
            await read()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && !state.showsRecoveryEmail && operation == nil {
                startRead()
            }
        }
        .onDisappear { operation?.cancel(); operation = nil; cancellation = nil }
    }

    // This form and the record editor are replaceable children. The concrete
    // workspace above retains the complete draft and owns read/close lifetime.
    private var domainsForm: some View {
        Form {
            Section {
                Text(localized("DNS hosting does not attach a website hostname or activate HTTPS. SMTP authentication is separate from DNS and delivery."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.secondary).accessibilityIdentifier("dns-error")
                    Button { startRead() } label: {
                        Text(localized("Reload saved state"))
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityIdentifier("dns-reload")
                }
            }
            if saved != nil {
                if let draft {
                    draftSection(draft)
                } else {
                    Section(localized("DNS zones")) {
                        if saved?.zones.isEmpty == true && claims.isEmpty { Text(localized("No domains added yet.")) }
                        ForEach(saved?.zones ?? []) { zone in
                            if zone.hosting == .native {
                                Button { self.draft = DNSDraft(zone: zone) } label: {
                                    VStack(alignment: .leading) {
                                        Text(zone.apex)
                                        Text(localized("Saved native DNS records")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }.accessibilityIdentifier("dns-zone-" + zone.apex)
                            } else {
                                DisclosureGroup {
                                    if let claim = claims.first(where: { $0.id == zone.id }) {
                                        NavigationLink(localized("Manage Cloudflare connection")) {
                                            CloudflareDetailView(claim: claim)
                                        }
                                    }
                                    recordRows(zone.records)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(zone.apex)
                                        Text(localized("Provider-managed by Cloudflare")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    ForEach(claims) { claim in
                        Section {
                            Text(claim.apex).font(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityLabel(localized("Domain name"))
                                .accessibilityValue(claim.apex)
                                .accessibilityAddTraits(.isHeader)
                            Text(claim.state == .pending ? localized("Waiting for domain verification") :
                                claim.state == .verified ? localized("Domain ownership verified") :
                                claim.state == .prepared ? localized("DNS prepared; nameservers not confirmed") : localized("DNS hosting active"))
                                .accessibilityIdentifier("dns-claim-status-" + claim.apex)
                            if claim.state == .prepared, let zone = saved?.zones.first(where: { $0.id == claim.id }) {
                                Text(localized("Records are served by Basstok. Set these nameservers at your registrar, then check them here. HTTPS and email setup are separate."))
                                ForEach(saved?.nativeNameservers ?? [], id: \.self) { Text($0).textSelection(.enabled) }
                                Button(localized("Check nameservers")) {
                                    mutate { _ = try await state.publishDNSZone(zone) }
                                }.accessibilityIdentifier("dns-check-nameservers")
                            }
                            NavigationLink(localized("Cloudflare")) {
                                CloudflareDetailView(claim: claim)
                            }.accessibilityIdentifier("dns-cloudflare-" + claim.apex)
                            if claim.state == .pending {
                                Text(localized("Add this exact TXT record at your current DNS provider, then check ownership."))
                                Text(claim.verificationRecord).textSelection(.enabled)
                                Text(claim.verificationValue).textSelection(.enabled)
                                Button(localized("Check ownership")) {
                                    mutate { _ = try await state.verifyDNSClaim(claim) }
                                }.accessibilityIdentifier("dns-verify")
                            }
                            if claim.state == .verified, !(saved?.nativeNameservers.isEmpty ?? true),
                               saved?.zones.contains(where: { $0.apex == claim.apex }) == false {
                                Button(localized("Host DNS with Basstok")) {
                                    draft = DNSDraft(claim: claim, nameservers: saved?.nativeNameservers ?? [])
                                }.accessibilityIdentifier("dns-host")
                            }
                            if claim.state == .verified, saved?.nativeNameservers.isEmpty == true {
                                Text(localized("Native DNS hosting is not available on this installation."))
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            if claim.state == .pending || claim.state == .verified {
                                Button(localized("Cancel DNS setup"), role: .destructive) { cancellation = claim }
                                    .accessibilityIdentifier("dns-cancel")
                            }
                        }
                    }
                }
            } else {
                Section(localized("DNS zones")) {
                    LabeledContent(localized("Domains"), value: "—")
                }
            }
            addDomainSection
        }
        .accessibilityIdentifier("dns-form")
        .allowsHitTesting(operation == nil)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle(localized("Domains")).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(false)
    }

    private var addDomainSection: some View {
        Section {
            TextField(localized("Domain name"), text: $apex)
                .focused($editingDomain).submitLabel(.search).onSubmit { checkAvailability() }
                .accessibilityIdentifier("dns-apex")
                .onChange(of: apex) { previous, value in
                    availability = nil
                    if value.utf8.count > 244 {
                        apex = previous
                        error = localized("The domain name is too long. Your previous value was kept.")
                    }
                }
            Button(localized("Request ownership verification")) {
                let value = apex
                mutate { _ = try await state.createDNSClaim(apex: value) }
            }.disabled(!admitted || !DNSRecord.validName(apex) || apex.utf8.count > 244 || claims.count >= 4)
                .accessibilityIdentifier("dns-create")
            Button(localized("Check availability")) { checkAvailability() }
                .disabled(!admitted || !DNSRecord.validName(apex) || apex.utf8.count > 244)
                .accessibilityIdentifier("domain-check-availability")
            if let availability {
                DomainAvailabilityResult(availability: availability)
            }
        } header: {
            Text(localized("Add a DNS domain"))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("dns-add-domain-heading")
        }
    }

    @ViewBuilder private func draftSection(_ value: DNSDraft) -> some View {
        Section {
            Text(value.apex).font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(localized("Domain name"))
                .accessibilityValue(value.apex)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("dns-draft-domain")
            if value.revision == nil {
                Text(localized("Copy all existing records, including mail and verification records, then save them here before changing nameservers."))
                Text(localized("Nameservers")).font(.headline)
                ForEach(saved?.nativeNameservers ?? [], id: \.self) { Text($0).textSelection(.enabled) }
            }
            if value.requiresReload {
                Text(localized("This draft is blocked. Review saved records below, then discard and reload before making a new change. Nothing will be replayed."))
                    .accessibilityIdentifier("dns-stale")
                DisclosureGroup(localized("Saved records")) {
                    if let zone = saved?.zones.first(where: { $0.apex == value.apex }) {
                        recordRows(zone.records)
                    } else { Text(localized("No saved zone.")) }
                }
            }
            Text(localized("Complete proposed record set")).font(.headline)
            ForEach(Array(value.records.enumerated()), id: \.offset) { index, record in
                DisclosureGroup {
                    if record.requiresLosslessReadOnly {
                        Text(localized("This record contains control characters. Its exact bytes are preserved. Editing is read-only here; displayed escapes identify the control characters."))
                    } else if record.data.type != "NS" {
                        Button(localized("Edit record")) { editing = DNSRecordEdit(index: index, record: record) }
                            .disabled(value.requiresReload)
                    }
                    if record.data.type != "NS" && record.data.type != "SOA" {
                        Button(localized("Remove record"), role: .destructive) { draft?.records.remove(at: index) }
                            .disabled(value.requiresReload)
                    }
                    recordDetails(record)
                } label: { DNSRecordRow(record: record) }
            }
            Button(localized("Add record")) {
                editing = DNSRecordEdit(index: nil, record: DNSRecord(owner: value.apex, ttl: 300, data: .txt(.init(strings: [""]))))
            }.disabled(value.requiresReload || value.records.count >= 4096).accessibilityIdentifier("dns-add-record")
            Button(localized("Review complete record set")) { confirmPublish = true }
                .disabled(value.requiresReload || !value.bounded).accessibilityIdentifier("dns-publish")
            Button(localized("Discard and reload"), role: .destructive) { confirmDiscard = true }
        }
    }

    @ViewBuilder private func recordRows(_ records: [DNSRecord]) -> some View {
        ForEach(Array(records.enumerated()), id: \.offset) { _, record in
            DisclosureGroup { recordDetails(record) } label: { DNSRecordRow(record: record) }
        }
    }
    @ViewBuilder private func recordDetails(_ record: DNSRecord) -> some View {
        LabeledContent(localized("TTL"), value: String(record.ttl))
        switch record.data {
        case .mx(let value): LabeledContent(localized("Preference"), value: String(value.preference))
        case .caa(let value): LabeledContent(localized("Flags"), value: String(value.flags))
        case .soa(let value):
            LabeledContent(localized("Serial"), value: String(value.serial))
            LabeledContent(localized("Refresh"), value: String(value.refresh))
            LabeledContent(localized("Retry"), value: String(value.retry))
            LabeledContent(localized("Expire"), value: String(value.expire))
            LabeledContent(localized("Minimum TTL"), value: String(value.minimum))
        default: EmptyView()
        }
    }
    private func checkAvailability() {
        guard operation == nil, admitted else { return }
        editingDomain = false
        let domain = apex
        let context = state.sessionAuthorizationContextID
        error = nil
        operation = Task {
            defer { if context == state.sessionAuthorizationContextID { operation = nil } }
            do {
                let result = try await state.domainAvailability(domain)
                try Task.checkCancellation()
                guard context == state.sessionAuthorizationContextID, domain == apex else { return }
                availability = result
            } catch {
                guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
                self.error = localized("Domain lookup failed. Try again later.")
            }
        }
    }

    private func startRead() {
        guard operation == nil else { return }
        if draft != nil { draft?.requiresReload = true }
        error = nil
        availability = nil
        let context = state.sessionAuthorizationContextID
        operation = Task {
            await read()
            if context == state.sessionAuthorizationContextID { operation = nil }
        }
    }
    private func read() async {
        let context = state.sessionAuthorizationContextID
        let requestID = UUID()
        readID = requestID
        do {
            let claims = try await state.dnsClaims()
            let zones = try await state.dnsZones()
            try Task.checkCancellation()
            guard context == state.sessionAuthorizationContextID, readID == requestID else { return }
            self.claims = claims.claims; saved = zones; admitted = true
        } catch {
            guard !Task.isCancelled, context == state.sessionAuthorizationContextID, readID == requestID else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                admitted = false; claims = []; saved = nil; draft = nil; editing = nil
            }
            self.error = localized("DNS is unavailable. Reload saved state to check your access.")
        }
    }
    private func mutate(_ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil, admitted else { return }
        do { try state.requireManagerActivation() } catch { return }
        let context = state.sessionAuthorizationContextID
        operation = Task {
            defer { if context == state.sessionAuthorizationContextID { operation = nil } }
            do {
                try await action()
                try Task.checkCancellation()
                guard context == state.sessionAuthorizationContextID else { return }
                error = nil
                await read()
            } catch {
                guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
                if let failure = error as? BasstokAPIError, failure.status == 409, failure.code == "dns_spf_conflict" {
                    self.error = localized("This name already has an SPF record. Edit that record to keep existing senders instead of adding another.")
                    return
                }
                draft?.requiresReload = true
                self.error = (error as? BasstokAPIError)?.code == "delegation_unverified"
                    ? localized("Parent delegation was not observed. Check the registrar’s nameservers, review saved state, then prepare a new request.")
                    : (error as? BasstokAPIError)?.code == "dns_cancel_conflict"
                    ? localized("Only unused DNS setup can be cancelled. Release record assignments and finish disconnecting Cloudflare first.")
                    : localized("The change could not be confirmed. Review saved state before making a new request; nothing is retried automatically.")
                await read()
            }
        }
    }
}

@MainActor
@Observable
final class CloudflareDetail {
    let claim: DNSClaim
    let context: UUID
    let accountID: String
    private let origin: URL?
    private let state: AppState
    private let browser: any ProviderBrowsing
    private var operation: Task<Void, Never>?
    private var gate = CloudflareCompletionGate()
    private var active = true
    private(set) var status: CloudflareConnection?
    private(set) var message: String?
    private(set) var busy = false
    private(set) var browsing = false
    private(set) var verified: Bool
    private(set) var inspection: CloudflareDNSInspection?
    private(set) var nativePreview: CloudflareNativeDNSPreview?
    private(set) var nativePrepared = false

    init(claim: DNSClaim, state: AppState, browser: any ProviderBrowsing = ProviderBrowser()) {
        self.claim = claim
        self.state = state
        self.browser = browser
        context = state.sessionAuthorizationContextID
        accountID = state.connection?.accountID ?? ""
        origin = state.connection?.baseURL
        verified = claim.state != .pending
    }

    var current: Bool {
        active && context == state.sessionAuthorizationContextID &&
            origin == state.connection?.baseURL && accountID == state.connection?.accountID
    }
    var canFinish: Bool {
        guard let status, let attempt = status.authorization else { return false }
        return !status.nativeDNSActive && status.available && !status.revocation_pending && attempt.isReady && gate.consumedID != attempt.id
    }
    var needsNewAuthorization: Bool {
        status?.nativeDNSActive != true && (status?.authorization?.state == .exchanging ||
            (status?.authorization?.state == .ready && !canFinish))
    }
    var canConnect: Bool {
        guard let status else { return false }
        return !status.nativeDNSActive && status.available && !status.revocation_pending && (!status.connected || needsNewAuthorization)
    }

    func close() {
        active = false
        operation?.cancel()
        operation = nil
        browser.cancel()
        nativePreview = nil
        inspection = nil
        status = nil
        browsing = false
        busy = false
    }

    func refresh() {
        guard current, !busy, !browsing, !state.showsRecoveryEmail else { return }
        message = nil
        run { await self.read() }
    }

    private func read() async {
        guard current, !Task.isCancelled else { return }
        nativePreview = nil
        do {
            let result = try await state.cloudflareConnection(claim, context: context)
            guard current, !Task.isCancelled else { return }
            status = result
            if !result.connected || result.revocation_pending || result.nativeDNSActive { inspection = nil }
        } catch {
            guard current, !Task.isCancelled else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                status = nil; inspection = nil
            }
            message = localized("Connection unavailable")
        }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        guard current, !busy else { return }
        nativePreview = nil
        busy = true
        operation = Task {
            await action()
            if self.current { self.busy = false; self.operation = nil }
        }
    }

    private func admitWrite() -> Bool {
        guard current, !busy, !browsing, status != nil else { return false }
        do { try state.requireManagerActivation(); return true } catch { return false }
    }

    func connect() {
        guard admitWrite(), canConnect else { return }
        run {
            self.message = nil
            do {
                let attempt = try await self.state.withCloudflareManagement(context: self.context) { api in
                    try await api.beginCloudflare(self.claim)
                }
                guard self.current, !Task.isCancelled else { return }
                let urls = try attempt.validatedURLs()
                try self.browser.open(provider: urls.provider, destination: urls.destination) { [weak self] url, cancelled in
                    self?.returned(attempt, url: url, cancelled: cancelled)
                }
                self.browsing = true
                self.status = nil
            } catch { await self.failed() }
        }
    }

    private func returned(_ attempt: CloudflareAuthorizationStart, url: URL?, cancelled: Bool) {
        guard current else { return }
        browsing = false
        run {
            var received = false
            do {
                if let url {
                    switch try attempt.receipt(url, accountID: self.accountID, claimID: self.claim.id) {
                    case .received: received = true
                    case .denied: self.message = localized("Cloudflare authorization was cancelled.")
                    case .failed:
                        self.message = localized("Cloudflare authorization could not finish. Read the current status before trying again.")
                    }
                } else {
                    self.message = cancelled ? localized("Cloudflare authorization was cancelled.") :
                        localized("Cloudflare authorization could not finish. Read the current status before trying again.")
                }
            } catch {
                self.message = localized("Cloudflare authorization could not finish. Read the current status before trying again.")
            }
            await self.read()
            if received { await self.complete(expectedID: attempt.id) }
        }
    }

    func finish() {
        guard admitWrite(), canFinish, let attempt = status?.authorization else { return }
        run {
            self.message = nil
            await self.read()
            await self.complete(expectedID: attempt.id)
        }
    }

    private func complete(expectedID: String) async {
        guard current, !Task.isCancelled, let status, gate.consume(status, expectedID: expectedID) else { return }
        do {
            let result = try await state.withCloudflareManagement(context: context) { api in
                try await api.completeCloudflare(self.claim, authorizationID: expectedID)
            }
            guard current, !Task.isCancelled else { return }
            self.status = result
        } catch { await failed() }
    }

    func disconnect() {
        guard admitWrite() else { return }
        run {
            self.message = nil
            self.status = nil
            self.inspection = nil
            do {
                let result = try await self.state.withCloudflareManagement(context: self.context) { api in
                    try await api.disconnectCloudflare(self.claim)
                }
                guard self.current, !Task.isCancelled else { return }
                self.status = result
            } catch { await self.failed() }
        }
    }

    func verify() {
        guard admitWrite(), status?.available == true, status?.connected == true,
              status?.revocation_pending == false, status?.nativeDNSActive == false else { return }
        run {
            self.message = nil
            do {
                let result = try await self.state.withCloudflareManagement(context: self.context) { api in
                    try await api.verifyCloudflare(self.claim)
                }
                guard self.current, !Task.isCancelled else { return }
                self.verified = result.claims.contains { $0.id == self.claim.id && $0.generation == self.claim.generation && $0.state != .pending }
                await self.read()
                if self.current && !Task.isCancelled && self.status?.connected == true && !self.verified {
                    self.message = localized("Your Cloudflare connection is saved. Domain verification is waiting for DNS to update. Try Verify with Cloudflare again shortly.")
                }
            } catch { await self.failed("Domain verification could not finish. Check the connection status, then try Verify with Cloudflare again.") }
        }
    }

    func inspectDNS() {
        changeDNS(changesRecords: false) { api in try await api.inspectCloudflareDNS(self.claim) }
    }

    func previewNativeDNS() {
        guard admitWrite(), !nativePrepared, status?.nativeDNSActive == false else { return }
        run {
            self.message = nil
            self.inspection = nil
            do {
                let preview = try await self.state.withCloudflareManagement(context: self.context) { api in
                    try await api.previewCloudflareNativeDNS(self.claim)
                }
                guard self.current, !Task.isCancelled else { return }
                self.nativePreview = preview
            } catch {
                await self.failed("DNS copy unavailable. Resolve pending DNS changes, turn off proxying, flattening and DNSSEC, and check that all records are supported. Then review again.", error: error)
            }
        }
    }

    func prepareNativeDNS() {
        guard admitWrite(), let preview = nativePreview, !nativePrepared else { return }
        run {
            do {
                try await self.state.withCloudflareManagement(context: self.context) { api in
                    try await api.prepareCloudflareNativeDNS(self.claim, preview: preview)
                }
                guard self.current, !Task.isCancelled else { return }
                self.nativePrepared = true
            } catch {
                await self.failed("DNS source changed. Review the copy again, or check Domains if a save may have succeeded.", error: error)
            }
        }
    }

    func assignDNS(_ record: CloudflareDNSRecord) {
        changeDNS { api in try await api.assignCloudflareDNS(self.claim, record: record) }
    }

    func releaseDNS(_ assigned: CloudflareDNSAssignment) {
        changeDNS { api in try await api.releaseCloudflareDNS(self.claim, assignmentID: assigned.id) }
    }

    func updateDNS(_ assigned: CloudflareDNSAssignment, record: CloudflareDNSRecord) {
        changeDNS { api in try await api.updateCloudflareDNS(self.claim, assignment: assigned, record: record) }
    }

    func deleteDNS(_ assigned: CloudflareDNSAssignment) {
        changeDNS { api in try await api.deleteCloudflareDNS(self.claim, assignment: assigned) }
    }

    func reconcileDNS(_ assigned: CloudflareDNSAssignment) {
        changeDNS { api in try await api.reconcileCloudflareDNS(self.claim, assignment: assigned) }
    }

    func createDNS(_ record: CloudflareDNSRecordInput) {
        changeDNS { api in try await api.createCloudflareDNS(self.claim, record: record) }
    }

    func reconcileCreation(_ creation: CloudflareDNSCreation) {
        changeDNS { api in try await api.reconcileCloudflareCreation(self.claim, creation: creation) }
    }

    private func changeDNS(
        changesRecords: Bool = true,
        _ action: @escaping @MainActor @Sendable (BasstokAPI) async throws -> CloudflareDNSInspection
    ) {
        guard admitWrite(), verified, status?.available == true, status?.connected == true,
              status?.revocation_pending == false, status?.nativeDNSActive == false,
              !changesRecords || (status?.certificate_validation_pending != true && inspection?.certificate_validation_pending != true)
        else { return }
        run {
            self.message = nil
            self.inspection = nil
            do {
                let result = try await self.state.withCloudflareManagement(context: self.context, action)
                guard self.current, !Task.isCancelled else { return }
                self.inspection = result
            } catch { await self.failed("DNS is unavailable. Reload saved state to check your access.", error: error) }
        }
    }

    private func failed(_ notice: String = "Cloudflare authorization could not finish. Read the current status before trying again.", error: Error? = nil) async {
        guard current, !Task.isCancelled else { return }
        message = localized((error as? BasstokAPIError)?.code == "dns_spf_conflict" && (error as? BasstokAPIError)?.status == 409
            ? "This name already has an SPF record. Edit that record to keep existing senders instead of adding another." : notice)
        await read()
    }
}

private struct CloudflareDetailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var detail: CloudflareDetail?
    @State private var editing: CloudflareDNSAssignment?
    @State private var deleting: CloudflareDNSAssignment?
    @State private var creating = false
    let claim: DNSClaim

    var body: some View {
        Form {
            Section {
                Text(claim.apex).font(.headline).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(localized("Domain name"))
                    .accessibilityValue(claim.apex)
                    .accessibilityAddTraits(.isHeader)
                Text(localized("Connecting Cloudflare does not publish DNS records or change email routing."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let detail, detail.current {
                let certificatePending = detail.status?.certificate_validation_pending == true || detail.inspection?.certificate_validation_pending == true
                if certificatePending {
                    Section {
                        Text(localized("A certificate check is pending. DNS changes are paused. Refresh to check progress."))
                            .accessibilityIdentifier("cloudflare-certificate-pending")
                    }
                }
                if let message = detail.message {
                    Section { Text(message).accessibilityIdentifier("cloudflare-message") }
                }
                if let status = detail.status {
                    Section {
                        if status.nativeDNSActive {
                            Text(localized("DNS is managed by Basstok."))
                            Text(localized(status.native_dns == .cleanupRequired
                                ? "Disconnect saved Cloudflare access to finish cleanup. Records at Cloudflare are not deleted."
                                : "Saved Cloudflare access is cleared. Basstok DNS is unchanged."))
                                .accessibilityIdentifier("cloudflare-native-handoff")
                        }
                        Text(status.connected ? localized("Connected") : localized("Not connected"))
                            .accessibilityIdentifier("cloudflare-status")
                        if !status.available && status.native_dns != .complete { Text(localized("Connection unavailable")) }
                        if status.revocation_pending {
                            Text(localized("Provider cleanup is pending. Your saved Cloudflare access is disabled."))
                            Button(localized("Finish disconnecting")) { detail.disconnect() }
                                .accessibilityIdentifier("cloudflare-disconnect")
                        } else {
                            if detail.needsNewAuthorization {
                                Text(localized("Cloudflare could not confirm the last connection attempt. Start a new connection."))
                            }
                            if detail.canFinish {
                                Button(localized("Finish connecting")) { detail.finish() }
                                    .accessibilityIdentifier("cloudflare-finish")
                            }
                            if detail.canConnect {
                                Button(localized("Connect Cloudflare")) { detail.connect() }
                                    .accessibilityIdentifier("cloudflare-connect")
                            }
                            if status.connected && !status.nativeDNSActive {
                                Text(detail.verified ? localized("Domain ownership verified") : localized("Waiting for domain verification"))
                                    .accessibilityIdentifier("cloudflare-ownership")
                                if detail.verified {
                                    Button(localized("Inspect DNS records")) { detail.inspectDNS() }
                                        .disabled(!status.available)
                                        .accessibilityIdentifier("cloudflare-inspect")
                                } else {
                                    Text(localized("Your connection is saved. Verify this domain to finish setup; Basstok adds only its ownership TXT record."))
                                    Button(localized("Verify with Cloudflare")) { detail.verify() }
                                        .disabled(!status.available)
                                        .accessibilityIdentifier("cloudflare-verify")
                                }
                                if claim.state == .verified && !detail.nativePrepared {
                                    Button(localized("Copy DNS to Basstok")) { detail.previewNativeDNS() }
                                        .disabled(!status.available || status.certificate_validation_pending)
                                }
                            }
                            if status.connected || status.authorization != nil || status.native_dns == .cleanupRequired {
                                Button(localized("Disconnect Cloudflare"), role: .destructive) { detail.disconnect() }
                                    .accessibilityIdentifier("cloudflare-disconnect")
                            }
                        }
                    }.allowsHitTesting(!detail.busy && !detail.browsing)
                } else {
                    Section {
                        LabeledContent(localized("Connection"), value: "—")
                    }
                }
                if let inspection = detail.inspection {
                    let native = claim.state == .prepared || claim.state == .published
                    if native { Text(localized("Provider records are read-only while DNS is prepared or published.")) }
                    let pending = native || certificatePending || inspection.pending_creation != nil || inspection.assignments.contains { $0.pending_update != nil }
                    Section(localized("DNS records")) {
                        Text(localized("Assign only records Basstok should manage. Assignment alone does not change DNS."))
                            .font(.footnote).foregroundStyle(.secondary)
                        if let creation = inspection.pending_creation {
                            Text(localized("Creation not confirmed. Check its outcome before making another change."))
                            Text("\(creation.record.type) · \(creation.record.name)")
                            Text(creation.record.content).font(.system(.body, design: .monospaced))
                            Button(localized("Check creation")) { detail.reconcileCreation(creation) }
                                .disabled(certificatePending).allowsHitTesting(!detail.busy && !detail.browsing)
                        } else if !pending && inspection.records.count < 100 && inspection.assignments.count < 100 {
                            Button(localized("Add record")) { creating = true }.allowsHitTesting(!detail.busy && !detail.browsing)
                        }
                        if inspection.records.isEmpty { Text(localized("No DNS records found.")) }
                        ForEach(inspection.records) { record in
                            VStack(alignment: .leading, spacing: 6) {
                                Text("\(record.type) · \(record.name)").font(.headline)
                                Text(record.content).font(.system(.body, design: .monospaced))
                                Text("\(localized("TTL (seconds)")) \(record.ttl == 1 ? localized("Automatic") : String(record.ttl))")
                                if let priority = record.priority { Text("\(localized("Priority")) \(priority)") }
                                if record.proxied == true { Text(localized("Proxied")) }
                                if !pending && !inspection.assignments.contains(where: { $0.record.id == record.id }) {
                                    Button(localized("Assign to Basstok")) { detail.assignDNS(record) }
                                        .allowsHitTesting(!detail.busy && !detail.browsing)
                                }
                            }.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }.accessibilityIdentifier("cloudflare-records")
                    if !inspection.assignments.isEmpty {
                        Section(localized("Assigned to Basstok")) {
                            Text(localized("Only Basstok should edit assigned records. Unassigned records remain untouched."))
                                .font(.footnote).foregroundStyle(.secondary)
                            ForEach(inspection.assignments) { assigned in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("\(assigned.record.type) · \(assigned.record.name)").font(.headline)
                                    Text(assigned.record.content).font(.system(.body, design: .monospaced))
                                    if let update = assigned.pending_update {
                                        Text(localized(update.operation == .delete
                                            ? "Deletion not confirmed. Check its outcome before making another change."
                                            : "Update not confirmed. Check its outcome before making another change."))
                                        Text(update.record.content).font(.system(.body, design: .monospaced))
                                        Text("\(localized("TTL (seconds)")) \(update.record.ttl == 1 ? localized("Automatic") : String(update.record.ttl))")
                                        if let priority = update.record.priority { Text("\(localized("Priority")) \(priority)") }
                                        if update.record.proxied == true { Text(localized("Proxied")) }
                                        Button(localized("Check update")) { detail.reconcileDNS(assigned) }
                                            .disabled(certificatePending).allowsHitTesting(!detail.busy && !detail.browsing)
                                    } else if !assigned.matches {
                                        Text(localized("Changed or missing in Cloudflare. Release this assignment before assigning the current record."))
                                    }
                                    if !pending {
                                        if assigned.matches {
                                            Button(localized("Edit record")) { editing = assigned }
                                                .allowsHitTesting(!detail.busy && !detail.browsing)
                                            if assigned.record.type != "NS" || assigned.record.name != claim.apex {
                                                Button(localized("Delete record"), role: .destructive) { deleting = assigned }
                                                    .allowsHitTesting(!detail.busy && !detail.browsing)
                                            }
                                        }
                                        Button(localized("Release assignment")) { detail.releaseDNS(assigned) }
                                            .allowsHitTesting(!detail.busy && !detail.browsing)
                                    }
                                }.buttonStyle(.borderless).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if let preview = detail.nativePreview {
                    Section(localized("Review copied DNS records")) {
                        Text(localized("All supported records are copied, including email records. Basstok replaces nameserver and SOA records; automatic TTL becomes 300 seconds. Stop external DNS edits, remove any registrar DS record, and review before saving. Change registrar nameservers only after saving. Cloudflare services are not transferred."))
                            .font(.footnote)
                        ForEach(Array(preview.zone.records.enumerated()), id: \.offset) { _, record in
                            DNSRecordRow(record: record)
                            Text("\(localized("TTL (seconds)")) \(record.ttl)").font(.caption)
                        }
                        Button(localized("Save DNS records")) { detail.prepareNativeDNS() }
                            .allowsHitTesting(!detail.busy && !detail.browsing)
                    }
                }
                Section {
                    Button(localized("Reload saved state")) { detail.refresh() }
                        .allowsHitTesting(!detail.busy && !detail.browsing).accessibilityIdentifier("cloudflare-reload")
                    Text(localized("Revoke the application’s authorization in Cloudflare to remove provider-wide access."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Link(localized("Cloudflare"), destination: URL(string: "https://dash.cloudflare.com/?to=%2Fprofile%2Faccess-management%2Fauthorization")!)
                        .accessibilityIdentifier("cloudflare-provider-access")
                }
            } else {
                Text(localized("Connection unavailable"))
            }
        }
        .accessibilityIdentifier("cloudflare-form")
        .onChange(of: detail?.nativePrepared) { _, prepared in if prepared == true { dismiss() } }
        .navigationTitle(localized("Cloudflare"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if detail == nil {
                detail = CloudflareDetail(claim: claim, state: state)
                detail?.refresh()
            }
        }
        .sheet(item: $editing) { assigned in
            CloudflareRecordEditor(assigned: assigned, apex: claim.apex, cancel: { editing = nil }) { record in
                editing = nil
                detail?.updateDNS(assigned, record: record.record(id: assigned.record.id))
            }
        }
        .sheet(isPresented: $creating) {
            CloudflareRecordEditor(apex: claim.apex, cancel: { creating = false }) { record in
                creating = false
                detail?.createDNS(record)
            }
        }
        .alert(localized("Delete record"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { assigned in
            Button(localized("Delete record"), role: .destructive) {
                deleting = nil
                detail?.deleteDNS(assigned)
            }
            Button(localized("Cancel"), role: .cancel) { deleting = nil }
        } message: { assigned in
            Text("\(assigned.record.type) · \(assigned.record.name)\n\n\(localized("Delete this DNS record? Services using it may stop working."))")
        }
        .onChange(of: state.sessionAuthorizationContextID) { _, _ in editing = nil; deleting = nil; creating = false; detail?.close() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { detail?.refresh() } }
        .onDisappear { detail?.close(); detail = nil }
    }
}

private struct CloudflareRecordEditor: View {
    @State private var draft: CloudflareRecordDraft
    @State private var invalid = false
    let fixedTarget: Bool
    let creating: Bool
    let apex: String
    let cancel: () -> Void
    let save: (CloudflareDNSRecordInput) -> Void

    init(assigned: CloudflareDNSAssignment? = nil, apex: String, cancel: @escaping () -> Void, save: @escaping (CloudflareDNSRecordInput) -> Void) {
        _draft = State(initialValue: assigned.map { CloudflareRecordDraft($0.record) } ?? CloudflareRecordDraft(apex: apex))
        fixedTarget = assigned?.record.type == "NS" && assigned?.record.name == apex
        creating = assigned == nil
        self.apex = apex
        self.cancel = cancel
        self.save = save
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if creating {
                        Text(localized("New records are published immediately and assigned to Basstok."))
                            .font(.footnote).foregroundStyle(.secondary)
                        Picker(localized("Record type"), selection: $draft.type) {
                            ForEach(["TXT", "A", "AAAA", "CNAME", "MX", "CAA", "NS"], id: \.self) { Text($0).tag($0) }
                        }
                        LabeledContent(localized("Name")) { TextField(localized("Name"), text: $draft.name).accessibilityIdentifier("cloudflare-create-name") }
                    } else { Text("\(draft.type) · \(draft.name)") }
                    if draft.type == "CAA" {
                        LabeledContent(localized("Flags")) { TextField(localized("Flags"), text: $draft.flags).keyboardType(.numberPad) }
                        LabeledContent(localized("Tag")) { TextField(localized("Tag"), text: $draft.tag) }
                        LabeledContent(localized("Value")) { TextField(localized("Value"), text: $draft.value, axis: .vertical) }
                    } else {
                        LabeledContent(localized("Value")) {
                            TextField(localized("Value"), text: $draft.content, axis: .vertical)
                                .accessibilityIdentifier("cloudflare-edit-content")
                                .disabled(fixedTarget)
                        }
                    }
                    if draft.type == "MX" {
                        LabeledContent(localized("Priority")) { TextField(localized("Priority"), text: $draft.priority).keyboardType(.numberPad) }
                    }
                }
                DisclosureGroup(localized("Advanced")) {
                    LabeledContent(localized("TTL (seconds)")) { TextField(localized("TTL (seconds)"), text: $draft.ttl).keyboardType(.numberPad) }
                    Text(localized("Use 1 for automatic TTL.")).font(.footnote).foregroundStyle(.secondary)
                    if ["A", "AAAA", "CNAME"].contains(draft.type) { Toggle(localized("Proxied"), isOn: $draft.proxied) }
                }
                if invalid { Text(localized("Check the DNS record values.")).foregroundStyle(.red) }
            }.textInputAutocapitalization(.never).autocorrectionDisabled()
                .navigationTitle(localized(creating ? "Add record" : "Edit record")).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(localized("Cancel"), action: cancel) }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(localized("Save")) {
                            do {
                                let record = try draft.input()
                                guard record.valid(apex: apex), !(creating && record.type == "NS" && record.name == apex) else {
                                    throw BasstokTransportError.invalidResponse
                                }
                                save(record)
                            }
                            catch { invalid = true }
                        }.accessibilityIdentifier("cloudflare-edit-save")
                    }
                }
        }
    }
}

private struct DNSRecordRow: View {
    let record: DNSRecord
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(record.owner).font(.subheadline).textSelection(.enabled)
            Text(record.data.type).font(.caption).foregroundStyle(.secondary)
            ForEach(Array(record.data.displayValues.enumerated()), id: \.offset) { _, value in
                Text(value.isEmpty ? localized("(empty string)") : DNSRecord.visibleValue(value))
                    .font(.footnote).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.accessibilityElement(children: .combine)
    }
}

private struct DNSRecordEdit: Identifiable {
    let id = UUID()
    let index: Int?
    let record: DNSRecord
}

private struct DNSRecordEditor: View {
    let close: () -> Void
    let apex: String
    let save: (DNSRecord) -> Bool
    @State private var owner: String
    @State private var ttl: String
    @State private var type: String
    @State private var values: [String]
    @State private var numbers: [String]
    @State private var error = false
    private enum Field: Hashable { case owner, value(Int), ttl, number(Int) }
    @FocusState private var editingField: Field?
    private let fixedType: Bool

    init(record: DNSRecord, apex: String, close: @escaping () -> Void, save: @escaping (DNSRecord) -> Bool) {
        self.apex = apex; self.close = close; self.save = save
        _owner = State(initialValue: record.owner)
        _ttl = State(initialValue: String(record.ttl))
        _type = State(initialValue: record.data.type)
        fixedType = record.data.type == "NS" || record.data.type == "SOA"
        _values = State(initialValue: record.data.displayValues)
        var numbers: [String] = []
        switch record.data {
        case .mx(let value): numbers = [String(value.preference)]
        case .caa(let value): numbers = [String(value.flags)]
        case .soa(let value):
            numbers = [value.serial, value.refresh, value.retry, value.expire, value.minimum].map { String($0) }
        default: break
        }
        _numbers = State(initialValue: numbers)
    }
    var body: some View {
        Form {
            Section {
                LabeledContent(localized("Name")) {
                    TextField(localized("Record name (full DNS name)"), text: $owner, axis: .vertical)
                        .focused($editingField, equals: .owner).disabled(fixedType)
                        .accessibilityIdentifier("dns-record-name")
                }
                if fixedType { Text(type) }
                else {
                    Picker(localized("Record type"), selection: $type) {
                        ForEach(["A", "AAAA", "CNAME", "MX", "TXT", "CAA"], id: \.self) { Text($0).tag($0) }
                    }.onChange(of: type) { _, value in
                        values = value == "CAA" ? ["", ""] : [""]
                        numbers = value == "MX" || value == "CAA" ? ["0"] : []
                    }
                }
                ForEach(values.indices, id: \.self) { index in
                    // TXT strings and other record values can be long. Give
                    // the persistent label and exact editable value their
                    // own width rather than constraining two text columns.
                    VStack(alignment: .leading, spacing: 6) {
                        Text(valueLabel(index))
                            .fixedSize(horizontal: false, vertical: true)
                        TextField(valueLabel(index), text: textBinding(index), axis: .vertical)
                            .lineLimit(1...6)
                            .focused($editingField, equals: .value(index))
                            .disabled(type == "NS" || (type == "SOA" && index == 0))
                            .accessibilityIdentifier("dns-value-\(index)")
                    }
                    if type == "TXT" && values.count > 1 {
                        Button(localized("Remove character string"), role: .destructive) { values.remove(at: index) }
                    }
                }
                if type == "TXT" {
                    Text(localized("Each field is one TXT character string. Boundaries and empty strings are preserved."))
                        .font(.footnote).foregroundStyle(.secondary)
                    Button(localized("Add character string")) { values.append("") }.disabled(values.count >= 16)
                }
            }
            Section {
                DisclosureGroup(localized("Timing and numeric fields")) {
                    LabeledContent(localized("TTL")) {
                        TextField(localized("TTL"), text: $ttl, axis: .vertical)
                            .focused($editingField, equals: .ttl).keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                    ForEach(numbers.indices, id: \.self) { index in
                        LabeledContent(numberLabel(index)) {
                            TextField(numberLabel(index), text: textBinding(index, numeric: true), axis: .vertical)
                                .focused($editingField, equals: .number(index)).keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
            } footer: {
                Text(localized("Save adds this record to your local draft. Review the complete record set before saving DNS records."))
            }
            if error { Text(localized("Check record values and size. The complete draft must fit within 4096 records and 1 MiB.")) }
        }
        .accessibilityIdentifier("dns-record-form")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .onChange(of: values) { previous, current in
            if current.contains(where: { $0.utf8.count > 4096 }) { values = previous; error = true }
        }
        .onChange(of: owner) { previous, value in
            if value.utf8.count > 254 { owner = previous; error = true }
        }
        .onChange(of: ttl) { previous, value in
            if value.utf8.count > 10 { ttl = previous; error = true }
        }
        .onChange(of: numbers) { previous, current in
            if current.contains(where: { $0.utf8.count > 10 }) { numbers = previous; error = true }
        }
        .navigationTitle(localized("DNS record")).navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button(localized("Cancel")) { close() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Save")) {
                    guard let record = record(), record.valid(for: apex), save(record) else { error = true; return }
                    close()
                }.accessibilityIdentifier("dns-save-record")
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button(localized("Done")) { editingField = nil }
                    .accessibilityIdentifier("dns-keyboard-done")
            }
        }
    }
    private func valueLabel(_ index: Int) -> String {
        switch type {
        case "A", "AAAA": localized("IP address")
        case "TXT": localized("Character string {0}", index + 1)
        case "CAA": index == 0 ? localized("Tag") : localized("Value")
        case "SOA": index == 0 ? localized("Primary nameserver (fixed)") : localized("Mailbox DNS name")
        case "MX": localized("Mail exchange")
        default: localized("Target DNS name")
        }
    }
    private func textBinding(_ index: Int, numeric: Bool = false) -> Binding<String> {
        Binding(get: {
            let fields = numeric ? numbers : values
            return fields.indices.contains(index) ? fields[index] : ""
        }, set: { value in
            if numeric {
                if numbers.indices.contains(index) { numbers[index] = value }
            } else if values.indices.contains(index) { values[index] = value }
        })
    }
    private func numberLabel(_ index: Int) -> String {
        if type == "MX" { return localized("Preference") }
        if type == "CAA" { return localized("Flags (0 or 128)") }
        return [localized("Serial"), localized("Refresh"), localized("Retry"), localized("Expire"), localized("Minimum TTL")][index]
    }
    private func record() -> DNSRecord? {
        guard let ttl = UInt32(ttl), let first = values.first else { return nil }
        let data: DNSRecordData
        switch type {
        case "A": data = .a(.init(address: first))
        case "AAAA": data = .aaaa(.init(address: first))
        case "CNAME": data = .cname(.init(target: first))
        case "NS": data = .ns(.init(target: first))
        case "TXT": data = .txt(.init(strings: values))
        case "MX":
            guard let preference = UInt16(numbers[0]) else { return nil }
            data = .mx(.init(preference: preference, exchange: first))
        case "CAA":
            guard let flags = UInt8(numbers[0]) else { return nil }
            data = .caa(.init(flags: flags, tag: first, value: values[1]))
        case "SOA":
            let parsed = numbers.compactMap { UInt32($0) }
            guard parsed.count == 5 else { return nil }
            data = .soa(.init(primary: first, mailbox: values[1], serial: parsed[0], refresh: parsed[1],
                             retry: parsed[2], expire: parsed[3], minimum: parsed[4]))
        default: return nil
        }
        return DNSRecord(owner: owner, ttl: ttl, data: data)
    }
}


// Report access is separately scoped
// to the fixed Moderator/Manager tiers, without opening Manager administration.
struct SafetyReportsEntry: View {
    @Environment(AppState.self) private var state
    var body: some View {
        if state.canReviewSafetyReports {
            Section {
                NavigationLink {
                    SafetyReportsView(fence: state.presentationPublicationFence())
                        .id(state.sessionAuthorizationContextID)
                } label: {
                    SettingsLabel(title: localized("Reports"), symbol: "exclamationmark.bubble.fill", color: .orange)
                }.accessibilityIdentifier("open-safety-reports")
            }
        }
    }
}

// Server admission, not a
// client-side role calculation, owns access to this foreground-only screen.

struct CommunityManagementView: View {
    @Environment(AppState.self) private var state
    @State private var admitted: AppState.PresentationPublicationFence

    init(admittedUnder fence: AppState.PresentationPublicationFence) {
        _admitted = State(initialValue: fence)
    }

    private var permitted: Bool {
        state.canPublishPresentation(admitted) && state.isAuthenticated &&
            !state.phoneVerificationRequired && !state.accountPresentationUnavailable &&
            (state.member?.systemLabels.contains(.manager) == true || state.isPendingFounder)
    }

    @State private var account: Account?
    @State private var members: [Member] = []
    @State private var nextOffset: UInt64?
    @State private var error: String?
    @State private var busy = false
    @State private var changeID: UUID?
    @State private var pendingAction: (@MainActor () async throws -> Void)?
    @State private var deletionName = ""
    @State private var confirmDeletion = false
    @FocusState private var editingDeletionName: Bool
    @State private var pictureDestination: Account?

    var body: some View {
        // Presentation modifiers belong to the List, so the management
        // Sections remain separate native rows with their own hit targets.
        List {
            if permitted { sections }
        }
        .allowsHitTesting(!busy)
        .navigationTitle(localized("Manage Channel"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("channel-management")
        .sheet(item: $pictureDestination) { selected in
            if permitted {
                CommunityPictureEditor(account: selected) { self.account = $0 }
            }
        }
        .task(id: permitted) {
            if permitted {
                await reload()
            } else {
                account = nil; members = []; nextOffset = nil; pictureDestination = nil; pendingAction = nil
                confirmDeletion = false; deletionName = ""
            }
        }
        .refreshable { await reload() }
    }

    @ViewBuilder private var operationStatus: some View {
        if let pendingAction, !state.isPendingFounder {
            Button(localized("Retry your change")) { change(pendingAction) }
                .accessibilityIdentifier("retry-founder-action")
        }
        if let error {
            Section {
                Text(error).foregroundStyle(.secondary)
                Button(localized("Try again")) { Task { await reload() } }
            }
        }
    }

    @ViewBuilder private var sections: some View {
        operationStatus
        if let account {
            communityIdentity(account)
            Section {
                membersLink

                if let scope = state.channelStatisticsScope {
                    NavigationLink(localized("Statistics")) {
                        ChannelStatisticsView(scope: scope)
                    }
                    .accessibilityIdentifier("channel-statistics-entry")
                }
            }
            if state.isCommunityContext {
                if BasstokDistribution.includesPaidOffer {
                    Section {
                        AccountPlanView(embedded: true).id(state.sessionAuthorizationContextID)
                    }
                }
                administrationSection
            }
            Section { advancedLink }
        }
    }

    private func communityIdentity(_ account: Account) -> some View {
        Section {

            Button { pictureDestination = account } label: {
                Text(localized(account.pictureAssetID == nil ? "Add Photo" : "Change Photo"))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(state.member?.systemLabels.contains(.manager) != true)
            .accessibilityIdentifier("edit-community-picture")
            NavigationLink {
                communityNameEditor(for: account)
            } label: {
                if state.isCommunityContext {
                    Text(localized("Name"))
                } else {
                    LabeledContent(localized("Name"), value: personalSiteTitle(account, in: state))
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
            }
            .accessibilityIdentifier("edit-community-name")
            audiencePicker(account)
        }
    }

    private func communityNameEditor(for account: Account) -> some View {
        let name = state.isCommunityContext ? account.name : personalSiteName(account.name) ?? ""
        return CommunityNameEditor(name: name, admittedUnder: admitted) { submitted, fence in
            guard !Task.isCancelled, permitted, state.canPublishPresentation(fence),
                  state.connection?.accountID == account.id else { return .failed }
            if state.isPendingFounder { return .activationRequired }
            let acknowledged = await changeAndWait(requiresActivation: false) {
                guard permitted, state.canPublishPresentation(fence),
                      state.connection?.accountID == account.id else { throw CancellationError() }
                let saved = try await state.renameCommunity(submitted)
                try Task.checkCancellation()
                guard permitted, state.canPublishPresentation(fence),
                      saved.id == account.id else { throw CancellationError() }
                self.account = saved
            }
            guard !Task.isCancelled, permitted, state.canPublishPresentation(fence),
                  state.connection?.accountID == account.id else { return .failed }
            // The failed write path rereads the same Account to resolve a lost
            // acknowledgement for this literal assignment.
            if acknowledged { pendingAction = nil }
            if acknowledged || (self.account?.id == account.id && self.account?.name == submitted) {
                error = nil
                return .saved
            }
            return .failed
        }
    }

    private var membersLink: some View {
        NavigationLink(localized("Members")) {
            List {
                if permitted {
                    operationStatus
                    memberSection
                }
            }
            .allowsHitTesting(!busy)
            .navigationTitle(localized("Members")).navigationBarTitleDisplayMode(.inline)
        }.accessibilityIdentifier("channel-members")
    }

    private var advancedLink: some View {
        NavigationLink(localized("Advanced")) {
            List {
                if permitted {
                    operationStatus
                    Section {
                        NavigationLink(localized("Notifications")) {
                            List {
                                if permitted {
                                    operationStatus
                                    notificationSection
                                }
                            }
                            .allowsHitTesting(!busy)
                            .navigationTitle(localized("Notifications")).navigationBarTitleDisplayMode(.inline)
                        }.accessibilityIdentifier("channel-notifications")
                    }
                    if state.isCommunityContext {
                        deletionSection
                    } else {
                        administrationSection
                    }
                }
            }
            .allowsHitTesting(!busy)
            .navigationTitle(localized("Advanced")).navigationBarTitleDisplayMode(.inline)
            .alert(localized("Permanently delete community"), isPresented: $confirmDeletion) {
                Button(localized("Permanently delete community"), role: .destructive) {
                    change { try await state.deleteCommunity(deletionName) }
                }
                Button(localized("Cancel"), role: .cancel) { }
            } message: {
                Text(localized("Permanently delete all members, posts, comments, messages and media. This cannot be undone."))
            }
        }.accessibilityIdentifier("channel-advanced")
    }

    private func audiencePicker(_ account: Account) -> some View {
        Picker(localized("Who can read posts"), selection: Binding(
            get: { account.systemLabels.first },
            set: { value in change { self.account = try await state.setCommunityAudience(value) } }
        )) {
            Text(localized("Everyone")).tag(SystemLabel?.none)
            Text(localized("Members")).tag(SystemLabel?.some(.membersOnly))
            Text(localized("Supporters and team")).tag(SystemLabel?.some(.supportersOnly))
            Text(localized("Team")).tag(SystemLabel?.some(.teamOnly))
        }
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier("community-audience")
    }

    private var memberSection: some View {
        Section(localized("Members")) {
            ForEach(members) { member in
                DisclosureGroup {
                    Picker(localized("Role"), selection: Binding(
                        get: { member.systemLabels.first { $0 != .supporter } },
                        set: { value in change { replace(try await state.setMemberRole(member.id, label: value)) } }
                    )) {
                        Text(localized("Member")).tag(SystemLabel?.none)
                        Text(localized("Team")).tag(SystemLabel?.some(.team))
                        Text(localized("Moderator")).tag(SystemLabel?.some(.moderator))

                        Text(localized("Admin")).tag(SystemLabel?.some(.manager))
                    }
                    .accessibilityIdentifier("manage-member-role-\(member.id)")
                    Toggle(localized("Supporter"), isOn: Binding(
                        get: { member.systemLabels.contains(.supporter) },
                        set: { value in change { replace(try await state.setMemberSupporter(member.id, supporter: value)) } }
                    ))
                } label: {
                    HStack {
                        MemberAvatar(name: state.memberPresentationName(member), memberID: member.id)
                        Text(state.memberPresentationName(member))
                    }
                    .accessibilityIdentifier("manage-member-\(member.id)")
                }
            }
            if let nextOffset {
                Button(localized("More members")) {
                    change(requiresActivation: false) {
                        let page = try await state.managedMembers(offset: nextOffset)
                        members = page.items
                        self.nextOffset = page.nextOffset
                    }
                }
            }
        }
    }

    private var administrationSection: some View {
        Section {
            NavigationLink(localized("Data and storage")) { StorageManagementView() }
                .accessibilityIdentifier("manage-storage")
            NavigationLink(localized("Email delivery")) { CommunityEmailView() }
                .accessibilityIdentifier("manage-email")
            NavigationLink(localized("Domains")) { DNSManagementView() }
                .accessibilityIdentifier("manage-dns")
        }
    }

    @ViewBuilder private var notificationSection: some View {
        if let account {
            Section {
                Toggle(localized("Pause notifications"), isOn: Binding(
                    get: { account.notificationsPaused },
                    set: { value in change { self.account = try await state.setNotificationsPaused(value) } }
                ))
                .accessibilityIdentifier("pause-notifications")
            } footer: {
                Text(localized("Paused activity will not be sent later. Sign-in and recovery email remain available."))
            }
        }
    }

    // The included channel belongs to the
    // personal Account; its full deletion stays in Profile.
    @ViewBuilder private var deletionSection: some View {
        if state.isCommunityContext, let account { Section {
            DisclosureGroup(localized("Delete community")) {
                Text(localized("Permanently delete all members, posts, comments, messages and media. This cannot be undone."))
                Text(localized("Access ends immediately. Stored data is removed in the background. Independent backups are not deleted."))
                Text(account.name).fontWeight(.semibold)
                TextField(localized("Type the community name to confirm"), text: $deletionName)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .focused($editingDeletionName)
                    .submitLabel(.done).onSubmit { editingDeletionName = false }
                    .accessibilityIdentifier("delete-community-name")
                Button(localized("Permanently delete community"), role: .destructive) { confirmDeletion = true }
                    .disabled(deletionName != account.name)
                    .accessibilityIdentifier("delete-community")
            }
        } }
    }

    private func replace(_ member: Member) {
        if let index = members.firstIndex(where: { $0.id == member.id }) { members[index] = member }
    }

    private func reload() async {
        let fence = state.presentationPublicationFence()
        error = nil
        guard !Task.isCancelled, permitted else { return }
        do {
            let value = try await state.managedAccount()
            guard !Task.isCancelled, permitted, state.canPublishPresentation(fence) else { return }
            guard value.id == fence.connection?.accountID else { throw BasstokTransportError.invalidResponse }
            account = value
            let page = try await state.managedMembers()
            guard !Task.isCancelled, permitted, state.canPublishPresentation(fence) else { return }
            members = page.items
            nextOffset = page.nextOffset
        } catch {
            guard !Task.isCancelled, state.canPublishPresentation(fence), !state.accountPresentationUnavailable else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                account = nil; members = []; nextOffset = nil; pictureDestination = nil
            }
            self.error = localized("Administration is unavailable. Check your access and try again.")
        }
    }

    private func change(requiresActivation: Bool = true, _ operation: @escaping @MainActor () async throws -> Void) {
        let fence = state.presentationPublicationFence()
        Task {
            guard !Task.isCancelled, state.canPublishPresentation(fence) else { return }
            _ = await changeAndWait(requiresActivation: requiresActivation, operation)
        }
    }

    @MainActor private func changeAndWait(requiresActivation: Bool = true,
        _ operation: @escaping @MainActor () async throws -> Void) async -> Bool {
        guard !Task.isCancelled, permitted, !busy else { return false }
        if requiresActivation && state.isPendingFounder {
            pendingAction = operation
            state.activatesManager = true; state.showsRecoveryEmail = true
            return false
        }
        let fence = state.presentationPublicationFence()
        let operationID = UUID()
        changeID = operationID
        busy = true
        defer {
            // Completion from old access must not unlock a newer operation.
            if changeID == operationID { busy = false; changeID = nil }
        }
        do {
            try await operation()
            guard !Task.isCancelled, state.canPublishPresentation(fence) else { return false }
            if requiresActivation { pendingAction = nil }
            error = nil
            return true
        }
        catch {
            guard !Task.isCancelled, state.canPublishPresentation(fence) else { return false }
            // Re-read before retaining any management presentation after a
            // failed mutation; revocation must close the overview too.
            await reload()
            guard !Task.isCancelled, state.canPublishPresentation(fence) else { return false }
            self.error = localized("Couldn’t save that change. Check your access and try again.")
            return false
        }
    }
}


// Settings-style name detail. Save waits for the canonical acknowledgement;
// a failed result keeps the exact edit for an explicit retry.
private struct CommunityNameEditor: View {
    enum SaveOutcome { case saved, activationRequired, failed }
    private enum Phase: Equatable { case editing, saving, failed }
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    private let initialName: String
    @State private var admitted: AppState.PresentationPublicationFence
    @State private var phase = Phase.editing
    @State private var active = true
    @State private var operation: Task<Void, Never>?
    @State private var showsActivation = false
    @FocusState private var editingName: Bool
    let save: @MainActor (String, AppState.PresentationPublicationFence) async -> SaveOutcome

    init(name: String, admittedUnder fence: AppState.PresentationPublicationFence,
        save: @escaping @MainActor (String, AppState.PresentationPublicationFence) async -> SaveOutcome) {
        _name = State(initialValue: name)
        initialName = name
        _admitted = State(initialValue: fence)
        self.save = save
    }

    private var current: Bool {
        active && state.canPublishPresentation(admitted) && !state.accountPresentationUnavailable
    }
    private var busy: Bool { phase == .saving }

    var body: some View {
        // Substitute only the content. The editor owns its buffer and fence
        // until a true exit, including while recovery email is being verified.
        ZStack {
            if showsActivation {
                RecoveryEmailForm(admittedUnder: admitted, backTitle: localized("Name")) {
                    showsActivation = false
                }
            } else {
                nameForm
            }
        }
        // Keep the editor mounted across same-Account metadata changes.
        .onChange(of: state.canPublishPresentation(admitted)) { _, permitted in
            if !permitted { finish() }
        }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in
            if unavailable { finish() }
        }
        .onDisappear { invalidate() }
    }

    private var nameForm: some View {
        Form {
            TextField(localized("Name"), text: $name)
                .focused($editingName)
                .allowsHitTesting(!busy)
                .accessibilityIdentifier("community-name")
            if phase == .failed {
                Section {
                    Text(localized("Couldn’t save this name. Try again."))
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("community-name-error")
                }
            }
        }
        .accessibilityIdentifier("community-name-form")
        .disabled(!current)
        .navigationTitle(localized("Name"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .interactiveDismissDisabled(busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel"), action: finish)
                    .allowsHitTesting(!busy)
                    .accessibilityIdentifier("cancel-community-name")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(localized("Save")) { saveName() }
                    .disabled(!current || (phase != .failed && name == initialName) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("save-community-name")
            }
        }
    }

    private func saveName() {
        guard current, !busy else { return }
        let submitted = name
        editingName = false
        phase = .saving
        operation = Task {
            guard !Task.isCancelled, current else { return }
            let outcome = await save(submitted, admitted)
            guard !Task.isCancelled, current else { return }
            operation = nil
            switch outcome {
            case .saved: finish()
            case .activationRequired:
                phase = .editing
                state.activatesManager = true
                showsActivation = true
            case .failed: phase = .failed
            }
        }
    }

    private func finish() {
        guard active else { return }
        invalidate()
        dismiss()
    }

    private func invalidate() {
        active = false
        operation?.cancel()
        operation = nil
    }
}


// Checking does not select a mail path.
// Credentials never enter drafts or the outbox.
private struct CommunityEmailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings: AccountEmailSettings?
    @State private var readContext: UUID?
    @State private var sender = ""
    @State private var host = ""
    @State private var port = "465"
    @State private var security = SmtpSecurity.implicitTLS
    @State private var username = ""
    @State private var password = ""
    @State private var notice: String?
    @State private var error: String?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent(localized("Delivery")) {
                    if let settings {
                        Text(localized(settings.smtp == nil ? "Using the default mail service" : "Using your mail server"))
                    } else { Text("—") }
                }
                .foregroundStyle(.secondary)
            } footer: {
                Text(localized("Choose the mail server for notifications and shared email. This does not set up a personal inbox. Recovery and account verification use Basstok’s mail service. Member email preferences and unsubscribe links still apply."))
            }
            Section(localized("Mail server")) {
                LabeledContent(localized("Sender address")) {
                    TextField(localized("Sender address"), text: $sender).keyboardType(.emailAddress)
                }
                LabeledContent(localized("SMTP server")) {
                    TextField(localized("SMTP server"), text: $host).keyboardType(.URL)
                }
                LabeledContent(localized("Port")) {
                    TextField(localized("Port"), text: $port).keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                }
                Picker(localized("Connection security"), selection: $security) {
                    Text("TLS").tag(SmtpSecurity.implicitTLS)
                    Text("STARTTLS").tag(SmtpSecurity.startTLS)
                }
            }
            Section {
                LabeledContent(localized("Username")) {
                    TextField(localized("Username"), text: $username)
                }
                LabeledContent(localized("Password")) {
                    SecureField(localized("Password"), text: $password)
                }
            } footer: {
                Text(localized("Credentials aren’t saved on this device or returned after you connect."))
            }
            Section {
                Button(localized("Check settings")) { run(save: false) }
                    .accessibilityIdentifier("check-email").disabled(!canCheck)
                Button(localized("Check and use")) { run(save: true) }
                    .accessibilityIdentifier("save-email").disabled(!canCheck)
            } footer: {
                Text(localized("Checking signs in securely without sending a message or changing delivery."))
            }
            Section(localized("Sending domain DNS")) {
                NavigationLink(localized("Check email DNS")) { EmailDNSCheckView() }
                    .accessibilityIdentifier("email-dns-check")
                NavigationLink(localized("DNS records")) { DNSManagementView() }
                    .accessibilityIdentifier("email-dns")
                Text(localized("Copy only the exact records supplied by your email provider. SMTP authentication does not verify DNS or delivery. Preserve existing senders, DKIM selectors, DMARC and inbox routing."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let error {
                Text(error).foregroundStyle(.secondary).accessibilityIdentifier("email-error")
                if settings == nil { Button(localized("Try again")) { Task { await load() } } }
            }
        }
        .accessibilityIdentifier("email-form")
        .allowsHitTesting(operation == nil)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(localized("Email delivery")).navigationBarTitleDisplayMode(.inline)
        .task(id: state.sessionAuthorizationContextID) {
            if readContext != state.sessionAuthorizationContextID {
                settings = nil; sender = ""; host = ""; port = "465"; security = .implicitTLS
                readContext = state.sessionAuthorizationContextID
            }
            clear(); await load()
        }
        .onChange(of: [sender, host, port, security.rawValue, username, password]) { _, _ in
            if operation == nil && (!username.isEmpty || !password.isEmpty) { notice = nil }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active && !state.showsRecoveryEmail { clear() } }
        .onDisappear { clear() }
    }

    private var canCheck: Bool {
        settings != nil && sender.contains("@") && sender.utf8.count <= 254 &&
        !host.isEmpty && host.utf8.count <= 253 && (UInt16(port) ?? 0) > 0 &&
        !username.isEmpty && username.utf8.count <= 512 && !password.isEmpty && password.utf8.count <= 1024
    }
    private func clear() {
        operation?.cancel(); operation = nil
        username = ""; password = ""; notice = nil
    }
    private func load() async {
        let context = state.sessionAuthorizationContextID
        let draft = [sender, host, port, security.rawValue]
        let fillSavedValues = settings == nil
        error = nil
        do {
            let value = try await state.communityEmail()
            try Task.checkCancellation()
            guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
            settings = value
            if fillSavedValues, draft == [sender, host, port, security.rawValue] {
                sender = value.smtp?.sender ?? ""; host = value.smtp?.host ?? ""
                port = String(value.smtp?.port ?? 465); security = value.smtp?.security ?? .implicitTLS
            }
        } catch {
            guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { settings = nil; clear() }
            self.error = localized("Email settings are unavailable. Check your access and try again.")
        }
    }
    private func run(save: Bool) {
        if state.isPendingFounder { state.activatesManager = true; state.showsRecoveryEmail = true; return }
        guard canCheck, operation == nil, let number = UInt16(port) else { return }
        error = nil; notice = nil
        let input = AccountEmailInput(endpoint: .init(sender: sender, host: host, port: number, security: security),
            credentials: .init(username: username, password: password))
        let context = state.sessionAuthorizationContextID
        operation = Task {
            do {
                if save {
                    let value = try await state.saveCommunityEmail(input)
                    try Task.checkCancellation()
                    guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                    settings = value; username = ""; password = ""
                } else { try await state.checkCommunityEmail(input) }
                try Task.checkCancellation()
                guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                notice = save ? localized("Your mail server is connected.") : localized("The check passed. Delivery is unchanged.")
            } catch {
                guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
                if let failure = error as? BasstokAPIError, failure.status == 401 || failure.status == 403 {
                    settings = nil; clear()
                }
                self.error = localized("Couldn’t verify or save these settings. Check your mail server and try again.")
            }
            guard !Task.isCancelled else { return }
            operation = nil
        }
    }
}


private struct EmailDNSCheckView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var claims: [DNSClaim] = []
    @State private var claimID = ""
    @State private var name = ""
    @State private var type = "TXT"
    @State private var value = ""
    @State private var priority = ""
    @State private var notice: String?
    @State private var loaded = false
    @State private var readContext: UUID?
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Text(localized("Compare one exact TXT, CNAME or MX record from your email provider with a current DNS lookup. Enter TXT values without surrounding DNS quotes."))
                Text(localized("DNS may be cached. A match does not confirm provider approval, SMTP delivery, or every required email record. Nothing is changed."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if loaded && claims.isEmpty {
                Text(localized("Verify a domain in DNS settings before checking its records."))
                NavigationLink(localized("DNS records")) { DNSManagementView() }
            } else {
                Section {
                    Picker(localized("Domain name"), selection: $claimID) {
                        if !loaded { Text("—").tag("") }
                        ForEach(claims) { Text($0.apex).tag($0.id) }
                    }
                    LabeledContent(localized("Record name")) {
                        TextField(localized("Record name"), text: $name)
                    }
                    Picker(localized("Type"), selection: $type) {
                        ForEach(["TXT", "CNAME", "MX"], id: \.self) { Text($0).tag($0) }
                    }
                    LabeledContent(localized("Value")) {
                        TextField(localized("Value"), text: $value, axis: .vertical)
                            .lineLimit(2...6)
                    }
                    if type == "MX" {
                        LabeledContent(localized("Priority")) {
                            TextField(localized("Priority (MX only)"), text: $priority).keyboardType(.numberPad)
                        }
                    }
                    Button(localized("Check email DNS")) { check() }
                        .disabled(!loaded || claimID.isEmpty || name.isEmpty || name.utf8.count > 253 || value.isEmpty || value.utf8.count > 4080 ||
                            (type == "MX" && UInt16(priority) == nil))
                        .accessibilityIdentifier("check-email-dns")
                }.allowsHitTesting(operation == nil)
            }
            if let notice {
                Text(notice).accessibilityIdentifier("email-dns-result")
                if !loaded { Button(localized("Try again")) { Task { await load() } } }
            }
        }
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .navigationTitle(localized("Check email DNS"))
        .task(id: state.sessionAuthorizationContextID) {
            if readContext != state.sessionAuthorizationContextID {
                loaded = false; claims = []; claimID = ""; name = ""; value = ""; priority = ""
                readContext = state.sessionAuthorizationContextID
            }
            clear(); await load()
        }
        .onChange(of: [claimID, name, type, value, priority]) { _, _ in notice = nil }
        .onChange(of: scenePhase) { _, phase in if phase != .active { clear() } }
        .onDisappear { clear() }
    }

    private func clear() { operation?.cancel(); operation = nil; notice = nil }
    private func load() async {
        let context = state.sessionAuthorizationContextID
        do {
            let result = try await state.dnsClaims()
            try Task.checkCancellation()
            guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
            claims = result.claims.filter { $0.state != .pending }
            if !claims.contains(where: { $0.id == claimID }) { claimID = claims.first?.id ?? "" }
            loaded = true
        } catch {
            guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { loaded = false; claims = []; claimID = "" }
            notice = localized("DNS could not be checked. Try again later.")
        }
    }
    private func check() {
        do { try state.requireManagerActivation() } catch { return }
        guard operation == nil, let claim = claims.first(where: { $0.id == claimID }) else { return }
        let input = EmailDNSCheck(claim_id: claim.id, generation: claim.generation,
            record: .init(name: name, type: type, value: value, priority: type == "MX" ? UInt16(priority) : nil))
        let context = state.sessionAuthorizationContextID
        notice = nil
        operation = Task {
            do {
                let result = try await state.checkEmailDNS(input, context: context)
                try Task.checkCancellation()
                guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                notice = result.status.message
            } catch {
                guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
                if let failure = error as? BasstokAPIError, [401, 403, 404, 409].contains(failure.status) {
                    claims = []; loaded = false
                }
                notice = localized("Check the record details and your domain access, then try again.")
            }
            guard !Task.isCancelled else { return }
            operation = nil
        }
    }
}

// Checking is separate from the
// deliberate durable move. Credentials never enter drafts or the outbox.
private struct StorageManagementView: View {
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var storage: AccountStorage?
    @State private var readContext: UUID?
    @State private var endpoint = ""
    @State private var region = ""
    @State private var bucket = ""
    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var sessionToken = ""
    @State private var error: String?
    @State private var verified = false
    @State private var confirmMove = false
    @State private var checkTask: Task<Void, Never>?
    private enum Field { case endpoint, region, bucket, accessKey, secretKey, sessionToken }
    @FocusState private var editing: Field?

    var body: some View {
        Form {
            Section(localized("Current storage")) {
                if let storage {
                    Text(storage.custody == .managed ? localized("Managed by Basstok") :
                        storage.custody == .transferring ? localized("Moving to your bucket") : localized("Your bucket"))
                        .fixedSize(horizontal: false, vertical: true)
                } else { LabeledContent(localized("Storage"), value: "—") }
                if let target = storage?.target {
                    LabeledContent(localized("Bucket"), value: target.bucket)
                    LabeledContent(localized("Region"), value: target.region)
                    Text(target.endpoint).font(.footnote).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            if let transfer = storage?.transfer {
                Section {
                    Text(localized("Community activity is paused while your data moves. You can leave this screen."))
                    Text(localized("{0} copied", ByteCountFormatter.string(fromByteCount: Int64(clamping: transfer.bytesCopied), countStyle: .file)))
                        .foregroundStyle(.secondary).accessibilityIdentifier("storage-progress")
                    Button(localized("Refresh status")) { Task { await load() } }
                        .accessibilityIdentifier("refresh-storage")
                    Button(localized("Resume transfer")) { run(.resume) }
                        .accessibilityIdentifier("resume-storage")
                } footer: { Text(localized("If the move was interrupted, check your bucket’s access and resume. Already copied data is kept.")) }
            } else {
                if storage == nil || storage?.custody == .managed {
                    Section {
                        LabeledContent(localized("Endpoint URL")) {
                            TextField(localized("Endpoint URL"), text: $endpoint)
                                .focused($editing, equals: .endpoint)
                                .submitLabel(.next).onSubmit { editing = .region }
                                .keyboardType(.URL).accessibilityIdentifier("storage-endpoint")
                        }
                        LabeledContent(localized("Region")) {
                            TextField(localized("Region"), text: $region)
                                .focused($editing, equals: .region)
                                .submitLabel(.next).onSubmit { editing = .bucket }
                                .accessibilityIdentifier("storage-region")
                        }
                        LabeledContent(localized("Bucket name")) {
                            TextField(localized("Bucket name"), text: $bucket)
                                .focused($editing, equals: .bucket)
                                .submitLabel(.next).onSubmit { editing = .accessKey }
                                .accessibilityIdentifier("storage-bucket")
                        }
                    } header: { Text(localized("S3-compatible bucket")) }
                    footer: { Text(localized("Check your connection without moving community data. The check creates and removes temporary test data.")) }
                }
                Section {
                    LabeledContent(localized("Access key ID")) {
                        TextField(localized("Access key ID"), text: $accessKey)
                            .keyboardType(.asciiCapable).textContentType(nil)
                            .focused($editing, equals: .accessKey)
                            .submitLabel(.next).onSubmit { editing = .secretKey }
                            .accessibilityIdentifier("storage-access-key")
                    }
                    LabeledContent(localized("Secret access key")) {
                        SecureField(localized("Secret access key"), text: $secretKey)
                            .keyboardType(.asciiCapable).textContentType(nil)
                            .focused($editing, equals: .secretKey)
                            .submitLabel(.done).onSubmit { editing = nil }
                            .accessibilityIdentifier("storage-secret-key")
                    }
                    DisclosureGroup(localized("Temporary credentials")) {
                        LabeledContent(localized("Session token")) {
                            SecureField(localized("Session token"), text: $sessionToken)
                                .keyboardType(.asciiCapable).textContentType(nil)
                                .focused($editing, equals: .sessionToken)
                                .submitLabel(.done).onSubmit { editing = nil }
                                .accessibilityIdentifier("storage-session-token")
                        }
                    }
                } header: { Text(localized("Access")) }
                footer: { Text(localized("Use credentials dedicated to this bucket. They aren’t saved on your device. Basstok retains them privately only when you move your community.")) }
                .privacySensitive()
                Section {
                    Button(localized("Check bucket")) { run(.check) }
                    .disabled(!canCheck)
                    .accessibilityIdentifier("check-storage")
                    if verified {
                        SwiftUI.Label {
                            Text(localized("Bucket check passed")).fixedSize(horizontal: false, vertical: true)
                        } icon: { Image(systemName: "checkmark.circle.fill") }
                            .foregroundStyle(.green).accessibilityIdentifier("storage-verified")
                        Text(localized("Your current storage is unchanged.")).foregroundStyle(.secondary)
                        if storage?.custody == .managed {
                            Button(localized("Move community…")) { confirmMove = true }
                                .accessibilityIdentifier("activate-storage")
                        }
                    }
                } footer: {
                    Text(localized("Your provider manages cleanup of unfinished uploads. Keep completed community data; don’t apply expiry rules to it."))
                }
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.secondary).accessibilityIdentifier("storage-error")
                    if storage == nil { Button(localized("Try again")) { Task { await load() } } }
                }
            }
            Section {
                Link(localized("Bucket requirements"), destination: URL(string: "https://github.com/basstok/storage")!)
            }
        }
        .accessibilityIdentifier("storage-form")
        .allowsHitTesting(checkTask == nil)
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(localized("Data and storage")).navigationBarTitleDisplayMode(.inline)
        .alert(localized("Move your community?"), isPresented: $confirmMove) {
            Button(localized("Move community")) { run(.move) }
            Button(localized("Not now"), role: .cancel) { }
        } message: {
            Text(localized("Your community will pause while its data moves to {0}. Unfinished uploads may need to be started again. The move continues if you close Basstok.", bucket))
        }
        .task(id: state.sessionAuthorizationContextID) {
            if readContext != state.sessionAuthorizationContextID {
                storage = nil; endpoint = ""; region = ""; bucket = ""
                readContext = state.sessionAuthorizationContextID
            }
            clear(); await load()
        }
        .onChange(of: [endpoint, region, bucket, accessKey, secretKey, sessionToken]) { _, _ in
            if storage != nil { verified = false; error = nil }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active && !state.showsRecoveryEmail { clear() } }
        .onDisappear { clear() }
    }

    private var canCheck: Bool {
        storage != nil && endpoint.hasPrefix("https://") && !region.isEmpty && bucket.count >= 3 &&
            !accessKey.isEmpty && !secretKey.isEmpty && endpoint.utf8.count <= 2048 &&
            region.utf8.count <= 64 && bucket.utf8.count <= 63 && accessKey.utf8.count <= 256 &&
            secretKey.utf8.count <= 1024 && sessionToken.utf8.count <= 4096
    }

    private func clear() {
        checkTask?.cancel(); checkTask = nil
        accessKey = ""; secretKey = ""; sessionToken = ""
        verified = false; editing = nil; confirmMove = false
    }

    private func load() async {
        let context = state.sessionAuthorizationContextID
        let draft = [endpoint, region, bucket]
        let fillSavedValues = storage == nil
        error = nil
        do {
            let value = try await state.accountStorage()
            try Task.checkCancellation()
            guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
            storage = value
            if fillSavedValues, draft == [endpoint, region, bucket] {
                endpoint = value.target?.endpoint ?? ""
                region = value.target?.region ?? ""
                bucket = value.target?.bucket ?? ""
            }
        } catch is CancellationError { }
        catch {
            guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { storage = nil; clear() }
            self.error = localized("Storage is unavailable. Check your access and try again.")
        }
    }

    private enum StorageAction { case check, move, resume }

    private func run(_ action: StorageAction) {
        if state.isPendingFounder { state.activatesManager = true; state.showsRecoveryEmail = true; return }
        guard storage != nil, (action == .resume || canCheck), checkTask == nil else { return }
        editing = nil; error = nil
        if action != .check { verified = false }
        let input = CustomerStorageInput(target: .init(endpoint: endpoint, region: region, bucket: bucket),
            credentials: .init(accessKeyID: accessKey, secretAccessKey: secretKey,
                               sessionToken: sessionToken.isEmpty ? nil : sessionToken))
        let context = state.sessionAuthorizationContextID
        checkTask = Task {
            do {
                switch action {
                case .check:
                    try await state.checkAccountStorage(input)
                case .move:
                    let value = try await state.activateAccountStorage(input)
                    try Task.checkCancellation()
                    guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                    storage = value
                case .resume:
                    let value = try await state.resumeAccountStorage()
                    try Task.checkCancellation()
                    guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                    storage = value
                }
                try Task.checkCancellation()
                guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                verified = action == .check
                if action != .check { accessKey = ""; secretKey = ""; sessionToken = "" }
            } catch {
                guard !Task.isCancelled, context == state.sessionAuthorizationContextID else { return }
                verified = false
                if let failure = error as? BasstokAPIError, failure.status == 401 || failure.status == 403 {
                    storage = nil; clear()
                    self.error = localized("Storage is unavailable. Check your access and try again.")
                } else {
                    self.error = action == .check
                        ? localized("Couldn’t verify this bucket. Check its address, credentials and access, then try again.")
                        : localized("Check storage status before trying again. A move already started continues without this screen.")
                    if action != .check, let value = try? await state.accountStorage(), !Task.isCancelled {
                        guard context == state.sessionAuthorizationContextID, !state.accountPresentationUnavailable else { return }
                        storage = value
                    }
                }
            }
            checkTask = nil
        }
    }
}


// Native and connected-community callers share
// AvatarView's image/initials rendering; resource-specific reads stay typed.
struct AccountCommunityImage: View {
    @Environment(AppState.self) private var state
    let account: Account
    var size: CGFloat = AvatarLayout.listSize

    private struct Read: Hashable {
        let accountID: String
        let assetID: String?
        let authorization: UUID
        let revision: UInt64
        let pixels: Int
    }

    var body: some View {
        let pixels = min(1024, max(1, Int(ceil(size * 3))))
        AvatarView(name: !state.isCommunityContext && state.connection?.accountID == account.id
            ? personalSiteTitle(account, in: state) : account.name, identity: "account:\(account.id)", size: size,
            shape: .roundedSquare, image: state.cachedCommunityPicture(account, maximumPixels: 1), fallback: .forum)
            .task(id: Read(accountID: account.id, assetID: account.pictureAssetID,
                authorization: state.sessionAuthorizationContextID,
                revision: state.personalPresentation.revision, pixels: pixels)) {
                _ = await state.communityPictureImage(account, maximumPixels: pixels)
            }
    }
}

// One optional editing workspace, used by both the new-community action and
// Administration. Photos and the existing square crop only prepare a draft;
// Done is the deliberate, server-authorized publication action.
struct CommunityPictureEditor: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let account: Account
    var saved: @MainActor (Account) -> Void = { _ in }
    @State private var current: Account
    @State private var draft: Draft = .unchanged
    @State private var photoEditing = MediaLibraryEditing()
    @State private var loading = true
    @State private var busy = false
    @State private var error: String?
    @State private var operation: Task<Void, Never>?

    private enum Draft {
        case unchanged
        case photo(Data, CGImage)
        case removed
    }

    init(account: Account, saved: @escaping @MainActor (Account) -> Void = { _ in }) {
        self.account = account
        self.saved = saved
        _current = State(initialValue: account)
    }

    private var hasChange: Bool {
        if case .unchanged = draft { return false }
        return true
    }

    private var hasPhoto: Bool {
        switch draft {
        case .photo: true
        case .removed: false
        case .unchanged: current.pictureAssetID != nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        Group {
                            switch draft {
                            case .unchanged: AccountCommunityImage(account: current, size: 96)
                            case .photo(_, let image):
                                AvatarView(name: state.isCommunityContext ? current.name : personalSiteTitle(current, in: state),
                                    identity: "account:\(current.id)", size: 96,
                                    shape: .roundedSquare, image: image)
                            case .removed:
                                AvatarView(name: state.isCommunityContext ? current.name : personalSiteTitle(current, in: state),
                                    identity: "account:\(current.id)", size: 96,
                                    shape: .roundedSquare, fallback: .forum)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(localized("Community photo"))
                        .accessibilityValue(localized(hasPhoto ? "Photo selected" : "Illustration"))
                        .accessibilityIdentifier("community-picture-preview")
                        .padding(.vertical)
                        Spacer()
                    }
                    Button(localized(hasPhoto ? "Change Photo" : "Add Photo")) {
                        photoEditing.choose(state: state, purpose: .avatar)
                    }
                    .accessibilityIdentifier("community-picture-library")
                    if hasPhoto {
                        Button(localized("Remove Photo"), role: .destructive) { draft = .removed; error = nil }
                            .accessibilityIdentifier("community-picture-remove")
                    }
                }
                .disabled(loading)
                if let error {
                    Section {
                        Text(error).foregroundStyle(.secondary)
                        if loading {
                            Button(localized("Try again")) { Task { await load() } }
                        }
                    }
                }
            }
            .disabled(state.member?.systemLabels.contains(.manager) != true).allowsHitTesting(!busy)
            .navigationTitle(localized(state.isCommunityContext ? "Community Photo" : "Channel Photo"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Cancel")) { dismiss() }.allowsHitTesting(!busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Done")) { save() }
                        .disabled(loading || !hasChange || state.member?.systemLabels.contains(.manager) != true)
                        .accessibilityIdentifier("community-picture-done")
                }
            }
            .modifier(MediaLibraryEditor(editor: photoEditing, purpose: .avatar) { media, fence in
                guard case .photo(let data) = media, state.canPublishPresentation(fence),
                      !state.accountPresentationUnavailable, state.connection?.accountID == account.id,
                      let image = attachmentThumbnail(data, maximumPixelSize: 384) else { return }
                draft = .photo(data, image)
                error = nil
            })
            .modifier(MediaEditingWorkspace())
        }
        .interactiveDismissDisabled(busy)
        .task { await load() }
        .onChange(of: state.sessionAuthorizationContextID) { dismiss() }
        .onChange(of: state.accountPresentationUnavailable) { _, unavailable in if unavailable { dismiss() } }
        .onDisappear { operation?.cancel(); operation = nil; photoEditing.cancel(); draft = .unchanged }
    }

    @MainActor private func load() async {
        let fence = state.presentationPublicationFence()
        do {
            let value = try await state.managedCommunityPicture(accountID: account.id)
            guard !Task.isCancelled, state.canPublishPresentation(fence), !state.accountPresentationUnavailable else { return }
            current = value
            loading = false
            error = nil
        } catch is CancellationError {} catch {
            guard state.canPublishPresentation(fence), !state.accountPresentationUnavailable else { return }
            self.error = localized("Couldn’t load the community photo. Try again.")
        }
    }

    @MainActor private func save() {
        guard !loading, !busy, hasChange else { return }
        let data: Data?
        switch draft {
        case .unchanged: return
        case .photo(let value, _): data = value
        case .removed: data = nil
        }
        let fence = state.presentationPublicationFence()
        busy = true
        error = nil
        operation = Task {
            defer { busy = false; operation = nil }
            do {
                let value = try await state.updateCommunityPicture(accountID: account.id, data: data)
                guard !Task.isCancelled, state.canPublishPresentation(fence), !state.accountPresentationUnavailable else { return }
                saved(value)
                dismiss()
            } catch is CancellationError {} catch {
                guard state.canPublishPresentation(fence), !state.accountPresentationUnavailable else { return }
                self.error = localized("Couldn’t save the community photo. Try again.")
            }
        }
    }
}
