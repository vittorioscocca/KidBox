//
//  BloodPressureReport.swift
//  KidBox
//
//  I dati del rapporto sulla pressione: periodo, medie, fasce e l'elenco di
//  tutte le misurazioni. Funzione pura, senza SwiftData né disegno: il PDF
//  (BloodPressureReportPDF) riceve questi valori e basta.
//

import Foundation

struct BPReportData {

    struct Row {
        let date: Date
        let systolic: Int
        let diastolic: Int
        let pulse: Int?
        /// Le singole letture della misurazione, nell'ordine in cui sono state prese.
        let readings: [BPReading]
        let notes: String?

        var category: BPCategory { .of(systolic: systolic, diastolic: diastolic) }
    }

    struct Average {
        let systolic: Int
        let diastolic: Int
    }

    struct CategoryShare {
        let category: BPCategory
        let count: Int
        /// Percentuale intera; le quattro fasce sommano sempre 100.
        let percent: Int
        let average: Average?
    }

    let subjectName: String
    let age: Int?
    /// Primo e ultimo giorno del periodo, entrambi compresi.
    let from: Date
    let to: Date
    /// Le fasce sono quelle degli adulti: sui figli il rapporto non giudica.
    let showsCategories: Bool
    /// Dalla più recente, come nell'app.
    let rows: [Row]

    var average: Average? { Self.average(rows) }

    /// Dalla fascia più alta alla più bassa.
    var shares: [CategoryShare] {
        let order: [BPCategory] = [.high, .elevated, .normal, .low]
        let groups = order.map { category in rows.filter { $0.category == category } }
        let percents = Self.percentages(groups.map(\.count))
        return order.indices.map { i in
            CategoryShare(category: order[i], count: groups[i].count,
                          percent: percents[i], average: Self.average(groups[i]))
        }
    }

    var pulses: [Int] { rows.compactMap(\.pulse) }

    var averagePulse: Int? {
        let list = pulses
        guard !list.isEmpty else { return nil }
        return Int((Double(list.reduce(0, +)) / Double(list.count)).rounded())
    }

    var highestSystolic: Row? { rows.max { $0.systolic < $1.systolic } }
    var highestDiastolic: Row? { rows.max { $0.diastolic < $1.diastolic } }
    var lowestSystolic: Row? { rows.min { $0.systolic < $1.systolic } }

    static func average(_ rows: [Row]) -> Average? {
        guard !rows.isEmpty else { return nil }
        let n = Double(rows.count)
        return Average(
            systolic: Int((Double(rows.map(\.systolic).reduce(0, +)) / n).rounded()),
            diastolic: Int((Double(rows.map(\.diastolic).reduce(0, +)) / n).rounded())
        )
    }

    /// Resti più grandi: arrotondando ogni fascia per conto suo il totale
    /// può fare 99 o 101, e su un documento per il medico si nota.
    static func percentages(_ counts: [Int]) -> [Int] {
        let total = counts.reduce(0, +)
        guard total > 0 else { return counts.map { _ in 0 } }
        var out = counts.map { $0 * 100 / total }
        let missing = 100 - out.reduce(0, +)
        let byRemainder = counts.indices.sorted {
            let a = counts[$0] * 100 % total
            let b = counts[$1] * 100 % total
            return a == b ? $0 < $1 : a > b
        }
        for i in byRemainder.prefix(missing) { out[i] += 1 }
        return out
    }
}

/// Il periodo che l'utente sceglie prima di esportare.
enum BPReportRange: String, CaseIterable, Identifiable {
    case month, threeMonths, sixMonths, year, all, custom
    var id: String { rawValue }

    /// Intervallo [inizio, fine) a giorni interi. `nil` = tutte le misurazioni.
    func interval(
        now: Date = Date(),
        customFrom: Date,
        customTo: Date,
        calendar: Calendar = .current
    ) -> DateInterval? {
        let today = calendar.startOfDay(for: now)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? now
        func back(_ component: Calendar.Component, _ value: Int) -> DateInterval {
            let start = calendar.date(byAdding: component, value: -value, to: today) ?? today
            return DateInterval(start: start, end: tomorrow)
        }
        switch self {
        case .month:       return back(.month, 1)
        case .threeMonths: return back(.month, 3)
        case .sixMonths:   return back(.month, 6)
        case .year:        return back(.year, 1)
        case .all:         return nil
        case .custom:
            let start = calendar.startOfDay(for: min(customFrom, customTo))
            let last = calendar.startOfDay(for: max(customFrom, customTo))
            let end = calendar.date(byAdding: .day, value: 1, to: last) ?? last
            return DateInterval(start: start, end: end)
        }
    }
}
