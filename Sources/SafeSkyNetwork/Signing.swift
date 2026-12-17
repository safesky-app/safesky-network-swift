// SS-HMAC signing (API specification 5.1 and 5.2).
//
// The API key never travels. Two values are derived from it:
//
// * the key identifier `kid`: base64url, without padding, of the first 16 bytes of SHA-256("kid:" + key);
// * a signing key per transport: HKDF-SHA256 of the key, salt `safesky-hmac-salt-v1`, info `auth-v1` for HTTPS and
//   `udp-v1` for UDP, 32 bytes. A UDP signature can therefore never be replayed as an HTTPS one.

import CryptoKit
import Foundation

enum SSHMAC {
    static let salt = Data("safesky-hmac-salt-v1".utf8)
    static let infoHTTP = Data("auth-v1".utf8)
    static let infoUDP = Data("udp-v1".utf8)
    static let algorithm = "SS-HMAC-SHA256-V1"
    static let udpSignatureBytes = 16

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64urlDecode(_ text: String) -> Data? {
        var s = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func kidBytes(_ apiKey: String) -> Data {
        Data(SHA256.hash(data: Data(("kid:" + apiKey).utf8)).prefix(16))
    }

    static func kid(_ apiKey: String) -> String { base64url(kidBytes(apiKey)) }

    static func deriveKey(_ apiKey: String, info: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(apiKey.utf8)), salt: salt, info: info,
                               outputByteCount: 32)
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    static func sha256Hex(_ data: Data) -> String { hex(Data(SHA256.hash(data: data))) }

    /// The raw query parameters sorted as strings, joined by `&`.
    static func canonicalQuery(_ rawQuery: String?) -> String {
        guard let rawQuery, !rawQuery.isEmpty else { return "" }
        return rawQuery.split(separator: "&", omittingEmptySubsequences: false).map(String.init)
            .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            .joined(separator: "&")
    }

    static func canonicalRequest(method: String, path: String, query: String?, host: String, date: String,
                                 nonce: String, body: Data) -> String {
        [method.uppercased(), path, canonicalQuery(query), "host:" + host, "x-ss-date:" + date,
         "x-ss-nonce:" + nonce, "", sha256Hex(body)].joined(separator: "\n")
    }

    static func signHTTP(key: SymmetricKey, canonical: String) -> String {
        Data(HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)).base64EncodedString()
    }

    /// The UDP signature: HMAC-SHA256 of the exact payload bytes, truncated to 16 bytes.
    static func signUDP(key: SymmetricKey, payload: Data) -> Data {
        Data(Data(HMAC<SHA256>.authenticationCode(for: payload, using: key)).prefix(udpSignatureBytes))
    }

    static func authorizationHeader(kid: String, signature: String) -> String {
        "SS-HMAC Credential=\(kid)/v1, SignedHeaders=host;x-ss-date;x-ss-nonce, Signature=\(signature)"
    }
}

extension SymmetricKey {
    var bytes: Data { withUnsafeBytes { Data($0) } }
}
