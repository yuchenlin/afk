import AudioToolbox
import AVFoundation
import os

private let audioLog = Logger(subsystem: "xyz.yuchenlin.afk", category: "audio")

/// Captures the microphone as 16 kHz mono PCM16 (the STT model's native format).
/// Callbacks run on the audio thread.
///
/// The engine is built once and reused. Creating a new engine on every hold is what
/// used to drop the first syllable: `start()` only then opened the device, and speech
/// during that wait was never recorded. Voice processing stays on so the macOS Mic Mode
/// the user picks in Control Center (Standard, Voice Isolation, Wide Spectrum) applies.
public final class AudioRecorder {
    public enum RecorderError: LocalizedError {
        case noInput
        case unsupportedFormat
        case deviceUnavailable(String)

        public var errorDescription: String? {
            switch self {
            case .noInput: return "No microphone input available"
            case .unsupportedFormat: return "Microphone format not supported"
            case let .deviceUnavailable(name): return "Couldn't use \(name)"
            }
        }
    }

    public static let sampleRate = 16_000

    private struct CaptureState {
        var capturing = false
        var needsConverterReset = false
        var onChunk: @Sendable (Data) -> Void = { _ in }
        var onLevel: @Sendable (Float) -> Void = { _ in }
        var startedAt: Date?
        var loggedFirstBuffer = false
    }

    private let target = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(AudioRecorder.sampleRate),
        channels: 1,
        interleaved: true
    )!
    private let handlers = OSAllocatedUnfairLock(initialState: CaptureState())
    private var engine: AVAudioEngine?
    private var installedDeviceID: AudioDeviceID?
    private var deviceName = "default input"
    private var voiceProcessing = false
    private var wantsRunning = false
    private var handlingConfigChange = false
    private var configObserver: NSObjectProtocol?
    private var restartTimes: [Date] = []

    public init() {}

    /// Opens the input once and closes it again, so the first real hold does not pay
    /// device-startup time. Safe to call when microphone permission is already granted.
    public func warmUp(device: AudioInputDevice?) {
        do {
            let name = try start(device: device, onChunk: { _ in }, onLevel: { _ in })
            stop()
            audioLog.info("warmed microphone \(name, privacy: .public)")
        } catch {
            audioLog.error("microphone warm-up failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Records from `device` (nil = system default). `onChunk` receives PCM16 bytes;
    /// `onLevel` receives a 0...1 loudness estimate. Returns the device actually used.
    @discardableResult
    public func start(
        device: AudioInputDevice?,
        onChunk: @escaping @Sendable (Data) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws -> String {
        let resolvedID = device?.id ?? AudioDevices.defaultInputDevice()?.id
        let reusedEngine = (engine != nil && installedDeviceID == resolvedID)
        if !reusedEngine {
            try makeEngine(device: device, deviceID: resolvedID)
        }
        let started = Date()
        handlers.withLock { state in
            state.capturing = true
            state.needsConverterReset = true
            state.onChunk = onChunk
            state.onLevel = onLevel
            state.startedAt = started
            state.loggedFirstBuffer = false
        }
        wantsRunning = true
        do {
            try startCurrentEngine()
        } catch {
            // Reused engines can go stale across sleep/wake/route changes, and some devices
            // reject voice processing only at start() time. Rebuild once (dropping VP if needed).
            let shouldDropVP = !reusedEngine && voiceProcessing
            audioLog.info("microphone start failed (\(error.localizedDescription, privacy: .public)); retrying (reused=\(reusedEngine, privacy: .public), dropVP=\(shouldDropVP, privacy: .public))")
            do {
                try makeEngine(device: device, deviceID: resolvedID, preferVoiceProcessing: !shouldDropVP)
                try startCurrentEngine()
            } catch {
                if !shouldDropVP && voiceProcessing {
                    audioLog.error("rebuilt voice-processing engine still failed, falling back to raw: \(error.localizedDescription, privacy: .public)")
                    do {
                        try makeEngine(device: device, deviceID: resolvedID, preferVoiceProcessing: false)
                        try startCurrentEngine()
                    } catch {
                        wantsRunning = false
                        handlers.withLock { $0.capturing = false }
                        throw error
                    }
                } else {
                    wantsRunning = false
                    handlers.withLock { $0.capturing = false }
                    throw error
                }
            }
        }
        let milliseconds = Date().timeIntervalSince(started) * 1000
        audioLog.info("recording from \(self.deviceName, privacy: .public) — engine ready in \(milliseconds, privacy: .public) ms, voiceProcessing=\(self.voiceProcessing, privacy: .public), micMode=\(AVCaptureDevice.activeMicrophoneMode.rawValue, privacy: .public)")
        return deviceName
    }

    private func startCurrentEngine() throws {
        if engine?.isRunning != true {
            try engine?.start()
        }
        if voiceProcessing {
            engine?.inputNode.isVoiceProcessingInputMuted = false
        }
    }

    /// Stops delivering buffers and releases the hardware. The engine stays built so the
    /// next hold can start without opening the device from scratch.
    public func stop() {
        wantsRunning = false
        handlers.withLock { $0.capturing = false }
        guard let engine else { return }
        if voiceProcessing {
            engine.inputNode.isVoiceProcessingInputMuted = true
        }
        engine.stop()
    }

    static func convert(
        _ buffer: AVAudioPCMBuffer,
        with converter: AVAudioConverter,
        to target: AVAudioFormat
    ) -> Data? {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let samples = output.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }

    // MARK: - Engine

    private func makeEngine(device: AudioInputDevice?, deviceID: AudioDeviceID?, preferVoiceProcessing: Bool = true) throws {
        tearDownEngine()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        var processing = false
        // Only enable Apple Voice Processing on built-in microphones. On external USB/Bluetooth
        // headsets (especially 16 kHz-in / 48 kHz-out devices), macOS AUVoiceProcessor does not
        // support Voice Isolation and triggers continuous downlink DSP I/O faults that degrade audio.
        let isBuiltIn = device?.isBuiltIn ?? deviceID.map(AudioDevices.isBuiltInDevice) ?? false
        if preferVoiceProcessing && isBuiltIn {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.isVoiceProcessingBypassed = false
                input.isVoiceProcessingAGCEnabled = true
                processing = true
                if #available(macOS 14, *) {
                    // Don't duck music or calls while dictating.
                    input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                        enableAdvancedDucking: false,
                        duckingLevel: .min
                    )
                }
                // Do NOT touch engine.mainMixerNode on macOS: attaching mainMixerNode defaults
                // the output side to 44.1 kHz while VPIO input runs at 48 kHz, causing
                // AUVPAggregate to fail initialization with -10875.
            } catch {
                audioLog.error("voice processing unavailable, recording raw: \(error.localizedDescription, privacy: .public)")
            }
        } else if preferVoiceProcessing {
            audioLog.info("external microphone detected (builtIn=false); skipping voice processing for clean raw capture")
        }
        if let device {
            guard let unit = input.audioUnit else { throw RecorderError.deviceUnavailable(device.name) }
            var id = device.id
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &id,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else { throw RecorderError.deviceUnavailable(device.name) }
        }
        do {
            try installTap(on: engine, voiceProcessing: processing)
        } catch {
            if processing {
                audioLog.error("tap failed with voice processing, falling back to raw: \(error.localizedDescription, privacy: .public)")
                try makeEngine(device: device, deviceID: deviceID, preferVoiceProcessing: false)
                return
            }
            throw error
        }
        engine.prepare()
        self.engine = engine
        self.installedDeviceID = deviceID
        self.voiceProcessing = processing
        self.deviceName = device?.name ?? AudioDevices.defaultInputDevice()?.name ?? "default input"
        restartTimes = []
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    /// Voice processing often stops the engine immediately after start and again on route
    /// changes. Reinstall the tap for the new format and start again while a hold is active;
    /// while idle, tear down so the next hold rebuilds cleanly for the new route/mode.
    private func handleConfigurationChange() {
        guard !handlingConfigChange else { return }
        guard wantsRunning else {
            audioLog.info("audio configuration changed while idle; rebuilding engine on next recording")
            tearDownEngine()
            return
        }
        guard let engine, !engine.isRunning else { return }
        let now = Date()
        restartTimes = restartTimes.filter { now.timeIntervalSince($0) < 10 }
        guard restartTimes.count < 3 else {
            audioLog.error("microphone stopped and did not restart")
            return
        }
        restartTimes.append(now)
        handlingConfigChange = true
        defer { handlingConfigChange = false }
        do {
            try installTap(on: engine, voiceProcessing: voiceProcessing)
            engine.prepare()
            try engine.start()
            if voiceProcessing {
                let capturing = handlers.withLock { $0.capturing }
                engine.inputNode.isVoiceProcessingInputMuted = !capturing
            }
            audioLog.info("restarted microphone after a configuration change")
        } catch {
            audioLog.error("microphone restart failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func installTap(on engine: AVAudioEngine, voiceProcessing: Bool) throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let hwFormat = input.outputFormat(forBus: 0)
        guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else { throw RecorderError.noInput }
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwFormat.sampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: monoFormat, to: target) else {
            throw RecorderError.unsupportedFormat
        }
        let target = self.target
        let handlers = self.handlers
        // External mics bypass macOS Voice Processing, so apply a lightweight 80 Hz high-pass
        // to strip USB/headset hum and DC offset before sending PCM to STT.
        let highPass = voiceProcessing ? nil : AudioDSP.HighPassFilter(sampleRate: AudioRecorder.sampleRate)
        // Passing `format: nil` taps the node's native format without calling SetOutputFormat
        // on the AudioUnit (which throws -10865 if already initialized or when VPIO exposes
        // a 9-channel aggregate format). We extract clean mono before resampling to 16 kHz.
        input.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            let state = handlers.withLock { state -> (Bool, Bool, @Sendable (Float) -> Void, @Sendable (Data) -> Void, Bool, TimeInterval) in
                let capturing = state.capturing
                let resetConverter = capturing && state.needsConverterReset
                if resetConverter { state.needsConverterReset = false }
                var log = false
                var elapsed: TimeInterval = 0
                if capturing, !state.loggedFirstBuffer, let started = state.startedAt {
                    state.loggedFirstBuffer = true
                    log = true
                    elapsed = Date().timeIntervalSince(started)
                }
                return (capturing, resetConverter, state.onLevel, state.onChunk, log, elapsed)
            }
            guard state.0 else { return }
            if state.1 {
                converter.reset()
                highPass?.reset()
            }
            if state.4 {
                audioLog.info("first audio buffer \(state.5 * 1000, privacy: .public) ms after start (\(buffer.format.sampleRate, privacy: .public) Hz, \(buffer.format.channelCount, privacy: .public) ch, \(buffer.frameLength, privacy: .public) frames)")
            }
            state.2(Self.level(of: buffer))
            guard let mono = Self.toMonoFloat32(buffer, format: monoFormat, voiceProcessing: voiceProcessing),
                  let converted = Self.convert(mono, with: converter, to: target), !converted.isEmpty
            else { return }
            let data = highPass?.process(converted) ?? converted
            state.3(data)
        }
    }

    /// Produces a 1-channel Float32 buffer matching `monoFormat` (or nil if sample rate mismatches).
    /// For macOS VoiceProcessingIO (which exposes 9 channels) and mono inputs, channel 0 holds
    /// the voice-processed speech; for raw stereo mics, averages L+R.
    private static func toMonoFloat32(
        _ buffer: AVAudioPCMBuffer,
        format monoFormat: AVAudioFormat,
        voiceProcessing: Bool
    ) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0, buffer.format.sampleRate == monoFormat.sampleRate else { return nil }
        if buffer.format.channelCount == 1, buffer.format.commonFormat == .pcmFormatFloat32, !buffer.format.isInterleaved {
            return buffer
        }
        guard let srcChannels = buffer.floatChannelData,
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = mono.floatChannelData?[0]
        else { return nil }
        let n = Int(buffer.frameLength)
        mono.frameLength = buffer.frameLength
        if !voiceProcessing && buffer.format.channelCount == 2 {
            let l = srcChannels[0]
            let r = srcChannels[1]
            for i in 0..<n { dst[i] = 0.5 * (l[i] + r[i]) }
        } else {
            dst.update(from: srcChannels[0], count: n)
        }
        return mono
    }

    private func tearDownEngine() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        installedDeviceID = nil
        voiceProcessing = false
    }

    /// RMS mapped from roughly -50…-10 dBFS onto 0…1.
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += channel[i] * channel[i] }
        let rms = (sum / Float(n)).squareRoot()
        let db = 20 * log10(max(rms, 1e-7))
        return min(1, max(0, (db + 50) / 40))
    }
}
