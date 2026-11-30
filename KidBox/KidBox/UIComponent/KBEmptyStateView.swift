//
//  KBEmptyStateView.swift
//  KidBox
//

import SwiftUI

/// Schermata di benvenuto di una sezione ancora vuota: icona, titolo, testo che
/// spiega a cosa serve la sezione, e il pulsante per creare il primo elemento.
///
/// Nasce da `NotesEmptyStateView` / `TodoEmptyStateView`, che avevano lo stesso
/// corpo copiato due volte. Averne uno solo evita che le sezioni divergano una
/// per una e tiene allineato il rendering con `KBEmptyState` su Android.
///
/// `secondaryTitle` serve alle sezioni con due modi di iniziare — Casa, dove si
/// può aggiungere sia un elemento sia una scadenza.
struct KBEmptyStateView: View {
    let systemImage: String
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    let actionTitle: LocalizedStringKey
    let actionSystemImage: String
    let action: () -> Void

    /// Tinta della sezione: Animali e Garage usano l'arancio, il resto l'accento KidBox.
    var accent: Color = .accentColor
    var secondaryTitle: LocalizedStringKey? = nil
    var secondarySystemImage: String? = nil
    var secondaryAction: (() -> Void)? = nil
    var density: Density = .full

    /// Quanta altezza si prende: dove ce n'è poca (vista Mese del Calendario)
    /// si toglie prima l'aria, poi icona e testo. Titolo e pulsante restano.
    enum Density {
        case full, reduced, minimal
    }

    var body: some View {
        VStack(spacing: density == .full ? 16 : 8) {
            if density != .minimal {
                Image(systemName: systemImage)
                    .font(.system(size: density == .full ? 52 : 30))
                    .foregroundStyle(.secondary)
            }

            Text(title)
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)

            if density != .minimal {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(action: action) {
                Label(actionTitle, systemImage: actionSystemImage)
                    .font(.subheadline).fontWeight(.medium)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                    .background(accent)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }

            if let secondaryTitle, let secondaryAction {
                Button(action: secondaryAction) {
                    Label(secondaryTitle, systemImage: secondarySystemImage ?? actionSystemImage)
                        .font(.subheadline).fontWeight(.medium)
                        .padding(.horizontal, 20).padding(.vertical, 10)
                        .foregroundStyle(accent)
                        .overlay(Capsule().stroke(accent, lineWidth: 1))
                }
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, density == .full ? 32 : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
