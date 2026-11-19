//
//  KBBloodPressure.swift
//  KidBox
//
//  Pressione sanguigna: una «misurazione» (KBBloodPressureEntry) è una o più
//  letture ravvicinate con la loro media; il «programma» (KBBloodPressurePlan)
//  dice quante letture fare per sessione, per quanto tempo e a che ore ricordarlo.
//
//  Firestore: families/{fid}/bloodPressureEntries/{id} e
//             families/{fid}/bloodPressurePlans/{id}
//  `childId` è il soggetto (figlio o adulto), come in tutta Salute.
//

import Foundation
import SwiftData

// MARK: - Lettura singola

/// Una lettura dello sfigmomanometro. Dentro una misurazione sono salvate
/// come JSON (`readingsJSON`): non servono query per lettura, solo la media.
struct BPReading: Codable, Equatable, Identifiable {
    var id = UUID()
    var systolic: Int
    var diastolic: Int
    var pulse: Int?

    enum CodingKeys: String, CodingKey { case s, d, p }

    init(systolic: Int, diastolic: Int, pulse: Int? = nil) {
        self.systolic = systolic
        self.diastolic = diastolic
        self.pulse = pulse
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        systolic  = try c.decode(Int.self, forKey: .s)
        diastolic = try c.decode(Int.self, forKey: .d)
        pulse     = try c.decodeIfPresent(Int.self, forKey: .p)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(systolic, forKey: .s)
        try c.encode(diastolic, forKey: .d)
        try c.encodeIfPresent(pulse, forKey: .p)
    }
}

enum BPReadings {

    static func encode(_ readings: [BPReading]) -> String {
        guard let data = try? JSONEncoder().encode(readings),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    static func decode(_ json: String) -> [BPReading] {
        guard let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([BPReading].self, from: data) else { return [] }
        return list
    }

    /// Media aritmetica arrotondata. `nil` se non ci sono letture.
    static func average(_ readings: [BPReading]) -> (systolic: Int, diastolic: Int, pulse: Int?)? {
        guard !readings.isEmpty else { return nil }
        let n = Double(readings.count)
        let sys = Double(readings.map(\.systolic).reduce(0, +)) / n
        let dia = Double(readings.map(\.diastolic).reduce(0, +)) / n
        let pulses = readings.compactMap(\.pulse)
        let pulse: Int? = pulses.isEmpty
            ? nil
            : Int((Double(pulses.reduce(0, +)) / Double(pulses.count)).rounded())
        return (Int(sys.rounded()), Int(dia.rounded()), pulse)
    }
}

// MARK: - Categoria

/// Fasce indicative (ESH/ESC per adulti). Non è una diagnosi: serve solo a
/// colorare il grafico. Per i figli le soglie sono diverse e non si colora.
enum BPCategory {
    case low        // < 90 o < 60
    case normal     // < 130 e < 85
    case elevated   // fino a 159 / 99
    case high       // >= 160 o >= 100

    static func of(systolic: Int, diastolic: Int) -> BPCategory {
        if systolic >= 160 || diastolic >= 100 { return .high }
        if systolic >= 130 || diastolic >= 85  { return .elevated }
        if systolic < 90 || diastolic < 60     { return .low }
        return .normal
    }
}

// MARK: - Durata del programma

enum BPPlanDuration: String, CaseIterable, Codable {
    case week, month, year, twoYears, forever

    /// Data di fine a partire dall'inizio; `nil` = per sempre.
    func endDate(from start: Date, calendar: Calendar = .current) -> Date? {
        let day = calendar.startOfDay(for: start)
        switch self {
        case .week:     return calendar.date(byAdding: .day, value: 7, to: day)
        case .month:    return calendar.date(byAdding: .month, value: 1, to: day)
        case .year:     return calendar.date(byAdding: .year, value: 1, to: day)
        case .twoYears: return calendar.date(byAdding: .year, value: 2, to: day)
        case .forever:  return nil
        }
    }
}

// MARK: - Modello: misurazione

@Model
final class KBBloodPressureEntry {

    @Attribute(.unique) var id: String
    var familyId: String
    var childId: String

    var measuredAt: Date
    /// `[BPReading]` come JSON (`[{"s":120,"d":80,"p":60}]`).
    var readingsJSON: String
    /// Medie già calcolate: grafico e statistiche non decodificano il JSON.
    var avgSystolic: Int
    var avgDiastolic: Int
    var avgPulse: Int?
    var notes: String?
    /// Programma da cui nasce la sessione guidata, se c'è.
    var planId: String?

    var isDeleted: Bool

    var createdAt: Date
    var updatedAt: Date
    var updatedBy: String?
    var createdBy: String?
    var syncStateRaw: Int
    var lastSyncError: String?

    var syncState: KBSyncState {
        get { KBSyncState(rawValue: syncStateRaw) ?? .synced }
        set { syncStateRaw = newValue.rawValue }
    }

    var readings: [BPReading] { BPReadings.decode(readingsJSON) }

    var category: BPCategory { .of(systolic: avgSystolic, diastolic: avgDiastolic) }

    init(
        id: String = UUID().uuidString,
        familyId: String,
        childId: String,
        measuredAt: Date = Date(),
        readings: [BPReading],
        notes: String? = nil,
        planId: String? = nil,
        isDeleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        updatedBy: String? = nil,
        createdBy: String? = nil
    ) {
        let avg = BPReadings.average(readings)
        self.id = id
        self.familyId = familyId
        self.childId = childId
        self.measuredAt = measuredAt
        self.readingsJSON = BPReadings.encode(readings)
        self.avgSystolic = avg?.systolic ?? 0
        self.avgDiastolic = avg?.diastolic ?? 0
        self.avgPulse = avg?.pulse
        self.notes = notes
        self.planId = planId
        self.isDeleted = isDeleted
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
        self.createdBy = createdBy
        self.syncStateRaw = KBSyncState.synced.rawValue
    }

    /// Riscrive le letture e ricalcola le medie.
    func setReadings(_ readings: [BPReading]) {
        let avg = BPReadings.average(readings)
        readingsJSON = BPReadings.encode(readings)
        avgSystolic = avg?.systolic ?? 0
        avgDiastolic = avg?.diastolic ?? 0
        avgPulse = avg?.pulse
    }
}

// MARK: - Modello: programma

@Model
final class KBBloodPressurePlan {

    @Attribute(.unique) var id: String
    var familyId: String
    var childId: String

    var durationRaw: String            // BPPlanDuration.rawValue
    var startDate: Date
    /// `nil` = per sempre.
    var endDate: Date?
    /// Letture per sessione (2 o 3), su cui si calcola la media.
    var readingsPerSession: Int
    /// Orari dei promemoria, in minuti dalla mezzanotte (08:00 = 480).
    var reminderMinutes: [Int]
    var reminderOn: Bool
    var isActive: Bool

    var isDeleted: Bool

    var createdAt: Date
    var updatedAt: Date
    var updatedBy: String?
    var createdBy: String?
    var syncStateRaw: Int
    var lastSyncError: String?

    var syncState: KBSyncState {
        get { KBSyncState(rawValue: syncStateRaw) ?? .synced }
        set { syncStateRaw = newValue.rawValue }
    }

    var duration: BPPlanDuration {
        get { BPPlanDuration(rawValue: durationRaw) ?? .week }
        set { durationRaw = newValue.rawValue }
    }

    /// Attivo e non scaduto.
    func isRunning(at date: Date = Date()) -> Bool {
        guard isActive, !isDeleted else { return false }
        if let endDate, endDate <= date { return false }
        return startDate <= date.addingTimeInterval(24 * 3600)
    }

    init(
        id: String = UUID().uuidString,
        familyId: String,
        childId: String,
        duration: BPPlanDuration = .week,
        startDate: Date = Date(),
        readingsPerSession: Int = 3,
        reminderMinutes: [Int] = [8 * 60, 20 * 60],
        reminderOn: Bool = true,
        isActive: Bool = true,
        isDeleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        updatedBy: String? = nil,
        createdBy: String? = nil
    ) {
        self.id = id
        self.familyId = familyId
        self.childId = childId
        self.durationRaw = duration.rawValue
        self.startDate = Calendar.current.startOfDay(for: startDate)
        self.endDate = duration.endDate(from: startDate)
        self.readingsPerSession = readingsPerSession
        self.reminderMinutes = reminderMinutes
        self.reminderOn = reminderOn
        self.isActive = isActive
        self.isDeleted = isDeleted
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.updatedBy = updatedBy
        self.createdBy = createdBy
        self.syncStateRaw = KBSyncState.synced.rawValue
    }
}
