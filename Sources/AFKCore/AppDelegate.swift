import AppKit
import ApplicationServices
import AVFoundation
import Security

/// Menu-bar agent: hold the shortcut (⌘G by default) → Grok speech-to-text → paste at caret.
@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let keyMonitor = KeyMonitor(hotkey: Hotkey.load())
    private let injector = TextInjector()
    private let recorder = AudioRecorder()
    private let overlay = ListeningOverlay()
    private var lexicon = VocabularyStore.load()
    private var lexiconModifiedAt = VocabularyStore.modificationDate()
    private let suggestions = SuggestionStore()
    private let editWatcher = EditWatcher()
    private lazy var vocabularyWindow = VocabularyWindowController(suggestions: suggestions)
    private let history = HistoryStore()
    private let settingsWindow = SettingsWindowController()
    private lazy var historyWindow = HistoryWindowController(
        store: history,
        paste: { [weak self] text in self?.injector.paste(text) },
        retry: { [weak self] entry, done in self?.retryHistoryEntry(entry, completion: done) }
    )

    /// Holds shorter than this are treated as taps; combo taps are passed through to the app.
    private let minimumHold: TimeInterval = 0.15
    /// Hands-free mode: presses shorter than this start hands-free; longer ones act as push-to-talk.
    private let handsFreeTapLimit: TimeInterval = 0.5
    /// Brief post-release capture window so the final syllable and in-flight audio buffers aren't clipped.
    private let tailCaptureDelay: TimeInterval = 0.18
    private let recordingTimeout: TimeInterval = 10

    private enum Capture {
        /// Push-to-talk: ends when the shortcut is released.
        case hold
        /// Ends on the next shortcut press, Esc (cancel), or auto-stop.
        case handsFree
    }

    private var enabled = true
    private var settings = TalkSettings.load()
    private var capture: Capture?
    private var pressStartedAt: Date?
    /// The release after a press that ended hands-free recording must not start anything.
    private var ignoreNextRelease = false
    private var session: SpeechSession?
    /// Why the current press can't record (missing key or microphone access).
    private var captureProblem: String?
    private var pauseDetector: PauseDetector?
    private var pauseTimer: Timer?
    /// Set while a `--self-test-*` step starts a recording; that recording shows its result
    /// instead of pasting. Real shortcut presses during a self-test still paste.
    private var selfTestStartingCapture = false
    private var captureIsSelfTest = false
    private var captureStartedAt: Date?
    /// After a permission error, polishing is skipped until this time so dictation stays fast.
    private var polishPausedUntil: Date?
    private var polishProblem: String?
    /// Avoids redundant local polish warm-ups during back-to-back dictations.
    private var lastPolishWarmUpAt: Date = .distantPast
    /// Missing or rejected API key / unknown model; shown at the top of the menu.
    private var apiProblem: String?
    /// Identifies the utterance awaiting a result; stale results and the watchdog check it.
    private var pendingResultID: UUID?
    private var tailFinishWork: DispatchWorkItem?
    private var copyLastItem: NSMenuItem!
    private var recordingTimeoutWork: DispatchWorkItem?
    private var permissionTimer: Timer?
    private var hasPermission = false
    private var permissionItem: NSMenuItem!
    private var microphonePermissionItem: NSMenuItem!
    private var signingWarningItem: NSMenuItem!
    private var hintItem: NSMenuItem!
    private var enableItem: NSMenuItem!
    private var shortcutItem: NSMenuItem!
    private var microphoneItem: NSMenuItem!
    private var talkModeItem: NSMenuItem!
    private var vocabularyItem: NSMenuItem!
    private var historyItem: NSMenuItem!
    private var outputItem: NSMenuItem!
    private var apiItem: NSMenuItem!
    /// iCloud KVS vocabulary remote-change observer (retained for process lifetime).
    private var vocabularyiCloudObserver: NSObjectProtocol?


    private var hotkey: Hotkey { keyMonitor.hotkey }
    private var isRecordingShortcut: Bool { recordingTimeoutWork != nil }

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        sttLog.info("AFK launched: \(AppVersion.current.menuTitle, privacy: .public) (\(Bundle.main.bundlePath, privacy: .public))")
        setupStatusItem()
        if case let .failure(problem) = Endpoint.current(for: .speech) { setApiProblem(problem.localizedDescription) }
        promptAccessibilityIfNeeded()

        keyMonitor.onHotkeyDown = { [weak self] in self?.hotkeyDown() }
        keyMonitor.onHotkeyUp = { [weak self] in self?.hotkeyUp() }
        keyMonitor.onRecordingFinished = { [weak self] in self?.finishRecording($0) }
        keyMonitor.onRecordingRejected = { NSSound.beep() }
        keyMonitor.onEscape = { [weak self] in self?.cancelHandsFree() }
        vocabularyWindow.onSave = { [weak self] lexicon in self?.vocabularySaved(lexicon) }
        settingsWindow.onSave = { [weak self] in self?.settingsSaved() }
        editWatcher.onCorrection = { [weak self] correction in
            guard let self else { return }
            if self.suggestions.record(
                heard: correction.heard,
                corrected: correction.corrected,
                existingLexicon: self.lexicon
            ) {
                self.refreshVocabularyMenu()
            }
        }
        installEditMenu()

        if !startListening() {
            overlay.showNotice("AFK needs Accessibility permission — see the menu bar", symbol: "exclamationmark.triangle.fill", autoHideAfter: 4)
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [self] granted in
                DispatchQueue.main.async {
                    self.refreshPermissionMenuItems()
                    if granted {
                        self.warmMicrophone()
                    } else {
                        self.showMicrophoneAlert()
                    }
                }
            }
        } else if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
            warmMicrophone()
        }
        refreshPermissionMenuItems()
        warmUpPolishModelIfLocal()
        runSelfTestIfRequested()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.enabled else { return }
                _ = self.startListening()
            }
        }

        // iCloud KVS vocabulary: pull remote (LWW) then watch for other-device edits.
        syncVocabularyFromiCloud()
        vocabularyiCloudObserver = VocabularyStore.observeExternalChanges { [weak self] in
            Task { @MainActor in self?.syncVocabularyFromiCloud() }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        stopCapture(finish: false)
        keyMonitor.stop()
    }

    // MARK: - Listening

    /// Starts the key listener; while Accessibility is missing, retries every 2s so it
    /// starts as soon as the user grants permission.
    @discardableResult
    private func startListening() -> Bool {
        if keyMonitor.start() {
            permissionTimer?.invalidate()
            permissionTimer = nil
            setPermission(true)
            return true
        }
        setPermission(false)
        if permissionTimer == nil {
            permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.keyMonitor.start() else { return }
                    self.permissionTimer?.invalidate()
                    self.permissionTimer = nil
                    self.setPermission(true)
                    self.overlay.showDone("AFK is ready — \(self.talkHint)")
                }
            }
        }
        return false
    }

    private func setPermission(_ granted: Bool) {
        hasPermission = granted
        refreshPermissionMenuItems()
        refreshShortcutMenu()
        refreshIdleTitle()
    }

    // MARK: - Talking

    private func hotkeyDown() {
        guard enabled, !isRecordingShortcut else { return }
        editWatcher.finishNow()
        if capture == .handsFree {
            ignoreNextRelease = true
            stopCapture(finish: true, tail: tailCaptureDelay)
            return
        }
        guard capture == nil, pendingResultID == nil else { return }

        let now = Date()
        pressStartedAt = now
        captureProblem = startCapture(.hold, at: now)
        if let problem = captureProblem {
            // Wait out the tap window so a quick shortcut tap doesn't flash a warning.
            DispatchQueue.main.asyncAfter(deadline: .now() + minimumHold) { [weak self] in
                guard let self, self.pressStartedAt == now else { return }
                self.overlay.showNotice(problem, symbol: "exclamationmark.triangle.fill", autoHideAfter: nil)
            }
        }
    }

    private func hotkeyUp() {
        if ignoreNextRelease {
            ignoreNextRelease = false
            return
        }
        guard let pressed = pressStartedAt else { return }
        pressStartedAt = nil
        let held = Date().timeIntervalSince(pressed)

        if let problem = captureProblem {
            captureProblem = nil
            if held >= minimumHold {
                overlay.showNotice(problem, symbol: "exclamationmark.triangle.fill", autoHideAfter: 4)
            } else {
                overlay.hide()
                if settings.mode == .hold { keyMonitor.replay(hotkey) }
            }
            return
        }
        guard capture == .hold else { return }

        switch settings.mode {
        case .handsFree where held < handsFreeTapLimit:
            enterHandsFree()
        case .hold where held < minimumHold:
            stopCapture(finish: false)
            overlay.hide()
            keyMonitor.replay(hotkey)
        default:
            stopCapture(finish: true, tail: tailCaptureDelay)
        }
    }

    private func enterHandsFree() {
        capture = .handsFree
        keyMonitor.interceptsEscape = true
        overlay.setHint("\(hotkey.displayName) to finish · esc to cancel")
        pauseTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkPause() }
        }
    }

    private func checkPause() {
        guard capture == .handsFree, let detector = pauseDetector,
              detector.shouldStop(at: Date(), autoStop: settings.autoStopAfterPause)
        else { return }
        stopCapture(finish: true)
    }

    private func cancelHandsFree() {
        guard capture == .handsFree else { return }
        stopCapture(finish: false)
        overlay.showNotice("Cancelled", symbol: "xmark.circle.fill", autoHideAfter: 1.2)
    }

    /// Starts mic capture and a streaming session; returns a user-facing reason if it can't.
    private func startCapture(_ kind: Capture, at start: Date) -> String? {
        let endpoint: Endpoint
        switch Endpoint.current(for: .speech) {
        case let .success(e):
            endpoint = e
        case let .failure(problem):
            setApiProblem(problem.localizedDescription)
            return problem.localizedDescription
        }
        sttLog.info("speech via \(endpoint.provider.displayName, privacy: .public) \(endpoint.model, privacy: .public)")
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [self] granted in
                DispatchQueue.main.async {
                    self.refreshPermissionMenuItems()
                    if !granted { self.showMicrophoneAlert() }
                }
            }
            return "Allow microphone access, then try again"
        default:
            showMicrophoneAlert()
            return "Microphone is off for AFK — open System Settings from the menu"
        }

        reloadLexiconIfChangedOnDisk()
        let session: SpeechSession
        if endpoint.provider == .xai {
            var sttConfig = GrokSttConfig(apiKey: endpoint.apiKey ?? "", keyterms: lexicon.keyTermsForStt)
            sttConfig.model = endpoint.model
            session = GrokSttSession(config: sttConfig)
        } else {
            session = BatchSpeechSession(endpoint: endpoint, vocabulary: lexicon.termsForPolish)
        }
        session.onPartial = { [weak self] text in
            guard let self else { return }
            self.overlay.updateTranscript(text)
            self.pauseDetector?.transcriptChanged(to: text, at: Date())
        }
        // Open the mic before the socket. Speech during the handshake stays buffered,
        // instead of being lost while the engine is still starting.
        do {
            try recorder.start(
                device: selectedInputDevice(),
                onChunk: { session.append($0) },
                onLevel: { [weak self] level in
                    DispatchQueue.main.async { self?.overlay.updateLevel(level) }
                }
            )
        } catch {
            session.cancel()
            return "Microphone error: \(error.localizedDescription)"
        }
        session.start()
        self.session = session
        capture = kind
        if endpoint.provider.hasEditableBaseURL {
            // Avoid waking two local MLX/GPU models at the exact same instant (they fight over
            // unified memory and SSD swap); let local ASR page in exclusively first.
            warmUpSpeechModelIfLocal(endpoint)
        } else {
            warmUpPolishModelIfLocal()
        }
        captureIsSelfTest = selfTestStartingCapture
        captureStartedAt = start
        pauseDetector = PauseDetector(startedAt: start)
        setStatusIcon(active: true, text: nil)
        statusItem.button?.toolTip = "AFK recording…"
        overlay.showListening()
        return nil
    }

    /// Ends the current recording; `finish` transcribes and pastes (unless a CLI self-test).
    /// A short `tail` keeps the mic open briefly after manual key-up so the last syllable and
    /// in-flight audio buffers are not clipped.
    private func stopCapture(finish: Bool, tail: TimeInterval = 0) {
        if !finish, let work = tailFinishWork {
            work.cancel()
            tailFinishWork = nil
            pendingResultID = nil
            recorder.stop()
            refreshIdleTitle()
            let pendingSession = self.session
            self.session = nil
            pendingSession?.cancel()
        }
        guard capture != nil else { return }
        capture = nil
        pauseTimer?.invalidate()
        pauseTimer = nil
        pauseDetector = nil
        keyMonitor.interceptsEscape = false

        guard finish, let session = self.session else {
            recorder.stop()
            refreshIdleTitle()
            let s = self.session
            self.session = nil
            s?.cancel()
            return
        }

        let isSelfTest = captureIsSelfTest
        let duration = captureStartedAt.map { Date().timeIntervalSince($0) }
        let resultID = UUID()
        pendingResultID = resultID
        overlay.showTranscribing()

        let finalizeCapture: @MainActor () -> Void = { [weak self] in
            guard let self, self.pendingResultID == resultID else { return }
            self.tailFinishWork = nil
            self.recorder.stop()
            self.refreshIdleTitle()
            self.session = nil
            self.finishUtterance(
                session,
                resultID: resultID,
                paste: !isSelfTest,
                record: !isSelfTest,
                duration: duration
            )
        }

        if tail > 0 {
            let work = DispatchWorkItem {
                Task { @MainActor in finalizeCapture() }
            }
            tailFinishWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + tail, execute: work)
        } else {
            finalizeCapture()
        }
    }

    private func finishUtterance(
        _ session: SpeechSession,
        resultID id: UUID,
        paste: Bool,
        record: Bool,
        duration: TimeInterval?
    ) {
        let pcm = session.recordedPCM
        session.finish(timeout: 6) { [weak self] result in
            guard let self, self.pendingResultID == id else { return }
            self.pendingResultID = nil
            self.deliver(result, pcm: pcm, paste: paste, record: record, duration: duration)
        }
        // The session falls back to batch after 6s and batch times out after 20s.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.pendingResultID == id else { return }
            self.pendingResultID = nil
            session.cancel()
            if record {
                self.saveFailedRecording(pcm: pcm, duration: duration, reason: "Timed out")
            }
            self.overlay.showNotice("Transcription timed out — recording saved in History to Retry", symbol: "exclamationmark.triangle.fill", autoHideAfter: 5)
        }
    }

    /// Saves audio for a failed dictation so the user can Retry from History without re-speaking.
    private func saveFailedRecording(pcm: Data?, duration: TimeInterval?, reason: String) {
        guard let pcm, pcm.count > AudioRecorder.sampleRate * 2 / 5 else { return }
        let id = UUID()
        guard let fileName = history.saveRecording(pcm16: pcm, for: id) else { return }
        history.add(TranscriptEntry(
            id: id,
            text: "[\(reason) — open History to Retry]",
            rawText: nil,
            duration: duration,
            appName: NSWorkspace.shared.frontmostApplication?.localizedName,
            pasted: false,
            audioFileName: fileName
        ))
        refreshHistoryMenu()
    }

    /// The saved input device, or nil (system default) if none is saved or it's unplugged.
    private func selectedInputDevice() -> AudioInputDevice? {
        guard let uid = settings.inputDeviceUID else { return nil }
        if let device = AudioDevices.device(uid: uid) { return device }
        sttLog.info("saved microphone is unavailable; using the system default")
        return nil
    }

    private func deliver(_ result: Result<String, Error>, pcm: Data? = nil, paste: Bool, record: Bool, duration: TimeInterval?) {
        if case .success = result { setApiProblem(nil) }
        switch result {
        case let .success(text) where !text.isEmpty:
            let withAliases = lexicon.applyReplacements(to: text)
            switch settings.outputStyle {
            case .original:
                finalize(withAliases, raw: withAliases == text ? nil : text, pcm: pcm, paste: paste, record: record, duration: duration)
                return
            case .fast:
                let cleaned = lexicon.applyReplacements(to: Polisher.stripFillers(withAliases))
                finalize(cleaned, raw: cleaned == text ? nil : text, pcm: pcm, paste: paste, record: record, duration: duration)
                return
            case .polished:
                guard Polisher.shouldPolish(withAliases) else {
                    finalize(withAliases, raw: withAliases == text ? nil : text, pcm: pcm, paste: paste, record: record, duration: duration)
                    return
                }
                if let until = polishPausedUntil, until > Date() {
                    finalize(withAliases, raw: withAliases == text ? nil : text, pcm: pcm, paste: paste, record: record, duration: duration,
                             fallbackReason: polishProblem ?? "polish unavailable")
                    return
                }
                polish(raw: text, prepared: withAliases, pcm: pcm, paste: paste, record: record, duration: duration)
            }
        case .success:
            overlay.showNotice("Didn't catch any speech — try again", symbol: "mic.slash.fill")
        case let .failure(error):
            if record {
                saveFailedRecording(pcm: pcm, duration: duration, reason: "Transcription failed")
            }
            if let problem = Self.apiProblem(for: error) {
                setApiProblem(problem + " — open Settings…")
                overlay.showNotice("\(problem) — open AFK → Settings… to test your key", symbol: "key.fill", autoHideAfter: 6)
            } else {
                overlay.showNotice("Transcription failed: \(error.localizedDescription)", symbol: "exclamationmark.triangle.fill", autoHideAfter: 5)
            }
        }
    }

    /// Recognizes key and model errors from speech-to-text, which need the user to act in Settings.
    static func apiProblem(for error: Error, provider: Provider = ProviderSettings.provider(for: .speech)) -> String? {
        guard case let GrokSttError.http(status, body) = error else { return nil }
        let model = ProviderSettings.model(for: .speech, provider: provider)
        switch KeyCheck.from(status: status, body: Data(body.utf8), model: model, seconds: 0) {
        case .invalidKey: return "\(provider.displayName) API key rejected"
        case .noAccess: return "\(provider.displayName) key has no speech-to-text access"
        case .modelNotFound: return "Speech model “\(model)” not found"
        default: return nil
        }
    }

    private func setApiProblem(_ problem: String?) {
        guard apiProblem != problem else { return }
        apiProblem = problem
        refreshApiMenu()
    }

    private func refreshApiMenu() {
        apiItem.title = "⚠️ " + (apiProblem ?? "")
        apiItem.isHidden = apiProblem == nil
    }

    @objc private func openSettings(_ sender: NSMenuItem?) {
        settingsWindow.show()
    }

    private func settingsSaved() {
        lastPolishWarmUpAt = .distantPast
        warmUpPolishModelIfLocal()
        setApiProblem(nil)
        polishProblem = nil
        polishPausedUntil = nil
        refreshOutputMenu()
        overlay.showDone("Settings saved — used from the next recording")
    }

    private func polish(raw: String, prepared: String, pcm: Data?, paste: Bool, record: Bool, duration: TimeInterval?) {
        guard case let .success(endpoint) = Endpoint.current(for: .polish) else {
            let stripped = lexicon.applyReplacements(to: Polisher.stripFillers(prepared))
            finalize(stripped, raw: stripped == raw ? nil : raw, pcm: pcm, paste: paste, record: record, duration: duration,
                     fallbackReason: "polish provider not set up (see Settings)")
            return
        }
        overlay.showPolishing()
        let id = UUID()
        pendingResultID = id
        let activeLexicon = lexicon
        let cutoff = Date().addingTimeInterval(-15 * 60)
        let recent = history.entries
            .prefix(5)
            .filter { $0.date >= cutoff }
            .map(\.text)
        let appName = NSWorkspace.shared.frontmostApplication?.localizedName
        let config = PolishConfig(
            endpoint: endpoint,
            vocabulary: activeLexicon.termsForPolish,
            recentContext: Array(recent.reversed()),
            appName: appName
        )
        Polisher.polish(prepared, config: config) { [weak self] result in
            guard let self, self.pendingResultID == id else { return }
            self.pendingResultID = nil
            switch result {
            case let .success(polished):
                if endpoint.provider.hasEditableBaseURL { self.lastPolishWarmUpAt = Date() }
                self.polishProblem = nil
                self.polishPausedUntil = nil
                let final = activeLexicon.applyReplacements(to: polished)
                self.finalize(final, raw: final == raw ? nil : raw, pcm: pcm, paste: paste, record: record, duration: duration)
            case let .failure(error):
                let reason = error.localizedDescription
                if case PolishError.permissionDenied = error {
                    self.polishProblem = "polish unavailable: \(reason) (see Settings → Test Key)"
                    self.polishPausedUntil = Date().addingTimeInterval(300)
                    self.refreshOutputMenu()
                }
                let stripped = activeLexicon.applyReplacements(to: Polisher.stripFillers(prepared))
                self.finalize(stripped, raw: stripped == raw ? nil : raw, pcm: pcm, paste: paste, record: record, duration: duration,
                              fallbackReason: "polish failed: \(reason)")
            }
        }
    }

    /// Re-runs STT + Polish + vocabulary on a History entry's saved WAV recording.
    private func retryHistoryEntry(
        _ entry: TranscriptEntry,
        completion: @escaping @MainActor @Sendable (Result<TranscriptEntry, Error>) -> Void
    ) {
        reloadLexiconIfChangedOnDisk()
        guard let pcm = history.loadRecordingPCM(for: entry) else {
            completion(.failure(AudioRecorder.RecorderError.noInput))
            return
        }
        let endpoint: Endpoint
        switch Endpoint.current(for: .speech) {
        case let .success(e): endpoint = e
        case let .failure(problem):
            completion(.failure(problem))
            return
        }
        let activeLexicon = lexicon
        let processed = AudioDSP.process(pcm16: pcm)
        let finishSpeech: @Sendable (Result<String, Error>) -> Void = { [weak self] sttResult in
            Task { @MainActor in
                guard let self else { return }
                switch sttResult {
                case let .failure(err):
                    completion(.failure(err))
                case let .success(raw):
                    let prepared = activeLexicon.applyReplacements(to: raw)
                    let commit: @MainActor (String, String?) -> Void = { finalText, rawText in
                        let updated = TranscriptEntry(
                            id: entry.id,
                            date: entry.date,
                            text: finalText,
                            rawText: rawText,
                            duration: entry.duration,
                            appName: entry.appName,
                            pasted: entry.pasted,
                            audioFileName: entry.audioFileName
                        )
                        self.history.update(updated)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(finalText, forType: .string)
                        completion(.success(updated))
                    }
                    guard self.settings.outputStyle == .polished,
                          Polisher.shouldPolish(prepared),
                          case let .success(polishEndpoint) = Endpoint.current(for: .polish)
                    else {
                        commit(prepared, prepared == raw ? nil : raw)
                        return
                    }
                    let cfg = PolishConfig(
                        endpoint: polishEndpoint,
                        vocabulary: activeLexicon.termsForPolish,
                        appName: entry.appName
                    )
                    Polisher.polish(prepared, config: cfg) { polishResult in
                        switch polishResult {
                        case let .success(polished):
                            let final = activeLexicon.applyReplacements(to: polished)
                            commit(final, final == raw ? nil : raw)
                        case .failure:
                            let stripped = activeLexicon.applyReplacements(to: Polisher.stripFillers(prepared))
                            commit(stripped, stripped == raw ? nil : raw)
                        }
                    }
                }
            }
        }
        if endpoint.provider == .xai {
            var cfg = GrokSttConfig(apiKey: endpoint.apiKey ?? "", keyterms: activeLexicon.keyTermsForStt)
            cfg.model = endpoint.model
            GrokBatchStt.transcribe(pcm: processed, config: cfg, completion: finishSpeech)
        } else {
            _ = OpenAITranscriber.transcribe(pcm: processed, endpoint: endpoint, vocabulary: activeLexicon.termsForPolish, completion: finishSpeech)
        }
    }

    /// Local ASR weights may have been paged to swap while idle; touch them as soon as
    /// the user presses the shortcut so key-up doesn't wait for disk page-in.
    private func warmUpSpeechModelIfLocal(_ endpoint: Endpoint) {
        guard endpoint.provider == .custom else { return }
        OpenAITranscriber.warmUp(endpoint)
    }

    /// Local polish models take a while to load or page back in from swap, and prefix-KV
    /// servers benefit from warming the real system prompt while the user talks.
    private func warmUpPolishModelIfLocal() {
        guard settings.outputStyle == .polished, case let .success(endpoint) = Endpoint.current(for: .polish),
              endpoint.provider.hasEditableBaseURL else { return }
        guard Date().timeIntervalSince(lastPolishWarmUpAt) >= 15 else { return }
        lastPolishWarmUpAt = Date()
        Polisher.warmUp(endpoint, vocabulary: lexicon.termsForPolish)
    }

    /// Records the transcript in history and pastes (or shows) it. `fallbackReason` explains
    /// why the original was used although polishing was requested.
    private func finalize(
        _ text: String,
        raw: String?,
        pcm: Data? = nil,
        paste: Bool,
        record: Bool,
        duration: TimeInterval?,
        fallbackReason: String? = nil
    ) {
        if record {
            let entryID = UUID()
            let audioFileName = pcm.flatMap { history.saveRecording(pcm16: $0, for: entryID) }
            history.add(TranscriptEntry(
                id: entryID,
                text: text,
                rawText: raw,
                duration: duration,
                appName: NSWorkspace.shared.frontmostApplication?.localizedName,
                pasted: paste,
                audioFileName: audioFileName
            ))
            refreshHistoryMenu()
        }
        if paste {
            injector.paste(text) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case let .pasted(landing):
                    self.editWatcher.watch(landing)
                case .unconfirmed:
                    self.overlay.showNotice("Copied to clipboard — press ⌘V to paste", symbol: "doc.on.clipboard", autoHideAfter: 4)
                }
            }
        }
        if let fallbackReason {
            let what = paste ? "Pasted original" : "Heard (original): \(text)"
            overlay.showNotice("\(what) — \(fallbackReason)", symbol: "exclamationmark.triangle.fill", autoHideAfter: 4)
        } else if paste {
            overlay.showDone(raw == nil ? "Pasted" : "Pasted (polished)")
        } else {
            overlay.showDone("Heard: \(text)")
        }
    }

    // MARK: - Diagnostics

    /// `open AFK.app --args <option>` drives the same code paths as the shortcut, without
    /// pasting, so the talk flow can be checked end to end without sending key presses:
    /// `--self-test-handsfree` (tap, 3 s, tap), `--self-test-cancel` (tap, 1.5 s, Esc),
    /// `--self-test-hold` (hold 2 s, release), `--self-test-autostop` (tap once; relies on
    /// auto-stop), `--self-test-polish [text]`.
    private func runSelfTestIfRequested() {
        let args = CommandLine.arguments
        let after: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { action() }
        }
        if let i = args.firstIndex(of: "--self-test-polish") {
            let sample = args.indices.contains(i + 1) ? args[i + 1]
                : "I feel the, the ... the product harness could be on the ... cursor codebase, you know."
            after(1) { [weak self] in
                self?.deliver(.success(sample), paste: false, record: false, duration: nil)
            }
            return
        }
        if args.contains("--open-settings") {
            after(0.5) { [weak self] in self?.openSettings(nil) }
            return
        }
        if args.contains("--open-history") {
            after(0.5) { [weak self] in self?.openHistory(nil) }
            return
        }
        if args.contains("--open-vocabulary") {
            after(0.5) { [weak self] in self?.openVocabulary(nil) }
            return
        }
        let flows: [String: [(TimeInterval, (AppDelegate) -> Void)]] = [
            "--self-test-handsfree": [(1, { $0.hotkeyDown() }), (1.1, { $0.hotkeyUp() }),
                                      (4.1, { $0.hotkeyDown() }), (4.2, { $0.hotkeyUp() })],
            "--self-test-cancel": [(1, { $0.hotkeyDown() }), (1.1, { $0.hotkeyUp() }),
                                   (2.6, { $0.cancelHandsFree() })],
            "--self-test-hold": [(1, { $0.hotkeyDown() }), (3, { $0.hotkeyUp() })],
            "--self-test-autostop": [(1, { $0.hotkeyDown() }), (1.1, { $0.hotkeyUp() })],
        ]
        guard let (name, steps) = flows.first(where: { args.contains($0.key) }) else { return }
        sttLog.info("self-test \(name, privacy: .public), mode=\(self.settings.mode.rawValue, privacy: .public)")
        for (delay, step) in steps {
            after(delay) { [weak self] in
                guard let self else { return }
                self.selfTestStartingCapture = true
                step(self)
                self.selfTestStartingCapture = false
                sttLog.info("self-test step at \(delay, privacy: .public)s: capture=\(String(describing: self.capture), privacy: .public)")
            }
        }
    }

    // MARK: - Shortcut

    private func applyHotkey(_ newValue: Hotkey) {
        guard newValue.isValid else { return }
        stopCapture(finish: false)
        pressStartedAt = nil
        keyMonitor.hotkey = newValue
        newValue.save()
        refreshShortcutMenu()
        refreshIdleTitle()
    }

    private func beginRecording() {
        guard startListening() else {
            showAccessibilityAlert()
            return
        }
        stopCapture(finish: false)
        pressStartedAt = nil
        keyMonitor.startRecording()
        setStatusIcon(active: false, text: "Press shortcut…")
        statusItem.button?.toolTip = "Press the new AFK shortcut, or Esc to cancel"
        overlay.showNotice("Press the new shortcut (Esc to cancel)", symbol: "keyboard", autoHideAfter: nil)

        let timeout = DispatchWorkItem { [weak self] in
            self?.keyMonitor.cancelRecording()
            self?.finishRecording(nil)
        }
        recordingTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + recordingTimeout, execute: timeout)
    }

    private func finishRecording(_ recorded: Hotkey?) {
        recordingTimeoutWork?.cancel()
        recordingTimeoutWork = nil
        if let recorded {
            applyHotkey(recorded)
            overlay.showDone("Shortcut set to \(recorded.displayName)")
        } else {
            refreshIdleTitle()
            overlay.hide()
        }
    }

    // MARK: - Menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        menu.autoenablesItems = false
        permissionItem = NSMenuItem(
            title: "⚠️ Grant Accessibility Permission…",
            action: #selector(openAccessibilitySettings(_:)),
            keyEquivalent: ""
        )
        permissionItem.target = self
        menu.addItem(permissionItem)

        microphonePermissionItem = NSMenuItem(
            title: "⚠️ Grant Microphone Permission…",
            action: #selector(openMicrophoneSettings(_:)),
            keyEquivalent: ""
        )
        microphonePermissionItem.target = self
        menu.addItem(microphonePermissionItem)

        signingWarningItem = NSMenuItem(
            title: "⚠️ Ad-hoc signed — rebuilds reset permissions",
            action: nil,
            keyEquivalent: ""
        )
        signingWarningItem.isEnabled = false
        signingWarningItem.isHidden = true
        menu.addItem(signingWarningItem)

        apiItem = NSMenuItem(title: "", action: #selector(openSettings(_:)), keyEquivalent: "")
        apiItem.target = self
        apiItem.isHidden = true
        menu.addItem(apiItem)

        hintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        hintItem.isEnabled = false
        menu.addItem(hintItem)

        enableItem = NSMenuItem(
            title: "Enabled",
            action: #selector(toggleEnabled(_:)),
            keyEquivalent: ""
        )
        enableItem.state = .on
        enableItem.target = self
        menu.addItem(enableItem)

        shortcutItem = NSMenuItem(title: "Shortcut", action: nil, keyEquivalent: "")
        shortcutItem.submenu = NSMenu()
        menu.addItem(shortcutItem)

        talkModeItem = NSMenuItem(title: "Talk Mode", action: nil, keyEquivalent: "")
        menu.addItem(talkModeItem)

        outputItem = NSMenuItem(title: "Output", action: nil, keyEquivalent: "")
        menu.addItem(outputItem)

        vocabularyItem = NSMenuItem(title: "Vocabulary…", action: #selector(openVocabulary(_:)), keyEquivalent: "")
        vocabularyItem.target = self
        menu.addItem(vocabularyItem)

        microphoneItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")
        let micMenu = NSMenu()
        // Rebuilt on every open so newly plugged-in devices appear.
        micMenu.delegate = self
        microphoneItem.submenu = micMenu
        menu.addItem(microphoneItem)

        menu.addItem(NSMenuItem.separator())

        historyItem = NSMenuItem(title: "History…", action: #selector(openHistory(_:)), keyEquivalent: "")
        historyItem.target = self
        menu.addItem(historyItem)

        copyLastItem = NSMenuItem(
            title: "Copy Last Transcript",
            action: #selector(copyLastTranscript(_:)),
            keyEquivalent: ""
        )
        copyLastItem.target = self
        menu.addItem(copyLastItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let appVersion = AppVersion.current
        let versionItem = NSMenuItem(title: appVersion.menuTitle, action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        versionItem.toolTip = appVersion.detail
        menu.addItem(versionItem)

        let quit = NSMenuItem(
            title: "Quit AFK",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        menu.addItem(quit)

        menu.delegate = self
        statusItem.menu = menu
        refreshTalkModeMenu()
        refreshMicrophoneMenu()
        refreshVocabularyMenu()
        refreshOutputMenu()
        refreshHistoryMenu()
        refreshShortcutMenu()
        refreshPermissionMenuItems()
    }

    /// Menu bar shows the AFK face; `active` (filled) while recording, plus optional text.
    private func setStatusIcon(active: Bool, text: String?) {
        guard let button = statusItem.button else { return }
        button.image = LogoMark.menuBarImage(active: active)
        button.imagePosition = text == nil ? .imageOnly : .imageLeft
        button.title = text.map { " " + $0 } ?? ""
    }

    private var talkHint: String {
        switch settings.mode {
        case .hold: return "hold \(hotkey.displayName) to talk"
        case .handsFree: return "tap \(hotkey.displayName) to start and stop (or hold to talk)"
        }
    }

    private func refreshIdleTitle() {
        guard !isRecordingShortcut else { return }
        let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        if hasPermission && micOK {
            setStatusIcon(active: false, text: nil)
            statusItem.button?.toolTip = "AFK — \(talkHint)"
        } else {
            setStatusIcon(active: false, text: "⚠︎")
            if !hasPermission {
                statusItem.button?.toolTip = "AFK needs Accessibility permission"
            } else {
                statusItem.button?.toolTip = "AFK needs Microphone permission"
            }
        }
    }

    private func refreshShortcutMenu() {
        hintItem.title = hasPermission
            ? talkHint.prefix(1).uppercased() + talkHint.dropFirst()
            : "Not listening — Accessibility permission needed"
        shortcutItem.title = "Shortcut: \(hotkey.displayName)"

        let submenu = NSMenu()
        var presets: [(Hotkey, String)] = [
            (.defaultValue, "\(Hotkey.defaultValue.displayName) (Default)"),
            (.fn, "Fn"),
        ]
        if !presets.contains(where: { $0.0 == hotkey }) {
            presets.append((hotkey, "Custom: \(hotkey.displayName)"))
        }
        for (preset, title) in presets {
            let item = NSMenuItem(title: title, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = try? JSONEncoder().encode(preset)
            item.state = preset == hotkey ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(NSMenuItem.separator())
        let record = NSMenuItem(
            title: "Record New Shortcut…",
            action: #selector(recordShortcut(_:)),
            keyEquivalent: ""
        )
        record.target = self
        submenu.addItem(record)
        shortcutItem.submenu = submenu
    }

    private func refreshTalkModeMenu() {
        let title: String
        switch settings.mode {
        case .hold: title = "Hold to Talk"
        case .handsFree: title = settings.autoStopAfterPause ? "Hands-Free, Auto-Stop" : "Hands-Free"
        }
        talkModeItem.title = "Talk Mode: \(title)"

        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let options: [(TalkMode, String)] = [
            (.hold, "Hold to Talk"),
            (.handsFree, "Hands-Free — tap \(hotkey.displayName) to start/stop, Esc cancels"),
        ]
        for (mode, label) in options {
            let item = NSMenuItem(title: label, action: #selector(selectTalkMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = settings.mode == mode ? .on : .off
            submenu.addItem(item)
        }
        submenu.addItem(NSMenuItem.separator())
        let autoStop = NSMenuItem(
            title: "Auto-Stop After a Pause (Hands-Free)",
            action: #selector(toggleAutoStop(_:)),
            keyEquivalent: ""
        )
        autoStop.target = self
        autoStop.state = settings.autoStopAfterPause ? .on : .off
        autoStop.isEnabled = settings.mode == .handsFree
        submenu.addItem(autoStop)
        talkModeItem.submenu = submenu
    }

    private func refreshMicrophoneMenu() {
        let devices = AudioDevices.inputDevices()
        let defaultName = AudioDevices.defaultInputDevice()?.name
        let saved = settings.inputDeviceUID
        let current = saved.flatMap { uid in devices.first { $0.uid == uid } }
        microphoneItem.title = "Microphone: \(current?.name ?? defaultName.map { "Default (\($0))" } ?? "Default")"

        guard let submenu = microphoneItem.submenu else { return }
        submenu.removeAllItems()
        let modeItem = NSMenuItem(
            title: "Mic Mode: \(Self.microphoneModeName)…",
            action: #selector(showMicrophoneMode(_:)),
            keyEquivalent: ""
        )
        modeItem.target = self
        modeItem.toolTip = "Opens the macOS Mic Mode control. Voice Isolation is the voice-enhancing mode. It sticks for AFK once you pick it. Wide Spectrum keeps the room; Standard is milder processing."
        submenu.addItem(modeItem)
        submenu.addItem(NSMenuItem.separator())
        let defaultItem = NSMenuItem(
            title: "System Default" + (defaultName.map { " (\($0))" } ?? ""),
            action: #selector(selectMicrophone(_:)),
            keyEquivalent: ""
        )
        defaultItem.target = self
        defaultItem.state = saved == nil ? .on : .off
        submenu.addItem(defaultItem)
        submenu.addItem(NSMenuItem.separator())
        for device in devices {
            let item = NSMenuItem(title: device.name, action: #selector(selectMicrophone(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = device.uid == saved ? .on : .off
            submenu.addItem(item)
        }
        if let saved, current == nil {
            let missing = NSMenuItem(title: "Saved microphone disconnected — using default", action: nil, keyEquivalent: "")
            missing.isEnabled = false
            missing.toolTip = saved
            submenu.addItem(NSMenuItem.separator())
            submenu.addItem(missing)
        }
    }

    private func refreshOutputMenu() {
        let label: String
        switch settings.outputStyle {
        case .original: label = "Original"
        case .fast: label = "Fast (Local)"
        case .polished: label = "Polished"
        }
        outputItem.title = "Output: \(label)"
        let submenu = NSMenu()
        submenu.autoenablesItems = false
        let options: [(OutputStyle, String)] = [
            (.original, "Original — exactly what was heard"),
            (.fast, "Fast (Local) — instant filler & alias cleanup (no LLM wait)"),
            (.polished, "Polished — full LLM cleanup, punctuation and homophones"),
        ]
        for (style, label) in options {
            let item = NSMenuItem(title: label, action: #selector(selectOutputStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.state = settings.outputStyle == style ? .on : .off
            submenu.addItem(item)
        }
        if let polishProblem, settings.outputStyle == .polished {
            submenu.addItem(.separator())
            let info = NSMenuItem(title: "⚠️ " + polishProblem.prefix(1).uppercased() + polishProblem.dropFirst(), action: nil, keyEquivalent: "")
            info.isEnabled = false
            submenu.addItem(info)
        }
        outputItem.submenu = submenu
    }

    @objc private func selectOutputStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = OutputStyle(rawValue: raw) else { return }
        settings.outputStyle = style
        settings.save()
        // Re-check access right away if the user switches polishing back on.
        polishPausedUntil = nil
        refreshOutputMenu()
    }

    private func refreshHistoryMenu() {
        historyItem.title = "History… (\(history.entries.count))"
        copyLastItem.isEnabled = !history.entries.isEmpty
    }

    @objc private func openHistory(_ sender: NSMenuItem?) {
        historyWindow.show()
    }

    private func refreshVocabularyMenu() {
        let pending = suggestions.items.count
        if pending > 0 {
            vocabularyItem.title = "Vocabulary… (\(lexicon.terms.count) terms · \(pending) new)"
        } else {
            vocabularyItem.title = "Vocabulary… (\(lexicon.terms.count) terms)"
        }
    }

    @objc private func openVocabulary(_ sender: NSMenuItem?) {
        vocabularyWindow.show()
    }

    private func vocabularySaved(_ newLexicon: LexiconStore) {
        lexicon = newLexicon
        lexiconModifiedAt = VocabularyStore.modificationDate()
        refreshVocabularyMenu()
        sttLog.info("vocabulary saved: \(newLexicon.terms.count, privacy: .public) terms (\(newLexicon.keyTermsForStt.count, privacy: .public) STT, \(newLexicon.replacements.count, privacy: .public) aliases)")
        overlay.showDone("Vocabulary saved: \(newLexicon.terms.count) terms, used from the next recording")
    }

    /// Hot-reloads `lexicon.txt` if modified externally (e.g. by a script or editor).
    private func reloadLexiconIfChangedOnDisk() {
        let mtime = VocabularyStore.modificationDate()
        guard mtime != lexiconModifiedAt else { return }
        lexiconModifiedAt = mtime
        let loaded = VocabularyStore.load()
        if loaded != lexicon {
            lexicon = loaded
            refreshVocabularyMenu()
            sttLog.info("vocabulary hot-reloaded from disk: \(loaded.terms.count, privacy: .public) terms (\(loaded.keyTermsForStt.count, privacy: .public) STT, \(loaded.replacements.count, privacy: .public) aliases)")
        }
    }

    /// Pull iCloud KVS vocabulary when newer than local (last-writer-wins on whole text).
    private func syncVocabularyFromiCloud() {
        let changed = VocabularyStore.pullFromiCloudIfNewer()
        let loaded = VocabularyStore.load()
        lexiconModifiedAt = VocabularyStore.modificationDate()
        if changed || loaded != lexicon {
            lexicon = loaded
            refreshVocabularyMenu()
            if changed {
                sttLog.info("vocabulary pulled from iCloud: \(loaded.terms.count, privacy: .public) terms")
            }
        }
    }

    /// Accessory apps have no visible menu bar, but text fields still need the standard
    /// Edit key equivalents (⌘X/⌘C/⌘V/⌘A/⌘Z), which are routed through the main menu.
    private func installEditMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
    }

    @objc private func selectTalkMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = TalkMode(rawValue: raw) else { return }
        if capture == .handsFree { stopCapture(finish: false) }
        settings.mode = mode
        settings.save()
        refreshTalkModeMenu()
        refreshShortcutMenu()
        refreshIdleTitle()
        overlay.showDone("Talk mode: \(mode == .hold ? "hold \(hotkey.displayName) to talk" : "tap \(hotkey.displayName) to start and stop")")
    }

    @objc private func toggleAutoStop(_ sender: NSMenuItem) {
        settings.autoStopAfterPause.toggle()
        settings.save()
        refreshTalkModeMenu()
    }

    /// Name of a macOS Mic Mode. Voice Isolation is the voice-enhancing one.
    private static func microphoneModeName(_ mode: AVCaptureDevice.MicrophoneMode) -> String {
        switch mode {
        case .voiceIsolation: return "Voice Isolation"
        case .wideSpectrum: return "Wide Spectrum"
        case .standard: return "Standard"
        @unknown default: return "Standard"
        }
    }

    private static var microphoneModeName: String {
        microphoneModeName(AVCaptureDevice.preferredMicrophoneMode)
    }

    /// macOS owns the mode. AFK only applies it, because voice processing is on while recording.
    @objc private func showMicrophoneMode(_ sender: NSMenuItem) {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    /// Shown once per launch when AFK is not already on Voice Isolation. The system will not
    /// let an app select the mode itself; the choice sticks for AFK after the user picks it.
    private var offeredVoiceIsolation = false

    private func offerVoiceIsolationIfNeeded() {
        guard !offeredVoiceIsolation else { return }
        guard !CommandLine.arguments.contains(where: { $0.hasPrefix("--self-test") || $0.hasPrefix("--open-") }) else { return }
        guard (selectedInputDevice() ?? AudioDevices.defaultInputDevice())?.isBuiltIn == true else { return }
        let preferred = AVCaptureDevice.preferredMicrophoneMode
        guard preferred != .voiceIsolation else { return }
        offeredVoiceIsolation = true
        let name = Self.microphoneModeName(preferred)
        overlay.showNotice(
            "Mic mode is \(name). Choose Voice Isolation so the Mac enhances your voice.",
            symbol: "mic.fill",
            autoHideAfter: 5
        )
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    /// Pay the microphone's first-open cost now, off the key-down path.
    private func warmMicrophone() {
        let device = selectedInputDevice()
        DispatchQueue.main.async { [weak self] in
            self?.recorder.warmUp(device: device)
            self?.offerVoiceIsolationIfNeeded()
        }
    }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        settings.inputDeviceUID = sender.representedObject as? String
        settings.save()
        refreshMicrophoneMenu()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let data = sender.representedObject as? Data,
              let preset = try? JSONDecoder().decode(Hotkey.self, from: data)
        else { return }
        applyHotkey(preset)
    }

    @objc private func recordShortcut(_ sender: NSMenuItem) {
        beginRecording()
    }

    @objc private func toggleEnabled(_ sender: NSMenuItem) {
        enabled.toggle()
        sender.state = enabled ? .on : .off
        keyMonitor.isEnabled = enabled
        if enabled {
            if !startListening() {
                showAccessibilityAlert()
            }
        } else {
            stopCapture(finish: false)
            pressStartedAt = nil
            overlay.hide()
            refreshIdleTitle()
        }
    }

    @objc private func openAccessibilitySettings(_ sender: NSMenuItem) {
        promptAccessibilityIfNeeded()
        openAccessibilityPane()
    }

    @objc private func copyLastTranscript(_ sender: NSMenuItem) {
        guard let text = history.entries.first?.text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusItem.menu || menu === microphoneItem.submenu { refreshMicrophoneMenu() }
        if menu === statusItem.menu {
            reloadLexiconIfChangedOnDisk()
            refreshVocabularyMenu()
            refreshHistoryMenu()
            refreshPermissionMenuItems()
        }
    }

    // MARK: - Permissions

    private func promptAccessibilityIfNeeded() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    private func refreshPermissionMenuItems() {
        permissionItem?.isHidden = hasPermission
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        microphonePermissionItem?.isHidden = (micStatus == .authorized)
        signingWarningItem?.isHidden = !isAdHocSigned
        if !isRecordingShortcut {
            refreshIdleTitle()
        }
    }

    /// Ad-hoc (CDHash-only) signatures change on every rebuild, so TCC forgets grants.
    private var isAdHocSigned: Bool {
        var code: SecStaticCode?
        let url = Bundle.main.bundleURL as CFURL
        guard SecStaticCodeCreateWithPath(url, [], &code) == errSecSuccess, let code else {
            return true
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let info = info as? [String: Any]
        else { return true }
        // No signing authority chain ⇒ ad-hoc / unsigned.
        if let certs = info[kSecCodeInfoCertificates as String] as? [Any], !certs.isEmpty {
            return false
        }
        return true
    }

    private func showAccessibilityAlert() {
        let alert = NSAlert()
        alert.messageText = "Accessibility required"
        alert.informativeText = """
        AFK needs Accessibility to watch its shortcut (\(hotkey.displayName)) and paste into other apps.

        System Settings → Privacy & Security → Accessibility → enable AFK.
        If you see several “AFK” rows, remove the old ones (from ad-hoc builds) and enable the current /Applications/AFK.app. AFK starts listening within a few seconds.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "OK")
        // Accessory apps aren't frontmost, so the alert would open behind other windows.
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openAccessibilityPane()
        }
    }

    private func showMicrophoneAlert() {
        let alert = NSAlert()
        alert.messageText = "Microphone required"
        alert.informativeText = """
        AFK records while you hold its shortcut so it can turn speech into text at the caret.

        System Settings → Privacy & Security → Microphone → enable AFK.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Settings")
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            openMicrophonePane()
        }
    }

    @objc private func openMicrophoneSettings(_ sender: NSMenuItem) {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [self] granted in
                DispatchQueue.main.async {
                    self.refreshPermissionMenuItems()
                    if granted {
                        self.warmMicrophone()
                    } else {
                        self.openMicrophonePane()
                    }
                }
            }
        } else {
            openMicrophonePane()
        }
    }

    private func openAccessibilityPane() {
        openPrivacyPane(anchors: [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        ])
    }

    private func openMicrophonePane() {
        openPrivacyPane(anchors: [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
        ])
    }

    private func openPrivacyPane(anchors: [String]) {
        for anchor in anchors {
            if let url = URL(string: anchor), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}
