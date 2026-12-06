import SwiftUI

// A decorative original-allocation
// mark, never a current-provider, identity, location or calling-authority claim.
enum PhoneOriginalCarrierIcon: String, CaseIterable, Sendable {
    case movistar = "OriginalCarrierMovistar"
    case o2 = "OriginalCarrierO2"
    case vivo = "OriginalCarrierVivo"
    case claro = "OriginalCarrierClaro"
    case tigo = "OriginalCarrierTigo"
    case vodafone = "OriginalCarrierVodafone"

    static func resolve(_ number: PhoneNumberPresentation) -> Self? {
        // Both values come from the existing complete-E.164 metadata bridge.
        // Exact labels are not global brand IDs: do not trim, case-fold, match
        // substrings, infer rebrands, or reuse a logo from an unrelated region.
        guard let region = number.metadata.regionCode, let carrier = number.metadata.originalCarrier else { return nil }
        switch (region, carrier) {
        case ("ES", "Movistar"): return .movistar
        case ("DE", "O2"), ("GB", "O2"): return .o2
        case ("BR", "Vivo"): return .vivo
        case ("PY", "Claro"): return .claro
        case ("PY", "Tigo"): return .tigo
        case ("DE", "Vodafone"): return .vodafone
        default: return nil
        }
    }

    var templateImage: Image { Image(decorative: rawValue).renderingMode(.template) }
}
