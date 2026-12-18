import Foundation
import Security
import CryptoKit

// MARK: - Keychain (device token + ElevenLabs key live here, never in UserDefaults)

enum Keychain {
    private static let service = "lens.secure"

    static func get(_ key: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data,
              let value = String(data: data, encoding: .utf8) else { return "" }
        return value
    }

    static func set(_ key: String, _ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(base as CFDictionary)
        guard !value.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - Certificate pinning

/// Accepts the Mac's self-signed certificate only if its SHA-256 fingerprint
/// matches the one from the pairing QR code. Anything else is refused.
enum CertPin {
    static func fingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    static func handle(
        _ challenge: URLAuthenticationChallenge,
        expected: String,
        completion: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completion(.performDefaultHandling, nil)
            return
        }
        let pin = expected.lowercased()
        if !pin.isEmpty, let actual = fingerprint(of: trust), actual == pin {
            completion(.useCredential, URLCredential(trust: trust))
        } else {
            print("[Lens] Certificate did not match the paired Mac. Connection refused.")
            completion(.cancelAuthenticationChallenge, nil)
        }
    }
}

final class PinnedSessionDelegate: NSObject, URLSessionDelegate {
    let expected: String
    init(expected: String) { self.expected = expected }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        CertPin.handle(challenge, expected: expected, completion: completionHandler)
    }
}

enum PinnedSession {
    static func make(fingerprint: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        return URLSession(configuration: cfg, delegate: PinnedSessionDelegate(expected: fingerprint), delegateQueue: nil)
    }
}

// MARK: - Pairing (lens://pair?h=IP&p=PORT&c=CODE&f=FINGERPRINT)

struct PairingLink {
    let host: String
    let port: Int
    let code: String
    let fingerprint: String

    init?(url: URL) {
        guard url.scheme == "lens", url.host == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func q(_ k: String) -> String { items.first(where: { $0.name == k })?.value ?? "" }
        let host = q("h"), code = q("c"), fp = q("f").lowercased()
        guard !host.isEmpty, host.count < 100,
              code.count == 8, code.allSatisfy(\.isNumber),
              fp.count == 64, fp.allSatisfy(\.isHexDigit),
              let port = Int(q("p")), (1...65535).contains(port) else { return nil }
        self.host = host
        self.port = port
        self.code = code
        self.fingerprint = fp
    }

    struct Result: Decodable { let token: String }

    /// Trades the one-time code for this phone's own token.
    func pair(deviceName: String) async throws -> String {
        var comps = URLComponents()
        comps.scheme = "https"
        comps.host = host
        comps.port = port
        comps.path = "/pair"
        guard let url = comps.url else { throw URLError(.badURL) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "name": deviceName])
        let session = PinnedSession.make(fingerprint: fingerprint)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? "refused"
            throw NSError(domain: "Lens", code: 1, userInfo: [NSLocalizedDescriptionKey: "Pairing failed: \(msg). Show a new code on the Mac and scan again."])
        }
        return try JSONDecoder().decode(Result.self, from: data).token
    }
}

// MARK: - Approval requests from Claude

struct PendingApproval: Identifiable, Equatable {
    let id: String          // five-letter request id from Claude Code
    let tool: String
    let description: String
    let preview: String
}

enum VoiceVerdict {
    case allow, deny

    /// Only clear words count. Anything else is ignored and we ask again.
    static func parse(_ text: String) -> VoiceVerdict? {
        let t = text.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let allow = ["approve", "approved", "yes approve", "allow", "yes do it", "go ahead", "do it", "yes"]
        let deny = ["deny", "denied", "no", "stop", "cancel", "don't", "dont", "no don't", "reject"]
        if allow.contains(t) { return .allow }
        if deny.contains(t) { return .deny }
        return nil
    }
}
