import CoreAudio
import EnsembleCore
import Foundation
import Synchronization

/// Captures everything the Mac plays (except Ensemble itself) and writes it into a ring.
///
/// Uses a Core Audio process tap, so no virtual audio driver is needed. The tap mutes
/// the original output while it runs, so apps stop playing directly to the default
/// device and are heard only through Ensemble's synced outputs.
final class SystemAudioCapture {
    let ring: StereoRing
    private(set) var sampleRate: Double = 48_000

    /// When on, a short click is mixed in once a second, for lining speakers up by ear.
    let testClicks = Atomic<Bool>(false)

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    // IO-thread scratch space.
    private let maxFrames = 16_384
    private let scratchL: UnsafeMutablePointer<Float>
    private let scratchR: UnsafeMutablePointer<Float>
    private var clickCountdown = 0
    private var clickPos = Int.max
    /// Loudest sample in the last capture buffer (diagnostics only).
    private(set) var peak: Float = 0

    init() {
        ring = StereoRing(capacityFrames: 1 << 17) // ~2.7 s at 48 kHz
        scratchL = .allocate(capacity: maxFrames)
        scratchR = .allocate(capacity: maxFrames)
    }

    deinit {
        stop()
        scratchL.deallocate()
        scratchR.deallocate()
    }

    func start() throws {
        stop()

        // 1. A tap on the whole system mix, leaving our own playback out (or we'd hear ourselves forever).
        let excluded = HAL.processObject(for: getpid()).map { [$0] } ?? []
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: excluded)
        if let bundleID = Bundle.main.bundleIdentifier { desc.bundleIDs = [bundleID] }
        desc.name = "Ensemble"
        desc.uuid = UUID()
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "Couldn't start capturing system audio")

        var format: AudioStreamBasicDescription = HAL.get(tapID, kAudioTapPropertyFormat, default: AudioStreamBasicDescription())
        if format.mSampleRate > 0 { sampleRate = format.mSampleRate }

        // 2. A private aggregate device that carries the tap. It needs a real device as its clock.
        guard let clockUID = Self.clockDeviceUID() else { throw AudioError("No output device to run the capture clock") }
        let config: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Ensemble Capture",
            kAudioAggregateDeviceUIDKey: "ensemble.capture.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: clockUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clockUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(config as CFDictionary, &aggregateID),
                  "Couldn't create the capture device")

        // The aggregate may run at the clock device's rate; re-read the tap format.
        format = HAL.get(tapID, kAudioTapPropertyFormat, default: format)
        if format.mSampleRate > 0 { sampleRate = format.mSampleRate }
        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = max(Int(format.mChannelsPerFrame), 1)

        // 3. Pull audio on the device's IO thread.
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, nil) { [unowned self] _, input, _, _, _ in
            self.ingest(input, interleaved: interleaved, channels: channels)
        }, "Couldn't open the capture device")
        try check(AudioDeviceStart(aggregateID, procID), "Couldn't start the capture device")
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// The built-in speakers make the steadiest clock; otherwise use the default output
    /// unless that's itself an aggregate (such as a Multi-Output Device).
    private static func clockDeviceUID() -> String? {
        let devices = AudioDevice.outputs()
        if let builtIn = devices.first(where: { $0.kind == .builtIn }) { return builtIn.uid }
        let def = HAL.defaultOutputDevice()
        if let d = devices.first(where: { $0.objectID == def }) { return d.uid }
        return devices.first?.uid
    }

    // MARK: IO thread

    private func ingest(_ input: UnsafePointer<AudioBufferList>, interleaved: Bool, channels: Int) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard list.count > 0 else { return }
        var frames = 0

        // The tap's streams come last in the aggregate's input list.
        if interleaved {
            let buf = list[list.count - 1]
            let n = Int(buf.mNumberChannels)
            guard let data = buf.mData?.assumingMemoryBound(to: Float.self), n > 0 else { return }
            frames = min(Int(buf.mDataByteSize) / (4 * n), maxFrames)
            for i in 0..<frames {
                scratchL[i] = data[i * n]
                scratchR[i] = n > 1 ? data[i * n + 1] : data[i * n]
            }
        } else {
            let first = max(list.count - channels, 0)
            guard let l = list[first].mData?.assumingMemoryBound(to: Float.self) else { return }
            let r = (channels > 1 && first + 1 < list.count ? list[first + 1].mData : list[first].mData)!
                .assumingMemoryBound(to: Float.self)
            frames = min(Int(list[first].mDataByteSize) / 4, maxFrames)
            scratchL.update(from: l, count: frames)
            scratchR.update(from: r, count: frames)
        }
        guard frames > 0 else { return }

        var p: Float = 0
        for i in 0..<frames { p = max(p, abs(scratchL[i]), abs(scratchR[i])) }
        peak = p

        if testClicks.load(ordering: .relaxed) { mixClicks(frames) } else { clickCountdown = 0 }
        ring.write(left: scratchL, right: scratchR, frames: frames)
    }

    /// A 4 ms, 2 kHz blip every second: short and bright, easy to hear doubling.
    private func mixClicks(_ frames: Int) {
        let clickLength = Int(sampleRate * 0.004)
        for i in 0..<frames {
            if clickCountdown <= 0 {
                clickCountdown = Int(sampleRate)
                clickPos = 0
            }
            clickCountdown -= 1
            if clickPos < clickLength {
                let t = Float(clickPos) / Float(sampleRate)
                let env = 1 - Float(clickPos) / Float(clickLength)
                let v = sinf(2 * .pi * 2000 * t) * env * 0.6
                scratchL[i] += v
                scratchR[i] += v
                clickPos += 1
            }
        }
    }
}
