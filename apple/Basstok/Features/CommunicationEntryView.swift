import SwiftUI

struct CommunicationEntryView: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    let request: CommunicationEntryRequest
    @State private var number: String
    @State private var callInfoPath: [KeypadCallInfo] = []

    init(request: CommunicationEntryRequest) {
        self.request = request
        if case .call(let number) = request.target { _number = State(initialValue: number) }
        else { _number = State(initialValue: "") }
    }

    var body: some View {
        Group {
            if request.isCurrent(in: state) {
                switch request.target {
                case .call:
                    NavigationStack(path: $callInfoPath) {
                        KeypadView(number: $number, showCallInfo: { callInfoPath.append($0) })
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("communication-call-review")
                            .navigationTitle(localized("Call"))
                            .navigationBarTitleDisplayMode(.inline)
                            .navigationDestination(for: KeypadCallInfo.self) { KeypadCallInfoView(info: $0) }
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button(localized("Close")) { dismiss() }
                                        .accessibilityIdentifier("communication-call-close")
                                }
                            }
                    }
                case .email(let email):
                    MailboxComposeEntry(initialDraft: MailboxEmailDraft(recipient: email.recipient,
                        subject: email.subject, body: email.body))
                }
            } else { Color.clear }
        }
        .onChange(of: request.isCurrent(in: state)) { _, current in if !current { dismiss() } }
        .onDisappear { number = "" }
    }
}
