//
//  BloodPressureChart.swift
//  KidBox
//
//  Grafico a «capsule»: per ogni giorno (o mese) la sistolica in alto, la
//  diastolica in basso, unite da un filo. Un solo valore = un anello.
//  Disegnato a mano (non Swift Charts) per avere esattamente questa forma.
//

import SwiftUI

extension BPCategory {
    var color: Color {
        switch self {
        case .low:      return Color(red: 0.30, green: 0.55, blue: 0.90)
        case .normal:   return Color(red: 0.24, green: 0.52, blue: 0.28)
        case .elevated: return Color(red: 0.95, green: 0.78, blue: 0.20)
        case .high:     return Color(red: 0.86, green: 0.27, blue: 0.25)
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .low:      return "Bassa"
        case .normal:   return "Nella norma"
        case .elevated: return "Elevata"
        case .high:     return "Alta"
        }
    }
}

struct BloodPressureChart: View {

    let buckets: [BPBucket]
    /// `false` per i figli: le soglie sono quelle degli adulti, quindi niente colore di giudizio.
    let colorsByCategory: Bool
    @Environment(\.colorScheme) private var colorScheme

    private let plotHeight: CGFloat = 250
    private let axisWidth: CGFloat = 48
    private let capsuleWidth: CGFloat = 9

    private var yRange: ClosedRange<Int> {
        let top = max(140, Int((Double(buckets.map(\.sysMax).max() ?? 0) / 20).rounded(.up)) * 20)
        let lowest = buckets.filter { !$0.isEmpty }.map(\.diaMin).min() ?? 60
        let bottom = min(40, Int((Double(lowest) / 20).rounded(.down)) * 20)
        return bottom...top
    }

    private var ticks: [Int] {
        stride(from: yRange.lowerBound, through: yRange.upperBound, by: 20).map { $0 }
    }

    private func y(_ value: Int) -> CGFloat {
        let span = CGFloat(yRange.upperBound - yRange.lowerBound)
        let frac = CGFloat(value - yRange.lowerBound) / span
        return plotHeight * (1 - frac)
    }

    private func color(for bucket: BPBucket) -> Color {
        guard colorsByCategory else { return KBTheme.tint }
        return BPCategory.of(systolic: bucket.sysMax, diastolic: bucket.diaMax).color
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    // Linee guida e valori dell'asse
                    ForEach(ticks, id: \.self) { tick in
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: y(tick)))
                            p.addLine(to: CGPoint(x: geo.size.width, y: y(tick)))
                        }
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 1)

                        Text(verbatim: "\(tick)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(KBTheme.cardBackground(colorScheme)))
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.2), lineWidth: 0.5))
                            .position(x: geo.size.width - axisWidth / 2 + 4, y: y(tick))
                    }

                    // Capsule
                    Canvas { ctx, size in
                        let step = (size.width - axisWidth) / CGFloat(max(buckets.count, 1))
                        let background = KBTheme.background(colorScheme)
                        for b in buckets where !b.isEmpty {
                            let x = step * (CGFloat(b.id) + 0.5)
                            let tint = color(for: b)

                            var line = Path()
                            line.move(to: CGPoint(x: x, y: y(b.sysMin)))
                            line.addLine(to: CGPoint(x: x, y: y(b.diaMax)))
                            ctx.stroke(line, with: .color(tint), lineWidth: 1.6)

                            for (top, bottom) in [(b.sysMax, b.sysMin), (b.diaMax, b.diaMin)] {
                                let mid = (y(top) + y(bottom)) / 2
                                let h = max(capsuleWidth, y(bottom) - y(top) + capsuleWidth)
                                let rect = CGRect(x: x - capsuleWidth / 2, y: mid - h / 2,
                                                  width: capsuleWidth, height: h)
                                let shape = Path(roundedRect: rect, cornerRadius: capsuleWidth / 2)
                                ctx.fill(shape, with: .color(background))
                                ctx.stroke(shape, with: .color(tint), lineWidth: 2.4)
                            }
                        }
                    }
                }
            }
            .frame(height: plotHeight)

            // Etichette dell'asse X
            GeometryReader { geo in
                let plotWidth = geo.size.width - axisWidth
                let step = plotWidth / CGFloat(max(buckets.count, 1))
                ZStack(alignment: .topLeading) {
                    ForEach(buckets) { bucket in
                        if let label = bucket.axisLabel {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                                .frame(width: max(step, 18))
                                .position(x: step * (CGFloat(bucket.id) + 0.5), y: 10)
                        }
                    }
                }
            }
            .frame(height: 22)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Grafico della pressione"))
    }
}
