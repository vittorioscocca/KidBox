//
//  BloodPressureAlarmIntent.swift
//  KidBox
//
//  Il pulsante «Misura ora» sulla sveglia di un promemoria di pressione: apre
//  l'app sulla sessione guidata. Come `CompleteTodoFromAlarmIntent`, è il pezzo
//  interno di una sveglia e non compare in Comandi Rapidi.
//

#if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
import AppIntents
import Foundation

struct StartBloodPressureFromAlarmIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Misura ora"
    static let isDiscoverable = false
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Famiglia") var familyId: String
    @Parameter(title: "Persona") var childId: String

    init() {}

    init(familyId: String, childId: String) {
        self.familyId = familyId
        self.childId = childId
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        // Passa dal canale dei deep link delle notifiche: lo ascolta `KidBoxApp`,
        // anche all'avvio a freddo (`onReceive` riceve il valore corrente).
        NotificationManager.shared.pendingDeepLink = .bloodPressure(familyId: familyId, childId: childId)
        return .result()
    }
}
#endif
