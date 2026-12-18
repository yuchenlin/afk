import Foundation

/// Lightweight speech preprocessing for 16 kHz mono PCM16 audio (inspired by Voxt's DSP).
///
/// Gives external USB/Bluetooth mics (where macOS Voice Processing is bypassed) clean
/// low-frequency rumble removal, speech-aware level normalization, and peak limiting
/// without introducing CoreAudio DSP faults.
public enum AudioDSP {
    public static let defaultHighPassHz = 80.0
    public static let targetSpeechDB = -18.0
    public static let limiterCeilingDB = -1.0
    private static let fullScale = 32_768.0
    private static let minDB = -120.0

    // MARK: - 4th-order Butterworth High-Pass Filter

    /// Two cascaded RBJ biquad high-pass sections (−24 dB/octave), primed on the mean of
    /// the first 20 ms so any DC offset does not ring at utterance onset.
    public final class HighPassFilter {
        private struct Biquad {
            let b0, b1, b2, a1, a2: Double
            var s1 = 0.0
            var s2 = 0.0

            init(rate: Double, hz: Double, q: Double) {
                let w = 2.0 * Double.pi * hz / rate
                let cw = cos(w)
                let alpha = sin(w) / (2.0 * q)
                let a0 = 1.0 + alpha
                b0 = (1.0 + cw) / 2.0 / a0
                b1 = -(1.0 + cw) / a0
                b2 = (1.0 + cw) / 2.0 / a0
                a1 = -2.0 * cw / a0
                a2 = (1.0 - alpha) / a0
            }

            mutating func step(_ x: Double) -> Double {
                let y = b0 * x + s1
                s1 = b1 * x - a1 * y + s2
                s2 = b2 * x - a2 * y
                return y
            }

            mutating func settle(_ x0: Double) {
                s2 = b2 * x0
                s1 = b1 * x0 + s2
            }

            mutating func reset() {
                s1 = 0
                s2 = 0
            }
        }

        // 4th-order Butterworth Q factors: 1/(2 cos(pi/8)) and 1/(2 cos(3 pi/8)).
        private var s0: Biquad
        private var s1: Biquad
        private let primeCount: Int
        private var primed = false

        public init(sampleRate: Int = AudioRecorder.sampleRate, cutoffHz: Double = AudioDSP.defaultHighPassHz) {
            let rate = Double(max(sampleRate, 1))
            let hz = min(max(cutoffHz, 1.0), rate / 5.0)
            self.s0 = Biquad(rate: rate, hz: hz, q: 0.5411961001461970)
            self.s1 = Biquad(rate: rate, hz: hz, q: 1.3065629648763766)
            self.primeCount = max(1, Int(rate * 0.02)) // 20 ms
        }

        public func reset() {
            s0.reset()
            s1.reset()
            primed = false
        }

        public func process(_ pcm16: Data) -> Data {
            let n = pcm16.count / 2
            guard n > 0 else { return Data() }
            var out = Data(count: n * 2)
            pcm16.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    let src = srcRaw.bindMemory(to: Int16.self)
                    let dst = dstRaw.bindMemory(to: Int16.self)
                    if !primed {
                        primed = true
                        let k = min(n, primeCount)
                        var sum = 0.0
                        for i in 0..<k { sum += Double(src[i]) }
                        s0.settle(sum / Double(k))
                        s1.settle(0)
                    }
                    for i in 0..<n {
                        let y = s1.step(s0.step(Double(src[i])))
                        dst[i] = Self.clampInt16(y)
                    }
                }
            }
            return out
        }

        private static func clampInt16(_ v: Double) -> Int16 {
            if v >= 32_767.0 { return Int16.max }
            if v <= -32_768.0 { return Int16.min }
            return Int16(v.rounded())
        }
    }

    // MARK: - Whole-utterance DSP (High-pass + Speech Normalization + Peak Limiter)

    /// Cleans a complete mono PCM16 utterance: removes sub-80 Hz hum, normalizes active
    /// speech toward −18 dBFS (without boosting silence), and soft-limits peaks at −1 dBFS.
    public static func process(pcm16: Data, sampleRate: Int = AudioRecorder.sampleRate) -> Data {
        let filtered = HighPassFilter(sampleRate: sampleRate).process(pcm16)
        return normalize(pcm16: filtered, sampleRate: sampleRate)
    }

    /// Speech-aware level normalization with peak limiting. Pure silence is returned unchanged.
    public static func normalize(pcm16: Data, sampleRate: Int = AudioRecorder.sampleRate) -> Data {
        let n = pcm16.count / 2
        let frame = max(sampleRate / 50, 1) // 20 ms
        guard n >= frame else { return pcm16 }

        var frameDB: [Double] = []
        var framePeaks: [Double] = []
        let frameCount = n / frame
        frameDB.reserveCapacity(frameCount)
        framePeaks.reserveCapacity(frameCount)

        pcm16.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for f in 0..<frameCount {
                let start = f * frame
                var sumSq = 0.0
                var maxAbs = 0.0
                for i in start..<(start + frame) {
                    let v = Double(samples[i]) / fullScale
                    sumSq += v * v
                    let a = abs(v)
                    if a > maxAbs { maxAbs = a }
                }
                let power = sumSq / Double(frame)
                let db = power > 0 ? max(10.0 * log10(power), minDB) : minDB
                frameDB.append(db)
                framePeaks.append(maxAbs > 0 ? max(20.0 * log10(maxAbs), minDB) : minDB)
            }
        }

        let sortedDB = frameDB.sorted()
        let floorDB = sortedDB[min(sortedDB.count - 1, Int(Double(sortedDB.count) * 0.15))]
        let threshold = max(floorDB + 8.0, -45.0)

        var speechPowerSum = 0.0
        var speechPeaks: [Double] = []
        for i in 0..<frameCount where frameDB[i] >= threshold {
            speechPowerSum += pow(10.0, frameDB[i] / 10.0)
            speechPeaks.append(framePeaks[i])
        }
        guard !speechPeaks.isEmpty else { return pcm16 }

        let speechDB = max(10.0 * log10(speechPowerSum / Double(speechPeaks.count)), minDB)
        speechPeaks.sort()
        let p99PeakDB = speechPeaks[Int(Double(speechPeaks.count - 1) * 0.99)]

        // Aim for targetSpeechDB, bounded to [-6, +18] dB and avoiding excessive limiting.
        var gainDB = targetSpeechDB - speechDB
        gainDB = min(18.0, max(-6.0, gainDB))
        let maxCleanGainDB = (limiterCeilingDB + 3.0) - p99PeakDB
        gainDB = min(gainDB, max(0.0, maxCleanGainDB))
        // Skip tiny adjustments (< 1 dB) to avoid unnecessary processing.
        guard abs(gainDB) >= 1.0 else { return pcm16 }

        let gain = pow(10.0, gainDB / 20.0)
        let ceilSample = fullScale * pow(10.0, limiterCeilingDB / 20.0)
        let release = exp(-1000.0 / (50.0 * Double(max(sampleRate, 1))))

        var out = Data(count: n * 2)
        pcm16.withUnsafeBytes { srcRaw in
            out.withUnsafeMutableBytes { dstRaw in
                let src = srcRaw.bindMemory(to: Int16.self)
                let dst = dstRaw.bindMemory(to: Int16.self)
                var limGain = 1.0
                for i in 0..<n {
                    let x = Double(src[i]) * gain
                    limGain = 1.0 - (1.0 - limGain) * release
                    let a = abs(x)
                    if a * limGain > ceilSample {
                        limGain = ceilSample / a
                    }
                    let y = x * limGain
                    if y >= 32_767.0 { dst[i] = Int16.max }
                    else if y <= -32_768.0 { dst[i] = Int16.min }
                    else { dst[i] = Int16(y.rounded()) }
                }
            }
        }
        return out
    }

    // MARK: - Pause & Quiet-Window Cut Detection (for incremental chunked ASR)

    /// Finds the midpoint (in samples) of the quietest `windowSamples` stretch in `[fromSample, toSample)`.
    public static func quietestCut(
        in pcm16: Data,
        fromSample: Int,
        toSample: Int,
        windowSamples: Int
    ) -> Int {
        let total = pcm16.count / 2
        let lo = max(0, min(fromSample, total))
        let hi = max(lo, min(toSample, total))
        let win = max(1, windowSamples)
        guard hi - lo >= win else { return hi }

        let step = max(1, win / 4)
        return pcm16.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            var prefix = [Double](repeating: 0, count: hi - lo + 1)
            var acc = 0.0
            for i in lo..<hi {
                let v = Double(samples[i])
                acc += v * v
                prefix[i - lo + 1] = acc
            }
            var bestCut = hi
            var bestEnergy = Double.infinity
            var pos = lo
            while pos <= hi - win {
                let e = prefix[pos - lo + win] - prefix[pos - lo]
                if e < bestEnergy {
                    bestEnergy = e
                    bestCut = pos + win / 2
                }
                pos += step
            }
            return bestCut
        }
    }

    /// Searches `[minSample, maxSample)` for the longest quiet pause of at least `minPauseMs`,
    /// returning its midpoint sample index (nil if no pause meets `minPauseMs`).
    public static func findPauseCut(
        in pcm16: Data,
        sampleRate: Int = AudioRecorder.sampleRate,
        minSample: Int,
        maxSample: Int,
        minPauseMs: Int = 350
    ) -> Int? {
        let total = pcm16.count / 2
        let frame = max(sampleRate / 50, 1) // 20 ms
        let hi = min(maxSample, total)
        let lo = max(0, min(minSample, hi))
        let totalFrames = hi / frame
        guard totalFrames >= 10 else { return nil }

        var energies = [Double](repeating: minDB, count: totalFrames)
        pcm16.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for f in 0..<totalFrames {
                let base = f * frame
                var sumSq = 0.0
                for i in base..<(base + frame) {
                    let v = Double(samples[i]) / fullScale
                    sumSq += v * v
                }
                let p = sumSq / Double(frame)
                energies[f] = p > 0 ? max(10.0 * log10(p), minDB) : minDB
            }
        }

        let sorted = energies.sorted()
        let floorDB = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.15))]
        let quietCutoff = max(floorDB + 6.0, -48.0)

        let minPauseFrames = max(1, minPauseMs / 20)
        let startFrame = lo / frame
        var bestRunStart = -1
        var bestRunLen = 0
        var runStart = -1

        for f in startFrame..<totalFrames {
            if energies[f] <= quietCutoff {
                if runStart < 0 { runStart = f }
            } else if runStart >= 0 {
                let len = f - runStart
                if len >= minPauseFrames && len > bestRunLen {
                    bestRunLen = len
                    bestRunStart = runStart
                }
                runStart = -1
            }
        }
        if runStart >= 0 {
            let len = totalFrames - runStart
            if len >= minPauseFrames && len > bestRunLen {
                bestRunLen = len
                bestRunStart = runStart
            }
        }
        guard bestRunStart >= 0 else { return nil }
        return (bestRunStart + bestRunLen / 2) * frame
    }
}
