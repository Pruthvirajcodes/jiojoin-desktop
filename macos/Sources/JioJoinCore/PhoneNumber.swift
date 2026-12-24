import Foundation

public enum PhoneNumber {
    /// Normalizes a dialed or caller-ID string for display and storage.
    public static func canonical(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }

        var cleaned = trimmed
        if cleaned.lowercased().hasPrefix("sip:") {
            cleaned = String(cleaned.dropFirst(4))
        } else if cleaned.lowercased().hasPrefix("tel:") {
            cleaned = String(cleaned.dropFirst(4))
        }
        if let at = cleaned.firstIndex(of: "@") {
            cleaned = String(cleaned[..<at])
        }
        if let semi = cleaned.firstIndex(of: ";") {
            cleaned = String(cleaned[..<semi])
        }

        let hasPlus = cleaned.hasPrefix("+")
        let digits = cleaned.filter { $0.isNumber || $0 == "*" || $0 == "#" }
        if digits.isEmpty { return trimmed }

        if hasPlus {
            return "+\(digits)"
        }
        if digits.count == 12 && digits.hasPrefix("91") {
            return "+\(digits)"
        }
        if digits.count == 11 && digits.hasPrefix("0") {
            return "+91\(digits.dropFirst())"
        }
        if digits.count == 10 && digits.allSatisfy(\.isNumber) {
            return "+91\(digits)"
        }
        return digits
    }

    /// Returns a 10-digit matching suffix for local Indian/E.164 contact matching.
    public static func matchKey(_ raw: String) -> String {
        let digits = canonical(raw).filter(\.isNumber)
        if digits.count >= 10 {
            return String(digits.suffix(10))
        }
        return digits
    }

    /// Formats a user-entered number into a dialable string for Jio IMS.
    public static func toDialString(_ raw: String) -> Result<String, DialError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .failure(.empty) }

        let hasPlus = trimmed.hasPrefix("+")
        let allowed = trimmed.filter { $0.isNumber || $0 == "*" || $0 == "#" }
        if allowed.isEmpty { return .failure(.invalid) }

        if hasPlus {
            guard allowed.allSatisfy(\.isNumber), allowed.count >= 7, allowed.count <= 15 else {
                return .failure(.invalid)
            }
            return .success("+\(allowed)")
        }
        guard allowed.count >= 3, allowed.count <= 16 else {
            return .failure(.invalid)
        }
        return .success(allowed)
    }

    public static func buildDialUri(dial: String, homeDomain: String) -> String {
        "sip:\(dial)@\(homeDomain);user=phone"
    }

    public enum DialError: Error, LocalizedError, Equatable {
        case empty
        case invalid

        public var errorDescription: String? {
            switch self {
            case .empty: return "Enter a phone number to call."
            case .invalid: return "That doesn't look like a valid phone number."
            }
        }
    }
}
