import Synchronization

/// Reads a `StereoRing` a fixed distance behind the writer, for one speaker.
///
/// Every speaker runs on its own hardware clock, so over minutes the speaker
/// drifts against the capture clock. The reader keeps its distance from the
/// writer at `targetFrames` by playing very slightly faster or slower
/// (at most ±0.3 %, inaudible), using 4-point Hermite interpolation.
/// Large jumps (a new delay setting, a dropout) re-anchor immediately.
public final class DriftReader: @unchecked Sendable {
    public let ring: StereoRing
    public let sampleRate: Double

    /// Desired distance behind the writer, in frames. Set from any thread.
    public let targetFrames = Atomic<Int>(0)

    // Render-thread state.
    private var readPos: Double = 0
    private var primed = false
    private var lastTarget = -1
    private var errAvg: Double = 0
    public private(set) var ratio: Double = 1
    public private(set) var reanchors = 0
    public private(set) var underruns = 0

    /// Beyond this error the reader jumps instead of slewing.
    private let jumpThreshold: Double
    private let gain = 2e-6
    private let maxAdjust = 0.003

    public init(ring: StereoRing, sampleRate: Double) {
        self.ring = ring
        self.sampleRate = sampleRate
        jumpThreshold = sampleRate * 0.05
    }

    /// Distance currently behind the writer, in frames (for diagnostics).
    public var currentFill: Double { Double(ring.written) - readPos }

    public func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let w = ring.written
        let target = targetFrames.load(ordering: .relaxed)
        let maxTarget = ring.capacity - frames * 4 - 8
        let t = Double(min(max(target, 0), maxTarget))

        if !primed || target != lastTarget {
            lastTarget = target
            guard anchor(writer: w, target: t, frames: frames) else {
                silence(left, right, frames)
                return
            }
        }

        let err = (Double(w) - readPos) - t
        if abs(err) > jumpThreshold {

            guard anchor(writer: w, target: t, frames: frames) else {
                silence(left, right, frames)
                return
            }
        } else {
            errAvg += (err - errAvg) * 0.01
        }
        let adjust = min(max(errAvg * gain, -maxAdjust), maxAdjust)
        ratio = 1 + adjust

        var pos = readPos
        for i in 0..<frames {
            let base = Int(pos.rounded(.down))
            if base + 2 >= w {
                // Caught up with the writer: underrun. Fill the rest with silence.
                for k in i..<frames { left[k] = 0; right[k] = 0 }
                underruns += 1
                primed = false
                return
            }
            let f = Float(pos - Double(base))
            left[i] = hermite(ring.l(base - 1), ring.l(base), ring.l(base + 1), ring.l(base + 2), f)
            right[i] = hermite(ring.r(base - 1), ring.r(base), ring.r(base + 1), ring.r(base + 2), f)
            pos += ratio
        }
        readPos = pos
    }

    private func anchor(writer w: Int, target t: Double, frames: Int) -> Bool {
        // Need the target distance plus a buffer's worth of lookahead.
        guard Double(w) >= t + Double(frames) + 4 else {
            primed = false
            return false
        }
        if primed { reanchors += 1 }
        readPos = Double(w) - t
        errAvg = 0
        primed = true
        return true
    }

    @inline(__always)
    private func silence(_ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>, _ n: Int) {
        l.update(repeating: 0, count: n)
        r.update(repeating: 0, count: n)
    }
}

@inline(__always)
func hermite(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, _ t: Float) -> Float {
    let c1 = 0.5 * (y2 - y0)
    let c2 = y0 - 2.5 * y1 + 2 * y2 - 0.5 * y3
    let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
    return ((c3 * t + c2) * t + c1) * t + y1
}
