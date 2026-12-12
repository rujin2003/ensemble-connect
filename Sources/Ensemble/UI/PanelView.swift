import EnsembleCore
import SwiftUI

enum Palette {
    /// One colour per speaker, used in the rail, meters and on the speaker's icon.
    static let lanes: [Color] = [
        Color(red: 0.26, green: 0.38, blue: 0.93), // cobalt
        Color(red: 0.08, green: 0.72, blue: 0.65), // teal
        Color(red: 0.88, green: 0.27, blue: 0.48), // magenta
        Color(red: 0.95, green: 0.66, blue: 0.00), // amber
    ]
    static func lane(_ i: Int) -> Color { lanes[i % lanes.count] }
    /// Lit "cut" buttons and the echo button.
    static let hot = Color(red: 0.88, green: 0.27, blue: 0.48)
}

enum PanelTab: String, CaseIterable { case speakers = "Speakers", sound = "Sound" }

struct PanelView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("tab") private var tab: PanelTab = .speakers

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.bottom, 14)

            if model.activeDevices.isEmpty == false {
                SyncRail(entries: model.lanes().map { entry in
                    SyncRail.Entry(name: entry.device.name, color: color(for: entry.device), lane: entry.lane)
                }, cushionMs: AppModel.cushionMs, live: model.isOn)
                .padding(.bottom, 14)
            }

            Picker("Section", selection: $tab) {
                ForEach(PanelTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .padding(.bottom, 12)

            switch tab {
            case .speakers: SpeakersTab()
            case .sound: SoundTab()
            }

            Divider().padding(.top, 12)
            footer.padding(.top, 10)
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            // For screenshots while developing: `--preview --sound-tab`.
            if CommandLine.arguments.contains("--sound-tab") { tab = .sound }
        }
    }

    private func color(for device: AudioDevice) -> Color {
        Palette.lane(model.devices.firstIndex(of: device) ?? 0)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ensemble")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                Text(model.statusLine)
                    .font(.callout)
                    .foregroundStyle(model.problem == nil ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle("Play through Ensemble", isOn: Binding(get: { model.isOn }, set: { model.setOn($0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.large)
                .disabled(model.activeDevices.isEmpty && !model.isOn)
        }
    }

    private var footer: some View {
        HStack {
            Toggle("Start at login", isOn: Binding(get: { model.launchAtLogin },
                                                   set: { model.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox)
            Spacer()
            Button("Quit Ensemble") {
                model.turnOff()
                NSApp.terminate(nil)
            }
            .keyboardShortcut("q")
        }
    }
}

// MARK: Speakers

struct SpeakersTab: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.devices.isEmpty {
                Text("No speakers found. Connect one in Bluetooth settings and it shows up here.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(Array(model.devices.enumerated()), id: \.element.id) { i, device in
                SpeakerRow(device: device, color: Palette.lane(i))
            }
            Toggle(isOn: $model.testClicks) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Play test clicks")
                    Text("Hear two clicks? Slide the late speaker's Timing right until they merge.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!model.isOn)
        }
    }
}

struct SpeakerRow: View {
    @EnvironmentObject var model: AppModel
    let device: AudioDevice
    let color: Color

    var body: some View {
        let s = model.settings(for: device)
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy(duration: 0.2)) { model.toggle(device) } } label: {
                HStack(spacing: 10) {
                    Image(systemName: device.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(s.enabled ? .white : .secondary)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(s.enabled ? color : Color.secondary.opacity(0.15)))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name).lineLimit(1)
                        if s.enabled && model.isOn {
                            LevelMeter(device: device, color: color)
                        } else {
                            Text(String(format: "%.0f ms delay reported", device.reportedLatencyMs))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 4)
                    Image(systemName: s.enabled ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 16))
                        .foregroundStyle(s.enabled ? color : Color.secondary.opacity(0.5))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(device.name), \(s.enabled ? "on" : "off")")

            if s.enabled {
                VStack(alignment: .leading, spacing: 4) {
                    Picker("Plays", selection: Binding(get: { s.role }, set: { model.setRole($0, for: device) })) {
                        ForEach(SpeakerRole.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    Text(s.role.hint)
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.bottom, 2)
                    LabeledSlider(title: "Volume", value: Binding(get: { Double(s.volume) },
                                                                  set: { model.setVolume(Float($0), for: device) }),
                                  range: 0...1, readout: "\(Int((s.volume * 100).rounded()))%")
                    LabeledSlider(title: "Timing", value: Binding(get: { s.timingMs },
                                                                  set: { model.setTiming(($0 / 5).rounded() * 5, for: device) }),
                                  range: -150...300, readout: timingText(s.timingMs))
                        .help("Sounds late compared with the others? Slide right.")
                }
                .padding(.leading, 38)
                .tint(color)
                .transition(.opacity)
            }
        }
    }

    private func timingText(_ ms: Double) -> String {
        if ms == 0 { return "As reported" }
        return ms > 0 ? "\(Int(ms)) ms late" : "\(Int(-ms)) ms early"
    }
}

/// A thin live bar showing what one speaker is playing.
struct LevelMeter: View {
    @EnvironmentObject var model: AppModel
    let device: AudioDevice
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { _ in
            let level = CGFloat(model.level(for: device))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule().fill(color).frame(width: max(geo.size.width * level, level > 0.01 ? 3 : 0))
                }
            }
            .frame(width: 150, height: 4)
        }
        .padding(.vertical, 4)
        .accessibilityHidden(true)
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let readout: String

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            Slider(value: $value, in: range)
                .controlSize(.small)
                .accessibilityLabel(title)
                .accessibilityValue(readout)
            Text(readout)
                .font(.system(.caption, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .trailing)
        }
    }
}

// MARK: Sound

struct SoundTab: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StyleSection()
            Divider()
            MixerSection()
        }
    }
}

struct StyleSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Style").font(.headline)
                Spacer()
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
            Picker("Sound style", selection: Binding(get: { model.sound.preset },
                                                     set: { model.choosePreset($0) })) {
                ForEach([SoundPreset.off, .music, .movie, .party] + (model.sound.preset == .custom ? [.custom] : [])) {
                    Text($0.title).tag($0)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)

            VStack(spacing: 4) {
                slider("Width", \.width, 0.5...2.2) { String(format: "%.0f%%", $0 * 100) }
                slider("Bass", \.bass, 0...10) { String(format: "+%.1f dB", $0) }
                slider("Room", \.room, 0...30) { String(format: "%.0f%%", $0) }
            }
            .disabled(model.sound.preset == .off)
            .opacity(model.sound.preset == .off ? 0.45 : 1)
        }
    }

    private var caption: String {
        switch model.sound.preset {
        case .off: "Untouched, as the app sent it"
        case .music: "Wider stage, warmer low end"
        case .movie: "Big, roomy, clear dialogue"
        case .party: "Heavy bass, stays tight"
        case .custom: "Your mix"
        }
    }

    private func slider(_ title: String, _ key: WritableKeyPath<SoundSettings, Float>,
                        _ range: ClosedRange<Double>, _ text: @escaping (Float) -> String) -> some View {
        LabeledSlider(title: title, value: Binding(get: { Double(model.sound[keyPath: key]) }, set: { v in
            var s = model.sound
            s[keyPath: key] = Float(v)
            s.preset = .custom
            model.sound = s
        }), range: range, readout: text(model.sound[keyPath: key]))
    }
}

struct MixerSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Mixer").font(.headline)
                Spacer()
                Button("Reset") { withAnimation(.snappy(duration: 0.2)) { model.resetDJ() } }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(model.dj == DJSettings())
            }

            HStack(alignment: .top, spacing: 12) {
                band("Low", \.low, \.lowCut)
                band("Mid", \.mid, \.midCut)
                band("High", \.high, \.highCut)
                Knob(title: "Filter", value: dj(\.filter), range: -1...1, tint: Palette.lane(0),
                     readout: filterText)
            }
            .frame(maxWidth: .infinity)

            HStack(spacing: 10) {
                LabeledSlider(title: "Boost", value: Binding(get: { Double(model.dj.boost) },
                                                             set: { model.dj.boost = Float($0) }),
                              range: 0...1, readout: model.dj.boost < 0.02 ? "Off" : "\(Int(model.dj.boost * 100))%")
                    .help("Lifts quiet parts and tames loud ones: fuller, louder, never distorted.")
                LatchButton(title: "Echo", isOn: dj(\.echo), tint: Palette.hot)
                    .help("A short DJ echo on everything.")
            }
        }
    }

    private func band(_ title: String, _ gain: WritableKeyPath<DJSettings, Float>,
                      _ cut: WritableKeyPath<DJSettings, Bool>) -> some View {
        VStack(spacing: 6) {
            Knob(title: title, value: dj(gain), range: -12...12, tint: .primary, dimmed: model.dj[keyPath: cut]) { v in
                model.dj[keyPath: cut] ? "Cut" : (v == 0 ? "0 dB" : String(format: "%+.0f dB", v))
            }
            LatchButton(title: "Cut", isOn: dj(cut), tint: Palette.hot)
        }
    }

    private func filterText(_ v: Float) -> String {
        if abs(v) < 0.03 { return "Off" }
        return v < 0 ? "Muffle \(Int(-v * 100))" : "Thin \(Int(v * 100))"
    }

    private func dj<T>(_ key: WritableKeyPath<DJSettings, T>) -> Binding<T> {
        Binding(get: { model.dj[keyPath: key] }, set: { model.dj[keyPath: key] = $0 })
    }
}
