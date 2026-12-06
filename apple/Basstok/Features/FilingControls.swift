import SwiftUI


// Shared controls only: callers retain their typed targets, consent and mutations.
struct NativeFilingButton: View {
    let presentation: NativeFilingPresentation
    var role: ButtonRole? = nil
    var selectionToolbar = false
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            if selectionToolbar {
                NativeFilingToolbarLabel(title: presentation.title, symbol: presentation.symbol)
            } else {
                SwiftUI.Label(presentation.title, systemImage: presentation.symbol)
            }
        }
        .tint(presentation.tint)
        .accessibilityLabel(presentation.title)
    }
}

// A semantic Label is extracted as an icon-only native toolbar item on iOS.
// Keep the explicitly requested written title in the shared rendered content.
struct NativeFilingToolbarLabel: View {
    let title: String
    let symbol: String

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.body)
            Text(title).font(.caption).multilineTextAlignment(.center)
        }
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
    }
}

// Use the navigation bar's native text action, including its platform appearance.
struct NativeFilingSelectionButton: ToolbarContent {
    @Binding var editMode: EditMode
    let accessibilityIdentifier: String

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(localized(editMode.isEditing ? "Done" : "Select")) {
                withAnimation { editMode = editMode.isEditing ? .inactive : .active }
            }
            .accessibilityIdentifier(accessibilityIdentifier)
        }
    }
}
