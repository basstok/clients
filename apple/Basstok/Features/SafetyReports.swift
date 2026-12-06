import SwiftUI

// Whole-screen reference: Feedback Assistant's report creation and reading
// flow. Basstok supplies its closed reason/details, authorized target and
// resolution instead of bug diagnostics or case-management fields.
struct SafetyReportForm: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let opening: SafetyReportOpening
    @State private var reason = SafetyReportReason.other
    @State private var details = ""
    @State private var sending = false
    @State private var failed = false
    @State private var sent = false

    private var current: Bool {
        state.canPublishPresentation(opening.fence) && state.isAuthenticated && !state.accountPresentationUnavailable
    }

    var body: some View {
        NavigationStack {
            Form {
                if current {
                    Section {
                        LabeledContent(localized("Report"), value: opening.subject.label)
                        Picker(localized("Reason"), selection: $reason) {
                            ForEach(SafetyReportReason.choices, id: \.self) { Text($0.label).tag($0) }
                        }.accessibilityIdentifier("report-reason")
                    }
                    Section {
                        TextField(localized("Additional details"), text: $details, axis: .vertical)
                            .lineLimit(4...8).accessibilityIdentifier("report-details")
                    } header: {
                        Text(localized("Details (Optional)"))
                    } footer: {
                        Text(localized("A moderator can review your report."))
                    }
                    if failed {
                        Section { Text(localized("Couldn’t send the report. Your details are still here.")) }
                    }
                }
            }
            .disabled(sent || !current)
            .allowsHitTesting(!sending)
            .navigationTitle(localized("Report"))
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(localized("Cancel")) { dismiss() }.disabled(sent).allowsHitTesting(!sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(localized("Send")) { send() }
                        .disabled(sent || !current || details.utf8.count > 2000)
                        .accessibilityIdentifier("report-send")
                }
            }
            .interactiveDismissDisabled(sending || sent)
            .alert(localized("Report sent"), isPresented: $sent) {
                Button(localized("OK")) { dismiss() }
            } message: {
                Text(localized("A moderator can now review it."))
            }
        }
        .onChange(of: current) { _, allowed in if !allowed { details = ""; sent = false; dismiss() } }
    }

    private func send() {
        guard !sending, !sent, current else { return }
        sending = true; failed = false
        let submittedReason = reason
        let submittedDetails = details.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await state.submitSafetyReport(opening.subject, reason: submittedReason,
                    details: submittedDetails.isEmpty ? nil : submittedDetails, admittedUnder: opening.fence)
                guard state.canPublishPresentation(opening.fence), !state.accountPresentationUnavailable else { return }
                // This sheet owns its acknowledgement. Publishing on the
                // obscured root while dismissing can lose the alert.
                sent = true
            } catch {
                guard state.canPublishPresentation(opening.fence), !state.accountPresentationUnavailable else { return }
                if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    details = ""
                    dismiss()
                } else {
                    failed = true
                }
            }
            sending = false
        }
    }
}

struct SafetyReportsView: View {
    @Environment(AppState.self) private var state
    let fence: AppState.PresentationPublicationFence
    @State private var reports: [SafetyReport]?
    @State private var offset: UInt64 = 0
    @State private var nextOffset: UInt64?
    @State private var loading = false
    @State private var failed = false
    @State private var denied = false
    @State private var requestID = UUID()

    private var current: Bool { !denied && state.canPublishPresentation(fence) && state.canReviewSafetyReports }

    var body: some View {
        Group {
            if current {
                List {
                    if let reports {
                        if reports.isEmpty {
                            ContentUnavailableView(localized("No open reports"), systemImage: "checkmark.shield",
                                description: Text(localized("New reports will appear here.")))
                        }
                        ForEach(reports) { report in
                            NavigationLink {
                                SafetyReportDetailView(report: report, fence: fence, reviewDenied: $denied) {
                                    Task { await load(0) }
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(report.reason.label).font(.headline)
                                    Text(report.subject.label).foregroundStyle(.secondary)
                                    if let details = report.details { Text(details).lineLimit(2) }
                                    if let date = report.createdAt.basstokDate {
                                        Text(date, style: .date).font(.caption).foregroundStyle(.secondary)
                                    }
                                }.padding(.vertical, 2)
                            }.accessibilityIdentifier("review-report-\(report.id)")
                        }
                        if offset > 0 || nextOffset != nil {
                            Section {
                                if offset > 0 {
                                    Button(localized("Previous")) { Task { await load(offset >= 30 ? offset - 30 : 0) } }
                                }
                                if let nextOffset {
                                    Button(localized("More reports")) { Task { await load(nextOffset) } }
                                }
                            }.allowsHitTesting(!loading)
                        }
                    } else {
                        Section(localized("Open reports")) {
                            LabeledContent(localized("Reports"), value: "—")
                        }
                    }
                    if failed {
                        Section {
                            Text(localized("Couldn’t load reports."))
                            Button(localized("Try Again")) { Task { await load(offset) } }
                        }
                    }
                }
                .refreshable { await load(offset) }
            } else {
                ContentUnavailableView(localized("Reports unavailable"), systemImage: "lock",
                    description: Text(localized("Moderator access is required.")))
            }
        }
        .navigationTitle(localized("Reports"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("safety-reports")
        .task { await load(offset) }
        .onChange(of: current) { _, allowed in
            if !allowed { requestID = UUID(); reports = nil; nextOffset = nil; failed = false }
        }
    }

    private func load(_ requestedOffset: UInt64) async {
        guard current else { return }
        let request = UUID(); requestID = request; loading = true; failed = false
        defer { if requestID == request { loading = false } }
        do {
            let page = try await state.openSafetyReports(offset: requestedOffset, admittedUnder: fence)
            guard current, requestID == request, !Task.isCancelled else { return }
            reports = page.items; offset = requestedOffset; nextOffset = page.nextOffset
        } catch {
            guard current, requestID == request, !Task.isCancelled else { return }
            if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true { denied = true; reports = nil; nextOffset = nil }
            failed = true
        }
    }
}

private struct SafetyReportDetailView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let report: SafetyReport
    let fence: AppState.PresentationPublicationFence
    @Binding var reviewDenied: Bool
    let resolved: () -> Void
    @State private var resolution = ""
    @State private var saving = false
    @State private var failed = false

    private var current: Bool { !reviewDenied && state.canPublishPresentation(fence) && state.canReviewSafetyReports }

    var body: some View {
        Group {
            if current {
                Form {
                    Section {
                        LabeledContent(localized("Reason"), value: report.reason.label)
                        if let date = report.createdAt.basstokDate {
                            LabeledContent(localized("Reported")) { Text(date, style: .date) }
                        }
                        if let details = report.details { Text(details).textSelection(.enabled) }
                    }
                    Section {
                        if let chat = report.subject.personalChatLocator, let accountID = report.reporterAccountID {
                            LabeledContent(localized("Member"), value: accountID + " / " + report.reporterMemberID)
                            LabeledContent(localized("Chat"), value: chat.ownerAccountID + " / " + chat.chatID)
                            if case .personalMessage(_, let messageID) = report.subject {
                                LabeledContent(localized("Message"), value: messageID)
                            }
                        } else {
                            NavigationLink { target } label: {
                                Text(localized("Open {0}", report.subject.label.lowercased()))
                            }.accessibilityIdentifier("report-open-target")
                        }
                    }
                    Section(localized("Resolution note (Optional)")) {
                        TextField(localized("Resolution note"), text: $resolution, axis: .vertical)
                            .lineLimit(3...6).accessibilityIdentifier("report-resolution")
                    }
                    Section {
                        Button(localized("Resolve Report")) { resolve() }
                            .disabled(resolution.utf8.count > 2000)
                            .accessibilityIdentifier("report-resolve")
                        if failed { Text(localized("Couldn’t resolve the report. Try again.")) }
                    }
                }.allowsHitTesting(!saving)
            }
        }
        .navigationTitle(localized("Report"))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: current) { _, allowed in if !allowed { resolution = ""; dismiss() } }
    }

    @ViewBuilder private var target: some View {
        // Existing readers and Engine admission evaluate current target access.
        // A Moderator report never substitutes Chat participation.
        switch report.subject {
        case .content(let id): ContentDetailView(destination: .init(contentID: id, commentID: nil))
        case .comment(let content, let comment): ContentDetailView(destination: .init(contentID: content, commentID: comment))
        case .member(let id): MemberProfileView(memberID: id)
        case .chat(let id):
            if let accountID = fence.connection?.accountID {
                ChatDetailView(destination: .init(chatID: .init(ownerAccountID: accountID, chatID: id), messageID: nil))
            }
        case .message(let chat, let message):
            if let accountID = fence.connection?.accountID {
                ChatDetailView(destination: .init(chatID: .init(ownerAccountID: accountID, chatID: chat), messageID: message))
            }
        case .personalChat, .personalMessage:
            EmptyView()
        }
    }

    private func resolve() {
        guard !saving, current else { return }
        saving = true; failed = false
        let submitted = resolution.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                try await state.resolveSafetyReport(report.id, resolution: submitted.isEmpty ? nil : submitted, admittedUnder: fence)
                guard current else { return }
                resolved(); dismiss()
            } catch {
                guard current else { return }
                if (error as? BasstokAPIError)?.isDefinitivePresentationClosure == true {
                    reviewDenied = true; resolution = ""; dismiss()
                    return
                }
                failed = true
            }
            saving = false
        }
    }
}
