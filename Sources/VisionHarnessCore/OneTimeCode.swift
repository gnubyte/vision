import Foundation
import CryptoKit

// MARK: - One-time codes (TOTP, RFC 6238)
//
// The six-digit codes an authenticator app shows for two-factor sign-in. A
// site hands out a shared secret — usually as an `otpauth://totp/…` URI in a
// QR code — and both sides derive the same short code from it and the clock.
// The vault keeps that URI beside a credential's password (in the Keychain,
// never in the metadata file) so the user can read the current code next to
// the password it goes with.
//
// Platform-neutral: CryptoKit's HMAC and Foundation only.

/// The hash a one-time code is computed with. SHA-1 is what nearly every
/// site uses; RFC 6238 also allows SHA-256 and SHA-512.
public enum OneTimeCodeAlgorithm: String, Codable, CaseIterable, Sendable {
    case sha1 = "SHA1"
    case sha256 = "SHA256"
    case sha512 = "SHA512"
}

/// A time-based one-time code's setup: the secret and how codes are made from it.
public struct OneTimeCode: Equatable, Sendable {
    /// The shared secret, decoded from base32.
    public var secret: Data
    /// Who issued it ("GitHub"), when the URI says.
    public var issuer: String?
    /// The account it belongs to ("me@example.com"), when the URI says.
    public var account: String?
    public var digits: Int
    /// Seconds each code lasts.
    public var period: Int
    public var algorithm: OneTimeCodeAlgorithm

    public init(secret: Data, issuer: String? = nil, account: String? = nil, digits: Int = 6,
                period: Int = 30, algorithm: OneTimeCodeAlgorithm = .sha1) {
        self.secret = secret
        self.issuer = issuer
        self.account = account
        self.digits = digits
        self.period = period
        self.algorithm = algorithm
    }

    // MARK: Parsing

    /// Read an `otpauth://totp/Issuer:account?secret=…&issuer=…&digits=…&period=…&algorithm=…`
    /// URI, or a bare base32 secret (what some sites show under "can't scan the code?").
    /// Counter-based `otpauth://hotp` codes, a secret that isn't base32, and digit or
    /// period values outside what authenticators accept are refused (nil).
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("otpauth://") {
            self.init(uri: trimmed)
        } else {
            guard let secret = Base32.decode(trimmed), !secret.isEmpty else { return nil }
            self.init(secret: secret)
        }
    }

    private init?(uri: String) {
        guard let components = URLComponents(string: uri),
              components.scheme?.lowercased() == "otpauth",
              components.host?.lowercased() == "totp" else { return nil }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            if let value = item.value { query[item.name.lowercased()] = value }
        }
        guard let encoded = query["secret"], let secret = Base32.decode(encoded), !secret.isEmpty else { return nil }

        // The label is "Issuer:account" or just "account", percent-encoded.
        let label = String(components.percentEncodedPath.drop(while: { $0 == "/" })).removingPercentEncoding ?? ""
        var labelIssuer: String?
        var account: String? = label
        if let colon = label.firstIndex(of: ":") {
            labelIssuer = String(label[..<colon]).trimmingCharacters(in: .whitespaces)
            account = String(label[label.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        }

        let digits = query["digits"].flatMap { Int($0) } ?? 6
        let period = query["period"].flatMap { Int($0) } ?? 30
        guard (6...10).contains(digits), (1...600).contains(period) else { return nil }
        let algorithm: OneTimeCodeAlgorithm
        switch (query["algorithm"] ?? "SHA1").uppercased().replacingOccurrences(of: "-", with: "") {
        case "SHA1": algorithm = .sha1
        case "SHA256": algorithm = .sha256
        case "SHA512": algorithm = .sha512
        default: return nil
        }
        self.init(secret: secret, issuer: (query["issuer"] ?? labelIssuer).flatMap(Self.nonEmpty),
                  account: account.flatMap(Self.nonEmpty), digits: digits, period: period, algorithm: algorithm)
    }

    /// The setup as an `otpauth://` URI — what the vault stores.
    public var uri: String {
        var components = URLComponents()
        components.scheme = "otpauth"
        components.host = "totp"
        let label = [issuer, account].compactMap { $0 }.joined(separator: ":")
        components.path = "/" + label
        var items = [URLQueryItem(name: "secret", value: Base32.encode(secret))]
        if let issuer { items.append(URLQueryItem(name: "issuer", value: issuer)) }
        items.append(URLQueryItem(name: "algorithm", value: algorithm.rawValue))
        items.append(URLQueryItem(name: "digits", value: String(digits)))
        items.append(URLQueryItem(name: "period", value: String(period)))
        components.queryItems = items
        return components.string ?? ""
    }

    // MARK: Codes

    /// The code for `date`, zero-padded to `digits`.
    public func code(at date: Date = .now) -> String {
        let counter = UInt64(max(0, date.timeIntervalSince1970) / Double(period))
        return Self.code(secret: secret, counter: counter, digits: digits, algorithm: algorithm)
    }

    /// Seconds until the code shown at `date` changes (1…period).
    public func secondsRemaining(at date: Date = .now) -> Int {
        let elapsed = Int(max(0, date.timeIntervalSince1970)) % period
        return period - elapsed
    }

    /// RFC 4226's HOTP: HMAC the big-endian counter, take four bytes at the
    /// offset the last nibble names, drop the sign bit, keep the low digits.
    public static func code(secret: Data, counter: UInt64, digits: Int, algorithm: OneTimeCodeAlgorithm) -> String {
        var big = counter.bigEndian
        let message = withUnsafeBytes(of: &big) { Data($0) }
        let key = SymmetricKey(data: secret)
        let mac: [UInt8]
        switch algorithm {
        case .sha1: mac = Array(HMAC<Insecure.SHA1>.authenticationCode(for: message, using: key))
        case .sha256: mac = Array(HMAC<SHA256>.authenticationCode(for: message, using: key))
        case .sha512: mac = Array(HMAC<SHA512>.authenticationCode(for: message, using: key))
        }
        let offset = Int(mac[mac.count - 1] & 0x0f)
        let binary = (UInt32(mac[offset] & 0x7f) << 24) | (UInt32(mac[offset + 1]) << 16)
            | (UInt32(mac[offset + 2]) << 8) | UInt32(mac[offset + 3])
        var modulus: UInt64 = 1
        for _ in 0..<digits { modulus *= 10 }
        let value = UInt64(binary) % modulus
        let text = String(value)
        return String(repeating: "0", count: max(0, digits - text.count)) + text
    }

    private static func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }
}

// MARK: - Base32 (RFC 4648)

public enum Base32 {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    /// Decode base32, ignoring case, spaces, hyphens and `=` padding. Nil when
    /// a character isn't in the alphabet.
    public static func decode(_ text: String) -> Data? {
        var lookup: [Character: UInt8] = [:]
        for (i, c) in alphabet.enumerated() { lookup[c] = UInt8(i) }
        var bytes: [UInt8] = []
        var buffer: UInt32 = 0
        var bits = 0
        for raw in text.uppercased() {
            if raw == " " || raw == "-" || raw == "=" || raw == "\n" || raw == "\t" { continue }
            guard let v = lookup[raw] else { return nil }
            buffer = (buffer << 5) | UInt32(v)
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> UInt32(bits)) & 0xff))
            }
        }
        return Data(bytes)
    }

    /// Encode as unpadded upper-case base32 (the form otpauth URIs use).
    public static func encode(_ data: Data) -> String {
        var out = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[Int((buffer >> UInt32(bits)) & 0x1f)])
            }
        }
        if bits > 0 { out.append(alphabet[Int((buffer << UInt32(5 - bits)) & 0x1f)]) }
        return out
    }
}
