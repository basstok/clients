import SwiftUI

// The same public material and installed-OS glass treatment serves Phone's
// controls and in-call keypad. It does not recreate a newer OS on iOS 18.
struct PhoneCallButtonSurface: ViewModifier {
    var selected = false
    var tint: Color? = nil

    @ViewBuilder func body(content: Self.Content) -> some View {
        if let tint { content.background(tint, in: Circle()) }
        else if selected { content.background(Color(uiColor: .label), in: Circle()) }
        else if #available(iOS 26.0, *) { content.glassEffect(.regular.interactive(), in: Circle()) }
        else { content.background(.regularMaterial, in: Circle()) }
    }
}


struct PhoneKeypad: View {
    @Environment(\.scenePhase) private var scenePhase
    let phone: ForegroundPhone
    let close: () -> Void
    @State private var failed = false
    @State private var attempt: UUID?
    @State private var digits = ""
    private let rows = [["1", "2", "3"], ["4", "5", "6"], ["7", "8", "9"], ["*", "0", "#"]]
    private let letters = ["2": "ABC", "3": "DEF", "4": "GHI", "5": "JKL", "6": "MNO",
                           "7": "PQRS", "8": "TUV", "9": "WXYZ", "0": "+"]

    var body: some View {
        VStack(spacing: 12) {
            Text(verbatim: digits.isEmpty ? " " : digits)
                .font(.largeTitle).lineLimit(1).minimumScaleFactor(0.5)
                .frame(height: 40).accessibilityIdentifier("phone-keypad-digits")
            if !phone.keypadAvailable {
                Text(localized("The keypad is unavailable for this call."))
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Grid(horizontalSpacing: 44, verticalSpacing: 12) {
                ForEach(rows, id: \.self) { row in
                    GridRow {
                        ForEach(row, id: \.self) { digit in
                            Button { sendDigit(digit) } label: {
                                VStack(spacing: 0) {
                                    Text(verbatim: digit).font(.system(size: digit == "*" ? 44 : 36, weight: .regular))
                                    Text(verbatim: letters[digit] ?? " ")
                                        .font(.system(size: 10, weight: .semibold)).tracking(2)
                                        .accessibilityHidden(true)
                                }
                                .frame(width: 76, height: 76)
                                .modifier(PhoneCallButtonSurface())
                            }
                            .buttonStyle(.plain)
                            .disabled(attempt == nil || phone.keypadAttempt != attempt)
                            .accessibilityLabel(digit == "*" ? localized("Asterisk") : digit == "#" ? localized("Number sign") : digit)
                            .accessibilityIdentifier("phone-keypad-" + digit)
                        }
                    }
                }
            }
        }
        .alert(localized("Couldn’t send the keypress"), isPresented: $failed) {
            Button(localized("OK"), role: .cancel) {}
        } message: {
            Text(localized("Wait a moment before trying again. The call has not ended."))
        }
        .onAppear { attempt = phone.liveAttempt }
        .onChange(of: phone.liveAttempt) { _, identity in if identity != attempt { closeKeypad() } }
        .onChange(of: phone.live) { _, live in if !live { closeKeypad() } }
        .onChange(of: phone.keypadAvailable) { _, available in if !available { failed = false; digits = "" } }
        .onChange(of: scenePhase) { _, phase in if phase != .active { closeKeypad() } }
        .onDisappear { failed = false; attempt = nil; digits = "" }
    }

    private func closeKeypad() {
        failed = false; attempt = nil; digits = ""
        close()
    }

    private func sendDigit(_ digit: String) {
        guard let attempt else { return }
        Task {
            let accepted = await phone.sendDigits(digit, attemptID: attempt)
            guard phone.keypadAttempt == attempt, scenePhase == .active else { return }
            if accepted { digits = String((digits + digit).suffix(16)) }
            else { failed = true }
        }
    }
}
