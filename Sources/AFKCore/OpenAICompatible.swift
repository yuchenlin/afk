import Foundation

/// One push-to-talk utterance, whichever provider transcribes it.
public protocol SpeechSession: AnyObject {
    /// Live transcript while recording (streaming or local incremental providers), on the main queue.
    var onPartial: (@MainActor @Sendable (String) -> Void)? { get set }
    /// Raw 16 kHz mono PCM16 captured for this utterance (used for history audio retention / Retry).
    var recordedPCM: Data { get }
    func start()
    func append(_ chunk: Data)
    func finish(timeout: TimeInterval, completion: @escaping @MainActor @Sendable (Result<String, Error>) -> Void)
    func cancel()
}

extension GrokSttSession: SpeechSession {}

/// Error text from either response shape: xAI's `{"error": "…"}` or the OpenAI /
/// OpenRouter / Ollama `{"error": {"message": "…"}}`.
public enum APIErrorBody {
    public static func message(from body: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let text = object["error"] as? String { return text }
            if let nested = object["error"] as? [String: Any], let text = nested["message"] as? String { return text }
            if let text = object["message"] as? String { return text }
        }
        return String(decoding: body.prefix(200), as: UTF8.self)
    }
}

/// `POST {base}/audio/transcriptions` (OpenAI format), used for OpenRouter, OpenAI, and
/// local OpenAI-compatible servers. Not streaming: the whole recording is sent at the end.
public enum OpenAITranscriber {
    /// Whisper-style prompts are capped at ~224 tokens; LLM-backed local/cloud endpoints
    /// (Qwen3-ASR, gpt-4o-transcribe, etc.) handle much larger term lists.
    static let maxWhisperPromptTerms = 40
    static let maxPromptTerms = 200

    public static func request(pcm: Data, endpoint: Endpoint, vocabulary: [String]) -> URLRequest? {
        guard let url = endpoint.url("/audio/transcriptions") else { return nil }
        let boundary = "afk-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        endpoint.authorize(&request)
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var fields = [("model", endpoint.model), ("response_format", "json")]
        let limit = endpoint.provider == .whisper ? maxWhisperPromptTerms : maxPromptTerms
        let terms = vocabulary.prefix(limit)
        if !terms.isEmpty { fields.append(("prompt", terms.joined(separator: ", "))) }

        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav(pcm16: pcm, sampleRate: AudioRecorder.sampleRate))
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        return request
    }

    public static func transcribe(
        pcm: Data,
        endpoint: Endpoint,
        vocabulary: [String],
        urlSession: URLSession = .shared,
        completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) -> URLSessionDataTask? {
        guard let request = request(pcm: pcm, endpoint: endpoint, vocabulary: vocabulary) else {
            completion(.failure(URLError(.badURL)))
            return nil
        }
        let task = urlSession.dataTask(with: request) { data, response, error in
            if let error { return completion(.failure(error)) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let body = data ?? Data()
            guard status == 200 else {
                return completion(.failure(GrokSttError.http(status, String(decoding: body, as: UTF8.self))))
            }
            guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let text = object["text"] as? String
            else { return completion(.failure(GrokSttError.badResponse)) }
            completion(.success(cleanTranscript(text)))
        }
        task.resume()
        return task
    }

    /// Normalizes transcripts from Whisper-family models: drops non-speech tags such as
    /// "[BLANK_AUDIO]" or "(music)", and converts Traditional Chinese to Simplified (small
    /// Whisper models often answer Mandarin in Traditional characters).
    public static func cleanTranscript(_ text: String) -> String {
        // Tags are all caps ("[BLANK_AUDIO]", "[NOISE]"); ordinary bracketed words are kept.
        var s = text.replacingOccurrences(of: #"\[[A-Z][A-Z_ ]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\((?:music|silence|noise|inaudible)\)"#, with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
        if s.unicodeScalars.contains(where: Polisher.isCJK),
           let simplified = s.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) {
            s = simplified
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Wraps mono PCM16 in a minimal WAV (RIFF) header.
    public static func wav(pcm16 pcm: Data, sampleRate: Int) -> Data {
        func le32(_ v: Int) -> Data { withUnsafeBytes(of: UInt32(v).littleEndian) { Data($0) } }
        func le16(_ v: Int) -> Data { withUnsafeBytes(of: UInt16(v).littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8)
        d += le32(36 + pcm.count) + Data("WAVE".utf8)
        d += Data("fmt ".utf8) + le32(16) + le16(1) + le16(1)  // PCM, mono
        d += le32(sampleRate) + le32(sampleRate * 2) + le16(2) + le16(16)
        d += Data("data".utf8) + le32(pcm.count) + pcm
        return d
    }
}

/// Records the utterance and transcribes it via OpenAI-compatible `/audio/transcriptions`.
///
/// For local servers (`hasEditableBaseURL`, e.g. local Qwen3-ASR or Whisper), long recordings
/// are incrementally transcribed in the background at natural quiet pauses (Voxt's `pieces`
/// pattern) and show live partial previews in the pill, so `finish` only waits on the final tail.
public final class BatchSpeechSession: SpeechSession, @unchecked Sendable {
    public var onPartial: (@MainActor @Sendable (String) -> Void)?

    private let endpoint: Endpoint
    private let vocabulary: [String]
    private let urlSession: URLSession
    private let enableIncremental: Bool
    private let queue = DispatchQueue(label: "xyz.yuchenlin.afk.batch-stt")

    private var audio = Data()
    private var cancelled = false
    private var finishRequested = false
    private var task: URLSessionDataTask?

    // Incremental background piece state (all confined to `queue`).
    private var committedBytes = 0
    private var committedTexts: [String] = []
    private var pieceInFlight = false
    private var pieceTask: URLSessionDataTask?
    private var previewTask: URLSessionDataTask?
    private var previewText = ""
    private var lastPauseCheckBytes = 0
    private var lastPreviewAt = Date.distantPast
    private var pendingFinish: ((@MainActor @Sendable (Result<String, Error>) -> Void))?

    // 16 kHz mono PCM16 = 32,000 bytes/s.
    private static let bytesPerSecond = AudioRecorder.sampleRate * 2
    private static let pieceTriggerBytes = 14 * bytesPerSecond
    private static let pieceMinCutSample = 10 * AudioRecorder.sampleRate
    private static let pieceMaxBytes = 24 * bytesPerSecond
    private static let previewInterval: TimeInterval = 2.5
    private static let previewMinBytes = Int(1.5 * Double(bytesPerSecond))
    private static let previewMaxBytes = 12 * bytesPerSecond

    public init(
        endpoint: Endpoint,
        vocabulary: [String],
        urlSession: URLSession = .shared,
        enableIncremental: Bool? = nil
    ) {
        self.endpoint = endpoint
        self.vocabulary = vocabulary
        self.urlSession = urlSession
        self.enableIncremental = enableIncremental ?? endpoint.provider.hasEditableBaseURL
    }

    public var recordedPCM: Data {
        queue.sync { audio }
    }

    public func start() {
        sttLog.info("batch: recording for \(self.endpoint.provider.displayName, privacy: .public) \(self.endpoint.model, privacy: .public) (incremental=\(self.enableIncremental, privacy: .public))")
    }

    public func append(_ chunk: Data) {
        queue.async {
            guard !self.cancelled, !self.finishRequested else { return }
            self.audio.append(chunk)
            if self.enableIncremental {
                self.maybeScheduleBackgroundWork()
            }
        }
    }

    /// `timeout` is unused: each HTTP request has its own timeout and the app has a watchdog.
    public func finish(timeout: TimeInterval, completion: @escaping @MainActor @Sendable (Result<String, Error>) -> Void) {
        queue.async {
            guard !self.cancelled else { return }
            self.finishRequested = true
            self.previewTask?.cancel()
            self.previewTask = nil
            if self.pieceInFlight {
                // Wait for the already-running committed piece before transcribing only the tail.
                self.pendingFinish = completion
                return
            }
            self.finishTail(completion: completion)
        }
    }

    public func cancel() {
        queue.async {
            self.cancelled = true
            self.pendingFinish = nil
            self.previewTask?.cancel()
            self.previewTask = nil
            self.pieceTask?.cancel()
            self.pieceTask = nil
            self.task?.cancel()
            self.task = nil
        }
    }

    // MARK: - Incremental Pieces & Live Preview (local ASR)

    private func maybeScheduleBackgroundWork() {
        guard !pieceInFlight else { return }
        let uncommitted = audio.count - committedBytes

        // 1. Committed piece on natural pause (>= 14 s uncommitted) or forced quietest cut (>= 24 s).
        if uncommitted >= Self.pieceTriggerBytes && audio.count - lastPauseCheckBytes >= Self.bytesPerSecond {
            lastPauseCheckBytes = audio.count
            let slice = Data(audio[committedBytes...])
            let sliceSamples = slice.count / 2
            var cutSample: Int?
            if let pause = AudioDSP.findPauseCut(
                in: slice,
                sampleRate: AudioRecorder.sampleRate,
                minSample: Self.pieceMinCutSample,
                maxSample: sliceSamples,
                minPauseMs: 350
            ) {
                cutSample = pause
            } else if uncommitted >= Self.pieceMaxBytes {
                cutSample = AudioDSP.quietestCut(
                    in: slice,
                    fromSample: (sliceSamples * 3) / 4,
                    toSample: sliceSamples,
                    windowSamples: AudioRecorder.sampleRate / 10
                )
            }

            if let cutSample, cutSample > 0 {
                let cutBytes = min(cutSample * 2, slice.count) & ~1
                if cutBytes > Self.bytesPerSecond {
                    startCommittedPiece(byteCount: cutBytes)
                    return
                }
            }
        }

        // 2. Lightweight live preview for the pill while speaking (cancelled immediately on finish).
        let now = Date()
        if previewTask == nil,
           uncommitted >= Self.previewMinBytes,
           uncommitted <= Self.previewMaxBytes,
           now.timeIntervalSince(lastPreviewAt) >= Self.previewInterval {
            lastPreviewAt = now
            let snap = AudioDSP.process(pcm16: Data(audio[committedBytes...]))
            previewTask = OpenAITranscriber.transcribe(
                pcm: snap,
                endpoint: endpoint,
                vocabulary: vocabulary,
                urlSession: urlSession
            ) { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    self.previewTask = nil
                    guard !self.cancelled, !self.finishRequested else { return }
                    if case let .success(text) = result, !text.isEmpty {
                        self.previewText = text
                        self.emitPartial()
                    }
                }
            }
        }
    }

    private func startCommittedPiece(byteCount: Int) {
        previewTask?.cancel()
        previewTask = nil
        pieceInFlight = true
        let targetEnd = committedBytes + byteCount
        let rawPiece = Data(audio[committedBytes..<targetEnd])
        let processed = AudioDSP.process(pcm16: rawPiece)
        let started = Date()
        sttLog.info("batch piece: transcribing \(rawPiece.count, privacy: .public) bytes in background")
        pieceTask = OpenAITranscriber.transcribe(
            pcm: processed,
            endpoint: endpoint,
            vocabulary: vocabulary,
            urlSession: urlSession
        ) { result in
            let seconds = Date().timeIntervalSince(started)
            self.queue.async {
                self.pieceTask = nil
                self.pieceInFlight = false
                guard !self.cancelled else { return }
                switch result {
                case let .success(text):
                    self.committedBytes = targetEnd
                    if !text.isEmpty { self.committedTexts.append(text) }
                    self.previewText = ""
                    sttLog.info("batch piece: committed \(text.count, privacy: .public) chars in \(seconds, privacy: .public)s")
                    self.emitPartial()
                case let .failure(error):
                    sttLog.error("batch piece failed (will retry on finish): \(error.localizedDescription, privacy: .public)")
                }
                if let completion = self.pendingFinish {
                    self.pendingFinish = nil
                    self.finishTail(completion: completion)
                }
            }
        }
    }

    private func emitPartial() {
        let parts = committedTexts + (previewText.isEmpty ? [] : [previewText])
        let text = TranscriptAssembler.join(parts)
        guard !text.isEmpty else { return }
        let handler = onPartial
        DispatchQueue.main.async { handler?(text) }
    }

    private func finishTail(completion: @escaping @MainActor @Sendable (Result<String, Error>) -> Void) {
        let tail = Data(audio[committedBytes...])
        let prefixTexts = committedTexts
        // Under ~0.2 s of remaining audio: return committed pieces immediately (or empty).
        guard tail.count > AudioRecorder.sampleRate * 2 / 5 else {
            let joined = TranscriptAssembler.join(prefixTexts)
            DispatchQueue.main.async { completion(.success(joined)) }
            return
        }
        let processed = AudioDSP.process(pcm16: tail)
        let started = Date()
        // The task's handler retains self until the result is delivered.
        self.task = OpenAITranscriber.transcribe(
            pcm: processed,
            endpoint: self.endpoint,
            vocabulary: self.vocabulary,
            urlSession: self.urlSession
        ) { result in
            let seconds = Date().timeIntervalSince(started)
            self.queue.async {
                guard !self.cancelled else { return }
                switch result {
                case let .success(text):
                    let joined = TranscriptAssembler.join(prefixTexts + [text])
                    sttLog.info("batch: \(joined.count) chars (\(prefixTexts.count) piece(s) + tail in \(seconds, privacy: .public)s)")
                    DispatchQueue.main.async { completion(.success(joined)) }
                case let .failure(error):
                    sttLog.error("batch failed: \(error.localizedDescription, privacy: .public)")
                    if !prefixTexts.isEmpty {
                        let joined = TranscriptAssembler.join(prefixTexts)
                        DispatchQueue.main.async { completion(.success(joined)) }
                    } else {
                        DispatchQueue.main.async { completion(.failure(error)) }
                    }
                }
            }
        }
    }
}
