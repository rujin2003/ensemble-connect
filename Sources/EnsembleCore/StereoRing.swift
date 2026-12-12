import Synchronization

/// Single-writer, many-reader stereo ring buffer.
///
/// The capture thread writes; each speaker's render thread reads through its own
/// `DriftReader`. Readers never modify the ring, so any number can follow the
/// writer at different distances (that distance is the speaker's delay).
public final class StereoRing: @unchecked Sendable {
    public let capacity: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)

    public init(capacityFrames: Int) {
        var cap = 1
        while cap < capacityFrames { cap <<= 1 }
        capacity = cap
        mask = cap - 1
        left = .allocate(capacity: cap)
        right = .allocate(capacity: cap)
        left.initialize(repeating: 0, count: cap)
        right.initialize(repeating: 0, count: cap)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    /// Total frames ever written. Frames `[written - capacity, written)` are readable.
    @inline(__always)
    public var written: Int { writeIndex.load(ordering: .acquiring) }

    public func write(left l: UnsafePointer<Float>, right r: UnsafePointer<Float>, frames: Int) {
        let w = writeIndex.load(ordering: .relaxed)
        for i in 0..<frames {
            let j = (w &+ i) & mask
            left[j] = l[i]
            right[j] = r[i]
        }
        writeIndex.store(w &+ frames, ordering: .releasing)
    }

    @inline(__always)
    func l(_ index: Int) -> Float { left[index & mask] }
    @inline(__always)
    func r(_ index: Int) -> Float { right[index & mask] }
}
