import SwiftUI

extension AccountUsage {
    var callingDescription: String? {
        current?.callingMinutesAvailable.map(Self.minutes)
    }
}

// A paid plan alone supplies no SMS quantity.
func smsUsageDescription(_ status: ManagedSMSState?) -> String {
    guard let remaining = status?.messagesAvailable else { return localized("Not reported") }
    return localized("{0} SMS remaining", String(remaining))
}


// A sheet keeps the originating Fax workspace and its unsent document in place.
struct AccountUsageButton: View {
    @Environment(AppState.self) private var state
    @State private var presented = false

    var body: some View {
        if state.isAuthenticated, !state.isCommunityContext, !state.accountPresentationUnavailable,
           state.memberSafety?.canUseManagedPhone == true {
            Button(localized("Usage"), systemImage: "chart.bar") { presented = true }
                .accessibilityIdentifier("account-usage-details")
                .sheet(isPresented: $presented) {
                    NavigationStack {
                        AccountUsageView(service: .fax).id(state.sessionAuthorizationContextID)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(localized("Done")) { presented = false }
                                        .accessibilityIdentifier("usage-close")
                                }
                            }
                    }
                }
                .onChange(of: state.personalPresentationScope) { presented = false }
                .onChange(of: state.sessionAuthorizationContextID) { presented = false }
                .onChange(of: state.selectedTab) { presented = false }
        }
    }
}


struct AccountUsageView: View {
    enum Service { case phone, fax }
    var service: Service = .phone
    @Environment(AppState.self) private var state
    @Environment(\.scenePhase) private var scenePhase
    @State private var usage: AccountUsage?
    @State private var usageScope: PersonalPresentation.Scope?
    @State private var sms: ManagedSMSState?
    @State private var loading = true
    @State private var denied = false
    @State private var failed = false
    @State private var revision = 0
    @State private var requestID = UUID()

    private var presentedUsage: AccountUsage? {
        guard !denied, !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return nil }
        return (usageScope == state.personalPresentationScope ? usage : nil) ??
            state.personalPresentation.accountUsage(scope: state.personalPresentationScope)
    }

    var body: some View {
        List {
            if state.accountPresentationUnavailable || state.accountAddressUnavailable {
                ContentUnavailableView(localized("Account unavailable"), systemImage: "person.crop.circle.badge.exclamationmark")
            } else if let usage = presentedUsage {
                usageRows(usage)
            } else if denied {
                Text(localized("Only this account’s creator can view its usage."))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if failed {
                ContentUnavailableView {
                    SwiftUI.Label(localized("Couldn’t load usage"), systemImage: "exclamationmark.triangle")
                } actions: {
                    retryButton
                }
                .accessibilityIdentifier("usage-retry")
            } else if loading {
                ProgressView().accessibilityLabel(localized("Loading usage"))
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(localized("Usage"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("account-usage")
        .task(id: "\(state.sessionAuthorizationContextID)-\(revision)") { await load() }
        .refreshable { await load() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { revision &+= 1 } }
        .onChange(of: state.sessionAuthorizationContextID) { clear() }
        .onChange(of: state.personalPresentationScope) { clear(); revision &+= 1 }
        .onChange(of: state.accountPresentationUnavailable) { if state.accountPresentationUnavailable { clear() } }
        .onChange(of: state.accountAddressUnavailable) { if state.accountAddressUnavailable { clear() } }
        .onDisappear { requestID = UUID(); loading = false }
    }

    @ViewBuilder private func usageRows(_ usage: AccountUsage) -> some View {
        if service == .phone {
            callsRows(usage)
            if let remaining = sms?.messagesAvailable {
                Section {
                    LabeledContent(localized("SMS available"), value: localized("{0} SMS remaining", String(remaining)))
                        .accessibilityIdentifier("usage-sms")
                } header: {
                    Text(localized("Text messages")).accessibilityIdentifier("usage-texts-section")
                }
            }
        } else {
            faxRows(usage)
        }
        statusRows(usage)
        if BasstokDistribution.includesPaidOffer,
           usage.current == nil || (service == .phone ? (!usage.callAllowanceAvailable && !usage.sponsoredCalling) : !usage.faxAllowanceAvailable) {
            Section {
                NavigationLink(localized("Review plan")) { AccountPlanView().id(state.sessionAuthorizationContextID) }
                    .accessibilityIdentifier("usage-review-plan")
            }
        }
        if failed { refreshFailure }
    }

    @ViewBuilder private func callsRows(_ usage: AccountUsage) -> some View {
        Section {
            if usage.sponsoredCalling {
                Text(localized("Eligible calls use the carrier balance. Availability depends on the number you call."))
                    .accessibilityIdentifier("usage-sponsored-calling")
            } else {
                LabeledContent(localized("Available"), value: usage.callingDescription ?? localized("Not reported"))
                    .accessibilityIdentifier("usage-calling")
                if usage.current != nil && !usage.callAllowanceAvailable {
                    Text(localized("No calling allowance available")).foregroundStyle(.secondary)
                        .accessibilityIdentifier("usage-exhausted")
                }
            }
        } header: {
            Text(localized("Calls")).accessibilityIdentifier("usage-calls-section")
        }
        Section {
            activityRows(incoming: usage.month.incoming.calls, outgoing: usage.month.outgoing.calls,
                         seconds: usage.month.incoming.callSeconds + usage.month.outgoing.callSeconds)
            if let minutes = usage.month.billedCallMinutes, minutes > 0 || !usage.sponsoredCalling {
                LabeledContent(localized("Billed this month"), value: AccountUsage.minutes(minutes))
            }
        } header: { Text(localized("This Month")) } footer: {
            if !usage.sponsoredCalling && usage.current?.callingMinutesAvailable != nil {
                Text(localized("Answered calls round up to whole minutes. Unanswered calls use none."))
                    .accessibilityIdentifier("usage-minute-rounding")
            }
        }
        ForEach(usage.previousCallActivity.reversed(), id: \.month) { period in
            if let date = period.date {
                Section {
                    activityRows(incoming: period.incomingCalls, outgoing: period.outgoingCalls, seconds: period.connectedSeconds)
                } header: {
                    Text(date.formatted(.dateTime.month(.wide).year().locale(AppLocalization.locale)))
                }
            }
        }
    }

    @ViewBuilder private func activityRows(incoming: UInt64, outgoing: UInt64, seconds: UInt64) -> some View {
        LabeledContent(localized("Outgoing calls"), value: outgoing.formatted())
        LabeledContent(localized("Incoming calls"), value: incoming.formatted())
        LabeledContent(localized("Connected time"), value: Duration.seconds(Int64(seconds)).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(AppLocalization.locale)))
    }

    @ViewBuilder private func faxRows(_ usage: AccountUsage) -> some View {
        Section {
            LabeledContent(localized("Sent pages"), value: usage.month.outgoing.faxPages.formatted())
                .accessibilityIdentifier("usage-fax-sent")
            LabeledContent(localized("Received pages"), value: usage.month.incoming.faxPages.formatted())
            if usage.current != nil && !usage.faxAllowanceAvailable {
                Text(localized("No fax allowance available")).foregroundStyle(.secondary)
                    .accessibilityIdentifier("usage-fax-exhausted")
            }
        } header: {
            Text(localized("This Month")).accessibilityIdentifier("usage-fax-section")
        } footer: {
            Text(localized("Sent pages count submissions, not confirmed delivery. Calls and fax share your allowance."))
        }
    }

    @ViewBuilder private func statusRows(_ usage: AccountUsage) -> some View {
        if usage.reconciliationRequired {
            Section {
                Text(localized("Your allowance needs to be checked before more activity can start."))
                    .accessibilityIdentifier("usage-reconciliation")
            }
        }
        let pending = usage.starter.pendingOperations + (usage.monthly?.pendingOperations ?? 0)
        if pending > 0 || usage.month.earlierPendingOperations > 0 {
            Section {
                if pending > 0 {
                    LabeledContent(localized("Pending activity"), value: pending.formatted())
                        .accessibilityIdentifier("usage-pending-activity")
                }
                if usage.month.earlierPendingOperations > 0 {
                    LabeledContent(localized("From earlier months"), value: usage.month.earlierPendingOperations.formatted())
                }
            } footer: {
                Text(localized("Allowance reserved for unfinished activity is not available to use."))
            }
        }
    }

    private var refreshFailure: some View {
        Section {
            Text(localized("Couldn’t update usage")).foregroundStyle(.secondary)
            retryButton
        }
    }

    private var retryButton: some View {
        Button { revision &+= 1 } label: {
            InlineActionProgressLabel(localized("Try again"), isRunning: loading)
        }
        .disabled(loading)
    }

    private func clear() {
        requestID = UUID()
        usage = nil; usageScope = nil
        sms = nil
        loading = false
        denied = false
        failed = false
    }

    private func load() async {
        guard !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { clear(); return }
        let identity = UUID()
        let context = state.sessionAuthorizationContextID
        requestID = identity
        denied = false
        loading = true
        do {
            let value = try await state.accountUsage()
            try Task.checkCancellation()
            guard requestID == identity, context == state.sessionAuthorizationContextID,
                  !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return }
            usage = value; usageScope = state.personalPresentationScope
            failed = false
            if service == .phone {
                do {
                    let availability = try await state.managedSMS()
                    guard !Task.isCancelled, requestID == identity, context == state.sessionAuthorizationContextID,
                          !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return }
                    sms = availability
                } catch {
                    guard !Task.isCancelled, requestID == identity, context == state.sessionAuthorizationContextID,
                          !state.accountPresentationUnavailable, !state.accountAddressUnavailable else { return }
                    if let failure = error as? BasstokAPIError,
                       failure.isDefinitivePresentationClosure || failure.isAccountAddressUnavailable { sms = nil }
                    else if !isTemporaryPhoneReadFailure(error) { sms = nil }
                }
            }
        } catch {
            guard !Task.isCancelled, requestID == identity, context == state.sessionAuthorizationContextID else { return }
            let failure = error as? BasstokAPIError
            denied = failure?.status == 403 && failure?.code == "usage_denied"
            if let failure, failure.isDefinitivePresentationClosure || failure.isAccountAddressUnavailable {
                usage = nil; sms = nil
            } else if !isTemporaryPhoneReadFailure(error) { usage = nil; sms = nil }
            failed = !denied
        }
        if requestID == identity { loading = false }
    }
}
