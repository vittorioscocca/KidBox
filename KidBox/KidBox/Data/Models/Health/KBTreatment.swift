//
//  KBTreatment.swift
//  KidBox
//
//  Created by vscocca on 04/03/26.
//

import Foundation
import SwiftData

@Model
final class KBTreatment {
    
    @Attribute(.unique) var id: String
    var familyId: String
    var childId: String
    /// Se non vuoto, cura legata a un animale (`KBPet.id`); `childId` resta vuoto per queste righe.
    var petId: String = ""

    var drugName: String
    var activeIngredient: String?
    
    var dosageValue: Double
    var dosageUnit: String
    
    var isLongTerm: Bool
    var durationDays: Int
    var startDate: Date
    var endDate: Date?
    
    var dailyFrequency: Int
    /// Se `> 0`, una sola dose ogni N giorni (calendario da `startDate`), solo al primo orario in `scheduleTimes`. Se `0`, frequenza classica `dailyFrequency` volte al giorno.
    var intervalBetweenDosesDays: Int = 0
    var scheduleTimesData: String   // stored: "08:00,14:00,20:00"
    
    var isActive: Bool
    var notes: String?
    var reminderEnabled: Bool
    var isDeleted: Bool
    
    var createdAt: Date
    var updatedAt: Date
    var updatedBy: String?
    var createdBy: String?
    var syncStatus: Int             // stored: KBSyncState.rawValue
    var lastSyncError: String?
    var syncStateRaw: Int
    
    /// Visita che ha prescritto la cura (collegamento da modulo visita).
    var prescribingVisitId: String?
    
    var syncState: KBSyncState {
        get { KBSyncState(rawValue: syncStateRaw) ?? .synced }
        set { syncStateRaw = newValue.rawValue }
    }
    
    // MARK: - Init
    
    init(
        id: String = UUID().uuidString,
        familyId: String,
        childId: String,
        petId: String = "",
        drugName: String,
        activeIngredient: String? = nil,
        dosageValue: Double = 0,
        dosageUnit: String = "ml",
        isLongTerm: Bool = false,
        durationDays: Int = 5,
        startDate: Date = Date(),
        endDate: Date? = nil,
        dailyFrequency: Int = 1,
        intervalBetweenDosesDays: Int = 0,
        scheduleTimes: [String] = ["08:00"],
        isActive: Bool = true,
        notes: String? = nil,
        reminderEnabled: Bool = false,
        isDeleted: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        updatedBy: String? = nil,
        createdBy: String? = nil,
        prescribingVisitId: String? = nil
    ) {
        self.id               = id
        self.familyId         = familyId
        self.childId          = childId
        self.petId            = petId
        self.drugName         = drugName
        self.activeIngredient = activeIngredient
        self.dosageValue      = dosageValue
        self.dosageUnit       = dosageUnit
        self.isLongTerm       = isLongTerm
        self.durationDays     = durationDays
        self.startDate        = startDate
        self.endDate          = endDate
        self.dailyFrequency   = dailyFrequency
        self.intervalBetweenDosesDays = max(0, intervalBetweenDosesDays)
        self.scheduleTimesData = scheduleTimes.joined(separator: ",")
        self.isActive         = isActive
        self.notes            = notes
        self.reminderEnabled  = reminderEnabled
        self.isDeleted        = isDeleted
        self.createdAt        = createdAt
        self.updatedAt        = updatedAt
        self.updatedBy        = updatedBy
        self.createdBy        = createdBy
        self.syncStatus       = KBSyncState.synced.rawValue
        self.syncStateRaw = KBSyncState.pendingUpsert.rawValue
        self.lastSyncError = nil
        self.prescribingVisitId = prescribingVisitId
    }
}

// MARK: - Computed wrappers (in extension: il macro @Model non le tocca)

extension KBTreatment {
    
    var scheduleTimes: [String] {
        get { scheduleTimesData.split(separator: ",").map(String.init).filter { !$0.isEmpty } }
        set { scheduleTimesData = newValue.joined(separator: ",") }
    }
    
    var totalDoses: Int {
        if isLongTerm { return -1 }
        if intervalBetweenDosesDays > 0 {
            let n = intervalBetweenDosesDays
            return max(1, (durationDays + n - 1) / n)
        }
        return dailyFrequency * durationDays
    }

    /// Frequenza non giornaliera (es. ogni 15 giorni).
    var usesIntervalSchedule: Bool { intervalBetweenDosesDays > 0 }

    /// `offset` = giorni da `startDate` (0 = primo giorno).
    func isScheduledDoseDay(calendarDayOffsetFromStart offset: Int) -> Bool {
        guard usesIntervalSchedule else { return true }
        let n = intervalBetweenDosesDays
        guard n > 0 else { return true }
        return offset >= 0 && offset % n == 0
    }

    /// Testo riassuntivo per UI (lista cure, dettaglio, ecc.).
    var frequencyDisplayLabel: String {
        if intervalBetweenDosesDays > 0 {
            return "Ogni \(intervalBetweenDosesDays) giorni"
        }
        return "\(dailyFrequency) volt\(dailyFrequency == 1 ? "a" : "e") al giorno"
    }
    
    var currentDay: Int? {
        guard isActive, !isLongTerm else { return nil }
        let days = Calendar.current.dateComponents([.day], from: startDate, to: Date()).day ?? 0
        let day  = days + 1
        return (1...durationDays).contains(day) ? day : nil
    }

    /// Durata di una cura a termine: «2 mesi» oppure «10 giorni».
    var durationDisplayLabel: String {
        KBTreatmentDuration.label(days: durationDays, from: startDate)
    }
}

// MARK: - Durata in mesi

/// La durata di una cura espressa in mesi di calendario.
///
/// I mesi non sono un campo salvato: si scrive sempre `durationDays`, che leggono
/// notifiche, calendario delle dosi, widget, web e build vecchie. «2 mesi»
/// diventa i giorni che coprono due mesi di calendario da `startDate`, e da lì
/// si riconosce. Allineato ad Android `TreatmentDuration`.
enum KBTreatmentDuration {
    static let maxMonths = 24

    /// Gregoriano sempre: con un calendario del telefono diverso (islamico,
    /// ebraico) i mesi darebbero giorni diversi sullo stesso dato.
    private static var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal
    }

    /// Mezzogiorno, così il cambio dell'ora non sposta il conto dei giorni.
    private static func noon(_ date: Date) -> Date {
        calendar.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
    }

    /// Giorni coperti da `months` mesi di calendario a partire da `start`.
    static func days(months: Int, from start: Date) -> Int {
        let first = noon(start)
        guard let end = calendar.date(byAdding: .month, value: months, to: first),
              let days = calendar.dateComponents([.day], from: first, to: end).day
        else { return months * 30 }
        return days
    }

    /// I mesi, se `days` copre esattamente dei mesi di calendario interi da `start`.
    static func wholeMonths(days: Int, from start: Date) -> Int? {
        let months = Int((Double(days) / 30.436875).rounded())
        guard months >= 1, self.days(months: months, from: start) == days else { return nil }
        return months
    }

    /// Nuova durata in giorni dopo aver aggiunto `months` mesi in coda alla cura.
    static func days(extending days: Int, byMonths months: Int, from start: Date) -> Int {
        // Una cura già in mesi si ricalcola dall'inizio, così resta in mesi:
        // 31 gen + 1 mese + 1 mese si ferma al 28 marzo, 31 gen + 2 mesi no.
        if let current = wholeMonths(days: days, from: start) {
            return self.days(months: current + months, from: start)
        }
        let first = noon(start)
        guard let currentEnd = calendar.date(byAdding: .day, value: days, to: first),
              let newEnd = calendar.date(byAdding: .month, value: months, to: currentEnd),
              let total = calendar.dateComponents([.day], from: first, to: newEnd).day
        else { return days + months * 30 }
        return total
    }

    static func label(days: Int, from start: Date) -> String {
        if let months = wholeMonths(days: days, from: start) { return monthsLabel(months) }
        return daysLabel(days)
    }

    static func monthsLabel(_ months: Int) -> String {
        months == 1 ? String(localized: "1 mese") : String(localized: "\(months) mesi")
    }

    static func daysLabel(_ days: Int) -> String {
        days == 1 ? String(localized: "1 giorno") : String(localized: "\(days) giorni")
    }
}
