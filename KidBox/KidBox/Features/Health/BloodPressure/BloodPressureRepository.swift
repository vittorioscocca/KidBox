//
//  BloodPressureRepository.swift
//  KidBox
//
//  Scritture locali + outbox per misurazioni e programmi. Le view non toccano
//  SwiftData né il SyncCenter direttamente: passano da qui.
//

import Foundation
import SwiftData
import FirebaseAuth

@MainActor
enum BloodPressureRepository {

    private static var uid: String { Auth.auth().currentUser?.uid ?? "local" }

    // MARK: Misurazioni

    /// `id` si passa solo per le misurazioni importate da Apple Salute, che lo
    /// derivano dalla misura (`BloodPressureHealthImport.idPrefix`).
    @discardableResult
    static func createEntry(
        id: String = UUID().uuidString,
        familyId: String,
        childId: String,
        measuredAt: Date,
        readings: [BPReading],
        notes: String?,
        planId: String?,
        context: ModelContext
    ) -> KBBloodPressureEntry {
        let entry = KBBloodPressureEntry(
            id: id,
            familyId: familyId,
            childId: childId,
            measuredAt: measuredAt,
            readings: readings,
            notes: clean(notes),
            planId: planId,
            updatedBy: uid,
            createdBy: uid
        )
        entry.syncState = .pendingUpsert
        context.insert(entry)
        try? context.save()
        SyncCenter.shared.enqueueBPEntryUpsert(entryId: entry.id, familyId: familyId, modelContext: context)
        SyncCenter.shared.flushGlobal(modelContext: context)
        return entry
    }

    static func update(
        _ entry: KBBloodPressureEntry,
        measuredAt: Date,
        readings: [BPReading],
        notes: String?,
        context: ModelContext
    ) {
        entry.measuredAt = measuredAt
        entry.setReadings(readings)
        entry.notes = clean(notes)
        entry.updatedAt = Date()
        entry.updatedBy = uid
        entry.syncState = .pendingUpsert
        entry.lastSyncError = nil
        try? context.save()
        SyncCenter.shared.enqueueBPEntryUpsert(entryId: entry.id, familyId: entry.familyId, modelContext: context)
        SyncCenter.shared.flushGlobal(modelContext: context)
    }

    static func delete(_ entry: KBBloodPressureEntry, context: ModelContext) {
        entry.isDeleted = true
        entry.updatedAt = Date()
        entry.updatedBy = uid
        entry.syncState = .pendingUpsert
        try? context.save()
        SyncCenter.shared.enqueueBPEntryDelete(entryId: entry.id, familyId: entry.familyId, modelContext: context)
        SyncCenter.shared.flushGlobal(modelContext: context)
    }

    // MARK: Programmi

    /// Crea un programma e chiude quelli ancora attivi della stessa persona:
    /// ne vale uno solo alla volta.
    @discardableResult
    static func createPlan(
        familyId: String,
        childId: String,
        duration: BPPlanDuration,
        readingsPerSession: Int,
        reminderMinutes: [Int],
        reminderOn: Bool,
        subjectName: String,
        context: ModelContext
    ) -> KBBloodPressurePlan {
        let cid = childId
        let fid = familyId
        let olds = (try? context.fetch(FetchDescriptor<KBBloodPressurePlan>(predicate: #Predicate {
            $0.familyId == fid && $0.childId == cid && $0.isActive == true && $0.isDeleted == false
        }))) ?? []
        for old in olds { close(old, context: context, save: false) }

        let plan = KBBloodPressurePlan(
            familyId: familyId,
            childId: childId,
            duration: duration,
            startDate: Date(),
            readingsPerSession: readingsPerSession,
            reminderMinutes: reminderMinutes,
            reminderOn: reminderOn,
            updatedBy: uid,
            createdBy: uid
        )
        plan.syncState = .pendingUpsert
        context.insert(plan)
        try? context.save()

        SyncCenter.shared.enqueueBPPlanUpsert(planId: plan.id, familyId: familyId, modelContext: context)
        SyncCenter.shared.flushGlobal(modelContext: context)
        Task { await BloodPressureReminderService.schedule(plan: plan, subjectName: subjectName) }
        return plan
    }

    /// Modifica orari, letture per sessione e promemoria di un programma in corso.
    /// La durata non si cambia: se serve un'altra durata si crea un nuovo programma.
    static func updatePlan(
        _ plan: KBBloodPressurePlan,
        readingsPerSession: Int,
        reminderMinutes: [Int],
        reminderOn: Bool,
        subjectName: String,
        context: ModelContext
    ) {
        plan.readingsPerSession = readingsPerSession
        plan.reminderMinutes = reminderMinutes
        plan.reminderOn = reminderOn
        plan.updatedAt = Date()
        plan.updatedBy = uid
        plan.syncState = .pendingUpsert
        try? context.save()
        SyncCenter.shared.enqueueBPPlanUpsert(planId: plan.id, familyId: plan.familyId, modelContext: context)
        SyncCenter.shared.flushGlobal(modelContext: context)
        Task { await BloodPressureReminderService.schedule(plan: plan, subjectName: subjectName) }
    }

    /// Chiude il programma: resta nello storico come non attivo e i promemoria si spengono.
    static func endPlan(_ plan: KBBloodPressurePlan, context: ModelContext) {
        close(plan, context: context, save: true)
    }

    private static func close(_ plan: KBBloodPressurePlan, context: ModelContext, save: Bool) {
        plan.isActive = false
        plan.updatedAt = Date()
        plan.updatedBy = uid
        plan.syncState = .pendingUpsert
        BloodPressureReminderService.cancel(planId: plan.id)
        SyncCenter.shared.enqueueBPPlanUpsert(planId: plan.id, familyId: plan.familyId, modelContext: context)
        if save {
            try? context.save()
            SyncCenter.shared.flushGlobal(modelContext: context)
        }
    }

    // MARK: Util

    private static func clean(_ text: String?) -> String? {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
