import SwiftUI

/// A DJ-mixer style rotary knob. Drag up or down to turn; double-click to reset.
/// Bipolar knobs light the arc outward from 12 o'clock, so "flat" reads at a glance.
struct Knob: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var defaultValue: Float = 0
    var bipolar = true
    var tint: Color = .primary
    var dimmed = false
    let readout: (Float) -> String

    @State private var dragStart: Float?
    private let size: CGFloat = 44
    private let sweep = 270.0 // degrees of travel

    private var fraction: Double { Double((value - range.lowerBound) / (range.upperBound - range.lowerBound)) }
    private var zeroFraction: Double { bipolar ? Double((defaultValue - range.lowerBound) / (range.upperBound - range.lowerBound)) : 0 }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                Circle().fill(Color.primary.opacity(0.06))
                arc(from: 0, to: 1).stroke(Color.primary.opacity(0.14), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                arc(from: min(zeroFraction, fraction), to: max(zeroFraction, fraction))
                    .stroke(tint.opacity(dimmed ? 0.3 : 1), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                // Pointer.
                Capsule()
                    .fill(Color.primary.opacity(dimmed ? 0.35 : 0.9))
                    .frame(width: 2.5, height: size * 0.28)
                    .offset(y: -size * 0.2)
                    .rotationEffect(.degrees(-sweep / 2 + sweep * fraction))
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
            .gesture(drag)
            .onTapGesture(count: 2) { value = defaultValue }
            .help("Drag up or down. Double-click to reset.")

            Text(title).font(.caption)
            Text(readout(value))
                .font(.system(.caption2, design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 64)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(readout(value))
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 20
            value = min(max(value + (direction == .increment ? step : -step), range.lowerBound), range.upperBound)
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 1)
            .onChanged { g in
                let start = dragStart ?? value
                if dragStart == nil { dragStart = value }
                // 160 points of travel turns the knob end to end.
                let delta = Float(-g.translation.height / 160) * (range.upperBound - range.lowerBound)
                var v = min(max(start + delta, range.lowerBound), range.upperBound)
                // Snap to the default when close, so finding "flat" is easy.
                if abs(v - defaultValue) < (range.upperBound - range.lowerBound) * 0.025 { v = defaultValue }
                value = v
            }
            .onEnded { _ in dragStart = nil }
    }

    private func arc(from a: Double, to b: Double) -> Path {
        Path { p in
            let start = 90 + (360 - sweep) / 2 // 135°: bottom-left
            p.addArc(center: CGPoint(x: size / 2, y: size / 2), radius: size / 2 - 2,
                     startAngle: .degrees(start + sweep * a), endAngle: .degrees(start + sweep * b), clockwise: false)
        }
    }
}

/// A small latching button, lit when on (Cut, Echo).
struct LatchButton: View {
    let title: String
    @Binding var isOn: Bool
    var tint: Color

    var body: some View {
        Button { isOn.toggle() } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(minWidth: 40)
                .padding(.vertical, 3)
                .padding(.horizontal, 8)
                .foregroundStyle(isOn ? Color.white : Color.primary)
                .background(Capsule().fill(isOn ? tint : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
