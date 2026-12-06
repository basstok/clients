import SwiftUI

struct DependencyNotices: View {
    private var notices: String {
        let text = Bundle.main.url(forResource: "PhoneDependencyNotices", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? localized("Dependency notices could not be loaded.")
        return (text + "\n\n" + PortraitNameCatalogue.notice).components(separatedBy: "\n\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .joined(separator: "\n\n")
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                ForEach(Array(notices.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .font(.footnote).foregroundStyle(.primary)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle(localized("Legal notices"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
