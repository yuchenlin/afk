import XCTest
@testable import AFKCore

final class AudioDSPTests: XCTestCase {
    private func sinePCM16(freq: Double, amplitude: Double, seconds: Double, sampleRate: Int = 16_000, dcOffset: Double = 0) -> Data {
        let count = Int(Double(sampleRate) * seconds)
        var data = Data(count: count * 2)
        data.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let t = Double(i) / Double(sampleRate)
                let v = (amplitude * sin(2.0 * .pi * freq * t) + dcOffset) * 32_767.0
                dst[i] = Int16(max(-32_768.0, min(32_767.0, v)))
            }
        }
        return data
    }

    private func rmsDB(_ pcm: Data, skipSamples: Int = 0) -> Double {
        let n = pcm.count / 2
        guard n > skipSamples else { return -120 }
        return pcm.withUnsafeBytes { raw in
            let s = raw.bindMemory(to: Int16.self)
            var sum = 0.0
            for i in skipSamples..<n {
                let v = Double(s[i]) / 32_768.0
                sum += v * v
            }
            let p = sum / Double(n - skipSamples)
            return p > 0 ? 10.0 * log10(p) : -120
        }
    }

    func testHighPassAttenuatesHumAndPassesSpeech() {
        let hum = sinePCM16(freq: 30, amplitude: 0.4, seconds: 0.5)
        let speech = sinePCM16(freq: 1000, amplitude: 0.4, seconds: 0.5)

        let filteredHum = AudioDSP.HighPassFilter(sampleRate: 16_000, cutoffHz: 80).process(hum)
        let filteredSpeech = AudioDSP.HighPassFilter(sampleRate: 16_000, cutoffHz: 80).process(speech)

        // Skip initial 100ms filter settle window
        let humDrop = rmsDB(hum, skipSamples: 1600) - rmsDB(filteredHum, skipSamples: 1600)
        let speechDrop = abs(rmsDB(speech, skipSamples: 1600) - rmsDB(filteredSpeech, skipSamples: 1600))
        XCTAssertGreaterThan(humDrop, 25.0, "30 Hz rumble should drop >25 dB")
        XCTAssertLessThan(speechDrop, 0.5, "1 kHz voice band should pass nearly untouched")
    }

    func testNormalizeBoostsQuietSpeechWithoutAmplifyingSilence() {
        let silence = Data(count: 16_000 * 2) // 1s zeros
        let processedSilence = AudioDSP.process(pcm16: silence)
        XCTAssertTrue(processedSilence.allSatisfy { $0 == 0 }, "silence stays silent")

        // Quiet speech (~ -34 dBFS) with leading/trailing silence
        let quiet = Data(count: 8_000 * 2) + sinePCM16(freq: 440, amplitude: 0.03, seconds: 1.0) + Data(count: 8_000 * 2)
        let beforeDB = rmsDB(quiet, skipSamples: 8_000)
        let boosted = AudioDSP.process(pcm16: quiet)
        let afterDB = rmsDB(boosted, skipSamples: 8_000)
        XCTAssertGreaterThan(afterDB, beforeDB + 8.0, "quiet speech gets clearly lifted toward target")
        XCTAssertLessThan(afterDB, -10.0, "normalized speech stays well below clipping")
    }

    func testFindPauseCutAndQuietestCutLandInsidePause() {
        let speech1 = sinePCM16(freq: 440, amplitude: 0.35, seconds: 2.0)
        let pause = Data(count: Int(16_000 * 0.6) * 2) // 600 ms silence at 2.0s..2.6s
        let speech2 = sinePCM16(freq: 440, amplitude: 0.35, seconds: 2.0)
        let full = speech1 + pause + speech2

        let pauseCut = AudioDSP.findPauseCut(in: full, sampleRate: 16_000, minSample: 16_000, maxSample: 16_000 * 4, minPauseMs: 350)
        XCTAssertNotNil(pauseCut)
        if let cut = pauseCut {
            let sec = Double(cut) / 16_000.0
            XCTAssertTrue((2.0...2.6).contains(sec), "pause cut landed at \(sec)s, expected inside 2.0..2.6s")
        }

        let quietCut = AudioDSP.quietestCut(in: full, fromSample: 16_000, toSample: 16_000 * 4, windowSamples: 1_600)
        let qSec = Double(quietCut) / 16_000.0
        XCTAssertTrue((2.0...2.6).contains(qSec), "quietest cut landed at \(qSec)s, expected inside 2.0..2.6s")
    }
}
