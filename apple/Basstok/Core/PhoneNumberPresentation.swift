import SwiftUI

// Disposable display only; never a dial/share destination.
struct PhoneNumberPresentation: Equatable, Sendable {
    struct Country: Equatable, Sendable {
        let regionCode: String
        let name: String
        let flag: String

        fileprivate init?(metadata: PhoneNumberMetadata) {
            // The bridge admits only complete, canonical E.164 and returns a
            // region only when exactly one numbering region matches that number.
            guard let type = metadata.numberType, type != "Toll-free", let code = metadata.regionCode,
                  code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) }),
                  let name = metadata.countryName else { return nil }
            regionCode = code; self.name = name
            flag = String(String.UnicodeScalarView(code.utf8.map { UnicodeScalar(UInt32($0) + 127397)! }))
        }
    }
    struct Fact: Equatable, Identifiable, Sendable {
        enum Kind: String, Sendable {
            case type = "number-type", plan = "numbering-country", area = "numbering-area", carrier = "original-carrier"
        }
        let kind: Kind
        let text: String
        var id: Kind { kind }
    }
    let number: String?
    let displayNumber: String?
    let metadata: PhoneNumberMetadata

    init(e164: String?) {
        number = e164.flatMap { PhoneCall.validNumber($0) ? $0 : nil }
        displayNumber = number.map(PhoneCall.displayNumber)
        metadata = PhoneNumberMetadata(e164: number)
    }

    var symbolName: String { metadata.numberType == "Mobile" ? "iphone" : "phone" }
    var hasMetadata: Bool { metadata.numberType != nil }
    var hasAllocation: Bool { metadata.numberingArea != nil || metadata.originalCarrier != nil }
    var country: Country? { .init(metadata: metadata) }

    func facts(includeCountry: Bool = false, omittingTypeMatching label: String? = nil) -> [Fact] {
        var result: [Fact] = []
        if let type = metadata.numberType, type != label { result.append(.init(kind: .type, text: type)) }
        if let plan = metadata.numberingPlan, includeCountry || !hasAllocation { result.append(.init(kind: .plan, text: plan)) }
        if let area = metadata.areaLabel { result.append(.init(kind: .area, text: area)) }
        if let carrier = metadata.carrierLabel { result.append(.init(kind: .carrier, text: carrier)) }
        return result
    }

    func outcomeSummary(_ outcome: String) -> String {
        [outcome, metadata.numberType].compactMap { $0 }.joined(separator: " · ")
    }

    var allocationSummary: String {
        [metadata.countryName, metadata.areaLabel, metadata.carrierLabel].compactMap { $0 }.joined(separator: " · ")
    }

    func dialSummary(isVerifiedOwnerNumber: Bool, includeAllocation: Bool, includeCountry: Bool = false) -> String {
        let own = isVerifiedOwnerNumber ? localized("Your verified phone number") : nil
        guard includeAllocation else { return own ?? metadata.numberType ?? "" }
        let heading: String
        if includeCountry, let country {
            heading = [country.name, own ?? metadata.numberType].compactMap { $0 }.joined(separator: " · ")
        } else {
            heading = [own, metadata.numberType].compactMap { $0 }.joined(separator: " · ")
        }
        let allocation = facts().filter { $0.kind != .type && !(includeCountry && country != nil && $0.kind == .plan) }
            .map(\.text).joined(separator: " · ")
        return [heading, allocation].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

// Ordinary native icon + aligned text column, shared by Recents and private My Card.
// Country/area/carrier are allocation facts, never a current location or provider assertion.
struct PhoneNumberMetadataView: View {
    let presentation: PhoneNumberPresentation
    var includeCountry = false
    var showsCountryFlag = false
    var showsOriginalCarrierIcon = false
    var omittingTypeMatching: String?
    var identifierPrefix: String?

    private var facts: [PhoneNumberPresentation.Fact] {
        presentation.facts(includeCountry: includeCountry, omittingTypeMatching: omittingTypeMatching).filter {
            !(showsCountryFlag && !includeCountry && presentation.country != nil && $0.kind == .plan)
        }
    }

    @ViewBuilder private func factText(_ fact: PhoneNumberPresentation.Fact) -> some View {
        let text = if includeCountry, fact.kind == .plan, let country = presentation.country {
            country.name
        } else if showsCountryFlag, !includeCountry, fact.kind == .type {
            presentation.country.map { fact.text + " · " + $0.name } ?? fact.text
        } else { fact.text }
        if let identifierPrefix {
            Text(verbatim: text).accessibilityIdentifier(identifierPrefix + "-" + fact.kind.rawValue)
        } else { Text(verbatim: text) }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if showsCountryFlag, !includeCountry, let country = presentation.country {
                Text(verbatim: country.flag).grayscale(1).accessibilityHidden(true)
            } else if presentation.metadata.numberType != omittingTypeMatching {
                Image(systemName: presentation.symbolName).frame(width: 18).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                ForEach(facts) { fact in
                    if includeCountry, fact.kind == .plan, let country = presentation.country {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            factText(fact)
                            Text(verbatim: country.flag).grayscale(1).accessibilityHidden(true)
                        }
                    } else if showsOriginalCarrierIcon, fact.kind == .carrier,
                              let icon = PhoneOriginalCarrierIcon.resolve(presentation) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            factText(fact)
                            icon.templateImage.resizable().scaledToFit()
                                .frame(width: 28, height: 16).accessibilityHidden(true)
                        }
                    } else { factText(fact) }
                }
            }
        }
    }
}

struct PhoneNumberContactRow: View {
    let title: String
    let presentation: PhoneNumberPresentation
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(title) {
                Text(verbatim: presentation.displayNumber ?? "").textSelection(.enabled)
                    .accessibilityIdentifier(identifier + "-value")
            }.accessibilityIdentifier(identifier)
            if !presentation.facts(omittingTypeMatching: title).isEmpty {
                PhoneNumberMetadataView(presentation: presentation, omittingTypeMatching: title, identifierPrefix: identifier)
                    .font(.caption).foregroundStyle(Color.secondary)
            }
        }
        .accessibilityElement(children: .contain)
    }
}
