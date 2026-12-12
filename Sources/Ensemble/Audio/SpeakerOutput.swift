import AudioToolbox
import AVFoundation
import EnsembleCore
import Synchronization

/// A Float that render threads read and the UI writes.
final class AtomicFloat: @unchecked Sendable {
    private let bits: Atomic<UInt32>
    init(_ v: Float) { bits = Atomic(v.bitPattern) }
    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}

/// Sound settings shared by every speaker. Read on render threads, written from the UI.
final class SharedSound: @unchecked Sendable {
    let width = AtomicFloat(1)
}

/// Plays the captured stream on one device, held back by that device's sync delay.
///
/// Chain:
///   ring → sync delay + drift correction → width → role (full / bass / surround)
///   → sound EQ → DJ EQ + filter → echo → room reverb → boost → limiter → device
///
/// AVAudioEngine converts the sample rate when the device runs at a different one
/// (the JBL runs at 44.1 kHz while capture runs at 48 kHz).
final class SpeakerOutput {
    let device: AudioDevice
    let reader: DriftReader
    let role: RoleProcessor
    /// Diagnostics: loudest sample sent in the last render, and how many renders ran.
    let meter = OutputMeter()
    /// What this speaker is playing right now, 0…1, for the level meter.
    let level = AtomicFloat(0)

    private let engine = AVAudioEngine()
    private let soundEQ = AVAudioUnitEQ(numberOfBands: 3)
    private let djEQ = AVAudioUnitEQ(numberOfBands: 5)
    private let echo = AVAudioUnitDelay()
    private let reverb = AVAudioUnitReverb()
    private let boost = AVAudioUnitEffect(audioComponentDescription: .apple(kAudioUnitSubType_DynamicsProcessor))
    private let limiter = AVAudioUnitEffect(audioComponentDescription: .apple(kAudioUnitSubType_PeakLimiter))
    private var configObserver: NSObjectProtocol?

    init(device: AudioDevice, ring: StereoRing, sampleRate: Double, sound: SharedSound,
         onConfigurationChange: @escaping () -> Void) throws {
        self.device = device
        reader = DriftReader(ring: ring, sampleRate: sampleRate)
        role = RoleProcessor(sampleRate: sampleRate)

        // Point this engine at its own device before building the graph.
        guard let unit = engine.outputNode.audioUnit else { throw AudioError("No output unit") }
        var deviceID = device.objectID
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
                  "Couldn't open \(device.name)")

        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let source = AVAudioSourceNode(format: format) { [reader, sound, role, meter] _, _, frameCount, data in
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            guard buffers.count >= 2,
                  let l = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frameCount)
            reader.render(left: l, right: r, frames: n)
            applyWidth(left: l, right: r, frames: n, width: sound.width.value)
            role.process(left: l, right: r, frames: n)
            meter.record(l, r, n)
            return noErr
        }

        let s = soundEQ.bands
        s[0].filterType = .lowShelf;   s[0].frequency = 90;    s[0].bypass = false
        s[1].filterType = .parametric; s[1].frequency = 350;   s[1].bandwidth = 1.2; s[1].bypass = false
        s[2].filterType = .highShelf;  s[2].frequency = 9_000; s[2].bypass = false

        // DJ-mixer EQ: three wide bands, plus a low-pass and high-pass for the filter knob.
        let d = djEQ.bands
        d[0].filterType = .lowShelf;         d[0].frequency = 250
        d[1].filterType = .parametric;       d[1].frequency = 1_000; d[1].bandwidth = 2
        d[2].filterType = .highShelf;        d[2].frequency = 3_500
        d[3].filterType = .resonantLowPass;  d[3].bandwidth = 0.6
        d[4].filterType = .resonantHighPass; d[4].bandwidth = 0.6
        d.forEach { $0.bypass = false }

        echo.lowPassCutoff = 5_000
        reverb.loadFactoryPreset(.mediumRoom)

        let chain: [AVAudioNode] = [source, soundEQ, djEQ, echo, reverb, boost, limiter]
        chain.forEach(engine.attach)
        for (a, b) in zip(chain, chain.dropFirst()) { engine.connect(a, to: b, format: format) }
        engine.connect(limiter, to: engine.mainMixerNode, format: format)

        // Level meter, measured after every effect, so cuts and boosts show up.
        let level = self.level
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            guard let ch = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let n = Int(buffer.frameLength), chans = Int(buffer.format.channelCount)
            var sum: Float = 0
            for c in 0..<chans { for i in 0..<n { sum += ch[c][i] * ch[c][i] } }
            let rms = sqrt(sum / Float(n * chans))
            let db = 20 * log10(max(rms, 1e-6))
            let target = min(max((db + 54) / 54, 0), 1)
            // Rise fast, fall slowly, like a real meter.
            let current = level.value
            level.value = target > current ? target : current * 0.82 + target * 0.18
        }

        engine.prepare()
        try engine.start()
        let startedFormat = engine.outputNode.outputFormat(forBus: 0)

        // Core Audio posts this for many reasons, including other clients starting on the same
        // device. Rebuilding on every one of them loops (a rebuild starts a client, which posts
        // again), so only react when this engine actually stopped or the device format changed.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [engine] _ in
                let now = engine.outputNode.outputFormat(forBus: 0)
                let sameFormat = now.sampleRate == startedFormat.sampleRate && now.channelCount == startedFormat.channelCount
                if engine.isRunning && sameFormat { return }
                if sameFormat, (try? engine.start()) != nil { return }
                onConfigurationChange()
            }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.stop()
    }

    func setDelay(ms: Double) {
        let frames = Int((ms / 1000 * reader.sampleRate).rounded())
        reader.targetFrames.store(max(frames, 0), ordering: .relaxed)
    }

    func setVolume(_ v: Float) { engine.mainMixerNode.outputVolume = v }

    func apply(sound s: SoundSettings, dj: DJSettings, role speakerRole: SpeakerRole) {
        let on = s.preset != .off
        let b = soundEQ.bands
        b[0].gain = on ? s.bass : 0
        // Pull a little mud out as bass goes up, so it stays punchy rather than boomy.
        b[1].gain = on ? -s.bass * 0.25 : 0
        b[2].gain = on ? s.preset.clarity : 0
        soundEQ.bypass = !on

        // A surround speaker gets extra room, which is most of what it's for.
        let room = on ? s.room + (speakerRole == .surround ? 20 : 0) : 0
        reverb.wetDryMix = min(room, 60)
        reverb.bypass = room == 0

        let d = djEQ.bands
        d[0].gain = dj.lowCut ? -60 : dj.low
        d[1].gain = dj.midCut ? -40 : dj.mid
        d[2].gain = dj.highCut ? -60 : dj.high
        // Filter knob: left sweeps a low-pass down from 20 kHz to 150 Hz, right sweeps a
        // high-pass up from 20 Hz to 5 kHz. Exponential, so it moves evenly to the ear.
        let f = Double(dj.filter)
        d[3].bypass = f > -0.03
        d[3].frequency = Float(20_000 * pow(150.0 / 20_000, -min(f, 0)))
        d[4].bypass = f < 0.03
        d[4].frequency = Float(20 * pow(5_000.0 / 20, max(f, 0)))
        djEQ.bypass = dj.isFlat

        echo.bypass = !dj.echo
        echo.delayTime = 0.32
        echo.feedback = 38
        echo.wetDryMix = 28

        // Boost: compress the loud parts, then lift everything. Fuller and louder, never clipping.
        let k = dj.boost
        boost.bypass = k < 0.02
        do {
            let u = boost.audioUnit
            AudioUnitSetParameter(u, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, -8 - 22 * k, 0)
            AudioUnitSetParameter(u, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, 12 - 8 * k, 0)
            AudioUnitSetParameter(u, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, 0.005, 0)
            AudioUnitSetParameter(u, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, 0.15, 0)
            AudioUnitSetParameter(u, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, 9 * k, 0)
        }
    }
}

extension AudioComponentDescription {
    static func apple(_ subType: OSType) -> AudioComponentDescription {
        AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: subType,
                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                  componentFlags: 0, componentFlagsMask: 0)
    }
}

final class OutputMeter: @unchecked Sendable {
    private let peakBits = Atomic<UInt32>(0)
    let renders = Atomic<Int>(0)
    var peak: Float { Float(bitPattern: peakBits.load(ordering: .relaxed)) }

    func record(_ l: UnsafePointer<Float>, _ r: UnsafePointer<Float>, _ n: Int) {
        var p: Float = 0
        for i in 0..<n { p = max(p, abs(l[i]), abs(r[i])) }
        peakBits.store(p.bitPattern, ordering: .relaxed)
        renders.add(1, ordering: .relaxed)
    }
}
