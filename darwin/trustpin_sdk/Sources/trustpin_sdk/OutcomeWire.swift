import Foundation
import TrustPinKit

// The outcome as sent to Dart: `{isAccepted, matchedPin, caCoverage}`, with
// the Swift case names as strings, the same form on both platforms. Dart
// refuses any other string.
//
// The enums come from a binary framework built for library evolution, so each
// switch keeps `@unknown default` (a compiler warning on a new case). Native
// adds cases only in a minor release and the plugin's dependency range admits
// patch releases only, so the defaults are not reached at run time; they send
// the values that claim nothing (`noPin`, `unavailable`).

extension TrustPinVerificationOutcome {
    var wire: [String: Any] {
        [
            OutcomeKey.isAccepted: isAccepted,
            OutcomeKey.matchedPin: matchedPin.wire,
            OutcomeKey.caCoverage: caCoverage.wire,
        ]
    }
}

extension TrustPinMatchedPin {
    var wire: String {
        switch self {
        case .leafCertificate: return "leafCertificate"
        case .leafKey:         return "leafKey"
        case .issuerKey:       return "issuerKey"
        case .rootKey:         return "rootKey"
        case .noPin:           return "noPin"
        @unknown default:      return "noPin"
        }
    }
}

extension TrustPinCACoverage {
    var wire: String {
        switch self {
        case .matched:          return "matched"
        case .notMatched:       return "notMatched"
        case .notConfigured:    return "notConfigured"
        case .unsupported:      return "unsupported"
        case .expired:          return "expired"
        case .ineligibleOrigin: return "ineligibleOrigin"
        case .invalidPolicy:    return "invalidPolicy"
        case .unavailable:      return "unavailable"
        @unknown default:       return "unavailable"
        }
    }
}
