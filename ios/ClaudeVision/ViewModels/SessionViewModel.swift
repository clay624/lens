import Foundation
import Combine
import UIKit

enum SessionState: String {
    case disconnected = "Disconnected"
    case idle = "Ready"
    case listening = "Listening"
    case thinking = "Thinking"
    case speaking = "Speaking"
}

@MainActor
class SessionViewModel: ObservableObject {
    @Published var state: SessionState = .disconnected
    @Published var transcript: [TranscriptMessage] = []
    @Published var currentTranscription: String = ""
    @Published var isConnected: Bool = false
    @Published var errorMessage: String?
    @Published var isProcessing: Bool = false
    @Published var connectionMode: ClaudeBridge.ConnectionMode = .channel
    /// Claude is waiting for the user to approve or deny an action.
    @Published var pendingApproval: PendingApproval?
    @Published var pairingMessage: String?
    /// Camera is off on purpose (privacy pause). No frames leave the phone.
    @Published var privacyPaused: Bool = false
    /// Meeting notes are being taken (Meeting mode). Shown as a banner.
    @Published var meetingOn: Bool = false
    private var watchTimer: Timer?

    @Published var config: ClaudeConfig {
        didSet {
            bridge.updateConfig(config)
            speechManager.configureElevenLabs(
                apiKey: config.elevenLabsAPIKey,
                voiceId: config.elevenLabsVoiceId
            )
            speechManager.setVoice(config.elevenLabsVoiceId)
            speechManager.setPauseThreshold(config.speechPauseThreshold)
            config.save()
        }
    }

    // Frame sources
    @Published var activeFrameSource: FrameSourceType = .iPhone {
        didSet { switchFrameSource() }
    }
    @Published var frameSourceStatus: FrameSourceStatus = .disconnected
    @Published var rayBanFrame: UIImage?

    // Mode system
    @Published var modeManager = ModeManager()

    // QR/Barcode toast
    @Published var codeToastMessage: String?
    @Published var codeToastDetectedCode: DetectedCode?

    let bridge: ClaudeBridge
    let speechManager = SpeechManager()
    let cameraManager = CameraManager()
    let rayBanManager = RayBanManager()
    private var cancellables = Set<AnyCancellable>()

    init(config: ClaudeConfig = ClaudeConfig.load()) {
        self.config = config
        self.bridge = ClaudeBridge(config: config)
        setupBindings()
        setupBridgeCallbacks()
        setupCodeDetection()
        rayBanManager.startMonitoringRegistration()
        speechManager.configureElevenLabs(
            apiKey: config.elevenLabsAPIKey,
            voiceId: config.elevenLabsVoiceId
        )

        // Forward Ray-Ban frames for SwiftUI reactivity
        rayBanManager.$latestImage
            .receive(on: RunLoop.main)
            .assign(to: &$rayBanFrame)

        // Forward Ray-Ban connection status
        rayBanManager.$connectionStatus
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, self.activeFrameSource == .rayBan else { return }
                self.frameSourceStatus = status
            }
            .store(in: &cancellables)

        // Forward bridge connection state
        bridge.$isConnected
            .receive(on: RunLoop.main)
            .assign(to: &$isConnected)

        bridge.$mode
            .receive(on: RunLoop.main)
            .assign(to: &$connectionMode)

        // React to mode changes (Meeting notes on/off, Ad Shoot auto-watch)
        modeManager.$activeMode
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in self?.onModeChange(mode) }
            .store(in: &cancellables)
    }

    // MARK: - Bridge Callbacks

    private func setupBridgeCallbacks() {
        // When Claude replies via the channel
        bridge.onReply = { [weak self] text, audio in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.transcript.append(TranscriptMessage(role: .assistant, text: text))
                self.isProcessing = false
                self.state = .speaking
                if let audio {
                    self.speechManager.playAudioData(audio) { [weak self] in
                        Task { @MainActor in
                            guard let self, self.isConnected, self.state == .speaking else { return }
                            self.startListening()
                        }
                    }
                } else {
                    self.speechManager.speak(text)
                    self.observeSpeechCompletion()
                }
            }
        }

        bridge.onApproval = { [weak self] approval in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.pendingApproval = approval
                UINotificationFeedbackGenerator().notificationOccurred(.warning)
                let what = approval.description.isEmpty ? "use \(approval.tool)" : approval.description
                self.transcript.append(TranscriptMessage(role: .assistant, text: "Wants to: \(what). Approve or deny?"))
                self.state = .speaking
                self.speechManager.speak("Claude wants to \(what). Say approve, or deny.")
                self.observeSpeechCompletion()
            }
        }

        bridge.onApprovalClosed = { [weak self] id in
            Task { @MainActor [weak self] in
                if self?.pendingApproval?.id == id { self?.pendingApproval = nil }
            }
        }

        bridge.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.errorMessage = message
                self?.isProcessing = false
            }
        }

        bridge.onStatus = { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if status == "connected" {
                    self.state = .idle
                    self.errorMessage = nil
                    try? AudioSessionManager.shared.configureForVoiceChat()
                    if !self.privacyPaused { self.startActiveFrameSource() }
                    // Re-sync safety state with the Mac after every (re)connect
                    self.bridge.sendPrivacy(paused: self.privacyPaused)
                    self.bridge.sendMeeting(on: self.meetingOn)
                    self.updateWatch()
                }
            }
        }

        bridge.onDisconnect = { [weak self] in
            Task { @MainActor in
                self?.state = .disconnected
            }
        }
    }

    // MARK: - QR/Barcode Detection

    private func setupCodeDetection() {
        cameraManager.$lastDetectedCode
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] code in
                guard let self else { return }
                self.handleDetectedCode(code)
            }
            .store(in: &cancellables)
    }

    private func handleDetectedCode(_ code: DetectedCode) {
        if modeManager.activeMode.id == "qr_scanner" {
            // In QR Scanner mode: automatically send to Claude
            let message = "I scanned a \(code.type) code: \(code.value). What is this?"
            Task { await self.sendText(message) }
        } else {
            // In other modes: show a toast notification
            codeToastDetectedCode = code
            codeToastMessage = "\(code.type): \(code.value)"
            // Auto-dismiss toast after 5 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                if self?.codeToastDetectedCode?.timestamp == code.timestamp {
                    self?.codeToastMessage = nil
                    self?.codeToastDetectedCode = nil
                }
            }
        }
    }

    func sendCodeToChat(_ code: DetectedCode) {
        codeToastMessage = nil
        codeToastDetectedCode = nil
        let message = "I scanned a \(code.type) code: \(code.value). What is this?"
        Task { await self.sendText(message) }
    }

    func copyCodeToClipboard(_ code: DetectedCode) {
        UIPasteboard.general.string = code.value
        codeToastMessage = "Copied!"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.codeToastMessage = nil
            self?.codeToastDetectedCode = nil
        }
    }

    // MARK: - Connection

    func connect() async {
        errorMessage = nil

        // Try channel mode first (WebSocket -> Claude Code session)
        bridge.mode = .channel
        bridge.connectWebSocket()

        // Also check health endpoint for status
        do {
            let health = try await bridge.checkHealth()
            if health.status == "ok" {
                print("[Session] Channel server health OK")
            }
        } catch {
            print("[Session] Health check failed (channel may still connect via WS): \(error.localizedDescription)")
        }
    }

    func disconnect() {
        watchTimer?.invalidate()
        watchTimer = nil
        speechManager.stopListening()
        speechManager.stopSpeaking()
        cameraManager.stop()
        rayBanManager.stop()
        bridge.disconnect()
        frameSourceStatus = .disconnected
        state = .disconnected
    }

    func connectGlasses() async {
        await rayBanManager.register()
    }

    // MARK: - Frame Source

    private func switchFrameSource() {
        cameraManager.stop()
        rayBanManager.stop()

        if activeFrameSource == .rayBan {
            // Reconfigure audio session for Bluetooth, then route mic
            try? AudioSessionManager.shared.configureForVoiceChat()
            // Retry mic routing after DAT SDK has had time to set up streaming
            // The SDK may reset the audio route when it starts
            for delay in [0.5, 1.5, 3.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    AudioSessionManager.shared.routeToBluetoothMicIfAvailable()
                }
            }
            if isConnected && !speechManager.isListening {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    self?.startListening()
                }
            }
        }
        startActiveFrameSource()
    }

    private func startActiveFrameSource() {
        do {
            switch activeFrameSource {
            case .iPhone:
                cameraManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try cameraManager.start()
                frameSourceStatus = .connected
            case .rayBan:
                rayBanManager.configure(frameInterval: config.videoFrameInterval, jpegQuality: config.videoJPEGQuality)
                try rayBanManager.start()
            }
            errorMessage = nil
        } catch {
            frameSourceStatus = .error(error.localizedDescription)
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Interrupt

    func interruptSpeaking() {
        speechManager.stopSpeaking()
        print("[Session] Speaking interrupted by user — resuming listening")
        // Brief delay for audio session to settle after stopping playback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.startListening()
        }
    }

    // MARK: - Voice

    func toggleListening() {
        if speechManager.isListening {
            speechManager.stopListening()
            state = .idle
        } else {
            startListening()
        }
    }

    func startListening() {
        if speechManager.isSpeaking {
            speechManager.stopSpeaking()
        }
        do {
            try speechManager.startListening()
            state = .listening
            errorMessage = nil
        } catch {
            errorMessage = "Mic: \(error.localizedDescription)"
        }
    }

    private func setupBindings() {
        speechManager.$transcribedText
            .receive(on: RunLoop.main)
            .assign(to: &$currentTranscription)

        speechManager.onSpeechPause = { [weak self] text in
            Task { @MainActor in
                await self?.handleUserSpeech(text)
            }
        }

        speechManager.setPauseThreshold(config.speechPauseThreshold)

        NotificationCenter.default.publisher(for: .audioInterruptionBegan)
            .sink { [weak self] _ in
                self?.speechManager.stopListening()
                self?.speechManager.stopSpeaking()
                self?.state = .idle
            }
            .store(in: &cancellables)
    }

    // MARK: - Send Message

    func sendText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        await handleUserSpeech(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - Privacy pause, meeting notes, ad shoot watch

    func setPrivacy(paused: Bool) {
        privacyPaused = paused
        if paused {
            cameraManager.stop()
            rayBanManager.stop()
            frameSourceStatus = .disconnected
        } else {
            startActiveFrameSource()
        }
        bridge.sendPrivacy(paused: paused)
        updateWatch()
        UINotificationFeedbackGenerator().notificationOccurred(paused ? .warning : .success)
        speechManager.speak(paused ? "Camera off." : "Camera on.")
    }

    func togglePrivacy() { setPrivacy(paused: !privacyPaused) }

    private func onModeChange(_ mode: VisionMode) {
        let wantMeeting = mode.id == "meeting"
        if wantMeeting != meetingOn {
            meetingOn = wantMeeting
            bridge.sendMeeting(on: wantMeeting)
            if wantMeeting {
                speechManager.speak("Meeting notes on. Let everyone know you're taking notes.")
            }
        }
        updateWatch()
    }

    /// In Ad Shoot mode, send a frame every 8 seconds so Claude can flag problems.
    private func updateWatch() {
        let shouldWatch = modeManager.activeMode.id == "ad_shoot" && !privacyPaused
        if shouldWatch && watchTimer == nil {
            watchTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.privacyPaused, self.pendingApproval == nil, self.bridge.isConnected else { return }
                    let frame: Data? = self.activeFrameSource == .iPhone ? self.cameraManager.consumeFrame() : self.rayBanManager.consumeFrame()
                    if let frame {
                        self.bridge.sendAutoFrame(frame, source: self.activeFrameSource == .iPhone ? "iphone" : "rayban")
                    }
                }
            }
        } else if !shouldWatch {
            watchTimer?.invalidate()
            watchTimer = nil
        }
    }

    /// Approve or deny from the on-screen buttons.
    func answerApproval(allow: Bool) {
        guard let approval = pendingApproval else { return }
        bridge.sendVerdict(requestId: approval.id, allow: allow)
        pendingApproval = nil
        transcript.append(TranscriptMessage(role: .user, text: allow ? "Approved" : "Denied"))
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if !allow { speechManager.speak("Okay, denied.") }
    }

    /// Opened from the QR code on the Mac: lens://pair?...
    func pair(with url: URL) async {
        guard let link = PairingLink(url: url) else { return }
        pairingMessage = "Pairing with your Mac..."
        do {
            let token = try await link.pair(deviceName: UIDevice.current.name)
            bridge.disconnect()
            var c = config
            c.gatewayHost = link.host
            c.gatewayPort = link.port
            c.certFingerprint = link.fingerprint
            c.channelToken = token
            config = c
            pairingMessage = "Paired. Connecting..."
            await connect()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.pairingMessage = nil }
        } catch {
            pairingMessage = nil
            errorMessage = error.localizedDescription
        }
    }

    private func handleUserSpeech(_ text: String) async {
        // While Claude is waiting on an approval, speech answers that first.
        if let approval = pendingApproval {
            currentTranscription = ""
            switch VoiceVerdict.parse(text) {
            case .allow?:
                answerApproval(allow: true)
            case .deny?:
                answerApproval(allow: false)
            case nil:
                state = .speaking
                speechManager.speak("Say approve, or deny, for: \(approval.description.isEmpty ? approval.tool : approval.description)")
                observeSpeechCompletion()
            }
            return
        }

        // Spoken camera controls, handled on the phone (never sent to Claude)
        let spoken = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let pausePhrases = ["camera off", "pause camera", "privacy", "privacy mode", "privacy pause", "stop camera", "lens pause", "lens camera off"]
        let resumePhrases = ["camera on", "resume camera", "start camera", "lens resume", "lens camera on"]
        if pausePhrases.contains(spoken) {
            currentTranscription = ""
            setPrivacy(paused: true)
            observeSpeechCompletion()
            return
        }
        if resumePhrases.contains(spoken) {
            currentTranscription = ""
            setPrivacy(paused: false)
            observeSpeechCompletion()
            return
        }

        // Meeting notes: save speech as notes unless it starts with "Lens"
        var text = text
        if meetingOn {
            if spoken.hasPrefix("lens") {
                text = String(text.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                if text.isEmpty { return }
            } else {
                bridge.sendTranscript(text)
                currentTranscription = ""
                if !speechManager.isListening { startListening() }
                return
            }
        }

        guard !isProcessing else { return }
        isProcessing = true

        transcript.append(TranscriptMessage(role: .user, text: text))
        currentTranscription = ""
        state = .thinking
        errorMessage = nil

        // Prepend mode system prompt as context
        let modeContext = modeManager.activeMode.systemPrompt
        let fullText = "[Mode: \(modeManager.activeMode.name)] \(modeContext)\n\nUser: \(text)"

        // Grab latest frame
        var image: Data?
        let source: String
        switch activeFrameSource {
        case .iPhone:
            image = cameraManager.consumeFrame()
            source = "iphone"
        case .rayBan:
            image = rayBanManager.consumeFrame()
            source = "rayban"
        }
        if privacyPaused { image = nil }

        if bridge.mode == .channel {
            // Pinned WebSocket; the bridge accepts frames up to 4 MB
            bridge.sendMessage(text: fullText, image: image, source: source)
            print("[Session] Sent to channel: \"\(text)\" with \(image != nil ? "image" : "no image") [mode: \(modeManager.activeMode.name)]")
            // Reply comes back via onReply. If nothing comes back, unstick after 2 minutes.
            let sentCount = transcript.count
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                guard let self, self.isProcessing, self.pendingApproval == nil, self.transcript.count == sentCount else { return }
                self.isProcessing = false
                self.state = .idle
                self.errorMessage = "No answer from Claude. Is the Lens session still open on your Mac?"
            }

        } else {
            // Gateway mode: REST fallback
            do {
                let response = try await bridge.chatREST(text: fullText, images: image.map { [$0] } ?? [])
                transcript.append(TranscriptMessage(
                    role: .assistant,
                    text: response.text,
                    toolCalls: response.tool_calls
                ))
                state = .speaking
                speechManager.speak(response.text)
                observeSpeechCompletion()
            } catch {
                errorMessage = error.localizedDescription
                state = .idle
            }
            isProcessing = false
        }
    }

    private func observeSpeechCompletion() {
        speechManager.$isSpeaking
            .dropFirst()
            .filter { !$0 }
            .first()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isConnected, self.state == .speaking else { return }
                self.startListening()
            }
            .store(in: &cancellables)
    }

    func resetConversation() async {
        transcript.removeAll()
        bridge.resetConversation()
        errorMessage = nil
    }
}
