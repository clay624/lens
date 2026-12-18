import Foundation

struct ClaudeConfig: Codable {
    var gatewayHost: String = ""
    var gatewayPort: Int = 18790
    /// SHA-256 of the paired Mac's certificate. Not secret, but required to connect.
    var certFingerprint: String = ""
    var videoFrameInterval: TimeInterval = 1.0
    var videoJPEGQuality: Double = 0.85
    var speechPauseThreshold: TimeInterval = 1.5
    var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel (default)

    // Secrets live in the Keychain, not in this saved struct.
    var channelToken: String {
        get { Keychain.get("channelToken") }
        set { Keychain.set("channelToken", newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }
    var elevenLabsAPIKey: String {
        get { Keychain.get("elevenLabsAPIKey") }
        set { Keychain.set("elevenLabsAPIKey", newValue.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    var isPaired: Bool { !gatewayHost.isEmpty && certFingerprint.count == 64 && !channelToken.isEmpty }

    private func url(scheme: String, path: String) -> URL {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = gatewayHost.isEmpty ? "invalid.local" : gatewayHost
        comps.port = gatewayPort
        comps.path = path
        return comps.url ?? URL(string: "https://invalid.local")!
    }

    var baseURL: URL { url(scheme: "https", path: "") }
    /// Token goes in the Authorization header only, never in the URL.
    var wsURL: URL { url(scheme: "wss", path: "/ws") }
    var chatURL: URL { url(scheme: "https", path: "/chat") }
    var healthURL: URL { url(scheme: "https", path: "/health") }
    var toolsURL: URL { url(scheme: "https", path: "/tools") }

    enum CodingKeys: String, CodingKey {
        case gatewayHost, gatewayPort, certFingerprint, videoFrameInterval, videoJPEGQuality,
             speechPauseThreshold, elevenLabsVoiceId
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gatewayHost = (try? c.decode(String.self, forKey: .gatewayHost)) ?? ""
        gatewayPort = (try? c.decode(Int.self, forKey: .gatewayPort)) ?? 18790
        certFingerprint = (try? c.decode(String.self, forKey: .certFingerprint)) ?? ""
        videoFrameInterval = (try? c.decode(TimeInterval.self, forKey: .videoFrameInterval)) ?? 1.0
        videoJPEGQuality = (try? c.decode(Double.self, forKey: .videoJPEGQuality)) ?? 0.85
        speechPauseThreshold = (try? c.decode(TimeInterval.self, forKey: .speechPauseThreshold)) ?? 1.5
        elevenLabsVoiceId = (try? c.decode(String.self, forKey: .elevenLabsVoiceId)) ?? "21m00Tcm4TlvDq8ikWAM"
    }

    // MARK: - Persistence

    private static let storageKey = "LensConfig"

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    static func load() -> ClaudeConfig {
        // Wipe anything the old app stored in plain text
        UserDefaults.standard.removeObject(forKey: "ClaudeConfig")
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let config = try? JSONDecoder().decode(ClaudeConfig.self, from: data) else {
            return ClaudeConfig()
        }
        return config
    }
}
