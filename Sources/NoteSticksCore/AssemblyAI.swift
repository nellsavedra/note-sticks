import Foundation

/// Turns an audio file into text with AssemblyAI's speech-to-text API.
///
/// The file has to be uploaded for that. Once the text is back, the transcript
/// and the uploaded file are deleted from AssemblyAI again.
public struct AssemblyAI {
    public enum Stage: Equatable, Sendable {
        case uploading, transcribing, tidyingUp
    }

    public enum Failure: LocalizedError, Equatable {
        case noKey
        case keyRejected
        case server(Int, String)
        case transcription(String)
        case unexpectedAnswer
        case tookTooLong

        public var errorDescription: String? {
            switch self {
            case .noKey:
                return "There is no AssemblyAI API key. Add it in Settings."
            case .keyRejected:
                return "AssemblyAI did not accept the API key. Check it in Settings."
            case .server(let status, let message):
                return "AssemblyAI answered with an error (\(status)): \(message)"
            case .transcription(let message):
                return "AssemblyAI could not transcribe the audio: \(message)"
            case .unexpectedAnswer:
                return "AssemblyAI sent an answer that could not be read."
            case .tookTooLong:
                return "The transcription did not finish in time."
            }
        }
    }

    public struct Transcript: Equatable {
        public let text: String
        /// Whether AssemblyAI's copy of the audio and of the transcript was deleted.
        public let deletedFromServer: Bool
    }

    public var apiKey: String
    public var baseURL: URL
    public var session: URLSession
    /// Seconds between two checks of a transcript in progress.
    public var pollInterval: TimeInterval
    /// Longest wait for one transcript.
    public var patience: TimeInterval

    /// Asked for by name: what AssemblyAI uses otherwise depends on how old the account is.
    static let model = "assemblyai-stt-3-7"

    public static let defaultBaseURL = URL(string: "https://api.assemblyai.com")!

    public init(
        apiKey: String, baseURL: URL = AssemblyAI.defaultBaseURL, session: URLSession = .shared,
        pollInterval: TimeInterval = 3, patience: TimeInterval = 3 * 3600
    ) {
        self.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.baseURL = baseURL
        self.session = session
        self.pollInterval = pollInterval
        self.patience = patience
    }

    /// Asks AssemblyAI whether it accepts the key, without transcribing anything.
    public func checkKey() async throws {
        guard !apiKey.isEmpty else { throw Failure.noKey }
        var components = URLComponents(url: baseURL.appendingPathComponent("v2/transcript"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: "1")]
        _ = try await send(request(components.url!, method: "GET"))
    }

    /// Uploads the file, waits for its transcript and deletes both from AssemblyAI.
    public func transcribe(file: URL, progress: @escaping (Stage) -> Void = { _ in }) async throws -> Transcript {
        guard !apiKey.isEmpty else { throw Failure.noKey }

        progress(.uploading)
        var upload = request(baseURL.appendingPathComponent("v2/upload"), method: "POST")
        upload.setValue("application/octet-stream", forHTTPHeaderField: "content-type")
        let (uploadData, uploadResponse) = try await session.upload(for: upload, fromFile: file)
        guard let audioURL = try Self.object(uploadData, uploadResponse)["upload_url"] as? String else {
            throw Failure.unexpectedAnswer
        }

        progress(.transcribing)
        var submit = request(baseURL.appendingPathComponent("v2/transcript"), method: "POST")
        submit.setValue("application/json", forHTTPHeaderField: "content-type")
        // The language is detected, so a note can be dictated in Spanish or in English.
        submit.httpBody = try JSONSerialization.data(withJSONObject: [
            "audio_url": audioURL, "speech_models": [Self.model], "language_detection": true, "speaker_labels": true,
        ] as [String: Any])
        guard let id = try await send(submit)["id"] as? String, !id.isEmpty else { throw Failure.unexpectedAnswer }

        do {
            let text = try await waitForText(id: id)
            progress(.tidyingUp)
            return Transcript(text: text, deletedFromServer: await delete(id: id))
        } catch {
            // Do not leave the audio on their servers because it failed.
            _ = await delete(id: id)
            throw error
        }
    }

    private func waitForText(id: String) async throws -> String {
        let transcriptURL = baseURL.appendingPathComponent("v2/transcript/\(id)")
        let deadline = Date().addingTimeInterval(patience)
        var stumbles = 0
        while true {
            let answer: [String: Any]
            do {
                answer = try await send(request(transcriptURL, method: "GET"))
                stumbles = 0
            } catch let failure as Failure {
                throw failure
            } catch {
                // The connection dropped while waiting: the transcript is still being made.
                stumbles += 1
                guard stumbles <= 20, Date() < deadline else { throw error }
                try await Task.sleep(nanoseconds: UInt64(max(pollInterval, 0.01) * 1_000_000_000))
                continue
            }
            switch answer["status"] as? String {
            case "completed":
                if let conversation = Self.conversation(answer["utterances"]) { return conversation }
                return await paragraphs(id: id) ?? (answer["text"] as? String ?? "")
            case "error":
                throw Failure.transcription(answer["error"] as? String ?? "no reason given")
            case "queued", "processing":
                guard Date() < deadline else { throw Failure.tookTooLong }
                try await Task.sleep(nanoseconds: UInt64(max(pollInterval, 0.01) * 1_000_000_000))
            default:
                throw Failure.unexpectedAnswer
            }
        }
    }

    /// Who said what, one paragraph for each turn. Nil when only one person
    /// speaks: that reads as plain text.
    private static func conversation(_ utterances: Any?) -> String? {
        var turns: [(speaker: String, text: String)] = []
        for utterance in utterances as? [[String: Any]] ?? [] {
            guard let speaker = utterance["speaker"] as? String,
                  let text = (utterance["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty
            else { continue }
            // The same person going on after a pause is still one turn.
            if turns.last?.speaker == speaker { turns[turns.count - 1].text += " " + text } else { turns.append((speaker, text)) }
        }
        guard turns.count > 1 else { return nil }
        return turns.map { "Speaker \($0.speaker): \($0.text)" }.joined(separator: "\n\n")
    }

    /// The transcript split into paragraphs, which reads better than one block. Nil: use the plain text.
    private func paragraphs(id: String) async -> String? {
        let url = baseURL.appendingPathComponent("v2/transcript/\(id)/paragraphs")
        guard let answer = try? await send(request(url, method: "GET")),
              let list = answer["paragraphs"] as? [[String: Any]] else { return nil }
        let texts = list.compactMap { ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    private func delete(id: String) async -> Bool {
        (try? await send(request(baseURL.appendingPathComponent("v2/transcript/\(id)"), method: "DELETE"))) != nil
    }

    private func request(_ url: URL, method: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue(apiKey, forHTTPHeaderField: "authorization")
        request.timeoutInterval = 60
        return request
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        return try Self.object(data, response)
    }

    private static func object(_ data: Data, _ response: URLResponse) throws -> [String: Any] {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status) else {
            if status == 401 || status == 403 { throw Failure.keyRejected }
            throw Failure.server(status, object?["error"] as? String ?? HTTPURLResponse.localizedString(forStatusCode: status))
        }
        guard let object else { throw Failure.unexpectedAnswer }
        return object
    }
}
