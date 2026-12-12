import AppKit
import EnsembleCore
import Foundation
import ServiceManagement

enum SoundPreset: String, CaseIterable, Codable, Identifiable {
    case off, music, movie, party, custom
    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "Pure"
        case .music: "Music"
        case .movie: "Movie"
        case .party: "Party"
        case .custom: "Custom"
        }
    }

    /// Width, bass (dB), room (% wet).
    var values: (width: Float, bass: Float, room: Float)? {
        switch self {
        case .off: (1, 0, 0)
        case .music: (1.35, 4, 6)
        case .movie: (1.7, 6, 14)
        case .party: (1.15, 8, 3)
        case .custom: nil
        }
    }

    /// High-shelf lift (dB) for dialogue and detail.
    var clarity: Float {
        switch self {
        case .off: 0
        case .music: 2
        case .movie: 3.5
        case .party: 1.5
        case .custom: 2
        }
    }
}

struct SoundSettings: Codable, Equatable {
    var preset: SoundPreset = .music
    var width: Float = 1.35
    var bass: Float = 4
    var room: Float = 6
}

struct SpeakerSettings: Codable, Equatable {
    var enabled = false
    var volume: Float = 0.9
    /// By-ear correction: how much later this speaker really is than macOS says.
    var timingMs: Double = 0
    var role: SpeakerRole = .full

    init(enabled: Bool = false) { self.enabled = enabled }

    // Tolerant decoding, so settings saved by older versions still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        volume = try c.decodeIfPresent(Float.self, forKey: .volume) ?? 0.9
        timingMs = try c.decodeIfPresent(Double.self, forKey: .timingMs) ?? 0
        role = try c.decodeIfPresent(SpeakerRole.self, forKey: .role) ?? .full
    }
}

/// The DJ strip. Gains in dB; filter −1 (low-pass) … 0 (off) … +1 (high-pass); boost 0…1.
struct DJSettings: Codable, Equatable {
    var low: Float = 0, mid: Float = 0, high: Float = 0
    var lowCut = false, midCut = false, highCut = false
    var filter: Float = 0
    var boost: Float = 0
    var echo = false

    var isFlat: Bool {
        low == 0 && mid == 0 && high == 0 && !lowCut && !midCut && !highCut && abs(filter) < 0.03
    }
}

extension SpeakerRole {
    var title: String {
        switch self {
        case .full: "Full"
        case .bass: "Bass"
        case .surround: "Surround"
        }
    }

    var hint: String {
        switch self {
        case .full: "Plays everything"
        case .bass: "Only the deep end. The others hand their bass to it."
        case .surround: "The room and echo of the mix. Put it behind you."
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published private(set) var devices: [AudioDevice] = []
    @Published var speakers: [String: SpeakerSettings] { didSet { save() } }
    @Published var sound: SoundSettings { didSet { save(); applySound() } }
    @Published var dj: DJSettings { didSet { save(); applySound() } }
    @Published private(set) var isOn = false
    @Published private(set) var problem: String?
    @Published var testClicks = false { didSet { capture?.testClicks.store(testClicks, ordering: .relaxed) } }
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    /// Headroom so capture and playback never collide, added to every speaker.
    static let cushionMs = 40.0
    /// A surround speaker plays this much after the front, so the sound stays anchored in
    /// front of you (the precedence effect) while the room seems to open up behind.
    static let surroundDelayMs = 15.0

    private var capture: SystemAudioCapture?
    private var outputs: [String: SpeakerOutput] = [:]
    private let shared = SharedSound()
    private var watcher: DeviceListWatcher?
    private var restartWork: DispatchWorkItem?
    private let defaults = UserDefaults.standard

    init() {
        speakers = (try? JSONDecoder().decode([String: SpeakerSettings].self,
                                              from: defaults.data(forKey: "speakers") ?? Data())) ?? [:]
        sound = (try? JSONDecoder().decode(SoundSettings.self, from: defaults.data(forKey: "sound") ?? Data())) ?? SoundSettings()
        dj = (try? JSONDecoder().decode(DJSettings.self, from: defaults.data(forKey: "dj") ?? Data())) ?? DJSettings()
        refreshDevices()
        watcher = DeviceListWatcher { [weak self] in
            Task { @MainActor in self?.devicesChanged() }
        }
        // First run: pick every speaker that's plugged in or paired right now.
        if speakers.isEmpty {
            for d in devices { speakers[d.uid] = SpeakerSettings(enabled: true) }
        }
        applySound()
        if defaults.bool(forKey: "wasOn") { turnOn() }
    }

    // MARK: Derived

    var activeDevices: [AudioDevice] { devices.filter { settings(for: $0).enabled } }

    func settings(for d: AudioDevice) -> SpeakerSettings { speakers[d.uid] ?? SpeakerSettings() }

    func lanes() -> [(device: AudioDevice, lane: SyncPlan.Lane)] {
        let active = activeDevices
        let lanes = SyncPlan.lanes(reportedMs: active.map(\.reportedLatencyMs),
                                   timingMs: active.map { settings(for: $0).timingMs })
        return zip(active, lanes).map { device, lane in
            var lane = lane
            if settings(for: device).role == .surround { lane.addedMs += Self.surroundDelayMs }
            return (device, lane)
        }
    }

    var statusLine: String {
        if let problem { return problem }
        let count = activeDevices.count
        guard isOn else {
            return count == 0 ? "Pick at least one speaker" : "Off. Your Mac plays sound as usual."
        }
        switch count {
        case 0: return "Pick at least one speaker"
        case 1: return "Playing on 1 speaker"
        default: return "Playing on \(count) speakers, in sync"
        }
    }

    // MARK: Actions

    func setOn(_ on: Bool) { on ? turnOn() : turnOff() }

    func turnOn() {
        // Outputs hold a reference to the capture's ring: never let them outlive it.
        outputs.removeAll()
        capture?.stop()
        capture = nil
        problem = nil
        do {
            let capture = SystemAudioCapture()
            self.capture = capture
            // The tap leaves Ensemble's own process (and bundle ID) out, so our playback is never re-captured.
            try capture.start()
            capture.testClicks.store(testClicks, ordering: .relaxed)
            isOn = true
            reconcileOutputs()
        } catch {
            turnOff()
            problem = error.localizedDescription
        }
        defaults.set(isOn, forKey: "wasOn")
    }

    func turnOff() {
        outputs.removeAll()
        capture?.stop()
        capture = nil
        isOn = false
        defaults.set(false, forKey: "wasOn")
    }

    func toggle(_ d: AudioDevice) {
        speakers[d.uid, default: SpeakerSettings()].enabled.toggle()
        reconcileOutputs()
        applySound() // crossover depends on which speakers are on
    }

    func setVolume(_ v: Float, for d: AudioDevice) {
        speakers[d.uid, default: SpeakerSettings()].volume = v
        outputs[d.uid]?.setVolume(v)
    }

    func setTiming(_ ms: Double, for d: AudioDevice) {
        speakers[d.uid, default: SpeakerSettings()].timingMs = ms
        applyDelays()
    }

    func setRole(_ role: SpeakerRole, for d: AudioDevice) {
        speakers[d.uid, default: SpeakerSettings()].role = role
        applySound()
        applyDelays()
    }

    /// Current meter reading for a speaker, 0…1 (0 when it isn't playing).
    func level(for d: AudioDevice) -> Float { outputs[d.uid]?.level.value ?? 0 }

    func resetDJ() { dj = DJSettings() }

    func choosePreset(_ p: SoundPreset) {
        var s = sound
        s.preset = p
        if let v = p.values { s.width = v.width; s.bass = v.bass; s.room = v.room }
        sound = s
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            problem = "Couldn't change Start at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Plumbing

    private func refreshDevices() {
        devices = AudioDevice.outputs().sorted { a, b in
            // Built-in first, then by name: a stable order for the list.
            if (a.kind == .builtIn) != (b.kind == .builtIn) { return a.kind == .builtIn }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func devicesChanged() {
        refreshDevices()
        // Newly paired speaker that's never been seen: leave it off until picked.
        reconcileOutputs()
    }

    /// Opens outputs for enabled speakers that are present, closes the rest.
    private func reconcileOutputs() {
        guard isOn, let capture else { return }
        let wanted = Dictionary(uniqueKeysWithValues: activeDevices.map { ($0.uid, $0) })

        for uid in outputs.keys where wanted[uid] == nil || outputs[uid]?.device.objectID != wanted[uid]?.objectID {
            outputs[uid] = nil
        }
        var failures: [String] = []
        for (uid, device) in wanted where outputs[uid] == nil {
            do {
                let out = try SpeakerOutput(device: device, ring: capture.ring, sampleRate: capture.sampleRate,
                                            sound: shared) { [weak self] in
                    Task { @MainActor in self?.restartSoon(uid) }
                }
                out.setVolume(settings(for: device).volume)
                outputs[uid] = out
            } catch {
                failures.append(device.name)
            }
        }
        problem = failures.isEmpty ? nil : "Couldn't play on \(failures.joined(separator: ", "))"
        applySound()
        applyDelays()
    }

    /// A device changed format or reconnected: rebuild its output after things settle.
    private func restartSoon(_ uid: String) {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refreshDevices()
            self.outputs[uid] = nil
            self.reconcileOutputs()
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func applyDelays() {
        objectWillChange.send()
        for (device, lane) in lanes() {
            outputs[device.uid]?.setDelay(ms: Self.cushionMs + lane.addedMs)
        }
    }

    /// Pushes sound, DJ and role settings to every open speaker.
    private func applySound() {
        shared.width.value = sound.preset == .off ? 1 : sound.width
        let active = activeDevices
        for out in outputs.values {
            let role = speakers[out.device.uid]?.role ?? .full
            // Full-range speakers hand their deep bass to a bass speaker, if there is one.
            let bassElsewhere = active.contains { $0.uid != out.device.uid && settings(for: $0).role == .bass }
            out.role.role = role
            out.role.handsOffBass = role == .full && bassElsewhere
            out.apply(sound: sound, dj: dj, role: role)
        }
    }

    /// One line of numbers for `--diagnose`: capture progress and each speaker's sync state.
    func diagnostics() -> String {
        guard let capture else { return "off \(problem ?? "")" }
        let speakers = outputs.values.map { o in
            String(format: "%@ renders=%d out-peak=%.3f fill=%.1fms target=%.1fms ratio=%.5f jumps=%d underruns=%d", o.device.name,
                   o.meter.renders.load(ordering: .relaxed), o.meter.peak,
                   o.reader.currentFill / o.reader.sampleRate * 1000,
                   Double(o.reader.targetFrames.load(ordering: .relaxed)) / o.reader.sampleRate * 1000,
                   o.reader.ratio, o.reader.reanchors, o.reader.underruns)
        }
        return String(format: "captured=%.1fs peak=%.3f @%.0fHz | ", Double(capture.ring.written) / capture.sampleRate,
                      capture.peak, capture.sampleRate) + speakers.joined(separator: " | ")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(speakers) { defaults.set(data, forKey: "speakers") }
        if let data = try? JSONEncoder().encode(sound) { defaults.set(data, forKey: "sound") }
        if let data = try? JSONEncoder().encode(dj) { defaults.set(data, forKey: "dj") }
    }
}
