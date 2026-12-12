import EnsembleCore
import SwiftUI

/// One lane per speaker on a shared time axis. The solid part is the speaker's own
/// delay; the hatched part is what Ensemble adds to hold it back. Every lane ends on
/// the same line: that's what "in sync" means.
struct SyncRail: View {
    struct Entry: Identifiable {
        let name: String
        let color: Color
        let lane: SyncPlan.Lane
        var id: String { name }
    }

    let entries: [Entry]
    let cushionMs: Double
    let live: Bool

    private var arrival: Double { (entries.map(\.lane.arrivalMs).max() ?? 0) }
    private var scale: Double { max(arrival * 1.12, 120) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(entries) { entry in
                HStack(spacing: 8) {
                    Text(shortName(entry.name))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 64, alignment: .leading)
                    GeometryReader { geo in
                        lane(entry, width: geo.size.width)
                    }
                    .frame(height: 10)
                }
            }
            HStack(spacing: 8) {
                Spacer().frame(width: 64)
                GeometryReader { geo in
                    let x = geo.size.width * arrival / scale
                    Text("Together at \(Int((arrival + cushionMs).rounded())) ms")
                        .font(.system(.caption2, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: min(max(x - 50, 50), geo.size.width - 50), y: 6)
                }
                .frame(height: 12)
            }
        }
        .overlay(alignment: .topLeading) { syncLine }
        .opacity(live ? 1 : 0.55)
        .animation(.snappy(duration: 0.25), value: entries.map(\.lane.arrivalMs))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sync: every speaker plays \(Int(arrival + cushionMs)) milliseconds behind your apps")
    }

    /// The vertical line every lane lands on.
    private var syncLine: some View {
        GeometryReader { geo in
            let barWidth = geo.size.width - 72
            Rectangle()
                .fill(Color.primary.opacity(0.75))
                .frame(width: 1.5, height: CGFloat(entries.count) * 17 - 2)
                .offset(x: 72 + barWidth * arrival / scale - 0.75, y: -2)
        }
    }

    private func lane(_ e: Entry, width: CGFloat) -> some View {
        let own = max(e.lane.reportedMs + e.lane.timingMs, 0)
        let reported = min(e.lane.reportedMs, own)
        let w = { (ms: Double) in width * ms / scale }
        return ZStack(alignment: .leading) {
            Capsule().fill(Color.secondary.opacity(0.12))
            HStack(spacing: 0) {
                // What macOS reports.
                Rectangle().fill(e.color).frame(width: w(reported))
                // The extra lateness found by ear.
                Rectangle().fill(e.color.opacity(0.55)).frame(width: w(own - reported))
                // The hold-back Ensemble adds.
                Hatch(color: e.color).frame(width: w(e.lane.addedMs))
            }
            .clipShape(Capsule())
        }
        .help(String(format: "%@: %.0f ms own delay, %.0f ms added by Ensemble", e.name, own, e.lane.addedMs))
    }

    private func shortName(_ name: String) -> String {
        name.replacingOccurrences(of: "MacBook Pro ", with: "")
            .replacingOccurrences(of: "MacBook Air ", with: "")
    }
}

/// Diagonal hatching: reads as "waiting" rather than sound.
private struct Hatch: View {
    let color: Color
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(color.opacity(0.12)))
            var p = Path()
            var x: CGFloat = -size.height
            while x < size.width {
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += 4
            }
            ctx.stroke(p, with: .color(color.opacity(0.6)), lineWidth: 1)
        }
    }
}
