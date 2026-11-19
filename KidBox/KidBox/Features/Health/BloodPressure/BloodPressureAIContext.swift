//
//  BloodPressureAIContext.swift
//  KidBox
//
//  Righe di contesto sulla pressione per l'AI Salute (scheda `salute-<nome>.md`
//  dell'assistente). Funzione pura: nessun accesso a SwiftData, si prova con
//  dati finti.
//
//  Il testo è per il modello, in italiano come il resto del contesto Salute:
//  non passa dal catalogo delle stringhe.
//

import Foundation

enum BloodPressureAIContext {

    /// - Parameters:
    ///   - entries: misurazioni della persona (le cancellate vengono scartate qui).
    ///   - plan: programma attivo, se c'è.
    ///   - isAdult: `false` per i figli: le soglie sono diverse e il modello
    ///     non deve giudicare con quelle degli adulti.
    ///   - maxRecent: quante misurazioni recenti elencare (meno nel contesto ridotto).
    static func lines(
        entries: [KBBloodPressureEntry],
        plan: KBBloodPressurePlan?,
        isAdult: Bool,
        now: Date = Date(),
        maxRecent: Int = 15
    ) -> [String] {
        let live = entries.filter { !$0.isDeleted }.sorted { $0.measuredAt > $1.measuredAt }
        let activePlan = plan.flatMap { $0.isRunning(at: now) ? $0 : nil }
        guard !live.isEmpty || activePlan != nil else { return [] }

        var out: [String] = ["\n--- PRESSIONE SANGUIGNA (\(live.count) misurazioni) ---"]

        if let last = live.first {
            var line = "Ultima misurazione: \(dateTime(last.measuredAt)) — \(last.avgSystolic)/\(last.avgDiastolic) mmHg"
            if let p = last.avgPulse { line += ", battito \(p)" }
            if last.readings.count > 1 { line += " (media di \(last.readings.count) letture)" }
            out.append(line)

            // Medie su finestre mobili.
            let windows: [(label: String, days: Int)] = [("7 giorni", 7), ("30 giorni", 30), ("90 giorni", 90)]
            var averages: [String] = []
            for w in windows {
                let list = within(live, days: w.days, endingAt: now)
                if let avg = average(list) {
                    averages.append("ultimi \(w.label): \(avg.sys)/\(avg.dia) (\(list.count) misurazioni)")
                }
            }
            if !averages.isEmpty { out.append("Medie: " + averages.joined(separator: "; ")) }

            // Estremi e andamento sugli ultimi 90 giorni.
            let recent = within(live, days: 90, endingAt: now)
            if let hi = recent.max(by: { $0.avgSystolic < $1.avgSystolic }),
               let lo = recent.min(by: { $0.avgSystolic < $1.avgSystolic }), recent.count > 1 {
                out.append("Ultimi 90 giorni — più alta: \(hi.avgSystolic)/\(hi.avgDiastolic) (\(date(hi.measuredAt))); più bassa: \(lo.avgSystolic)/\(lo.avgDiastolic) (\(date(lo.measuredAt)))")
            }
            if let trend = trendLine(live, now: now) { out.append(trend) }

            if isAdult {
                if let avg = average(within(live, days: 30, endingAt: now)) ?? average([last]) {
                    out.append("Fascia indicativa della media recente (adulti, solo orientativa): \(label(BPCategory.of(systolic: avg.sys, diastolic: avg.dia)))")
                }
            } else {
                out.append("Nota: è un minore, le soglie degli adulti non valgono; non giudicare i valori con quelle e rimanda al pediatra.")
            }
        }

        if let activePlan {
            var line = "Programma di misurazione attivo: \(activePlan.readingsPerSession) letture per sessione"
            if activePlan.reminderOn, !activePlan.reminderMinutes.isEmpty {
                line += ", promemoria alle " + activePlan.reminderMinutes.sorted()
                    .map { BloodPressureStats.timeString(minutes: $0) }.joined(separator: ", ")
            }
            if let end = activePlan.endDate { line += ", fino al \(date(end.addingTimeInterval(-1)))" } else { line += ", senza scadenza" }
            let today = BloodPressureStats.sessionsToday(plan: activePlan, entries: live)
            line += "; sessioni di oggi: \(today)"
            out.append(line)
            out.append("Protocollo: \(Int(BloodPressureProtocol.restSeconds / 60)) minuti di riposo da seduti, poi le letture a \(Int(BloodPressureProtocol.gapSeconds / 60)) minuto l'una dall'altra; si salva la media.")
        }

        if !live.isEmpty {
            out.append("Misurazioni recenti:")
            for e in live.prefix(maxRecent) {
                var line = "• \(dateTime(e.measuredAt)) — \(e.avgSystolic)/\(e.avgDiastolic) mmHg"
                if let p = e.avgPulse { line += ", battito \(p)" }
                let rs = e.readings
                if rs.count > 1 {
                    line += " [media di \(rs.count): " + rs.map { "\($0.systolic)/\($0.diastolic)" }.joined(separator: ", ") + "]"
                }
                if let n = e.notes, !n.isEmpty { line += " — \(n.count > 80 ? String(n.prefix(80)) + "…" : n)" }
                out.append(line)
            }
            if live.count > maxRecent { out.append("(altre \(live.count - maxRecent) misurazioni più vecchie non elencate)") }
        }
        return out
    }

    /// Quante misurazioni valgono come «dato sanitario» per decidere se un adulto ha una scheda Salute.
    static func hasData(entries: [KBBloodPressureEntry], plan: KBBloodPressurePlan?) -> Bool {
        entries.contains { !$0.isDeleted } || (plan?.isRunning() ?? false)
    }

    // MARK: Calcoli

    private static func within(_ list: [KBBloodPressureEntry], days: Int, endingAt now: Date) -> [KBBloodPressureEntry] {
        let start = now.addingTimeInterval(-Double(days) * 24 * 3600)
        return list.filter { $0.measuredAt >= start && $0.measuredAt <= now }
    }

    private static func average(_ list: [KBBloodPressureEntry]) -> (sys: Int, dia: Int)? {
        guard !list.isEmpty else { return nil }
        let n = Double(list.count)
        return (Int((Double(list.map(\.avgSystolic).reduce(0, +)) / n).rounded()),
                Int((Double(list.map(\.avgDiastolic).reduce(0, +)) / n).rounded()))
    }

    /// Ultimi 30 giorni contro i 30 precedenti, solo se in entrambi ci sono almeno due misurazioni.
    private static func trendLine(_ list: [KBBloodPressureEntry], now: Date) -> String? {
        let cur = within(list, days: 30, endingAt: now)
        let prevEnd = now.addingTimeInterval(-30 * 24 * 3600)
        let prev = within(list, days: 30, endingAt: prevEnd)
        guard cur.count >= 2, prev.count >= 2, let a = average(cur), let b = average(prev) else { return nil }
        func delta(_ v: Int) -> String { v == 0 ? "invariata" : (v > 0 ? "+\(v)" : "\(v)") }
        return "Andamento (ultimi 30 giorni rispetto ai 30 precedenti): sistolica \(delta(a.sys - b.sys)) mmHg, diastolica \(delta(a.dia - b.dia)) mmHg"
    }

    private static func label(_ c: BPCategory) -> String {
        switch c {
        case .low:      return "bassa"
        case .normal:   return "nella norma"
        case .elevated: return "elevata"
        case .high:     return "alta"
        }
    }

    // MARK: Date

    private static func date(_ d: Date) -> String {
        d.formatted(.dateTime.day().month(.abbreviated).year().locale(kbDeviceLocale()))
    }

    private static func dateTime(_ d: Date) -> String {
        d.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(kbDeviceLocale()))
    }
}
