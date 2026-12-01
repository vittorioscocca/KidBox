//
//  KBPrivacyCover.swift
//  KidBox
//
//  Copertura delle schermate sensibili (MASVS-PLATFORM-3, dal 01/12/2026).
//

import SwiftUI

/// Copre la schermata quando la sua immagine può uscire dal controllo
/// dell'utente:
/// - **multitasking**: iOS fotografa l'app quando smette di essere attiva e
///   mostra quella foto nel selettore delle app; senza copertura ci finiscono
///   password, numeri di carta e documenti d'identità;
/// - **registrazione o duplicazione dello schermo** (`isSceneCaptured`).
///
/// Gli screenshot su iOS non si possono impedire: questa è la parte che si può
/// fare. Si usa su Password, carte di pagamento e documenti del Wallet:
/// `.kbPrivacyCover()` sulla vista radice della schermata. La copertura è
/// locale alla vista, non un interruttore globale: niente corse fra
/// `onAppear` e `onDisappear` quando si passa da una schermata protetta
/// all'altra.
struct KBPrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSceneCaptured) private var isSceneCaptured

    func body(content: Content) -> some View {
        content.overlay {
            if scenePhase != .active || isSceneCaptured {
                ZStack {
                    Rectangle().fill(.regularMaterial)
                    VStack(spacing: 12) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(verbatim: "KidBox")
                            .font(.headline)
                            .foregroundStyle(.secondary)
                    }
                }
                .ignoresSafeArea()
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
    }
}

extension View {
    /// Copre la schermata nel multitasking e durante la registrazione dello schermo.
    func kbPrivacyCover() -> some View {
        modifier(KBPrivacyCover())
    }
}
