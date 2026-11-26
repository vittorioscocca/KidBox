//
//  VehicleDeadlineRecurrence.swift
//  KidBox
//

import Foundation

/// Ripetizione di una scadenza veicolo: «ogni N giorni, settimane, mesi, anni».
///
/// La data salvata è quella di partenza e non si riscrive: la prossima si
/// calcola sempre da lì (`partenza + k × N`), così «31 gennaio, ogni mese»
/// torna al 31 dopo febbraio. Solo Foundation. Gemello Android:
/// `VehicleDeadlineRecurrence.kt`.
struct VehicleDeadlineRecurrence: Equatable {
    enum Unit: String, CaseIterable, Identifiable {
        case day, week, month, year
        var id: String { rawValue }
    }

    var unit: Unit
    var every: Int

    init(unit: Unit, every: Int = 1) {
        self.unit = unit
        self.every = max(1, every)
    }

    /// Nil se i valori mancano o non si riconoscono: la scadenza non si ripete.
    init?(unit: String?, every: Int?) {
        guard let unit, let parsed = Unit(rawValue: unit), let every, every >= 1 else { return nil }
        self.init(unit: parsed, every: every)
    }

    /// Formato `"month:2"`; stringa vuota o assente = non si ripete.
    init?(encoded: String?) {
        let parts = (encoded ?? "").split(separator: ":")
        guard parts.count == 2 else { return nil }
        self.init(unit: String(parts[0]), every: Int(parts[1]))
    }

    var encoded: String { "\(unit.rawValue):\(every)" }

    private var component: Calendar.Component {
        switch unit {
        case .day, .week: return .day
        case .month: return .month
        case .year: return .year
        }
    }

    /// Quante unità di `component` fra un'occorrenza e la successiva.
    private var step: Int { unit == .week ? every * 7 : every }

    /// Le prime `count` occorrenze dal giorno di `from` in poi (oggi compreso).
    func occurrences(anchor: Date, from: Date, count: Int, calendar: Calendar = .current) -> [Date] {
        let floor = calendar.startOfDay(for: from)
        let elapsed = calendar.dateComponents([component], from: anchor, to: floor)
            .value(for: component) ?? 0
        var index = max(0, elapsed / step - 1)
        var result: [Date] = []
        while result.count < count {
            guard let date = calendar.date(byAdding: component, value: index * step, to: anchor) else { break }
            if calendar.startOfDay(for: date) >= floor { result.append(date) }
            index += 1
        }
        return result
    }

    /// La data da mostrare: senza ripetizione è quella salvata.
    static func upcoming(_ anchor: Date, _ rule: VehicleDeadlineRecurrence?,
                         now: Date = Date(), calendar: Calendar = .current) -> Date {
        rule?.occurrences(anchor: anchor, from: now, count: 1, calendar: calendar).first ?? anchor
    }

    /// I preavvisi che hanno senso: «una settimana prima» di una scadenza
    /// giornaliera o settimanale coincide con un'occorrenza precedente.
    static func usableOffsets(_ offsets: [Int], _ rule: VehicleDeadlineRecurrence?) -> [Int] {
        guard let rule, rule.unit == .day || rule.unit == .week else { return offsets }
        let usable = offsets.filter { $0 < rule.step }
        return usable.isEmpty && !offsets.isEmpty ? [0] : usable
    }

    // MARK: - Testi

    var localizedSummary: String {
        if every == 1 {
            switch unit {
            case .day: return String(localized: "Ogni giorno")
            case .week: return String(localized: "Ogni settimana")
            case .month: return String(localized: "Ogni mese")
            case .year: return String(localized: "Ogni anno")
            }
        }
        switch unit {
        case .day: return String(localized: "Ogni \(every) giorni")
        case .week: return String(localized: "Ogni \(every) settimane")
        case .month: return String(localized: "Ogni \(every) mesi")
        case .year: return String(localized: "Ogni \(every) anni")
        }
    }

    /// Per il quaderno dell'assistente, che è in italiano.
    var italianSummary: String {
        let names: (one: String, many: String)
        switch unit {
        case .day: names = ("giorno", "giorni")
        case .week: names = ("settimana", "settimane")
        case .month: names = ("mese", "mesi")
        case .year: names = ("anno", "anni")
        }
        return every == 1 ? "ogni \(names.one)" : "ogni \(every) \(names.many)"
    }
}
