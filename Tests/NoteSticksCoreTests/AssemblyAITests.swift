import Foundation
import Testing
@testable import NoteSticksCore

/// Answers requests in place of AssemblyAI. Each test talks to a host of its
/// own, so tests running side by side do not see each other's requests.
final class FakeServer: URLProtocol, @unchecked Sendable {
    struct Seen: Sendable {
        let method: String
        let path: String
        let key: String?
        let body: Data
    }

    typealias Answer = @Sendable (Seen, Int) -> (status: Int, json: String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: Answer] = [:]
    nonisolated(unsafe) private static var seen: [String: [Seen]] = [:]

    /// - Returns: the address to give the client, and a way to read what it sent.
    static func start(_ answer: @escaping Answer) -> (url: URL, session: URLSession, requests: @Sendable () -> [Seen]) {
        let host = "fake-\(UUID().uuidString.lowercased()).invalid"
        lock.withLock { answers[host] = answer }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeServer.self]
        return (URL(string: "https://\(host)")!, URLSession(configuration: configuration), {
            lock.withLock { seen[host] ?? [] }
        })
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let host = request.url?.host ?? ""
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        let request = Seen(
            method: self.request.httpMethod ?? "", path: self.request.url?.path ?? "",
            key: self.request.value(forHTTPHeaderField: "authorization"), body: body
        )
        let (answer, count): (Answer?, Int) = Self.lock.withLock {
            Self.seen[host, default: []].append(request)
            return (Self.answers[host], Self.seen[host]!.filter { $0.method == request.method && $0.path == request.path }.count)
        }
        let (status, json) = answer?(request, count) ?? (500, "{}")
        let response = HTTPURLResponse(url: self.request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

func audioFile() -> URL {
    let url = makeDirectory().appendingPathComponent("clip.m4a")
    try! Data("not really audio".utf8).write(to: url)
    return url
}

@Test func transcribesAndDeletesTheServerCopy() async throws {
    let server = FakeServer.start { request, count in
        switch (request.method, request.path) {
        case ("POST", "/v2/upload"): return (200, #"{"upload_url":"https://cdn.example/upload/1"}"#)
        case ("POST", "/v2/transcript"): return (200, #"{"id":"t1","status":"queued"}"#)
        case ("GET", "/v2/transcript/t1"):
            let status = count == 1 ? "queued" : count == 2 ? "processing" : "completed"
            return (200, #"{"id":"t1","status":"\#(status)","text":"hola mundo. second part.","utterances":[{"speaker":"A","text":"hola mundo."},{"speaker":"A","text":"second part."}]}"#)
        case ("GET", "/v2/transcript/t1/paragraphs"):
            return (200, #"{"id":"t1","paragraphs":[{"text":"Hola mundo."},{"text":" Second part. "}]}"#)
        case ("DELETE", "/v2/transcript/t1"): return (200, #"{"id":"t1","status":"completed","is_deleted":true}"#)
        default: return (404, #"{"error":"Not found"}"#)
        }
    }
    var stages: [AssemblyAI.Stage] = []
    let client = AssemblyAI(apiKey: " secret-key\n", baseURL: server.url, session: server.session, pollInterval: 0.01)
    let transcript = try await client.transcribe(file: audioFile()) { stages.append($0) }

    #expect(transcript.text == "Hola mundo.\n\nSecond part.")
    #expect(transcript.deletedFromServer)
    #expect(stages == [.uploading, .transcribing, .tidyingUp])

    let requests = server.requests()
    #expect(requests.map { "\($0.method) \($0.path)" } == [
        "POST /v2/upload", "POST /v2/transcript",
        "GET /v2/transcript/t1", "GET /v2/transcript/t1", "GET /v2/transcript/t1",
        "GET /v2/transcript/t1/paragraphs", "DELETE /v2/transcript/t1",
    ])
    #expect(requests.allSatisfy { $0.key == "secret-key" })
    #expect(String(decoding: requests[0].body, as: UTF8.self) == "not really audio")
    let submitted = try JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any]
    #expect(submitted?["audio_url"] as? String == "https://cdn.example/upload/1")
    #expect(submitted?["language_detection"] as? Bool == true)
    #expect(submitted?["speech_models"] as? [String] == ["assemblyai-stt-3-7"])
    #expect(submitted?["speaker_labels"] as? Bool == true)
    #expect(submitted?.count == 4)
}

@Test func aConversationSaysWhoSpeaks() async throws {
    let server = FakeServer.start { request, _ in
        switch (request.method, request.path) {
        case ("POST", "/v2/upload"): return (200, #"{"upload_url":"u"}"#)
        case ("POST", "/v2/transcript"): return (200, #"{"id":"t4","status":"queued"}"#)
        case ("GET", "/v2/transcript/t4"):
            return (200, #"""
            {"id":"t4","status":"completed","text":"all of it","utterances":[
              {"speaker":"A","text":"¿Vienes mañana?"},{"speaker":"B","text":" Sí. "},{"speaker":"B","text":"A las diez."},
              {"speaker":"A","text":" "},{"speaker":"A","text":"Perfecto."}]}
            """#)
        default: return (200, "{}")
        }
    }
    let client = AssemblyAI(apiKey: "k", baseURL: server.url, session: server.session, pollInterval: 0.01)
    let transcript = try await client.transcribe(file: audioFile())
    #expect(transcript.text == "Speaker A: ¿Vienes mañana?\n\nSpeaker B: Sí. A las diez.\n\nSpeaker A: Perfecto.")
    #expect(transcript.deletedFromServer)
}

@Test func aFailedTranscriptIsReportedAndStillDeleted() async throws {
    let server = FakeServer.start { request, _ in
        switch (request.method, request.path) {
        case ("POST", "/v2/upload"): return (200, #"{"upload_url":"https://cdn.example/upload/2"}"#)
        case ("POST", "/v2/transcript"): return (200, #"{"id":"t2","status":"queued"}"#)
        case ("GET", "/v2/transcript/t2"): return (200, #"{"id":"t2","status":"error","error":"no spoken audio"}"#)
        default: return (200, "{}")
        }
    }
    let client = AssemblyAI(apiKey: "k", baseURL: server.url, session: server.session, pollInterval: 0.01)
    await #expect(throws: AssemblyAI.Failure.transcription("no spoken audio")) {
        try await client.transcribe(file: audioFile())
    }
    #expect(server.requests().last.map { "\($0.method) \($0.path)" } == "DELETE /v2/transcript/t2")
}

@Test func aRejectedKeySaysSo() async throws {
    let server = FakeServer.start { _, _ in (401, #"{"error":"Authentication error, API token missing/invalid"}"#) }
    let client = AssemblyAI(apiKey: "wrong", baseURL: server.url, session: server.session)
    await #expect(throws: AssemblyAI.Failure.keyRejected) { try await client.transcribe(file: audioFile()) }
    await #expect(throws: AssemblyAI.Failure.keyRejected) { try await client.checkKey() }
    await #expect(throws: AssemblyAI.Failure.noKey) {
        try await AssemblyAI(apiKey: "  ", baseURL: server.url, session: server.session).transcribe(file: audioFile())
    }
}

@Test func withoutParagraphsThePlainTextIsUsed() async throws {
    let server = FakeServer.start { request, _ in
        switch (request.method, request.path) {
        case ("POST", "/v2/upload"): return (200, #"{"upload_url":"u"}"#)
        case ("POST", "/v2/transcript"): return (200, #"{"id":"t3","status":"queued"}"#)
        case ("GET", "/v2/transcript/t3"): return (200, #"{"id":"t3","status":"completed","text":"just the text"}"#)
        case ("DELETE", "/v2/transcript/t3"): return (500, #"{"error":"try later"}"#)
        default: return (500, #"{"error":"boom"}"#)
        }
    }
    let client = AssemblyAI(apiKey: "k", baseURL: server.url, session: server.session, pollInterval: 0.01)
    let transcript = try await client.transcribe(file: audioFile())
    #expect(transcript.text == "just the text")
    #expect(!transcript.deletedFromServer)
}

@Test func replacingANoteKeepsWhatItReplaces() throws {
    let store = try makeStore()
    let note = try store.createNote(content: "written by hand")
    try store.replace(id: note.id, content: "written by an agent")
    #expect(try store.note(id: note.id)?.content == "written by an agent")
    #expect(try store.revisions(noteID: note.id).map(\.content) == ["written by hand"])
    #expect(throws: NoteStoreError.self) { try store.replace(id: "no such note", content: "x") }
    store.close()
}
