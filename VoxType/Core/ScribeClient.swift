import Foundation
import OSLog

/// Uploads a completed recording to ElevenLabs Scribe v2 and returns the
/// transcript. One in-flight request at a time; a newer request cancels the
/// previous one.
final class ScribeClient {
    enum ScribeError: LocalizedError, Equatable {
        case missingAPIKey
        case emptyAudio
        case cancelled
        case invalidResponse
        case emptyTranscript
        case server(String)
        case transport(String)

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "Add an ElevenLabs API key in Settings before dictating."
            case .emptyAudio:
                return "No microphone audio was captured."
            case .cancelled:
                return "The transcription request was cancelled."
            case .invalidResponse:
                return "ElevenLabs returned a response \(AppIdentity.displayName) could not read."
            case .emptyTranscript:
                return "No speech was detected in the recording."
            case .server(let message), .transport(let message):
                return message
            }
        }

        /// Transport-level failures are worth one automatic retry; server
        /// rejections (bad key, quota) are not.
        var isRetryable: Bool {
            if case .transport = self {
                return true
            }
            return false
        }
    }

    private let queue = DispatchQueue(label: "\(AppIdentity.bundleIdentifier).scribe")
    private let logger = Logger(subsystem: AppIdentity.loggerSubsystem, category: "ScribeClient")
    private let decoder = JSONDecoder()
    private lazy var session = URLSession(configuration: .default)
    private var currentTask: URLSessionDataTask?
    private var currentRequestID: UUID?

    func cancel() {
        queue.async { [weak self] in
            self?.currentTask?.cancel()
            self?.currentTask = nil
            self?.currentRequestID = nil
        }
    }

    /// Completion always fires exactly once, on the main thread — including
    /// for cancellation, which callers filter via `.cancelled`.
    func transcribe(audioData: Data, apiKey: String, completion: @escaping (Result<String, ScribeError>) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                return
            }

            self.currentTask?.cancel()
            let requestID = UUID()
            self.currentRequestID = requestID

            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedKey.isEmpty else {
                self.currentRequestID = nil
                self.finish(.failure(.missingAPIKey), completion: completion)
                return
            }
            guard !audioData.isEmpty else {
                self.currentRequestID = nil
                self.finish(.failure(.emptyAudio), completion: completion)
                return
            }

            let url = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
            let request = self.request(url: url, apiKey: trimmedKey, audioData: audioData)

            self.logger.info("Uploading \(audioData.count, privacy: .public) PCM bytes to Scribe v2")
            let task = self.session.dataTask(with: request) { [weak self] data, response, error in
                guard let self else {
                    return
                }
                self.queue.async {
                    guard self.currentRequestID == requestID else {
                        return
                    }
                    self.currentTask = nil
                    self.currentRequestID = nil
                    self.handleResponse(data: data, response: response, error: error, completion: completion)
                }
            }
            self.currentTask = task
            task.resume()
        }
    }

    private func handleResponse(
        data: Data?,
        response: URLResponse?,
        error: Error?,
        completion: @escaping (Result<String, ScribeError>) -> Void
    ) {
        if let error {
            if (error as? URLError)?.code == .cancelled {
                finish(.failure(.cancelled), completion: completion)
            } else {
                finish(.failure(.transport(error.localizedDescription)), completion: completion)
            }
            return
        }

        guard let httpResponse = response as? HTTPURLResponse, let data else {
            finish(.failure(.invalidResponse), completion: completion)
            return
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            let message = errorMessage(from: data)
                ?? "ElevenLabs transcription failed with HTTP \(httpResponse.statusCode)."
            logger.error("Scribe request failed: HTTP \(httpResponse.statusCode, privacy: .public)")
            finish(.failure(.server(message)), completion: completion)
            return
        }

        guard let batchResponse = try? decoder.decode(ScribeTranscriptResponse.self, from: data) else {
            finish(.failure(.invalidResponse), completion: completion)
            return
        }

        let transcript = batchResponse.transcript
        guard !transcript.isEmpty else {
            // An HTTP 200 with no text is still a lost dictation from the
            // user's perspective — fail loudly, never silently succeed.
            finish(.failure(.emptyTranscript), completion: completion)
            return
        }
        finish(.success(transcript), completion: completion)
    }

    private func request(url: URL, apiKey: String, audioData: Data) -> URLRequest {
        var form = MultipartFormData()
        form.appendField(name: "model_id", value: "scribe_v2")
        form.appendField(name: "file_format", value: "pcm_s16le_16")
        form.appendField(name: "timestamps_granularity", value: "none")
        form.appendField(name: "tag_audio_events", value: "false")
        form.appendField(name: "no_verbatim", value: "true")
        form.appendFile(
            name: "file",
            fileName: "recording.pcm",
            contentType: "application/octet-stream",
            data: audioData
        )

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue(form.contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = form.finalizedData()
        return request
    }

    private func errorMessage(from data: Data) -> String? {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            return message(from: object)
        }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
    }

    private func message(from object: Any) -> String? {
        if let string = object as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        if let array = object as? [Any] {
            return array.compactMap { message(from: $0) }.joined(separator: " ").nilIfEmpty
        }
        guard let dictionary = object as? [String: Any] else {
            return nil
        }
        for key in ["detail", "message", "error"] {
            if let value = dictionary[key], let extracted = message(from: value) {
                return extracted
            }
        }
        return nil
    }

    private func finish(
        _ result: Result<String, ScribeError>,
        completion: @escaping (Result<String, ScribeError>) -> Void
    ) {
        DispatchQueue.main.async {
            completion(result)
        }
    }
}

private struct ScribeTranscriptResponse: Decodable {
    let text: String?

    var transcript: String {
        text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private struct MultipartFormData {
    let boundary = "Boundary-\(UUID().uuidString)"
    private var data = Data()

    var contentType: String {
        "multipart/form-data; boundary=\(boundary)"
    }

    mutating func appendField(name: String, value: String) {
        data.appendString("--\(boundary)\r\n")
        data.appendString("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
        data.appendString("\(value)\r\n")
    }

    mutating func appendFile(name: String, fileName: String, contentType: String, data fileData: Data) {
        data.appendString("--\(boundary)\r\n")
        data.appendString("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(fileName)\"\r\n")
        data.appendString("Content-Type: \(contentType)\r\n\r\n")
        data.append(fileData)
        data.appendString("\r\n")
    }

    func finalizedData() -> Data {
        var finalized = data
        finalized.appendString("--\(boundary)--\r\n")
        return finalized
    }
}

private extension Data {
    mutating func appendString(_ string: String) {
        append(Data(string.utf8))
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
