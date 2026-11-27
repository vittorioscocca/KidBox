//
//  BloodPressureReportShareCard.swift
//  KidBox
//
//  «Condividi rapporto sulla pressione», in fondo alla scheda: l'anteprima
//  disegnata delle pagine, una frase e la riga che apre la scelta del periodo.
//  Tutto il riquadro è toccabile.
//

import SwiftUI

struct BloodPressureReportShareCard: View {

    @Environment(\.colorScheme) private var colorScheme

    let onShare: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Condividi rapporto sulla pressione")
                .font(.title3.bold())
                .padding(.top, 6)
            Button(action: onShare) {
                VStack(spacing: 0) {
                    BloodPressureReportThumbnail()
                        .padding(.top, 20)
                        .padding(.bottom, 18)
                    Text("Il PDF si crea sul tuo dispositivo, con medie, valori più alti e tutte le misurazioni. Sei tu a mandarlo al medico, all'allenatore o a un familiare.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 14)
                    Divider()
                    HStack(spacing: 10) {
                        Text("Condividi il rapporto completo")
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 16)
                }
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Le prime pagine del rapporto in miniatura: solo disegno, nessun dato. La
/// carta resta bianca anche in tema scuro.
private struct BloodPressureReportThumbnail: View {

    private let size = CGSize(width: 138, height: 190)

    var body: some View {
        ZStack {
            sheet
                .rotationEffect(.degrees(5))
                .offset(x: 16, y: 4)
            sheet
                .offset(x: -6)
        }
        .frame(width: size.width + 56, height: size.height + 12)
        .accessibilityHidden(true)
    }

    private var sheet: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Testata
            VStack(alignment: .leading, spacing: 3) {
                line(width: 34, height: 2.5, opacity: 0.35)
                line(width: 52, height: 4, opacity: 0.75)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .background(Color(red: 0.95, green: 0.94, blue: 0.92))

            VStack(alignment: .leading, spacing: 7) {
                line(width: 76, height: 5, opacity: 0.8)
                HStack(spacing: 4) {
                    Image(systemName: "heart.fill")
                        .font(.system(size: 7))
                        .foregroundStyle(Color(red: 0.78, green: 0.16, blue: 0.16))
                    line(width: 24, height: 3.5, opacity: 0.55)
                }
                ForEach(Array(Self.rows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        line(width: row.label, height: 2.5, opacity: 0.4)
                        Spacer(minLength: 0)
                        line(width: 22, height: 3, opacity: 0.65)
                        Circle().fill(row.category.color).frame(width: 4, height: 4)
                    }
                    .padding(.bottom, 1)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Color.black.opacity(0.08)).frame(height: 0.5).offset(y: 3)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            Spacer(minLength: 0)
        }
        .frame(width: size.width, height: size.height)
        .background(Color.white)
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .shadow(color: .black.opacity(0.18), radius: 7, y: 4)
    }

    private static let rows: [(label: CGFloat, category: BPCategory)] = [
        (44, .normal), (36, .elevated), (48, .normal), (40, .high),
        (34, .normal), (46, .elevated), (38, .normal), (42, .low),
    ]

    private func line(width: CGFloat, height: CGFloat, opacity: Double) -> some View {
        Capsule().fill(Color.black.opacity(opacity)).frame(width: width, height: height)
    }
}
