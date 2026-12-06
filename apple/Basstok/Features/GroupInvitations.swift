import SwiftUI

struct GroupInvitationsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let admittedScope: PersonalPresentation.Scope
    @State private var invitations: [MembershipInvitation] = []
    @State private var issued: IssuedMembershipInvitation?
    @State private var busy = false
    @State private var failed = false
    @State private var unconfirmed = false
    @State private var active = true
    @State private var operation: Task<Void, Never>?
    private var current: Bool { active && admittedScope == state.personalPresentationScope && state.canManageGroupInvitations }

    var body: some View {
        NavigationStack {
            Form {
                if current {
                    Section {
                        Text(localized("Invitations let people join this private group. They expire after seven days."))
                        Button(localized("Create invitation"), systemImage: "person.badge.plus") { issue() }
                            .disabled(unconfirmed || invitations.filter { $0.expiry > Date() }.count >= 64)
                            .accessibilityIdentifier("group-invitation-issue")
                    } footer: {
                        Text(localized("A link is shown only when created. If you lose it, revoke its entry and create another. Revocation stops new joins, not existing members."))
                    }
                    if let issued, let origin = state.connection?.baseURL {
                        Section(localized("New private invitation")) {
                            ShareLink(item: GroupInvitationLink(origin: origin, token: issued.token).url,
                                subject: Text(localized("Private group invitation")),
                                message: Text(localized("Use Basstok to review this private group invitation. Joining is your choice."))) {
                                SwiftUI.Label(localized("Share private invitation"), systemImage: "square.and.arrow.up")
                            }.accessibilityIdentifier("group-invitation-share")
                            LabeledContent(localized("Expires")) {
                                Text(issued.invitation.expiry, format: .dateTime).foregroundStyle(.secondary)
                            }
                            Button(localized("Hide link")) { self.issued = nil }
                        }
                    }
                    Section(localized("Invitations")) {
                        ForEach(invitations) { invitation in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(localized("Expires"))
                                    Text(invitation.expiry, format: .dateTime).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(localized("Revoke"), role: .destructive) { revoke(invitation.id) }
                                    .allowsHitTesting(!busy).accessibilityIdentifier("group-invitation-revoke-" + invitation.id)
                            }
                        }
                    }
                    if failed {
                        Text(localized(unconfirmed ? "Invitation creation wasn’t confirmed. Refresh the list before creating another. A lost link cannot be recovered." :
                            "Couldn’t update invitations. Try refreshing the list.")).foregroundStyle(.secondary)
                            .accessibilityIdentifier("group-invitations-error")
                    }
                    Button(localized("Refresh")) { Task { await load() } }.allowsHitTesting(!busy)
                        .accessibilityIdentifier("group-invitations-refresh")
                }
            }
            .navigationTitle(localized("Invitations")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(localized("Done")) { dismiss() } } }
        }
        .task { await load() }
        .onChange(of: state.personalPresentationScope) { clear(); dismiss() }
        .onChange(of: state.canManageGroupInvitations) { if !current { clear(); dismiss() } }
        .onDisappear { active = false; operation?.cancel(); clear() }
    }

    private func clear() { issued = nil; invitations = [] }
    private func load() async {
        guard current, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await state.membershipInvitations()
            guard current, !Task.isCancelled else { return }
            invitations = result; failed = false; unconfirmed = false
        } catch { if current && !Task.isCancelled { failed = true } }
    }
    private func issue() {
        guard current, !busy, !unconfirmed else { return }
        busy = true; issued = nil
        operation = Task {
            defer { busy = false }
            guard current, !Task.isCancelled else { return }
            do {
                let result = try await state.issueMembershipInvitation()
                guard current, !Task.isCancelled else { return }
                issued = result
                invitations.append(result.invitation)
                failed = false
            } catch { if current && !Task.isCancelled { failed = true; unconfirmed = true } }
        }
    }
    private func revoke(_ id: String) {
        guard current, !busy else { return }
        busy = true
        if issued?.invitation.id == id { issued = nil }
        operation = Task {
            defer { busy = false }
            guard current, !Task.isCancelled else { return }
            do {
                try await state.revokeMembershipInvitation(id)
                guard current, !Task.isCancelled else { return }
                invitations.removeAll { $0.id == id }; failed = false
            } catch { if current && !Task.isCancelled { failed = true } }
        }
    }
}

struct GroupInvitationJoinView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let link: GroupInvitationLink
    @State private var prepared: PreparedGroupInvitation?
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(prepared?.target.account?.name ?? link.origin.host ?? localized("Private group"))
                        .font(.headline).accessibilityIdentifier("group-invitation-target")
                    Text(verbatim: link.origin.absoluteString).foregroundStyle(.secondary)
                    Text(localized("This is a private group invitation. Opening the link doesn’t join the group."))
                    Button(localized(prepared?.restoresMembership == true ? "Open existing membership" : "Join group")) {
                        if let prepared { accept(prepared) }
                    }
                    .disabled(prepared == nil)
                    .accessibilityIdentifier("group-invitation-join")
                    if failed {
                        Text(localized("Couldn’t open this invitation. It may have expired or been revoked. Your existing access is unchanged."))
                            .foregroundStyle(.secondary).accessibilityIdentifier("group-invitation-error")
                        Button(localized("Review group")) { Task { await prepare() } }.allowsHitTesting(!busy)
                    }
                }
            }
            .navigationTitle(localized("Private invitation")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button(localized("Cancel")) { state.dismissGroupInvitation(); dismiss() }.allowsHitTesting(!state.joiningGroupInvitation)
            } }
        }
        .interactiveDismissDisabled(state.joiningGroupInvitation)
        .task(id: state.personalPresentationScope) { prepared = nil; await prepare() }
    }
    private func prepare() async {
        failed = false
        do { prepared = try await state.prepareGroupInvitation(link) }
        catch { if !Task.isCancelled { prepared = nil; failed = true } }
    }
    private func accept(_ prepared: PreparedGroupInvitation) {
        guard !busy else { return }
        busy = true; failed = false
        Task {
            defer { busy = false }
            do {
                try await state.acceptGroupInvitation(prepared)
                if state.groupInvitation == nil { dismiss() }
                else { failed = true }
            } catch { if !(error is CancellationError) { failed = true } }
        }
    }
}
