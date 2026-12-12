/// Works out how long to hold back each speaker so they all sound at once.
public enum SyncPlan {
    public struct Lane: Equatable, Sendable {
        /// Latency macOS reports for the device.
        public var reportedMs: Double
        /// Extra lateness the person dialled in by ear (can be negative).
        public var timingMs: Double
        /// Delay the app adds so this speaker lines up with the slowest one.
        public var addedMs: Double
        /// When sound comes out of this speaker, relative to capture.
        public var arrivalMs: Double { max(reportedMs + timingMs, 0) + addedMs }
    }

    /// - Parameters:
    ///   - reportedMs: each speaker's reported output latency.
    ///   - timingMs: each speaker's by-ear correction ("sounds late by …").
    public static func lanes(reportedMs: [Double], timingMs: [Double]) -> [Lane] {
        precondition(reportedMs.count == timingMs.count)
        let effective = zip(reportedMs, timingMs).map { max($0 + $1, 0) }
        let slowest = effective.max() ?? 0
        return effective.indices.map { i in
            Lane(reportedMs: reportedMs[i], timingMs: timingMs[i], addedMs: slowest - effective[i])
        }
    }
}

/// Mid/side stereo width. 1 leaves the signal alone, 0 is mono, above 1 is wider.
public func applyWidth(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int, width: Float) {
    if width == 1 { return }
    // Keep loudness roughly even as width grows.
    let norm: Float = 1 / max(1, 0.5 + 0.5 * width)
    for i in 0..<frames {
        let m = (left[i] + right[i]) * 0.5
        let s = (left[i] - right[i]) * 0.5 * width
        left[i] = (m + s) * norm
        right[i] = (m - s) * norm
    }
}
