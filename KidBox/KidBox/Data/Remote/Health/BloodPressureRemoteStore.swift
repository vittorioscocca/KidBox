//
//  BloodPressureRemoteStore.swift
//  KidBox
//
//  families/{familyId}/bloodPressureEntries/{id}
//  families/{familyId}/bloodPressurePlans/{id}
//
//  Le regole Firestore sono quelle generiche delle sottocollezioni di famiglia
//  (`match /{coll}/{docId}/{subpath=**}`): nessuna modifica alle rules.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

// MARK: - DTO

struct RemoteBPEntryDTO {
    let id: String
    let familyId: String
    let childId: String
    let measuredAt: Date
    let readingsJSON: String
    let avgSystolic: Int
    let avgDiastolic: Int
    let avgPulse: Int?
    let notes: String?
    let planId: String?
    let isDeleted: Bool
    let createdAt: Date?
    let updatedAt: Date?
    let updatedBy: String?
    let createdBy: String?
}

struct RemoteBPPlanDTO {
    let id: String
    let familyId: String
    let childId: String
    let durationRaw: String
    let startDate: Date
    let endDate: Date?
    let readingsPerSession: Int
    let reminderMinutes: [Int]
    let reminderOn: Bool
    let isActive: Bool
    let isDeleted: Bool
    let createdAt: Date?
    let updatedAt: Date?
    let updatedBy: String?
    let createdBy: String?
}

enum BPEntryRemoteChange {
    case upsert(RemoteBPEntryDTO)
    case remove(String)
}

enum BPPlanRemoteChange {
    case upsert(RemoteBPPlanDTO)
    case remove(String)
}

// MARK: - Store

final class BloodPressureRemoteStore {

    private var db: Firestore { Firestore.firestore() }

    private func entries(_ familyId: String) -> CollectionReference {
        db.collection("families").document(familyId).collection("bloodPressureEntries")
    }

    private func plans(_ familyId: String) -> CollectionReference {
        db.collection("families").document(familyId).collection("bloodPressurePlans")
    }

    private func requireUid() throws -> String {
        guard let uid = Auth.auth().currentUser?.uid else {
            throw NSError(domain: "KidBox", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Not authenticated"])
        }
        return uid
    }

    // MARK: Outbound — misurazioni

    func upsertEntry(dto: RemoteBPEntryDTO) async throws {
        let uid = try requireUid()
        let ref = entries(dto.familyId).document(dto.id)

        var data: [String: Any] = [
            "familyId":     dto.familyId,
            "childId":      dto.childId,
            "measuredAt":   Timestamp(date: dto.measuredAt),
            "readingsJSON": dto.readingsJSON,
            "avgSystolic":  dto.avgSystolic,
            "avgDiastolic": dto.avgDiastolic,
            "isDeleted":    dto.isDeleted,
            "updatedBy":    uid,
            "updatedAt":    FieldValue.serverTimestamp(),
            "createdAt":    FieldValue.serverTimestamp()
        ]
        data["avgPulse"]  = dto.avgPulse  ?? FieldValue.delete()
        data["notes"]     = dto.notes     ?? FieldValue.delete()
        data["planId"]    = dto.planId    ?? FieldValue.delete()
        data["createdBy"] = dto.createdBy ?? FieldValue.delete()

        try await ref.setData(data, merge: true)
        KBLog.sync.kbInfo("BP entry upsert OK id=\(dto.id)")
    }

    func softDeleteEntry(familyId: String, entryId: String) async throws {
        let uid = try requireUid()
        try await entries(familyId).document(entryId).setData([
            "isDeleted": true,
            "updatedBy": uid,
            "updatedAt": FieldValue.serverTimestamp()
        ], merge: true)
    }

    // MARK: Outbound — programmi

    func upsertPlan(dto: RemoteBPPlanDTO) async throws {
        let uid = try requireUid()
        let ref = plans(dto.familyId).document(dto.id)

        var data: [String: Any] = [
            "familyId":           dto.familyId,
            "childId":            dto.childId,
            "durationRaw":        dto.durationRaw,
            "startDate":          Timestamp(date: dto.startDate),
            "readingsPerSession": dto.readingsPerSession,
            "reminderMinutes":    dto.reminderMinutes,
            "reminderOn":         dto.reminderOn,
            "isActive":           dto.isActive,
            "isDeleted":          dto.isDeleted,
            "updatedBy":          uid,
            "updatedAt":          FieldValue.serverTimestamp(),
            "createdAt":          FieldValue.serverTimestamp()
        ]
        if let end = dto.endDate {
            data["endDate"] = Timestamp(date: end)
        } else {
            data["endDate"] = FieldValue.delete()
        }
        data["createdBy"] = dto.createdBy ?? FieldValue.delete()

        try await ref.setData(data, merge: true)
        KBLog.sync.kbInfo("BP plan upsert OK id=\(dto.id)")
    }

    func softDeletePlan(familyId: String, planId: String) async throws {
        let uid = try requireUid()
        try await plans(familyId).document(planId).setData([
            "isDeleted": true,
            "isActive":  false,
            "updatedBy": uid,
            "updatedAt": FieldValue.serverTimestamp()
        ], merge: true)
    }

    // MARK: Inbound

    private static func entryDTO(
        _ doc: QueryDocumentSnapshot, familyId: String, childId: String
    ) -> RemoteBPEntryDTO {
        let d = doc.data()
        return RemoteBPEntryDTO(
            id:           doc.documentID,
            familyId:     d["familyId"] as? String ?? familyId,
            childId:      d["childId"] as? String ?? childId,
            measuredAt:   (d["measuredAt"] as? Timestamp)?.dateValue() ?? Date(),
            readingsJSON: d["readingsJSON"] as? String ?? "[]",
            avgSystolic:  d["avgSystolic"] as? Int ?? 0,
            avgDiastolic: d["avgDiastolic"] as? Int ?? 0,
            avgPulse:     d["avgPulse"] as? Int,
            notes:        d["notes"] as? String,
            planId:       d["planId"] as? String,
            isDeleted:    d["isDeleted"] as? Bool ?? false,
            createdAt:    (d["createdAt"] as? Timestamp)?.dateValue(),
            updatedAt:    (d["updatedAt"] as? Timestamp)?.dateValue(),
            updatedBy:    d["updatedBy"] as? String,
            createdBy:    d["createdBy"] as? String
        )
    }

    /// Le misurazioni della persona dopo `since`, **comprese le cancellate**,
    /// lette dal server: l'importazione da Apple Salute non deve né duplicare né
    /// far ricomparire niente, e la copia locale al primo avvio è vuota. Senza
    /// rete lancia. Il filtro sulla persona è locale: con quello sulla data
    /// servirebbe un indice composto.
    func fetchEntries(familyId: String, childId: String, since: Date) async throws -> [RemoteBPEntryDTO] {
        let snap = try await entries(familyId)
            .whereField("measuredAt", isGreaterThanOrEqualTo: Timestamp(date: since))
            .getDocuments(source: .server)
        return snap.documents
            .filter { $0.data()["childId"] as? String == childId }
            .map { Self.entryDTO($0, familyId: familyId, childId: childId) }
    }

    func listenEntries(
        familyId: String,
        childId: String,
        onChange: @escaping ([BPEntryRemoteChange]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration {
        entries(familyId)
            .whereField("childId", isEqualTo: childId)
            .whereField("isDeleted", isEqualTo: false)
            .addSnapshotListener(includeMetadataChanges: false) { snap, err in
                if let err {
                    KBLog.sync.kbError("BP entries listener error: \(err.localizedDescription)")
                    onError(err)
                    return
                }
                guard let snap else { return }

                let changes: [BPEntryRemoteChange] = snap.documentChanges.map { diff in
                    let doc = diff.document
                    switch diff.type {
                    case .removed:
                        return .remove(doc.documentID)
                    case .added, .modified:
                        return .upsert(Self.entryDTO(doc, familyId: familyId, childId: childId))
                    }
                }
                if !changes.isEmpty { onChange(changes) }
            }
    }

    func listenPlans(
        familyId: String,
        childId: String,
        onChange: @escaping ([BPPlanRemoteChange]) -> Void,
        onError: @escaping (Error) -> Void
    ) -> ListenerRegistration {
        plans(familyId)
            .whereField("childId", isEqualTo: childId)
            .whereField("isDeleted", isEqualTo: false)
            .addSnapshotListener(includeMetadataChanges: false) { snap, err in
                if let err {
                    KBLog.sync.kbError("BP plans listener error: \(err.localizedDescription)")
                    onError(err)
                    return
                }
                guard let snap else { return }

                let changes: [BPPlanRemoteChange] = snap.documentChanges.map { diff in
                    let doc = diff.document
                    let d = doc.data()
                    switch diff.type {
                    case .removed:
                        return .remove(doc.documentID)
                    case .added, .modified:
                        return .upsert(RemoteBPPlanDTO(
                            id:                 doc.documentID,
                            familyId:           d["familyId"] as? String ?? familyId,
                            childId:            d["childId"] as? String ?? childId,
                            durationRaw:        d["durationRaw"] as? String ?? "week",
                            startDate:          (d["startDate"] as? Timestamp)?.dateValue() ?? Date(),
                            endDate:            (d["endDate"] as? Timestamp)?.dateValue(),
                            readingsPerSession: d["readingsPerSession"] as? Int ?? 3,
                            reminderMinutes:    (d["reminderMinutes"] as? [Any])?.compactMap { $0 as? Int } ?? [],
                            reminderOn:         d["reminderOn"] as? Bool ?? false,
                            isActive:           d["isActive"] as? Bool ?? true,
                            isDeleted:          d["isDeleted"] as? Bool ?? false,
                            createdAt:          (d["createdAt"] as? Timestamp)?.dateValue(),
                            updatedAt:          (d["updatedAt"] as? Timestamp)?.dateValue(),
                            updatedBy:          d["updatedBy"] as? String,
                            createdBy:          d["createdBy"] as? String
                        ))
                    }
                }
                if !changes.isEmpty { onChange(changes) }
            }
    }
}
