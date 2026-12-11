import AppKit
import Foundation
import OSLog

enum DictationStatus: Equatable {
    case ready
    case recording
    case processing
    case error(String)
    case needsAttention(String)
}

/// The one state machine for the dictation pipeline:
///
///     idle ── hold began ──▶ recording(n) ── hold ended ──▶ processing(n) ──▶ idle
///
/// Every async completion carries the session number it belongs to; a stale
/// completion (from a cancelled recording or a timed-out upload) is dropped
/// instead of clobbering a live session. Every phase has a timeout — the app
/// can never wedge in "Processing…" until restart.
@MainActor
final class DictationController {
    private let settings: AppSettings
    private let recorder = AudioRecorder()
    private let scribeClient = ScribeClient()
    private let paster = TextPaster()
    private let sounds = SoundManager()
    private let hud = RecordingHUD()
    private let hotkeyManager: HotkeyManager
    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "DictationController")

    private enum State: Equatable {
        case idle
        case recording(session: Int)
        case processing(session: Int)
    }

    private var state: State = .idle
    private var sessionCounter = 0
    /// True once the hold passed the tap threshold (sound played, HUD shown).
    private var sessionConfirmed = false
    private var recordingPasteTarget: PasteTarget?
    private var captureStartWatchdog: DispatchWorkItem?
    private var processingWatchdog: DispatchWorkItem?
    private var maxRecordingWorkItem: DispatchWorkItem?
    private var didRetryTransport = false
    private var hotkeyHealthy = true

    private(set) var lastTranscript: String?
    /// Sticky failure shown in the menu until the next recording starts.
    private var stickyError: String?

    var onStatusChanged: ((DictationStatus) -> Void)?
    var onOpenSettingsRequested: (() -> Void)?

    /// Capture start must produce audio within this window or the recording
    /// fails loudly. Generous enough for Bluetooth mics switching profiles.
    private static let captureStartTimeout: TimeInterval = 4.0
    /// Hard ceiling on upload + transcription; the guarantee that
    /// "Processing…" always ends.
    private static let processingTimeout: TimeInterval = 90.0
    private static let maxRecordingDuration: TimeInterval = 10 * 60

    init(settings: AppSettings) {
        self.settings = settings
        self.hotkeyManager = HotkeyManager(triggerKeyCode: settings.hotkeyKeyCode)
        wireHotkey()
        wireRecorder()
    }

    func start() {
        if Permissions.hasAccessibilityAccess {
            hotkeyManager.setup()
        } else {
            // Triggers the system prompt on first run; the health timer
            // installs the tap once the grant lands.
            Permissions.requestAccessibilityAccess(prompt: true)
            hotkeyManager.setup()
        }
        if Permissions.microphoneUndetermined {
            Permissions.requestMicrophoneAccess { _ in }
        }
        publishStatus()
    }

    func shutdown() {
        hotkeyManager.teardown()
        recorder.stopAndDiscard()
        scribeClient.cancel()
    }

    // MARK: - Wiring

    private func wireHotkey() {
        hotkeyManager.onHoldBegan = { [weak self] in
            self?.beginTentativeRecording()
        }
        hotkeyManager.onHoldConfirmed = { [weak self] in
            self?.confirmRecording()
        }
        hotkeyManager.onTapCancelled = { [weak self] in
            self?.cancelTentativeRecording()
        }
        hotkeyManager.onHoldEnded = { [weak self] in
            self?.finishRecording()
        }
        hotkeyManager.onHealthChanged = { [weak self] healthy in
            self?.hotkeyHealthy = healthy
            self?.publishStatus()
        }
    }

    private func wireRecorder() {
        recorder.onFirstBuffer = { [weak self] in
            self?.cancelCaptureStartWatchdog()
        }
        recorder.onInterrupted = { [weak self] message in
            self?.failSession(message)
        }
        recorder.onOverflow = { [weak self] in
            self?.finishRecording()
        }
    }

    // MARK: - Recording lifecycle

    /// Key went down. Start capturing immediately (so the first syllable is
    /// never lost) but stay silent — this may still turn out to be a tap.
    private func beginTentativeRecording() {
        guard case .idle = state else {
            return
        }

        stickyError = nil
        sessionCounter += 1
        let session = sessionCounter
        sessionConfirmed = false
        didRetryTransport = false

        guard Permissions.hasMicrophoneAccess else {
            state = .idle
            deferUntilConfirmedOrTap {
                self.showBlockingError("Microphone access is missing. Grant it in System Settings → Privacy → Microphone.")
                Permissions.requestMicrophoneAccess { granted in
                    if !granted {
                        Permissions.openMicrophoneSettings()
                    }
                }
            }
            return
        }
        guard case .present = settings.readAPIKey() else {
            deferUntilConfirmedOrTap {
                let state = self.settings.readAPIKey()
                if case .unreadable = state {
                    self.showBlockingError("The saved API key could not be read from Keychain. Open Settings and re-enter it.")
                } else {
                    self.showBlockingError("No ElevenLabs API key is set. Add one in Settings.")
                }
                self.onOpenSettingsRequested?()
            }
            return
        }

        recordingPasteTarget = PasteTarget.current()

        do {
            try recorder.start()
        } catch {
            deferUntilConfirmedOrTap {
                self.showBlockingError(error.localizedDescription)
            }
            return
        }

        state = .recording(session: session)
        armCaptureStartWatchdog(session: session)
        armMaxRecordingTimer(session: session)
    }

    /// The hold crossed the tap threshold — this is a real dictation.
    private func confirmRecording() {
        guard case .recording = state else {
            runDeferredHoldAction()
            return
        }
        sessionConfirmed = true
        if settings.soundEnabled {
            sounds.playStart()
        }
        hud.show(.recording(startedAt: Date()))
        publishStatus()
    }

    /// Released before the threshold: it was a keystroke, not a dictation.
    private func cancelTentativeRecording() {
        pendingHoldAction = nil
        guard case .recording = state else {
            return
        }
        clearWatchdogs()
        recorder.stopAndDiscard()
        state = .idle
        publishStatus()
    }

    private func finishRecording() {
        runDeferredHoldAction()
        guard case .recording(let session) = state else {
            return
        }
        clearWatchdogs()

        state = .processing(session: session)
        if sessionConfirmed, settings.soundEnabled {
            sounds.playStop()
        }
        hud.show(.processing)
        publishStatus()
        armProcessingWatchdog(session: session)

        recorder.stopAndDrain { [weak self] audioData in
            guard let self else {
                return
            }
            guard case .processing(session: session) = self.state else {
                return
            }

            // Anything under ~0.2 s of audio is an accidental press.
            let minBytes = Int(0.2 * 16_000 * 2)
            guard audioData.count >= minBytes else {
                self.completeSession()
                return
            }
            self.transcribe(audioData: audioData, session: session)
        }
    }

    private func transcribe(audioData: Data, session: Int) {
        guard let apiKey = settings.readAPIKey().key else {
            failSession("The API key could not be read from Keychain.")
            return
        }

        scribeClient.transcribe(audioData: audioData, apiKey: apiKey) { [weak self] result in
            guard let self else {
                return
            }
            guard case .processing(session: session) = self.state else {
                return
            }

            switch result {
            case .success(let transcript):
                self.deliver(transcript: transcript, session: session)
            case .failure(.cancelled):
                break
            case .failure(let error) where error.isRetryable && !self.didRetryTransport:
                self.didRetryTransport = true
                self.logger.warning("Transport error, retrying once: \(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, case .processing(session: session) = self.state else {
                        return
                    }
                    self.transcribe(audioData: audioData, session: session)
                }
            case .failure(let error):
                self.failSession(error.errorDescription ?? "Transcription failed.")
            }
        }
    }

    private func deliver(transcript: String, session: Int) {
        lastTranscript = transcript
        let target = recordingPasteTarget
        recordingPasteTarget = nil

        paster.deliver(transcript, to: target) { [weak self] result in
            guard let self else {
                return
            }
            // The 1.2 s clipboard-restore delay means this can arrive after
            // the session already completed; only the HUD/status reflect it.
            switch result {
            case .pasted:
                self.hud.show(.success("Pasted"))
            case .leftOnClipboard(let reason):
                self.logger.info("Transcript left on clipboard: \(reason, privacy: .public)")
                self.hud.show(.notice("Copied — \(reason)"))
            }
            self.publishStatus()
        }
        completeSession()
    }

    // MARK: - Session teardown

    private func completeSession() {
        clearWatchdogs()
        state = .idle
        sessionConfirmed = false
        hotkeyManager.resetHoldState()
        publishStatus()
    }

    private func failSession(_ message: String) {
        clearWatchdogs()
        recorder.stopAndDiscard()
        scribeClient.cancel()
        recordingPasteTarget = nil
        let wasSilent = !sessionConfirmed && stateIsRecording
        state = .idle
        sessionConfirmed = false
        hotkeyManager.resetHoldState()

        if wasSilent {
            // The user never saw a recording start; don't shout about it.
            logger.warning("Tentative recording failed silently: \(message, privacy: .public)")
            publishStatus()
            return
        }
        showBlockingError(message)
    }

    private var stateIsRecording: Bool {
        if case .recording = state {
            return true
        }
        return false
    }

    private func showBlockingError(_ message: String) {
        stickyError = message
        hud.show(.error(message))
        publishStatus()
    }

    // MARK: - Deferred error surfacing

    /// Errors hit at key-down time (missing key, missing permission) should
    /// only surface if the press turns out to be a real hold — a quick tap
    /// of ` while unconfigured must not spam error HUDs.
    private var pendingHoldAction: (() -> Void)?

    private func deferUntilConfirmedOrTap(_ action: @escaping () -> Void) {
        pendingHoldAction = action
    }

    private func runDeferredHoldAction() {
        let action = pendingHoldAction
        pendingHoldAction = nil
        action?()
    }

    // MARK: - Watchdogs

    private func armCaptureStartWatchdog(session: Int) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, case .recording(session: session) = self.state else {
                return
            }
            self.failSession("No audio arrived from the microphone. Another app may be holding it, or the input device is not working.")
        }
        captureStartWatchdog = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureStartTimeout, execute: workItem)
    }

    private func cancelCaptureStartWatchdog() {
        captureStartWatchdog?.cancel()
        captureStartWatchdog = nil
    }

    private func armProcessingWatchdog(session: Int) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, case .processing(session: session) = self.state else {
                return
            }
            self.scribeClient.cancel()
            self.failSession("Transcription timed out. Check your network connection and try again.")
        }
        processingWatchdog = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.processingTimeout, execute: workItem)
    }

    private func armMaxRecordingTimer(session: Int) {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, case .recording(session: session) = self.state else {
                return
            }
            self.finishRecording()
        }
        maxRecordingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maxRecordingDuration, execute: workItem)
    }

    private func clearWatchdogs() {
        captureStartWatchdog?.cancel()
        captureStartWatchdog = nil
        processingWatchdog?.cancel()
        processingWatchdog = nil
        maxRecordingWorkItem?.cancel()
        maxRecordingWorkItem = nil
    }

    // MARK: - Status / menu

    private func publishStatus() {
        onStatusChanged?(currentStatus())
    }

    func currentStatus() -> DictationStatus {
        switch state {
        case .recording where sessionConfirmed:
            return .recording
        case .processing:
            return .processing
        default:
            break
        }
        if let stickyError {
            return .error(stickyError)
        }
        if !Permissions.hasAccessibilityAccess {
            return .needsAttention("Accessibility permission needed")
        }
        if !Permissions.hasMicrophoneAccess, !Permissions.microphoneUndetermined {
            return .needsAttention("Microphone permission needed")
        }
        if !hotkeyHealthy {
            return .needsAttention("Hotkey inactive")
        }
        if case .absent = settings.readAPIKey() {
            return .needsAttention("API key needed")
        }
        if case .unreadable = settings.readAPIKey() {
            return .needsAttention("API key unreadable — re-enter it in Settings")
        }
        return .ready
    }

    // MARK: - Menu actions

    func copyLastTranscript() {
        guard let lastTranscript else {
            return
        }
        paster.copyToClipboard(lastTranscript)
        hud.show(.notice("Copied last transcript"))
    }

    // MARK: - Hotkey configuration (Settings)

    func setHotkey(_ keyCode: UInt16) {
        settings.hotkeyKeyCode = keyCode
        hotkeyManager.triggerKeyCode = keyCode
    }

    func beginHotkeyCapture(_ completion: @escaping (UInt16?) -> Void) {
        hotkeyManager.captureNextKey(completion)
    }

    func cancelHotkeyCapture() {
        hotkeyManager.cancelKeyCapture()
    }

    var hotkeyDisplayName: String {
        KeyCodes.displayName(for: settings.hotkeyKeyCode)
    }
}
