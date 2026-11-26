//
//  VehicleReminderService.swift
//  KidBox
//

import Foundation
import SwiftData
import UserNotifications

/// Notifiche locali per le scadenze veicolo in Garage.
///
/// Strategia:
/// - Identificativi deterministici `vehicle.<vehicleId>.<kind>.offset<giorni>` così
///   aggiornare/cancellare è idempotente.
/// - `UNCalendarNotificationTrigger` sulla data concreta della scadenza, **non
///   ricorrente**. Un trigger annuale non lascia mai la coda dei pendenti: con 64
///   slot totali due auto ne occupavano 16 in permanenza, e continuavano ad
///   avvisare per anni su una polizza mai rinnovata. Ora ogni avviso libera il
///   suo posto quando scatta, e la finestra si riapre da [rescheduleAllActive]
///   al rientro in app — stesso schema di `HousePaymentReminderService`.
/// - Fino a 3 avvisi per scadenza, scelti dall'utente tra: giorno stesso, 2 giorni prima,
///   1 settimana prima (`KBVehicle.reminderOffsetsJson`).
@MainActor
final class VehicleReminderService {

    static let shared = VehicleReminderService()
    private init() {}

    private let center = UNUserNotificationCenter.current()

    // MARK: - Public

    func cancelAll(vehicleId: String) async {
        KBDeviceReminderLedger.forget(KBDeviceReminderLedger.vehicle(vehicleId))
        let prefix = Self.idPrefix(vehicleId: vehicleId)
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(prefix) }
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        KBLog.sync.kbDebug("[VehicleReminder] cancelled count=\(ids.count) vehicleId=\(vehicleId)")
    }

    /// Riapre la finestra per tutti i veicoli con promemoria attivi. Va chiamata
    /// al rientro in app: senza trigger ricorrenti è l'unico momento in cui gli
    /// avvisi già scattati vengono rimpiazzati.
    func rescheduleAllActive(modelContext: ModelContext) async {
        let descriptor = FetchDescriptor<KBVehicle>(
            predicate: #Predicate { $0.isDeleted == false && $0.reminderEnabled == true }
        )
        guard let rows = try? modelContext.fetch(descriptor) else { return }
        // Solo ciò che è già armato su questo device: il refresh rinnova, non crea.
        let mine = rows.filter { KBDeviceReminderLedger.contains(KBDeviceReminderLedger.vehicle($0.id)) }
        for vehicle in mine {
            await scheduleReminders(for: vehicle)
        }
        KBLog.sync.kbDebug("[VehicleReminder] rescheduleAllActive count=\(mine.count)/\(rows.count)")
    }

    /// (Ri)schedula tutti i promemoria per un veicolo in base a `reminderEnabled` e alle date impostate.
    func scheduleReminders(for vehicle: KBVehicle) async {
        await cancelAll(vehicleId: vehicle.id)

        guard vehicle.reminderEnabled, !vehicle.isDeleted else { return }

        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            KBLog.sync.kbDebug("[VehicleReminder] notifications not authorized — skip vehicleId=\(vehicle.id)")
            return
        }

        let calendar = Calendar.current
        let label = vehicle.name
        let offsets = VehicleReminderOffsets.decode(json: vehicle.reminderOffsetsJson)

        // `titleKey` porta dentro anche il tipo di scadenza: tenendolo come
        // argomento già tradotto resterebbe congelato alla lingua di quando il
        // promemoria è stato armato.
        typealias Spec = (key: String, titleKey: String, titleArgs: [KBNotificationLocalization.Arg],
                          date: Date?, offsets: [Int], recurrence: VehicleDeadlineRecurrence?)
        let fixed: [(key: String, titleKey: String, date: Date?)] = [
            ("insurance", "Promemoria: Assicurazione: %@", vehicle.insuranceExpiryDate),
            ("revision", "Promemoria: Revisione: %@", vehicle.revisionExpiryDate),
            ("tax", "Promemoria: Bollo: %@", vehicle.taxExpiryDate),
            ("service", "Promemoria: Prossimo tagliando: %@", vehicle.nextServiceDate),
        ]
        var specs: [Spec] = fixed.map {
            ($0.key, $0.titleKey, [.text(label)], $0.date, offsets.offsets(forKind: $0.key),
             vehicle.recurrence(forKind: $0.key))
        }
        specs += vehicle.customDeadlines.map { deadline -> Spec in
            let name: KBNotificationLocalization.Arg =
                deadline.title.isEmpty ? .localized("Scadenza") : .text(deadline.title)
            return ("custom_\(deadline.id)", "Promemoria: %@: %@", [name, .text(label)],
                    deadline.date, deadline.reminderOffsets, deadline.recurrence)
        }

        let now = Date()
        for spec in specs {
            guard let anchor = spec.date else { continue }
            // Le ripetute: solo le prossime occorrenze, perché iOS tiene poche
            // notifiche in coda. La finestra si riapre al rientro in app.
            let window = spec.recurrence == nil ? 1 : (spec.recurrence?.unit == .day ? 7 : 2)
            // Due in più: l'occorrenza di oggi può avere l'avviso già passato.
            let deadlines = spec.recurrence?.occurrences(anchor: anchor, from: now, count: window + 2,
                                                         calendar: calendar) ?? [anchor]

            for days in VehicleDeadlineRecurrence.usableOffsets(spec.offsets, spec.recurrence) {
                var scheduled = 0
                for deadline in deadlines where scheduled < window {
                    let startOfDeadline = calendar.startOfDay(for: deadline)
                    guard let fireDay = calendar.date(byAdding: .day, value: -days, to: startOfDeadline) else { continue }
                    var comps = calendar.dateComponents([.year, .month, .day], from: fireDay)
                    comps.hour = 9
                    comps.minute = 0
                    // Avviso già passato: senza ripetizione non c'è altro finché
                    // l'utente non aggiorna la data.
                    guard let fireDate = calendar.date(from: comps), fireDate > now else { continue }
                    let suffix = scheduled == 0 ? "" : ".n\(scheduled)"
                    scheduled += 1

                    await scheduleOne(
                        identifier: "vehicle.\(vehicle.id).\(spec.key).offset\(days)\(suffix)",
                        titleKey: spec.titleKey,
                        titleArgs: spec.titleArgs,
                        bodyKey: Self.offsetBodyKey(days: days),
                        familyId: vehicle.familyId,
                        vehicleId: vehicle.id,
                        kind: spec.key,
                        slot: "offset\(days)",
                        components: comps
                    )
                }
            }
        }
    }

    // MARK: - Private

    private static func offsetBodyKey(days: Int) -> String {
        switch days {
        case 0: return "Scade oggi — tocca in Garage."
        case 2: return "Scade tra 2 giorni — Garage."
        default: return "Scade tra una settimana — Garage."
        }
    }

    private static func idPrefix(vehicleId: String) -> String { "vehicle.\(vehicleId)." }

    private func scheduleOne(
        identifier: String,
        titleKey: String,
        titleArgs: [KBNotificationLocalization.Arg],
        bodyKey: String,
        familyId: String,
        vehicleId: String,
        kind: String,
        slot: String,
        components: DateComponents
    ) async {
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.threadIdentifier = "kidbox.vehicles"
        content.userInfo = [
            "type": "vehicle_deadline_reminder",
            "familyId": familyId,
            "vehicleId": vehicleId,
            "kind": kind,
            "slot": slot,
        ]
        KBNotificationLocalization.setText(
            on: content,
            titleKey: titleKey,
            titleArgs: titleArgs,
            bodyKey: bodyKey
        )

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        if await KBLocalNotificationBudget.shared.add(request, priority: .deadline) {
            KBDeviceReminderLedger.record(KBDeviceReminderLedger.vehicle(vehicleId))
            KBLog.sync.kbDebug("[VehicleReminder] scheduled id=\(identifier)")
        }
    }
}
