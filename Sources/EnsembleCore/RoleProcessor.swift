import Foundation
import Synchronization

/// What a speaker plays.
public enum SpeakerRole: Int, Codable, CaseIterable, Sendable {
    /// Everything.
    case full
    /// Only the deep end (below the crossover), in mono.
    case bass
    /// The ambience of the mix: what differs between left and right (reverb, room,
    /// wide instruments). Played slightly late behind you, it wraps the sound around.
    case surround
}

/// Second-order IIR filter (RBJ cookbook), transposed direct form II.
public struct Biquad: Sendable {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0

    public init() {}

    public static func lowPass(_ freq: Double, q: Double = 0.7071, sampleRate: Double) -> Biquad {
        let (cosw, alpha) = Self.prep(freq, q, sampleRate)
        return Biquad(b: [(1 - cosw) / 2, 1 - cosw, (1 - cosw) / 2], a: [1 + alpha, -2 * cosw, 1 - alpha])
    }

    public static func highPass(_ freq: Double, q: Double = 0.7071, sampleRate: Double) -> Biquad {
        let (cosw, alpha) = Self.prep(freq, q, sampleRate)
        return Biquad(b: [(1 + cosw) / 2, -(1 + cosw), (1 + cosw) / 2], a: [1 + alpha, -2 * cosw, 1 - alpha])
    }

    private static func prep(_ f: Double, _ q: Double, _ sr: Double) -> (Double, Double) {
        let w = 2 * Double.pi * min(f, sr * 0.45) / sr
        return (cos(w), sin(w) / (2 * q))
    }

    private init(b: [Double], a: [Double]) {
        b0 = Float(b[0] / a[0]); b1 = Float(b[1] / a[0]); b2 = Float(b[2] / a[0])
        a1 = Float(a[1] / a[0]); a2 = Float(a[2] / a[0])
    }

    @inline(__always)
    public mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Shapes one speaker's signal for its role. Runs on the render thread; role and
/// crossover can be changed from any thread and take effect on the next buffer.
public final class RoleProcessor: @unchecked Sendable {
    public static let crossoverHz = 120.0

    private let sampleRate: Double
    private let roleBits = Atomic<Int>(SpeakerRole.full.rawValue)
    private let crossoverBits = Atomic<Bool>(false)

    // Render-thread state. Two cascaded Butterworths = 4th-order Linkwitz-Riley,
    // so the bass speaker and the full-range speakers sum back flat.
    private var activeRole = SpeakerRole.full
    private var activeCrossover = false
    private var l1 = Biquad(), l2 = Biquad(), r1 = Biquad(), r2 = Biquad()
    private var s1 = Biquad(), s2 = Biquad()

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    public var role: SpeakerRole {
        get { SpeakerRole(rawValue: roleBits.load(ordering: .relaxed)) ?? .full }
        set { roleBits.store(newValue.rawValue, ordering: .relaxed) }
    }

    /// For full-range speakers: hand everything below the crossover to a bass speaker.
    public var handsOffBass: Bool {
        get { crossoverBits.load(ordering: .relaxed) }
        set { crossoverBits.store(newValue, ordering: .relaxed) }
    }

    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        let role = self.role, crossover = handsOffBass
        if role != activeRole || crossover != activeCrossover { redesign(role, crossover) }

        switch role {
        case .full:
            guard crossover else { return }
            for i in 0..<frames {
                left[i] = l2.process(l1.process(left[i]))
                right[i] = r2.process(r1.process(right[i]))
            }
        case .bass:
            for i in 0..<frames {
                let m = (left[i] + right[i]) * 0.5
                let y = l2.process(l1.process(m))
                left[i] = y
                right[i] = y
            }
        case .surround:
            for i in 0..<frames {
                let m = (left[i] + right[i]) * 0.5
                let s = (left[i] - right[i]) * 0.5
                // Mostly ambience, with a trace of the centre so mono songs don't go silent.
                let amb = s * 1.4 + m * 0.18
                let y = s2.process(s1.process(amb))
                left[i] = y
                right[i] = y
            }
        }
    }

    private func redesign(_ role: SpeakerRole, _ crossover: Bool) {
        activeRole = role
        activeCrossover = crossover
        let sr = sampleRate, x = Self.crossoverHz
        switch role {
        case .full:
            l1 = .highPass(x, sampleRate: sr); l2 = l1; r1 = l1; r2 = l1
        case .bass:
            l1 = .lowPass(x, sampleRate: sr); l2 = l1
        case .surround:
            // Rear channels classically sit between ~100 Hz and 7 kHz: no boom, no hiss.
            s1 = .highPass(150, sampleRate: sr); s2 = .lowPass(7_000, sampleRate: sr)
        }
    }
}
