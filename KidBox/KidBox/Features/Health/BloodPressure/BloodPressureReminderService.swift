//
//  BloodPressureReminderService.swift
//  KidBox
//
//  Promemoria locali del programma di misurazione + notifica di fine timer
//  durante la sessione guidata.
//
//  I promemoria sono del dispositivo che salva il programma: il sync non ne
//  arma mai (vedi `project_promemoria_device_locali`).
//
//  Due strategie, per non sforare il tetto di 64 notifiche pendenti di iOS:
//  - programmi corti (al massimo 30 promemoria in tutto): una notifica con la
//    data esatta per ogni giorno e orario;
//  - programmi lunghi o senza fine: una notifica che si ripete ogni giorno
//    all'ora. La fine di un programma lungo la applica `sweep`, a ogni
//    apertura della scheda e all'avvio.
//

import Foundation
import SwiftData
import UserNotifications

enum BloodPressureReminderService {

    static let timerIdentifier = "kb.bp.timer"
    private static let datedLimit = 30

    private static func prefix(_ planId: String) -> String { "kb.bp.plan.\(planId)." }

    // MARK: Cancel

    static func cancelNow(planId: String) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(prefix(planId)) }
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// Versione che si può chiamare da contesti sincroni (sync inbound, outbox).
    nonisolated static func cancel(planId: String) {
        Task { await cancelNow(planId: planId) }
    }

    // MARK: Schedule

    /// Riarma i promemoria del programma: cancella quelli vecchi e ne programma di nuovi.
    @MainActor
    static func schedule(plan: KBBloodPressurePlan, subjectName: String) async {
        let planId = plan.id
        await cancelNow(planId: planId)

        let times = Array(Set(plan.reminderMinutes)).sorted()
        guard plan.reminderOn, plan.isRunning(), !times.isEmpty else { return }
        guard await ensureAuthorized() else { return }

        let cal = Calendar.current
        let now = Date()
        let today = cal.startOfDay(for: now)
        let who = subjectName.trimmingCharacters(in: .whitespacesAndNewlines)

        func content() -> UNMutableNotificationContent {
            let c = UNMutableNotificationContent()
            c.sound = .default
            c.userInfo = [
                "type": "bp_reminder",
                "familyId": plan.familyId,
                "childId": plan.childId,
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
            return c
        }

        var requests: [UNNotificationRequest] = []

        let totalDays: Int? = plan.endDate.map {
            max(1, cal.dateComponents([.day], from: max(today, plan.startDate), to: $0).day ?? 1)
        }
        let useDated = totalDays.map { $0 * times.count <= datedLimit } ?? false

        if useDated, let totalDays {
            let first = max(today, cal.startOfDay(for: plan.startDate))
            for day in 0..<totalDays {
                guard let base = cal.date(byAdding: .day, value: day, to: first) else { continue }
                for (idx, minutes) in times.enumerated() {
                    guard let fire = cal.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: base),
                          fire > now else { continue }
                    if let end = plan.endDate, fire >= end { continue }
                    let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
                    requests.append(UNNotificationRequest(
                        identifier: "\(prefix(planId))d\(day).m\(idx)",
                        content: content(),
                        trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                    ))
                }
            }
        } else {
            for (idx, minutes) in times.enumerated() {
                var comps = DateComponents()
                comps.hour = minutes / 60
                comps.minute = minutes % 60
                requests.append(UNNotificationRequest(
                    identifier: "\(prefix(planId))r\(idx)",
                    content: content(),
                    trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: true)
                ))
            }
        }

        _ = await KBLocalNotificationBudget.shared.add(requests, priority: .deadline)
    }

    // MARK: Sweep

    /// Toglie i promemoria dei programmi scaduti o chiusi.
    @MainActor
    static func sweep(modelContext: ModelContext) async {
        let plans = (try? modelContext.fetch(FetchDescriptor<KBBloodPressurePlan>())) ?? []
        for plan in plans {
            if plan.isDeleted || !plan.isRunning() {
                await cancelNow(planId: plan.id)
            }
        }
    }

    // MARK: Timer di sessione

    /// Notifica che suona a fine timer, per quando l'app non è in primo piano.
    static func scheduleTimerEnd(after seconds: TimeInterval, titleKey: String, bodyKey: String) async {
        cancelTimerEnd()
        guard seconds > 1, await ensureAuthorized() else { return }
        let c = UNMutableNotificationContent()
        c.sound = .default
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

    // MARK: Permessi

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
