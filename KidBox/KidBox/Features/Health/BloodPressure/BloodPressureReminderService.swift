//
//  BloodPressureReminderService.swift
//  KidBox
//
//  Promemoria del programma di misurazione + notifica di fine timer durante la
//  sessione guidata.
//
//  I promemoria sono **urgenti**, come un evento urgente del calendario:
//  - i prossimi (entro 48 ore) sono una **sveglia AlarmKit** (suona anche in
//    silenzioso e in full immersion), col pulsante «Misura ora» che apre la
//    sessione guidata;
//  - gli altri sono notifiche locali `.timeSensitive`;
//  - dove le sveglie non esistono o sono negate (Mac Catalyst, permesso rifiutato)
//    anche i prossimi ripiegano sulla notifica.
//
//  Sono del dispositivo che salva il programma (vedi `KBDeviceReminderLedger`):
//  il sync non ne arma mai. Si arma una **finestra scorrevole** di occorrenze a
//  data esatta e `refreshArmed` la rinnova a ogni rientro in app; un programma
//  scaduto o chiuso si spegne lì.
//

import Foundation
import SwiftData
import UserNotifications

enum BloodPressureReminderService {

    static let timerIdentifier = "kb.bp.timer"
    /// Quante occorrenze future restano armate (sveglie e notifiche insieme).
    private static let windowOccurrences = 12
    /// Entro questo tempo un promemoria diventa sveglia.
    private static let alarmHorizon: TimeInterval = 48 * 3600

    private static func prefix(_ planId: String) -> String { "kb.bp.plan.\(planId)." }
    private static func ledgerKey(_ planId: String) -> String { "bpPlan:\(planId)" }
    private static func alarmRegistryKey(_ planId: String) -> String { "kb.bp.alarms.\(planId)" }

    // MARK: Cancel

    /// Toglie notifiche e sveglie del programma.
    static func cancelNow(planId: String) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(prefix(planId)) }
        if !ids.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: ids)
            center.removeDeliveredNotifications(withIdentifiers: ids)
        }
        let defaults = UserDefaults.standard
        for entityId in defaults.stringArray(forKey: alarmRegistryKey(planId)) ?? [] {
            KBUrgentAlarmService.cancel(entityId: entityId, kind: .bloodPressure)
        }
        defaults.removeObject(forKey: alarmRegistryKey(planId))
    }

    /// Versione che si può chiamare da contesti sincroni (sync inbound, outbox).
    nonisolated static func cancel(planId: String) {
        Task { await cancelNow(planId: planId) }
    }

    /// Il programma sparisce per davvero: oltre agli avvisi si toglie l'iscrizione al riarmo.
    static func forget(planId: String) async {
        await cancelNow(planId: planId)
        KBDeviceReminderLedger.forget(ledgerKey(planId))
    }

    // MARK: Schedule

    /// Riarma i promemoria del programma: cancella i vecchi e programma la finestra nuova.
    @MainActor
    static func schedule(plan: KBBloodPressurePlan, subjectName: String) async {
        let planId = plan.id
        await cancelNow(planId: planId)

        let fires = BloodPressureStats.upcomingFireDates(for: plan, limit: windowOccurrences)
        guard !fires.isEmpty else {
            if !plan.isRunning() { KBDeviceReminderLedger.forget(ledgerKey(planId)) }
            return
        }
        KBDeviceReminderLedger.record(ledgerKey(planId))

        let who = subjectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let familyId = plan.familyId
        let childId = plan.childId
        let now = Date()

        var alarmIds: [String] = []
        var notificationDates: [Date] = []
        for fire in fires {
            if fire.timeIntervalSince(now) <= alarmHorizon {
                let title = KBNotificationLocalization.text("Misura la pressione") + (who.isEmpty ? "" : " · \(who)")
                let entityId = "\(planId).\(stamp(fire))"
                let armed = await KBUrgentAlarmService.schedule(
                    entityId: entityId,
                    kind: .bloodPressure,
                    title: title,
                    fireAt: fire,
                    familyId: familyId,
                    childId: childId
                )
                if armed {
                    alarmIds.append(entityId)
                    continue
                }
            }
            notificationDates.append(fire)
        }
        if !alarmIds.isEmpty {
            UserDefaults.standard.set(alarmIds, forKey: alarmRegistryKey(planId))
        }
        guard !notificationDates.isEmpty, await ensureAuthorized() else { return }

        let cal = Calendar.current
        var requests: [UNNotificationRequest] = []
        for fire in notificationDates {
            let c = UNMutableNotificationContent()
            c.sound = .default
            c.interruptionLevel = .timeSensitive
            c.userInfo = [
                "type": "bp_reminder",
                "familyId": familyId,
                "childId": childId,
                "planId": planId,
            ]
            if who.isEmpty {
                KBNotificationLocalization.setText(
                    on: c,
                    titleKey: "Misura la pressione",
                    bodyKey: "È l'ora di misurare la pressione. Siediti comodo: prima 4 minuti di riposo."
                )
            } else {
                KBNotificationLocalization.setText(
                    on: c,
                    titleKey: "Misura la pressione",
                    bodyKey: "È l'ora della misurazione di %@. Siediti comodo: prima 4 minuti di riposo.",
                    bodyArgs: [.text(who)]
                )
            }
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            requests.append(UNNotificationRequest(
                identifier: "\(prefix(planId))\(stamp(fire))",
                content: c,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            ))
        }
        // Urgenti: stessa classe delle cure, non vanno sacrificate per prime.
        _ = await KBLocalNotificationBudget.shared.add(requests, priority: .critical)
    }

    // MARK: Rinnovo

    /// Rinnova la finestra dei programmi armati **su questo dispositivo** e spegne
    /// quelli scaduti, chiusi o cancellati altrove. Non crea mai promemoria per
    /// un programma arrivato dal sync.
    @MainActor
    static func refreshArmed(modelContext: ModelContext) async {
        let keys = KBDeviceReminderLedger.keys(withPrefix: "bpPlan:")
        guard !keys.isEmpty else { return }
        let plans = (try? modelContext.fetch(FetchDescriptor<KBBloodPressurePlan>())) ?? []
        var byId: [String: KBBloodPressurePlan] = [:]
        for p in plans { byId[p.id] = p }

        for key in keys {
            let planId = String(key.dropFirst("bpPlan:".count))
            guard let plan = byId[planId], !plan.isDeleted, plan.isRunning(), plan.reminderOn else {
                await forget(planId: planId)
                continue
            }
            await schedule(plan: plan, subjectName: subjectName(for: plan.childId, in: modelContext))
        }
    }

    @MainActor
    private static func subjectName(for childId: String, in context: ModelContext) -> String {
        let cid = childId
        if let child = try? context.fetch(FetchDescriptor<KBChild>(predicate: #Predicate { $0.id == cid })).first {
            return child.name
        }
        if let member = try? context.fetch(FetchDescriptor<KBFamilyMember>(predicate: #Predicate { $0.userId == cid })).first {
            return member.displayName ?? ""
        }
        return ""
    }

    // MARK: Timer di sessione

    /// Notifica che suona a fine timer, per quando l'app non è in primo piano.
    static func scheduleTimerEnd(after seconds: TimeInterval, titleKey: String, bodyKey: String) async {
        cancelTimerEnd()
        guard seconds > 1, await ensureAuthorized() else { return }
        let c = UNMutableNotificationContent()
        c.sound = .default
        c.interruptionLevel = .timeSensitive
        c.userInfo = ["type": "bp_timer"]
        KBNotificationLocalization.setText(on: c, titleKey: titleKey, bodyKey: bodyKey)
        let request = UNNotificationRequest(
            identifier: timerIdentifier,
            content: c,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        )
        _ = await KBLocalNotificationBudget.shared.add(request, priority: .critical)
    }

    static func cancelTimerEnd() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [timerIdentifier])
        center.removeDeliveredNotifications(withIdentifiers: [timerIdentifier])
    }

    // MARK: Util

    private static func stamp(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(format: "%04d%02d%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    private static func ensureAuthorized() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            return (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        default:
            return false
        }
    }
}
