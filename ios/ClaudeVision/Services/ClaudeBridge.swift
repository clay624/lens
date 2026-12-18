import Foundation
import AVFoundation

/// Connects the app to the Lens bridge on the Mac over a pinned TLS WebSocket.
/// Every connection checks the Mac's certificate fingerprint from pairing.
class ClaudeBridge: NSObject, ObservableObject, URLSessionWebSocketDelegate {
    @Published var isConnected: Bool = false
    @Published var mode: ConnectionMode = .channel

    enum ConnectionMode: String {
        case channel  // WebSocket → Claude Code session
        case gateway  // legacy, unused
    }

    // Callbacks
    var onReply: ((String, Data?) -> Void)?          // (text, ElevenLabs mp3 if the Mac made one)
    var onStatus: ((String) -> Void)?
    var onThinking: ((String) -> Void)?
    var onDisconnect: (() -> Void)?
    var onApproval: ((PendingApproval) -> Void)?
    var onApprovalClosed: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private var webSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession?
    private var config: ClaudeConfig
    private var conversationId: String?
    private var reconnectAttempts = 0
    private let maxReconnectAttempts = 8
    private var isManualDisconnect = false
    private var pingTimer: Timer?

    init(config: ClaudeConfig) {
        self.config = config
        super.init()
    }

    func updateConfig(_ config: ClaudeConfig) {
        self.config = config
    }

    // MARK: - Connect

    func connectWebSocket() {
        guard config.isPaired else {
            print("[Bridge] Not paired yet. Scan the QR code on your Mac.")
            onError?("Not paired yet. On your Mac, open Lens and tap Show pairing code, then scan it with your camera.")
            return
        }
        isManualDisconnect = false

        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
        self.urlSession = session
        var request = URLRequest(url: config.wsURL)
        request.setValue("Bearer \(config.channelToken)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1024 * 1024
        self.webSocket = task
        task.resume()
        receiveMessage()
    }

    func disconnect() {
        isManualDisconnect = true
        pingTimer?.invalidate()
        pingTimer = nil
        webSocket?.cancel(with: .goingAway, reason: nil)
        webSocket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        isConnected = false
        onDisconnect?()
    }

    private func receiveMessage() {
        webSocket?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self.handleWebSocketMessage(text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) { self.handleWebSocketMessage(text) }
                @unknown default:
                    break
                }
                self.receiveMessage()
            case .failure(let error):
                print("[Bridge] WebSocket receive error: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.isConnected = false
                    self.attemptReconnect()
                }
            }
        }
    }

    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch type {
            case "status":
                let status = json["status"] as? String ?? ""
                if status == "connected" {
                    self.isConnected = true
                    self.reconnectAttempts = 0
                    self.startPingTimer()
                }
                self.onStatus?(status)

            case "reply":
                let replyText = json["text"] as? String ?? ""
                let audio = (json["audio_b64"] as? String).flatMap { Data(base64Encoded: $0) }
                self.onReply?(replyText, audio)

            case "approval":
                guard let id = json["request_id"] as? String else { return }
                self.onApproval?(PendingApproval(
                    id: id,
                    tool: json["tool"] as? String ?? "a tool",
                    description: json["description"] as? String ?? "",
                    preview: json["preview"] as? String ?? ""
                ))

            case "approval_closed":
                if let id = json["request_id"] as? String { self.onApprovalClosed?(id) }

            case "thinking":
                self.onThinking?(json["text"] as? String ?? "")

            case "error":
                self.onError?(json["error"] as? String ?? "Something went wrong")

            default:
                break
            }
        }
    }

    // MARK: - Send

    /// Text + optional camera frame over the WebSocket.
    func sendMessage(text: String, image: Data? = nil, source: String = "iphone") {
        var payload: [String: Any] = [
            "type": "message",
            "text": text,
            "source": source,
        ]
        if let imageData = image {
            payload["image"] = imageData.base64EncodedString()
        }
        send(payload)
    }

    /// Answer Claude's "can I do this?" request.
    func sendVerdict(requestId: String, allow: Bool) {
        send(["type": "verdict", "request_id": requestId, "behavior": allow ? "allow" : "deny"])
    }

    /// Camera privacy: the Mac also drops any frame while paused.
    func sendPrivacy(paused: Bool) {
        send(["type": "privacy", "paused": paused])
    }

    /// Meeting notes on/off. Only while on does the Mac accept note text.
    func sendMeeting(on: Bool) {
        send(["type": "meeting", "on": on])
    }

    /// A line of meeting speech, saved as notes (not sent to Claude).
    func sendTranscript(_ text: String) {
        send(["type": "transcript", "text": text])
    }

    /// Periodic frame for the ad shoot director. Claude only speaks if something is wrong.
    func sendAutoFrame(_ image: Data, source: String) {
        send(["type": "auto_frame", "image": image.base64EncodedString(), "source": source])
    }

    private func send(_ payload: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }
        webSocket?.send(.string(jsonString)) { error in
            if let error { print("[Bridge] Send error: \(error.localizedDescription)") }
        }
    }

    // MARK: - Legacy REST (kept so older screens compile; goes through the pinned session)

    func chatREST(text: String, images: [Data] = []) async throws -> ChatResponse {
        let base64Images = images.map { $0.base64EncodedString() }
        let request = ChatRequest(text: text, images: base64Images, conversation_id: conversationId)
        var urlRequest = URLRequest(url: config.chatURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("Bearer \(config.channelToken)", forHTTPHeaderField: "Authorization")
        urlRequest.timeoutInterval = 60
        urlRequest.httpBody = try JSONEncoder().encode(request)
        let (data, response) = try await PinnedSession.make(fingerprint: config.certFingerprint).data(for: urlRequest)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ClaudeBridgeError.serverError(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Not available")
        }
        let chatResponse = try JSONDecoder().decode(ChatResponse.self, from: data)
        conversationId = chatResponse.conversation_id
        return chatResponse
    }

    func checkHealth() async throws -> HealthResponse {
        let (data, _) = try await PinnedSession.make(fingerprint: config.certFingerprint).data(from: config.healthURL)
        return try JSONDecoder().decode(HealthResponse.self, from: data)
    }

    // MARK: - Reconnection

    private func attemptReconnect() {
        guard !isManualDisconnect, reconnectAttempts < maxReconnectAttempts else { return }
        reconnectAttempts += 1
        let delay = min(Double(reconnectAttempts) * 2.0, 15.0)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connectWebSocket()
        }
    }

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.webSocket?.sendPing { _ in }
        }
    }

    // MARK: - URLSession delegate

    /// Certificate pinning: only the Mac we paired with is accepted.
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        CertPin.handle(challenge, expected: config.certFingerprint, completion: completionHandler)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol proto: String?) {
        print("[Bridge] WebSocket opened")
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isConnected = false
            if closeCode.rawValue == 4001 {
                // Removed on the Mac: forget the token, do not retry.
                self.isManualDisconnect = true
                self.config.channelToken = ""
                self.onError?("This phone was removed on the Mac. Pair again to reconnect.")
                return
            }
            self.attemptReconnect()
        }
    }

    func resetConversation() {
        conversationId = nil
    }
}

enum ClaudeBridgeError: LocalizedError {
    case invalidResponse
    case serverError(statusCode: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid response from server"
        case .serverError(let code, let message): return "Server error (\(code)): \(message)"
        }
    }
}
