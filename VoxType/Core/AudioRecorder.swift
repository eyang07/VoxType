import AVFoundation
import Foundation
import OSLog

/// Captures microphone audio and accumulates it as 16 kHz mono s16le PCM —
/// the format Scribe expects. One recorder, one recording at a time.
final class AudioRecorder {
    enum RecorderError: LocalizedError {
        case unavailableInput
        case converterCreationFailed

        var errorDescription: String? {
            switch self {
            case .unavailableInput:
                return "The microphone is not currently available."
            case .converterCreationFailed:
                return "Could not prepare microphone audio for transcription."
            }
        }
    }

    /// ~64 MB ≈ 35 minutes of 16 kHz s16 mono; a runaway hold cannot grow
    /// memory without bound.
    private static let maxRecordingBytes = 64 * 1024 * 1024

    private let audioEngine = AVAudioEngine()
    private let bufferQueue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).audio-buffer")
    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "AudioRecorder")
    private var tapInstalled = false
    private var isCapturing = false
    private var captureGeneration = 0
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var configurationObserver: NSObjectProtocol?

    // Accessed only on bufferQueue.
    private var recordedData = Data()
    private var reportedOverflow = false

    /// Fires on main once the first converted buffer arrives — the liveness
    /// signal that capture really started.
    var onFirstBuffer: (() -> Void)?
    /// Fires on main when capture died mid-recording and could not recover.
    var onInterrupted: ((String) -> Void)?
    /// Fires on main when the recording hit the size cap.
    var onOverflow: (() -> Void)?

    init() {
        // Do not touch audioEngine.inputNode here: accessing it before the
        // microphone permission is granted triggers an implicit system
        // prompt outside our controlled flow.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    deinit {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        stopAndDiscard()
    }

    func start() throws {
        captureGeneration += 1
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil

        bufferQueue.sync {
            recordedData.removeAll(keepingCapacity: true)
            reportedOverflow = false
        }

        try startEngine()
        isCapturing = true
    }

    /// Stops capture and delivers everything recorded so far. The completion
    /// runs on main after the buffer queue is fenced, so no in-flight buffer
    /// can arrive after it.
    func stopAndDrain(_ completion: @escaping (Data) -> Void) {
        stopEngine()
        bufferQueue.async { [weak self] in
            let data = self?.recordedData ?? Data()
            self?.recordedData = Data()
            DispatchQueue.main.async {
                completion(data)
            }
        }
    }

    func stopAndDiscard() {
        stopEngine()
        bufferQueue.async { [weak self] in
            self?.recordedData = Data()
        }
    }

    // MARK: - Engine lifecycle

    private func startEngine() throws {
        if audioEngine.isRunning, tapInstalled {
            return
        }
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        audioEngine.reset()
        try installTap()
        try audioEngine.start()
    }

    private func stopEngine() {
        captureGeneration += 1
        pendingRestartWorkItem?.cancel()
        pendingRestartWorkItem = nil
        isCapturing = false

        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.reset()
    }

    /// Device switches (AirPods connecting, dock changes) fire this. One
    /// delayed restart attempt; if that fails, the recording fails loudly
    /// rather than pretending to capture.
    private func handleConfigurationChange() {
        guard isCapturing else {
            return
        }
        logger.warning("Audio engine configuration changed mid-recording; restarting capture")

        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.reset()

        let restartGeneration = captureGeneration
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isCapturing, self.captureGeneration == restartGeneration else {
                return
            }
            do {
                try self.startEngine()
                self.logger.info("Capture restarted after configuration change")
            } catch {
                self.isCapturing = false
                self.onInterrupted?("The microphone changed and \(AppIdentity.displayName) could not resume recording.")
            }
        }
        pendingRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: workItem)
    }

    // MARK: - Tap + conversion

    private func installTap() throws {
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            logger.error("Input format unavailable: rate=\(inputFormat.sampleRate, privacy: .public) channels=\(inputFormat.channelCount, privacy: .public)")
            throw RecorderError.unavailableInput
        }

        let bufferSize = AVAudioFrameCount(max(1, Int(inputFormat.sampleRate / 10.0)))
        let conversionState = PCMConversionState()
        var reportedFirstBuffer = false
        var reportedConversionFailure = false

        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: nil) { [weak self] buffer, _ in
            guard let self else {
                return
            }

            guard let data = conversionState.convert(buffer), !data.isEmpty else {
                if conversionState.consecutiveFailureCount >= 5 && !reportedConversionFailure {
                    reportedConversionFailure = true
                    DispatchQueue.main.async { [weak self] in
                        self?.onInterrupted?("Could not convert microphone audio for transcription.")
                    }
                }
                return
            }
            reportedConversionFailure = false

            if !reportedFirstBuffer {
                reportedFirstBuffer = true
                DispatchQueue.main.async { [weak self] in
                    self?.onFirstBuffer?()
                }
            }

            self.bufferQueue.async { [weak self] in
                guard let self else {
                    return
                }
                guard self.recordedData.count + data.count <= Self.maxRecordingBytes else {
                    if !self.reportedOverflow {
                        self.reportedOverflow = true
                        DispatchQueue.main.async { [weak self] in
                            self?.onOverflow?()
                        }
                    }
                    return
                }
                self.recordedData.append(data)
            }
        }
        tapInstalled = true
    }
}

/// Converts arbitrary input buffers to 16 kHz mono Int16 PCM, recreating the
/// converter when the input format changes mid-capture (device switch).
private final class PCMConversionState {
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )
    private(set) var consecutiveFailureCount = 0

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let outputFormat else {
            consecutiveFailureCount += 1
            return nil
        }

        if converter == nil || inputFormat?.isEqual(buffer.format) != true {
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
            inputFormat = buffer.format
        }
        guard let converter else {
            consecutiveFailureCount += 1
            return nil
        }

        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let frameCapacity = AVAudioFrameCount(max(1, Int(ceil(Double(buffer.frameLength) * ratio))))
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCapacity) else {
            consecutiveFailureCount += 1
            return nil
        }

        var suppliedInput = false
        var error: NSError?
        let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            defer { suppliedInput = true }
            if suppliedInput {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, status != .error, let channelData = convertedBuffer.int16ChannelData else {
            consecutiveFailureCount += 1
            return nil
        }

        consecutiveFailureCount = 0
        let frameLength = Int(convertedBuffer.frameLength)
        guard frameLength > 0 else {
            return Data()
        }
        return Data(bytes: channelData.pointee, count: frameLength * MemoryLayout<Int16>.size)
    }
}
