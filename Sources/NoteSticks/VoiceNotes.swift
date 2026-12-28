import AVFoundation
import AppKit
import NoteSticksCore
import Security

/// The AssemblyAI API key lives in the macOS keychain, not in the settings
/// file or in the notes folder.
enum Keychain {
    struct Failure: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
        }
    }

    /// A build run outside the app (a test run) keeps its own item, away from the real key.
    private static let service = Bundle.main.bundleIdentifier ?? "app.notesticks.NoteSticks.dev"

    private static func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    /// - Parameter secret: nil removes it.
    static func save(_ secret: String?, account: String) throws {
        SecItemDelete(item(account) as CFDictionary)
        guard let secret else { return }
        var new = item(account)
        new[kSecValueData as String] = Data(secret.utf8)
        new[kSecAttrLabel as String] = "NoteSticks: \(account)"
        let status = SecItemAdd(new as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    static func read(account: String) -> String? {
        var query = item(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// What the app and the command line share about voice notes: where the
/// audio goes, which key is used, and how a recording becomes a note.
enum Transcriber {
    static let keyAccount = "AssemblyAI API key"

    /// Recordings stay here, on this Mac. They are not in the notes database,
    /// so they are in none of its backups either.
    static func recordingsFolder(in dataDirectory: URL) -> URL {
        dataDirectory.appendingPathComponent("Recordings", isDirectory: true)
    }

    static func newRecordingURL(in dataDirectory: URL, at date: Date) throws -> URL {
        let folder = recordingsFolder(in: dataDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "recording-\(formatter.string(from: date))"
        var file = folder.appendingPathComponent("\(name).m4a")
        // Two in the same second: neither takes the place of the other.
        var number = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = folder.appendingPathComponent("\(name)-\(number).m4a")
            number += 1
        }
        return file
    }

    /// `ASSEMBLYAI_API_KEY` in the environment wins, for scripts and test runs.
    static func apiKey() -> String? {
        if let key = ProcessInfo.processInfo.environment["ASSEMBLYAI_API_KEY"], !key.isEmpty { return key }
        return Keychain.read(account: keyAccount)
    }

    static func client(key: String) -> AssemblyAI {
        // Test runs point this at a stand-in server.
        let address = ProcessInfo.processInfo.environment["NOTESTICKS_ASSEMBLYAI_URL"].flatMap(URL.init(string:))
        return AssemblyAI(apiKey: key, baseURL: address ?? AssemblyAI.defaultBaseURL)
    }

    static func saveKey(_ key: String?) throws {
        try Keychain.save(key, account: keyAccount)
        Prefs.assemblyAIKeyEnding = key.map { String($0.suffix(4)) }
    }

    /// "Voice note 17 Dec 2026 16:42 · 3:12", a blank line, then what was said.
    static func noteText(transcript: String, recordedAt: Date, duration: TimeInterval?) -> String {
        var title = "Voice note \(Format.stamp(recordedAt))"
        if let duration, duration >= 1 { title += " · \(Format.duration(duration))" }
        let said = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        return title + "\n\n" + (said.isEmpty ? "(No speech was recognised.)" : said)
    }

    static func duration(of file: URL) async -> TimeInterval? {
        guard let time = try? await AVURLAsset(url: file).load(.duration), time.isNumeric else { return nil }
        return time.seconds
    }

    /// Sends the audio to AssemblyAI and stores the text as a new note. The
    /// audio file is left where it is.
    static func transcribe(
        file: URL, into store: NoteStore, recordedAt: Date, duration: TimeInterval?,
        progress: @escaping (AssemblyAI.Stage) -> Void = { _ in }
    ) async throws -> (note: Note, deletedFromServer: Bool) {
        guard let key = apiKey() else { throw AssemblyAI.Failure.noKey }
        let transcript = try await client(key: key).transcribe(file: file, progress: progress)
        let note = try store.createNote(content: noteText(transcript: transcript.text, recordedAt: recordedAt, duration: duration))
        return (note, transcript.deletedFromServer)
    }
}

extension AssemblyAI.Stage {
    /// What is going on, for whoever is waiting.
    var label: String {
        switch self {
        case .uploading: return "Sending the audio to AssemblyAI…"
        case .transcribing: return "Transcribing…"
        case .tidyingUp: return "Deleting AssemblyAI's copy…"
        }
    }
}

/// Records the chosen microphone into an audio file.
final class Recorder: NSObject, AVCaptureFileOutputRecordingDelegate {
    enum Failure: LocalizedError {
        case noMicrophone
        case cannotUse(String)

        var errorDescription: String? {
            switch self {
            case .noMicrophone: return "No microphone was found."
            case .cannotUse(let name): return "The microphone \"\(name)\" could not be used."
            }
        }
    }

    /// The recording ended and its file is closed: because it was stopped, or
    /// by itself (the microphone was unplugged, the disk filled up). Called
    /// with the file, or with what went wrong, and with when it had started.
    var onFinish: ((Result<URL, Error>, Date) -> Void)?

    private var session: AVCaptureSession?
    private var output: AVCaptureAudioFileOutput?
    private var began = Date()
    private(set) var startedAt: Date?
    private(set) var microphoneName = ""

    var isRecording: Bool { startedAt != nil }

    static func microphones() -> [AVCaptureDevice] {
        let kinds: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            kinds = [.microphone, .external]
        } else {
            kinds = [.builtInMicrophone, .externalUnknown]
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: kinds, mediaType: .audio, position: .unspecified).devices
    }

    /// The microphone chosen in Settings, or the system's when none is chosen or it is unplugged.
    static func microphone(id: String?) -> AVCaptureDevice? {
        id.flatMap { id in microphones().first { $0.uniqueID == id } } ?? AVCaptureDevice.default(for: .audio)
    }

    /// Asks macOS for the microphone, the first time, and reports the answer.
    static func requestAccess(_ answer: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            answer(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { allowed in
                DispatchQueue.main.async { answer(allowed) }
            }
        default:
            answer(false)
        }
    }

    func start(microphoneID: String?, to file: URL) throws {
        guard let device = Self.microphone(id: microphoneID) else { throw Failure.noMicrophone }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioFileOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw Failure.cannotUse(device.localizedName) }
        session.addInput(input)
        session.addOutput(output)
        // Speech: one channel of AAC is plenty, and about 0.5 MB per minute.
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        session.startRunning()
        output.startRecording(to: file, outputFileType: .m4a, recordingDelegate: self)
        self.session = session
        self.output = output
        microphoneName = device.localizedName
        began = Date()
        startedAt = began
    }

    /// Test hook: a recording without a microphone, made from an audio file.
    func debugStart(hearing sound: URL, to file: URL) throws {
        try FileManager.default.copyItem(at: sound, to: file)
        debugFile = file
        began = Date()
        startedAt = began
    }

    private var debugFile: URL?

    /// Ends the recording. `onFinish` is called once the file is complete.
    func stop() {
        if let file = debugFile, isRecording {
            startedAt = nil
            // As with a microphone, the file is closed a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.debugFile = nil
                self.onFinish?(.success(file), self.began)
            }
            return
        }
        guard let output, isRecording else { return }
        startedAt = nil
        output.stopRecording()
    }

    /// Whether a file is still being written (also for a moment after `stop`).
    var isWriting: Bool { output != nil || debugFile != nil }

    /// How loud the microphone is right now, from 0 (silence) to 1. Nil when
    /// nothing is being recorded or macOS does not say.
    var level: Double? {
        guard isRecording, let output else { return nil }
        // The loudest channel: an audio interface often has the microphone on one of several.
        let channels = output.connections.flatMap(\.audioChannels)
        return channels.map(\.averagePowerLevel).max().map(Loudness.fraction(decibels:))
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo file: URL, from connections: [AVCaptureConnection], error: Error?) {
        // An error here can still come with a complete file, when the recording was cut short.
        let complete = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        let finish = {
            self.session?.stopRunning()
            self.session = nil
            self.output = nil
            self.startedAt = nil
            self.onFinish?(complete ? .success(file) : .failure(error ?? Failure.cannotUse(self.microphoneName)), self.began)
        }
        if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
    }
}

/// Voice notes: record, send the audio to AssemblyAI, store the text as a note.
final class VoiceNotes: @unchecked Sendable {
    /// The microphone is on: a recording has really begun.
    var onStart: (() -> Void)?
    /// Something to show changed: recording started or stopped, a transcript is under way.
    var onChange: (() -> Void)?
    /// A transcript was stored as this note.
    var onNote: ((Note) -> Void)?
    /// Title and explanation of something that went wrong.
    var onProblem: ((String, String) -> Void)?
    /// There is no API key yet.
    var onMissingKey: (() -> Void)?
    /// macOS asked whether NoteSticks may use the microphone, and got its answer.
    var onMicrophoneAnswer: (() -> Void)?

    private let store: NoteStore
    private let recorder = Recorder()
    private var starting = false
    /// macOS is asking, right now, whether NoteSticks may use the microphone.
    /// Its question has the keyboard until it is answered.
    private(set) var isAskingForMicrophone = false
    /// Transcripts being made, and what the latest one is doing.
    private(set) var transcribing = 0
    private(set) var stage: AssemblyAI.Stage?

    init(store: NoteStore) {
        self.store = store
        recorder.onFinish = { [weak self] result, began in
            guard let self else { return }
            let name = self.recordingName
            // Left for later, it stays on the list of recordings to transcribe.
            let isForLater = self.quitting || self.goingToSleep
            self.recordingName = nil
            self.goingToSleep = false
            switch result {
            case .success(let file):
                if !isForLater { self.transcribeRecording(file, recordedAt: began) }
                self.onChange?()
            case .failure(let error):
                self.onChange?()
                // No alert now: it would hold up the quitting or the sleep.
                guard !isForLater else { return }
                if let name { self.pending.removeAll { $0 == name } }
                self.onProblem?("The recording could not be finished", error.localizedDescription)
            }
        }
    }

    private var quitting = false
    /// The recording is being closed because the Mac goes to sleep.
    private var goingToSleep = false
    /// Waits for the network after waking up.
    private var afterWaking: DispatchWorkItem?
    /// File name of the recording being made.
    private var recordingName: String?
    /// Paths of the audio files whose text is on its way.
    private var underWay: Set<String> = []

    private static func path(_ file: URL) -> String { file.resolvingSymlinksInPath().path }

    /// Between the end of a recording and the start of its transcript: the
    /// file is being closed, or its length read.
    var isSettling: Bool { (!isRecording && recorder.isWriting) || underWay.count > transcribing }

    /// File names of the recordings whose text is not in yet. They are written
    /// down with the notes: what quitting, an update or sleep interrupts is
    /// taken up again.
    private var pending: [String] {
        get { (try? store.meta("pending_recordings"))?.split(separator: "\n").map(String.init) ?? [] }
        set {
            do {
                try store.setMeta("pending_recordings", newValue.joined(separator: "\n"))
            } catch {
                NSLog("NoteSticks: could not note down the recordings to transcribe: \(error)")
            }
        }
    }

    /// Transcribes the recordings that something interrupted.
    func takeUpPending() {
        guard Self.hasKey else { return }
        let folder = Transcriber.recordingsFolder(in: store.directory)
        for name in pending where name != recordingName {
            let file = folder.appendingPathComponent(name)
            if underWay.contains(Self.path(file)) { continue }
            if FileManager.default.fileExists(atPath: file.path) {
                transcribeRecording(file)
            } else {
                pending.removeAll { $0 == name }
            }
        }
    }

    /// Nobody says anything in less than a second: that is the shortcut pressed
    /// twice by accident. It gets no note and is not sent; its audio stays.
    private func transcribeRecording(_ file: URL, recordedAt: Date? = nil) {
        underWay.insert(Self.path(file))
        Task { [weak self] in
            // Read from the file: a recording that was cut short is shorter than the clock said.
            let length = await Transcriber.duration(of: file)
            await MainActor.run { [weak self] in
                guard let self else { return }
                if let length, length < 1 {
                    self.isDone(with: file)
                    self.onChange?()
                } else {
                    self.send(file, recordedAt: recordedAt, duration: length)
                }
            }
        }
    }

    private func isDone(with file: URL) {
        underWay.remove(Self.path(file))
        let folder = Transcriber.recordingsFolder(in: store.directory)
        pending.removeAll { Self.path(folder.appendingPathComponent($0)) == Self.path(file) }
    }
    /// Test hook: what is recorded instead of the microphone.
    var debugSound: URL?

    /// The app is about to quit: close the audio file, so that it can be
    /// played and transcribed later. Waits for it, but not for long.
    func finishBeforeQuitting() {
        guard recorder.isWriting else { return }
        quitting = true
        closeRecording()
    }

    /// The Mac is about to sleep: the recording ends here, and is transcribed
    /// after waking up, when there is a network again.
    func finishBeforeSleep() {
        afterWaking?.cancel()  // asleep again before it got to them
        guard recorder.isWriting else { return }
        goingToSleep = true
        closeRecording()
    }

    func wokeUp() {
        afterWaking?.cancel()
        guard !pending.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.takeUpPending() }
        afterWaking = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func closeRecording() {
        recorder.stop()
        let limit = Date().addingTimeInterval(3)
        while recorder.isWriting, Date() < limit {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }

    var recordingSince: Date? { recorder.startedAt }
    var isRecording: Bool { recorder.isRecording }
    /// How loud the microphone is right now, 0 to 1; nil when it cannot be told.
    var inputLevel: Double? { recorder.level }
    var isBusy: Bool { isRecording || transcribing > 0 }

    static var hasKey: Bool {
        Prefs.assemblyAIKeyEnding != nil || ProcessInfo.processInfo.environment["ASSEMBLYAI_API_KEY"]?.isEmpty == false
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    private func startRecording() {
        // Not while the previous recording's file is still being closed.
        guard !starting, !recorder.isWriting else { return }
        guard Self.hasKey else {
            onMissingKey?()
            return
        }
        if let debugSound {
            begin { try recorder.debugStart(hearing: debugSound, to: $0) }
            return
        }
        // macOS only lets an app with a stated reason ask for the microphone,
        // and that reason is in the app bundle.
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            onProblem?("Recording needs the installed app", "Run NoteSticks from its app to record.")
            return
        }
        starting = true
        isAskingForMicrophone = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
        Recorder.requestAccess { [weak self] allowed in
            guard let self else { return }
            self.starting = false
            if self.isAskingForMicrophone {
                self.isAskingForMicrophone = false
                self.onMicrophoneAnswer?()
            }
            guard allowed else {
                self.onProblem?(
                    "NoteSticks may not use the microphone",
                    "Allow it in System Settings → Privacy & Security → Microphone, then try again."
                )
                return
            }
            self.begin { try self.recorder.start(microphoneID: Prefs.microphoneID, to: $0) }
        }
    }

    private func begin(_ record: (URL) throws -> Void) {
        do {
            let file = try Transcriber.newRecordingURL(in: store.directory, at: Date())
            try record(file)
            recordingName = file.lastPathComponent
            pending.append(file.lastPathComponent)
            onStart?()
            onChange?()
        } catch {
            onProblem?("Could not start recording", error.localizedDescription)
        }
    }

    private func stopRecording() {
        recorder.stop()
        onChange?()
    }

    /// Transcribes a file picked by hand, unless that is being done already.
    func transcribe(file: URL) {
        guard underWay.insert(Self.path(file)).inserted else { return }
        send(file)
    }

    /// - Parameters:
    ///   - recordedAt: nil to use the file's own date.
    private func send(_ file: URL, recordedAt: Date? = nil, duration: TimeInterval? = nil) {
        guard Self.hasKey else {
            underWay.remove(Self.path(file))
            onChange?()
            onMissingKey?()
            return
        }
        transcribing += 1
        stage = .uploading
        onChange?()
        let store = self.store
        Task { [weak self] in
            let made = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            let length: TimeInterval?
            if let duration { length = duration } else { length = await Transcriber.duration(of: file) }
            let outcome: Result<(note: Note, deletedFromServer: Bool), Error>
            do {
                outcome = .success(try await Transcriber.transcribe(
                    file: file, into: store, recordedAt: recordedAt ?? made ?? Date(), duration: length,
                    progress: { [weak self] stage in
                        DispatchQueue.main.async { [weak self] in
                            self?.stage = stage
                            self?.onChange?()
                        }
                    }
                ))
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isDone(with: file)
                self.transcribing -= 1
                if self.transcribing == 0 { self.stage = nil }
                self.onChange?()
                switch outcome {
                case .success(let made):
                    if !made.deletedFromServer {
                        NSLog("NoteSticks: the transcript is stored, but AssemblyAI's copy could not be deleted")
                    }
                    self.onNote?(made.note)
                case .failure(let error):
                    self.onProblem?(
                        "The recording was not transcribed",
                        """
                        \(error.localizedDescription)

                        The audio is safe, at:
                        \(file.path)

                        To try again: ··· menu → Transcribe Audio File…
                        """
                    )
                }
            }
        }
    }
}
