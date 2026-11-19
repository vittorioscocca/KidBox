//
//  BloodPressureStats.swift
//  KidBox
//
//  Logica pura della scheda Pressione: periodi, intervalli, raggruppamento nei
//  «bucket» del grafico e statistiche. Nessuna dipendenza da SwiftUI.
//

import Foundation

enum BPPeriod: String, CaseIterable, Identifiable {
    case week, month, year
    var id: String { rawValue }
}

/// Un punto del grafico: tutte le misurazioni di un giorno (settimana, mese)
/// o di un mese (anno).
struct BPBucket: Identifiable {
    let id: Int
    let label: String
    /// Etichetta mostrata sull'asse (nil = bucket senza etichetta, es. i giorni non multipli di 5).
    let axisLabel: String?
    let entries: [KBBloodPressureEntry]
    /// L'intervallo che il bucket copre (un giorno, o un mese nella vista Anno).
    let interval: DateInterval
    /// Titolo breve per il tooltip: «Giugno» (anno) o «12 giu» (settimana, mese).
    let tooltipTitle: String
    /// Titolo della lista: «Giugno 2024» o «12 giugno 2024».
    let listTitle: String

    var isEmpty: Bool { entries.isEmpty }
    var sysMax: Int { entries.map(\.avgSystolic).max() ?? 0 }
    var sysMin: Int { entries.map(\.avgSystolic).min() ?? 0 }
    var diaMax: Int { entries.map(\.avgDiastolic).max() ?? 0 }
    var diaMin: Int { entries.map(\.avgDiastolic).min() ?? 0 }

    var avgSystolic: Int {
        guard !entries.isEmpty else { return 0 }
        return Int((Double(entries.map(\.avgSystolic).reduce(0, +)) / Double(entries.count)).rounded())
    }
    var avgDiastolic: Int {
        guard !entries.isEmpty else { return 0 }
        return Int((Double(entries.map(\.avgDiastolic).reduce(0, +)) / Double(entries.count)).rounded())
    }
}

struct BPSummary {
    let avgSystolic: Int
    let avgDiastolic: Int
    let avgPulse: Int?
    let maxSystolic: KBBloodPressureEntry
    let maxDiastolic: KBBloodPressureEntry
    let minSystolic: KBBloodPressureEntry
}

/// I tempi della procedura. Sono scritti anche nei testi della sessione, del programma e dei
/// promemoria (chiavi del catalogo con il numero dentro): se cambiano qui, vanno cambiati anche lì.
enum BloodPressureProtocol {
    /// Riposo da seduti prima della prima lettura.
    static let restSeconds: TimeInterval = 5 * 60
    /// Pausa fra una lettura e la successiva.
    static let gapSeconds: TimeInterval = 1 * 60
}

enum BloodPressureStats {

    static func calendar() -> Calendar {
        var cal = Calendar.current
        cal.locale = kbDeviceLocale()
        return cal
    }

    /// Intervallo [inizio, fine) del periodo, spostato di `offset` unità (0 = corrente, -1 = precedente).
    static func interval(for period: BPPeriod, offset: Int, now: Date = Date()) -> DateInterval {
        let cal = calendar()
        let component: Calendar.Component
        switch period {
        case .week:  component = .weekOfYear
        case .month: component = .month
        case .year:  component = .year
        }
        let shifted = cal.date(byAdding: component, value: offset, to: now) ?? now
        return cal.dateInterval(of: component, for: shifted)
            ?? DateInterval(start: shifted, duration: 7 * 24 * 3600)
    }

    static func title(for period: BPPeriod, interval: DateInterval) -> String {
        let cal = calendar()
        let locale = kbDeviceLocale()
        let last = interval.end.addingTimeInterval(-1)
        switch period {
        case .year:
            return String(cal.component(.year, from: interval.start))
        case .month:
            return interval.start.formatted(.dateTime.month(.abbreviated).year().locale(locale)).capitalized
        case .week:
            let from = cal.component(.day, from: interval.start)
            let to = last.formatted(.dateTime.day().month(.abbreviated).year().locale(locale))
            // Settimana a cavallo di due mesi: «30 giu – 6 lug 2024».
            if cal.component(.month, from: interval.start) != cal.component(.month, from: last) {
                let fromFull = interval.start.formatted(.dateTime.day().month(.abbreviated).locale(locale))
                return "\(fromFull) – \(to)"
            }
            return "\(from)–\(to)"
        }
    }

    static func entries(
        _ all: [KBBloodPressureEntry],
        in interval: DateInterval
    ) -> [KBBloodPressureEntry] {
        all.filter { !$0.isDeleted && $0.measuredAt >= interval.start && $0.measuredAt < interval.end }
            .sorted { $0.measuredAt > $1.measuredAt }
    }

    static func buckets(
        for period: BPPeriod,
        interval: DateInterval,
        entries: [KBBloodPressureEntry]
    ) -> [BPBucket] {
        let cal = calendar()
        let locale = kbDeviceLocale()

        switch period {
        case .week:
            let symbols = cal.shortWeekdaySymbols
            return (0..<7).map { i in
                let day = cal.date(byAdding: .day, value: i, to: interval.start) ?? interval.start
                let weekday = cal.component(.weekday, from: day)
                let label = symbols[(weekday - 1) % symbols.count].capitalized
                let list = entries.filter { cal.isDate($0.measuredAt, inSameDayAs: day) }
                return BPBucket(id: i, label: label, axisLabel: label, entries: list,
                                interval: dayInterval(day, cal),
                                tooltipTitle: shortDay(day, locale), listTitle: longDay(day, locale))
            }
        case .month:
            let days = cal.range(of: .day, in: .month, for: interval.start)?.count ?? 30
            return (0..<days).map { i in
                let day = cal.date(byAdding: .day, value: i, to: interval.start) ?? interval.start
                let n = i + 1
                let list = entries.filter { cal.isDate($0.measuredAt, inSameDayAs: day) }
                return BPBucket(id: i, label: "\(n)", axisLabel: n % 5 == 0 ? "\(n)" : nil, entries: list,
                                interval: dayInterval(day, cal),
                                tooltipTitle: shortDay(day, locale), listTitle: longDay(day, locale))
            }
        case .year:
            return (0..<12).map { i in
                let month = cal.date(byAdding: .month, value: i, to: interval.start) ?? interval.start
                let name = month.formatted(.dateTime.month(.narrow).locale(locale)).uppercased()
                let list = entries.filter { cal.isDate($0.measuredAt, equalTo: month, toGranularity: .month) }
                let span = cal.dateInterval(of: .month, for: month)
                    ?? DateInterval(start: month, duration: 30 * 24 * 3600)
                return BPBucket(id: i, label: name, axisLabel: name, entries: list, interval: span,
                                tooltipTitle: month.formatted(.dateTime.month(.wide).locale(locale)).capitalized,
                                listTitle: month.formatted(.dateTime.month(.wide).year().locale(locale)).capitalized)
            }
        }
    }

    private static func dayInterval(_ day: Date, _ cal: Calendar) -> DateInterval {
        cal.dateInterval(of: .day, for: day) ?? DateInterval(start: day, duration: 24 * 3600)
    }

    private static func shortDay(_ day: Date, _ locale: Locale) -> String {
        day.formatted(.dateTime.day().month(.abbreviated).locale(locale))
    }

    private static func longDay(_ day: Date, _ locale: Locale) -> String {
        day.formatted(.dateTime.day().month(.wide).year().locale(locale))
    }

    static func summary(_ entries: [KBBloodPressureEntry]) -> BPSummary? {
        guard let maxS = entries.max(by: { $0.avgSystolic < $1.avgSystolic }),
              let maxD = entries.max(by: { $0.avgDiastolic < $1.avgDiastolic }),
              let minS = entries.min(by: { $0.avgSystolic < $1.avgSystolic }) else { return nil }
        let n = Double(entries.count)
        let sys = Int((Double(entries.map(\.avgSystolic).reduce(0, +)) / n).rounded())
        let dia = Int((Double(entries.map(\.avgDiastolic).reduce(0, +)) / n).rounded())
        let pulses = entries.compactMap(\.avgPulse)
        let pulse: Int? = pulses.isEmpty
            ? nil
            : Int((Double(pulses.reduce(0, +)) / Double(pulses.count)).rounded())
        return BPSummary(avgSystolic: sys, avgDiastolic: dia, avgPulse: pulse,
                         maxSystolic: maxS, maxDiastolic: maxD, minSystolic: minS)
    }

    // MARK: Programma

    /// Sessioni completate oggi per questo programma.
    static func sessionsToday(plan: KBBloodPressurePlan, entries: [KBBloodPressureEntry]) -> Int {
        let cal = Calendar.current
        return entries.filter {
            !$0.isDeleted && $0.planId == plan.id && cal.isDateInToday($0.measuredAt)
        }.count
    }

    /// Il prossimo orario di promemoria oggi non ancora passato, se esiste.
    static func nextReminderToday(plan: KBBloodPressurePlan, now: Date = Date()) -> Date? {
        let cal = Calendar.current
        return plan.reminderMinutes.sorted().compactMap { m in
            cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: now)
        }.first { $0 > now }
    }

    /// Le prossime occorrenze del programma, in ordine, al massimo `limit`.
    static func upcomingFireDates(
        for plan: KBBloodPressurePlan,
        now: Date = Date(),
        limit: Int = 12
    ) -> [Date] {
        let times = Array(Set(plan.reminderMinutes)).sorted()
        guard plan.reminderOn, plan.isRunning(at: now), !times.isEmpty else { return [] }
        let cal = Calendar.current
        let firstDay = max(cal.startOfDay(for: now), cal.startOfDay(for: plan.startDate))
        var out: [Date] = []
        var dayOffset = 0
        // Un programma lungo ha sempre occorrenze: ci si ferma al limite. Uno corto
        // finisce con la sua data di fine. Il tetto sui giorni evita giri infiniti.
        while out.count < limit, dayOffset < 400 {
            guard let day = cal.date(byAdding: .day, value: dayOffset, to: firstDay) else { break }
            if let end = plan.endDate, day >= end { break }
            for m in times {
                guard let fire = cal.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day),
                      fire > now else { continue }
                if let end = plan.endDate, fire >= end { continue }
                out.append(fire)
                if out.count == limit { break }
            }
            dayOffset += 1
        }
        return out
    }

    static func timeString(minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
