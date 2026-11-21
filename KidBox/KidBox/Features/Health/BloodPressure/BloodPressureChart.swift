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
        case .elevated: return Color(red: 0.96, green: 0.58, blue: 0.16)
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

    /// Giudizio a parole sulla media del periodo (solo adulti).
    var verdict: LocalizedStringKey {
        switch self {
        case .low:      return "La media del periodo è bassa: se hai capogiri o stanchezza parlane con il medico."
        case .normal:   return "La media del periodo è nella norma."
        case .elevated: return "La media del periodo è al limite: tienila d'occhio e parlane con il medico."
        case .high:     return "La media del periodo è sopra i limiti: parlane con il medico."
        }
    }
}

struct BloodPressureChart: View {

    let buckets: [BPBucket]
    /// `false` per i figli: le soglie sono quelle degli adulti, quindi niente colore di giudizio.
    let colorsByCategory: Bool
    /// Il bucket toccato: si evidenzia e mostra il tooltip.
    @Binding var selectedId: Int?
    /// Tocco sul tooltip: apre la lista delle misurazioni del bucket.
    let onOpen: (BPBucket) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private let plotHeight: CGFloat = 250
    /// Spazio sopra la riga dei 140 dove sta il tooltip.
    private let topInset: CGFloat = 76
    private let axisWidth: CGFloat = 48
    private let capsuleWidth: CGFloat = 9
    private let tooltipWidth: CGFloat = 232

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
        return topInset + plotHeight * (1 - frac)
    }

    private var selected: BPBucket? {
        guard let id = selectedId else { return nil }
        return buckets.first { $0.id == id && !$0.isEmpty }
    }

    private func color(for bucket: BPBucket) -> Color {
        guard colorsByCategory else { return KBTheme.tint }
        return BPCategory.of(systolic: bucket.sysMax, diastolic: bucket.diaMax).color
    }

    private func centerX(_ bucket: BPBucket, step: CGFloat) -> CGFloat {
        step * (CGFloat(bucket.id) + 0.5)
    }

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let plotWidth = geo.size.width - axisWidth
                let step = plotWidth / CGFloat(max(buckets.count, 1))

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

                    // Filo verticale del bucket selezionato
                    if let sel = selected {
                        Path { p in
                            let x = centerX(sel, step: step)
                            p.move(to: CGPoint(x: x, y: topInset - 6))
                            p.addLine(to: CGPoint(x: x, y: topInset + plotHeight + 2))
                        }
                        .stroke(Color.secondary.opacity(0.55), lineWidth: 1.5)
                    }

                    // Capsule
                    Canvas { ctx, size in
                        let step = (size.width - axisWidth) / CGFloat(max(buckets.count, 1))
                        let background = KBTheme.background(colorScheme)
                        for b in buckets where !b.isEmpty {
                            let x = centerX(b, step: step)
                            let tint = color(for: b)
                            let isSelected = b.id == selectedId

                            var line = Path()
                            line.move(to: CGPoint(x: x, y: y(b.sysMin)))
                            line.addLine(to: CGPoint(x: x, y: y(b.diaMax)))
                            ctx.stroke(line, with: .color(tint), lineWidth: isSelected ? 2.4 : 1.6)

                            for (top, bottom) in [(b.sysMax, b.sysMin), (b.diaMax, b.diaMin)] {
                                let mid = (y(top) + y(bottom)) / 2
                                let h = max(capsuleWidth, y(bottom) - y(top) + capsuleWidth)
                                let rect = CGRect(x: x - capsuleWidth / 2, y: mid - h / 2,
                                                  width: capsuleWidth, height: h)
                                let shape = Path(roundedRect: rect, cornerRadius: capsuleWidth / 2)
                                // Selezionato: capsula piena.
                                ctx.fill(shape, with: .color(isSelected ? tint : background))
                                ctx.stroke(shape, with: .color(tint), lineWidth: 2.4)
                            }
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                    // Strato dei tocchi: sceglie il bucket più vicino.
                    Rectangle()
                        .fill(Color.clear)
                        .frame(width: plotWidth, height: topInset + plotHeight)
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { value in
                            handleTap(value.location, step: step, plotWidth: plotWidth)
                        })

                    if let sel = selected {
                        tooltip(for: sel)
                            .position(
                                x: min(max(centerX(sel, step: step), tooltipWidth / 2), geo.size.width - tooltipWidth / 2),
                                y: topInset / 2 - 2
                            )
                    }
                }
            }
            .frame(height: topInset + plotHeight)
            .sensoryFeedback(.selection, trigger: selectedId)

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
                                .position(x: centerX(bucket, step: step), y: 10)
                        }
                    }
                }
            }
            .frame(height: 22)
            .accessibilityHidden(true)
        }
    }

    // MARK: Tooltip

    private func tooltip(for b: BPBucket) -> some View {
        Button { onOpen(b) } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(b.tooltipTitle) – misurazioni: \(b.entries.count)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        Text("Media sistole")
                        Text(verbatim: "\(b.avgSystolic) mmHg").fontWeight(.semibold)
                    }
                    .font(.footnote)
                    HStack(spacing: 4) {
                        Text("Media diastole")
                        Text(verbatim: "\(b.avgDiastolic) mmHg").fontWeight(.semibold)
                    }
                    .font(.footnote)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(width: tooltipWidth, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(KBTheme.tint.opacity(0.16)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    // MARK: Tocco

    private func handleTap(_ point: CGPoint, step: CGFloat, plotWidth: CGFloat) {
        guard step > 0, point.x <= plotWidth else { selectedId = nil; return }
        let candidates = buckets.filter { !$0.isEmpty }
        guard let nearest = candidates.min(by: {
            abs(centerX($0, step: step) - point.x) < abs(centerX($1, step: step) - point.x)
        }), abs(centerX(nearest, step: step) - point.x) <= max(step * 0.75, 16) else {
            selectedId = nil
            return
        }
        selectedId = (selectedId == nearest.id) ? nil : nearest.id
    }
}
