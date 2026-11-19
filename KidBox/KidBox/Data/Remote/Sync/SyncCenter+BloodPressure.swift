//
//  SyncCenter+BloodPressure.swift
//  KidBox
//
//  Sync di misurazioni e programmi della pressione sanguigna. Stesso schema dei
//  vaccini: listener realtime per (famiglia, soggetto), LWW sull'`updatedAt`,
//  anti-resurrect, outbox con upsert/delete.
//

import Foundation
import SwiftData
import FirebaseFirestore

extension SyncCenter {

    // MARK: - Realtime

    func startBloodPressureRealtime(familyId: String, childId: String, modelContext: ModelContext) {
        KBLog.sync.kbInfo("startBloodPressureRealtime familyId=\(familyId) childId=\(childId)")
        stopBloodPressureRealtime()

        bpEntryListener = bpRemote.listenEntries(
            familyId: familyId,
            childId: childId,
            onChange: { [weak self] changes in
                Task { @MainActor in
                    self?.applyBPEntriesInbound(changes: changes, modelContext: modelContext)
                }
            },
            onError: { [weak self] err in
                guard let self, Self.isPermissionDenied(err) else { return }
                Task { @MainActor in
                    self.handleFamilyAccessLost(familyId: familyId, source: "bloodPressureEntries", error: err)
                }
            }
        )

        bpPlanListener = bpRemote.listenPlans(
            familyId: familyId,
            childId: childId,
            onChange: { [weak self] changes in
                Task { @MainActor in
                    self?.applyBPPlansInbound(changes: changes, modelContext: modelContext)
                }
            },
            onError: { [weak self] err in
                guard let self, Self.isPermissionDenied(err) else { return }
                Task { @MainActor in
                    self.handleFamilyAccessLost(familyId: familyId, source: "bloodPressurePlans", error: err)
                }
            }
        )
    }

    func stopBloodPressureRealtime() {
        if bpEntryListener != nil || bpPlanListener != nil {
            KBLog.sync.kbInfo("stopBloodPressureRealtime")
        }
        bpEntryListener?.remove()
        bpEntryListener = nil
        bpPlanListener?.remove()
        bpPlanListener = nil
    }

    // MARK: - Inbound: misurazioni

    func applyBPEntriesInbound(changes: [BPEntryRemoteChange], modelContext: ModelContext) {
        do {
            for change in changes {
                switch change {
                case .upsert(let dto):
                    let eid = dto.id
                    let local = try modelContext.fetch(
                        FetchDescriptor<KBBloodPressureEntry>(predicate: #Predicate { $0.id == eid })
                    ).first
                    let remoteStamp = dto.updatedAt ?? Date.distantPast

                    if let local {
                        // Anti-resurrect
                        if local.isDeleted && (local.syncState == .pendingDelete || local.syncState == .pendingUpsert) {
                            continue
                        }
                        if remoteStamp >= local.updatedAt {
                            if dto.isDeleted {
                                modelContext.delete(local)
                            } else {
                                local.measuredAt   = dto.measuredAt
                                local.readingsJSON = dto.readingsJSON
                                local.avgSystolic  = dto.avgSystolic
                                local.avgDiastolic = dto.avgDiastolic
                                local.avgPulse     = dto.avgPulse
                                local.notes        = dto.notes
                                local.planId       = dto.planId
                                local.isDeleted    = false
                                local.updatedAt    = remoteStamp
                                local.updatedBy    = dto.updatedBy
                                local.syncState    = .synced
                                local.lastSyncError = nil
                            }
                        }
                    } else {
                        guard !dto.isDeleted else { continue }
                        let e = KBBloodPressureEntry(
                            id: dto.id,
                            familyId: dto.familyId,
                            childId: dto.childId,
                            measuredAt: dto.measuredAt,
                            readings: BPReadings.decode(dto.readingsJSON),
                            notes: dto.notes,
                            planId: dto.planId,
                            createdAt: dto.createdAt ?? Date(),
                            updatedAt: remoteStamp,
                            updatedBy: dto.updatedBy,
                            createdBy: dto.createdBy
                        )
                        // Le medie del server vincono: un client più recente potrebbe
                        // calcolarle diversamente da come le ricalcola questo.
                        e.readingsJSON = dto.readingsJSON
                        e.avgSystolic  = dto.avgSystolic
                        e.avgDiastolic = dto.avgDiastolic
                        e.avgPulse     = dto.avgPulse
                        e.syncState = .synced
                        modelContext.insert(e)
                    }

                case .remove(let id):
                    let eid = id
                    if let local = try modelContext.fetch(
                        FetchDescriptor<KBBloodPressureEntry>(predicate: #Predicate { $0.id == eid })
                    ).first {
                        modelContext.delete(local)
                    }
                }
            }
            try modelContext.save()
        } catch {
            KBLog.sync.kbError("applyBPEntriesInbound failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Inbound: programmi

    func applyBPPlansInbound(changes: [BPPlanRemoteChange], modelContext: ModelContext) {
        do {
            for change in changes {
                switch change {
                case .upsert(let dto):
                    let pid = dto.id
                    let local = try modelContext.fetch(
                        FetchDescriptor<KBBloodPressurePlan>(predicate: #Predicate { $0.id == pid })
                    ).first
                    let remoteStamp = dto.updatedAt ?? Date.distantPast

                    if let local {
                        if local.isDeleted && (local.syncState == .pendingDelete || local.syncState == .pendingUpsert) {
                            continue
                        }
                        if remoteStamp >= local.updatedAt {
                            if dto.isDeleted {
                                BloodPressureReminderService.cancel(planId: pid)
                                modelContext.delete(local)
                            } else {
                                local.durationRaw        = dto.durationRaw
                                local.startDate          = dto.startDate
                                local.endDate            = dto.endDate
                                local.readingsPerSession = dto.readingsPerSession
                                local.reminderMinutes    = dto.reminderMinutes
                                local.reminderOn         = dto.reminderOn
                                local.isActive           = dto.isActive
                                local.isDeleted          = false
                                local.updatedAt          = remoteStamp
                                local.updatedBy          = dto.updatedBy
                                local.syncState          = .synced
                                local.lastSyncError      = nil
                                // Un programma chiuso da un altro dispositivo non deve
                                // continuare a suonare su questo.
                                if !dto.isActive { BloodPressureReminderService.cancel(planId: pid) }
                            }
                        }
                    } else {
                        guard !dto.isDeleted else { continue }
                        let p = KBBloodPressurePlan(
                            id: dto.id,
                            familyId: dto.familyId,
                            childId: dto.childId,
                            duration: BPPlanDuration(rawValue: dto.durationRaw) ?? .week,
                            startDate: dto.startDate,
                            readingsPerSession: dto.readingsPerSession,
                            reminderMinutes: dto.reminderMinutes,
                            reminderOn: dto.reminderOn,
                            isActive: dto.isActive,
                            createdAt: dto.createdAt ?? Date(),
                            updatedAt: remoteStamp,
                            updatedBy: dto.updatedBy,
                            createdBy: dto.createdBy
                        )
                        p.endDate = dto.endDate
                        p.syncState = .synced
                        modelContext.insert(p)
                        // Nessun promemoria armato: sono del dispositivo che li ha creati.
                    }

                case .remove(let id):
                    let pid = id
                    BloodPressureReminderService.cancel(planId: id)
                    if let local = try modelContext.fetch(
                        FetchDescriptor<KBBloodPressurePlan>(predicate: #Predicate { $0.id == pid })
                    ).first {
                        modelContext.delete(local)
                    }
                }
            }
            try modelContext.save()
        } catch {
            KBLog.sync.kbError("applyBPPlansInbound failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Outbox

    func enqueueBPEntryUpsert(entryId: String, familyId: String, modelContext: ModelContext) {
        upsertOp(familyId: familyId, entityType: SyncEntityType.bloodPressureEntry.rawValue,
                 entityId: entryId, opType: "upsert", modelContext: modelContext)
    }

    func enqueueBPEntryDelete(entryId: String, familyId: String, modelContext: ModelContext) {
        upsertOp(familyId: familyId, entityType: SyncEntityType.bloodPressureEntry.rawValue,
                 entityId: entryId, opType: "delete", modelContext: modelContext)
    }

    func enqueueBPPlanUpsert(planId: String, familyId: String, modelContext: ModelContext) {
        upsertOp(familyId: familyId, entityType: SyncEntityType.bloodPressurePlan.rawValue,
                 entityId: planId, opType: "upsert", modelContext: modelContext)
    }

    func enqueueBPPlanDelete(planId: String, familyId: String, modelContext: ModelContext) {
        upsertOp(familyId: familyId, entityType: SyncEntityType.bloodPressurePlan.rawValue,
                 entityId: planId, opType: "delete", modelContext: modelContext)
    }

    // MARK: - Process outbox op

    func processBPEntry(op: KBSyncOp, modelContext: ModelContext) async throws {
        let eid = op.entityId
        let entry = try modelContext.fetch(
            FetchDescriptor<KBBloodPressureEntry>(predicate: #Predicate { $0.id == eid })
        ).first

        switch op.opType {
        case "upsert":
            guard let e = entry else { return }
            e.syncState = .pendingUpsert
            e.lastSyncError = nil
            try modelContext.save()

            try await bpRemote.upsertEntry(dto: RemoteBPEntryDTO(
                id: e.id, familyId: e.familyId, childId: e.childId,
                measuredAt: e.measuredAt, readingsJSON: e.readingsJSON,
                avgSystolic: e.avgSystolic, avgDiastolic: e.avgDiastolic, avgPulse: e.avgPulse,
                notes: e.notes, planId: e.planId, isDeleted: e.isDeleted,
                createdAt: e.createdAt, updatedAt: e.updatedAt,
                updatedBy: e.updatedBy, createdBy: e.createdBy
            ))
            e.syncState = .synced
            e.lastSyncError = nil
            try modelContext.save()

        case "delete":
            try await bpRemote.softDeleteEntry(familyId: op.familyId, entryId: eid)
            if let e = entry {
                modelContext.delete(e)
                try modelContext.save()
            }

        default:
            break
        }
    }

    func processBPPlan(op: KBSyncOp, modelContext: ModelContext) async throws {
        let pid = op.entityId
        let plan = try modelContext.fetch(
            FetchDescriptor<KBBloodPressurePlan>(predicate: #Predicate { $0.id == pid })
        ).first

        switch op.opType {
        case "upsert":
            guard let p = plan else { return }
            p.syncState = .pendingUpsert
            p.lastSyncError = nil
            try modelContext.save()

            try await bpRemote.upsertPlan(dto: RemoteBPPlanDTO(
                id: p.id, familyId: p.familyId, childId: p.childId,
                durationRaw: p.durationRaw, startDate: p.startDate, endDate: p.endDate,
                readingsPerSession: p.readingsPerSession, reminderMinutes: p.reminderMinutes,
                reminderOn: p.reminderOn, isActive: p.isActive, isDeleted: p.isDeleted,
                createdAt: p.createdAt, updatedAt: p.updatedAt,
                updatedBy: p.updatedBy, createdBy: p.createdBy
            ))
            p.syncState = .synced
            p.lastSyncError = nil
            try modelContext.save()

        case "delete":
            BloodPressureReminderService.cancel(planId: pid)
            try await bpRemote.softDeletePlan(familyId: op.familyId, planId: pid)
            if let p = plan {
                modelContext.delete(p)
                try modelContext.save()
            }

        default:
            break
        }
    }
}
