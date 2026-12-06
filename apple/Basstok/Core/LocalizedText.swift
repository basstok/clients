import Foundation

enum AppLocalization {
    // iOS resolves the app preference and regional variants against the bundle.
    // Retained catalog languages outside this wave display Basstok copy in English.
    static let languageCode = supportedLanguage(for: Bundle.main.preferredLocalizations.first)
    static let locale = presentationLocale(languageCode: languageCode, regionalLocale: .current)
    static let bundle = Bundle.main.url(forResource: languageCode, withExtension: "lproj").flatMap(Bundle.init(url:))

    static func supportedLanguage(for preferredLocalization: String?) -> String {
        guard let preferredLocalization else { return "en" }
        let code = Locale(identifier: preferredLocalization).language.languageCode?.identifier
        switch code {
        case "de": return "de"
        case "es": return "es"
        default: return "en"
        }
    }

    static func presentationLocale(languageCode: String, regionalLocale: Locale) -> Locale {
        let code = Locale.LanguageCode(languageCode)
        guard regionalLocale.language.languageCode != code else { return regionalLocale }
        var components = Locale.Components(locale: regionalLocale)
        components.languageComponents = .init(languageCode: code, region: regionalLocale.region)
        components.calendar = regionalLocale.calendar.identifier
        components.hourCycle = regionalLocale.hourCycle
        return Locale(components: components)
    }
}

// Only Basstok-owned English source text is passed here. Values interpolated
// into it are never looked up as translation keys or interpreted as markup.
func localized(_ source: String, _ arguments: Any...) -> String {
    let translated = AppLocalization.bundle?.localizedString(forKey: source, value: source, table: nil) ?? source
    guard !arguments.isEmpty else { return translated }
    var result = ""
    var remaining = translated[...]
    while let opening = remaining.firstIndex(of: "{"),
          let closing = remaining[opening...].firstIndex(of: "}") {
        result += remaining[..<opening]
        let token = remaining[remaining.index(after: opening)..<closing]
        if let index = Int(token), arguments.indices.contains(index) {
            result += String(describing: arguments[index])
        } else {
            result += remaining[opening...closing]
        }
        remaining = remaining[remaining.index(after: closing)...]
    }
    result += remaining
    return result
}
