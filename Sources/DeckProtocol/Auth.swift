import CryptoKit
import Foundation

/// Challenge-response device authentication.
///
/// The phone holds a P-256 private key per agent; the agent keeps only the
/// public key. Each connection gets a fresh nonce in `hello`, and the phone
/// signs a string that binds agent, device, nonce and route.
public enum DeckAuth {
    public static func challenge(agentId: String, deviceId: String, nonce: String, route: Route) -> Data {
        Data("claude-deck/auth/v1\n\(agentId)\n\(deviceId)\n\(nonce)\n\(route.rawValue)".utf8)
    }

    /// 32 random bytes, base64url without padding.
    public static func makeNonce() -> String {
        randomToken(bytes: 32)
    }

    public static func randomToken(bytes: Int) -> String {
        var g = SystemRandomNumberGenerator()
        let data = Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &g) })
        return base64url(data)
    }

    public static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Signs with any P-256 signer (software or Secure Enclave key).
    public static func sign(
        challenge: Data,
        with sign: (Data) throws -> P256.Signing.ECDSASignature
    ) rethrows -> String {
        try sign(challenge).derRepresentation.base64EncodedString()
    }

    public static func verify(signature: String, challenge: Data, publicKey: String) -> Bool {
        guard let sigData = Data(base64Encoded: signature),
              let keyData = Data(base64Encoded: publicKey),
              let key = try? P256.Signing.PublicKey(rawRepresentation: keyData),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: sigData)
        else { return false }
        return key.isValidSignature(sig, for: challenge)
    }

    /// Constant-time string comparison for pairing codes and tokens.
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
