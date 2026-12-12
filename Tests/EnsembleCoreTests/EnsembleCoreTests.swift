import Foundation
import Testing
@testable import EnsembleCore

@Suite struct SyncPlanTests {
    @Test func slowestSpeakerGetsNoDelay() {
        let lanes = SyncPlan.lanes(reportedMs: [123, 27], timingMs: [0, 0])
        #expect(lanes[0].addedMs == 0)
        #expect(lanes[1].addedMs == 96)
        #expect(lanes[0].arrivalMs == lanes[1].arrivalMs)
    }

    @Test func byEarTimingShiftsTheOthers() {
        // Bluetooth is really 80 ms later than reported.
        let lanes = SyncPlan.lanes(reportedMs: [123, 27], timingMs: [80, 0])
        #expect(lanes[1].addedMs == 176)
        #expect(lanes[0].arrivalMs == lanes[1].arrivalMs)
    }
}

@Suite struct DriftReaderTests {
    /// Feeds a sine through the ring with the writer's clock running fast by
    /// `ppm` and checks the reader settles at its target without re-anchoring.
    func run(ppm: Double, seconds: Double) -> (reader: DriftReader, maxStep: Float) {
        let sr = 48_000.0
        let ring = StereoRing(capacityFrames: 1 << 17)
        let reader = DriftReader(ring: ring, sampleRate: sr)
        reader.targetFrames.store(Int(sr * 0.1), ordering: .relaxed) // 100 ms

        let inChunk = 512, outChunk = 470
        var l = [Float](repeating: 0, count: inChunk), r = l
        var ol = [Float](repeating: 0, count: outChunk), or = ol
        var phase = 0.0, written = 0.0, read = 0.0
        let writeRate = sr * (1 + ppm / 1_000_000)
        var maxStep: Float = 0, last: Float? = nil
        var t = 0.0
        let dt = 0.001
        while t < seconds {
            t += dt
            while written + Double(inChunk) <= writeRate * t {
                for i in 0..<inChunk {
                    let v = Float(sin(phase)) * 0.5
                    l[i] = v; r[i] = v
                    phase += 2 * .pi * 440 / sr
                }
                ring.write(left: l, right: r, frames: inChunk)
                written += Double(inChunk)
            }
            while read + Double(outChunk) <= sr * t {
                reader.render(left: &ol, right: &or, frames: outChunk)
                read += Double(outChunk)
                if t > 2 { // after priming, output must be smooth
                    for v in ol {
                        if let p = last { maxStep = max(maxStep, abs(v - p)) }
                        last = v
                    }
                }
            }
        }
        return (reader, maxStep)
    }

    @Test(arguments: [0.0, 150.0, -150.0])
    func holdsTargetUnderDrift(ppm: Double) {
        let (reader, maxStep) = run(ppm: ppm, seconds: 60)
        let err = abs(reader.currentFill - 4800)
        #expect(err < 1000, "fill drifted by \(err) frames")
        #expect(reader.reanchors == 0)
        // A 440 Hz sine at 0.5 never steps more than ~0.03 per sample.
        #expect(maxStep < 0.05)
    }
}

@Suite struct RoleProcessorTests {
    /// RMS of the processor's output for a sine at `freq`, after the filters settle.
    func level(_ role: SpeakerRole, crossover: Bool = false, freq: Double, stereo: (Float, Float) = (1, 1)) -> Float {
        let sr = 48_000.0, n = 48_000
        let p = RoleProcessor(sampleRate: sr)
        p.role = role
        p.handsOffBass = crossover
        var l = (0..<n).map { Float(sin(2 * .pi * freq * Double($0) / sr)) * stereo.0 }
        var r = (0..<n).map { Float(sin(2 * .pi * freq * Double($0) / sr)) * stereo.1 }
        p.process(left: &l, right: &r, frames: n)
        let tail = l[(n / 2)...]
        return sqrt(tail.map { $0 * $0 }.reduce(0, +) / Float(tail.count))
    }

    @Test func bassKeepsLowsDropsHighs() {
        #expect(level(.bass, freq: 50) > 0.6)
        #expect(level(.bass, freq: 1_000) < 0.01)
    }

    @Test func crossoverMovesBassOffFullSpeakers() {
        #expect(level(.full, crossover: true, freq: 40) < 0.1)
        #expect(level(.full, crossover: true, freq: 1_000) > 0.65)
        #expect(level(.full, crossover: false, freq: 40) > 0.65)
    }

    @Test func surroundIsMostlyAmbience() {
        let mono = level(.surround, freq: 1_000, stereo: (1, 1))     // same in both ears
        let wide = level(.surround, freq: 1_000, stereo: (1, -1))    // fully different
        #expect(wide > 0.9)
        #expect(mono < 0.15)
        #expect(mono > 0.05) // a trace of centre so mono songs aren't silent
    }
}
