//
//  VehicleCustomDeadline.swift
//  KidBox
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

/// Scadenza libera di un veicolo (bombola GPL, permesso ZTL…): come bollo e
/// assicurazione, ma col nome scelto dall'utente.
///
/// Sta nel campo `customDeadlines` del documento veicolo:
/// `[{id, titleEnc | title, date, reminderOffsets}]`. Il nome viaggia cifrato
/// in `titleEnc`; `title` in chiaro solo se manca la chiave di famiglia. Non
/// passa da `secure`: un'app che non conosce il campo, riscrivendo il blob, lo
/// perderebbe. Gemello Android: `VehicleCustomDeadline.kt`.
struct VehicleCustomDeadline: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var title: String
    var date: Date
    var reminderOffsets: [Int]
    /// Valorizzato solo se il nome cifrato non si è aperto: si riscrive com'era.
    var titleEnc: String?
    var repeatUnit: String? = nil
    var repeatEvery: Int? = nil

    var recurrence: VehicleDeadlineRecurrence? {
        get { VehicleDeadlineRecurrence(unit: repeatUnit, every: repeatEvery) }
        set {
            repeatUnit = newValue?.unit.rawValue
            repeatEvery = newValue?.every
        }
    }

    var upcomingDate: Date { VehicleDeadlineRecurrence.upcoming(date, recurrence) }

    var displayTitle: String { title.isEmpty ? String(localized: "Scadenza") : title }

    // MARK: - Copia locale (SwiftData)

    static func decodeList(_ json: String?) -> [VehicleCustomDeadline] {
        guard let json, let data = json.data(using: .utf8),
              let list = try? JSONDecoder().decode([VehicleCustomDeadline].self, from: data)
        else { return [] }
        return list
    }

    static func encodeList(_ list: [VehicleCustomDeadline]) -> String {
        guard let data = try? JSONEncoder().encode(list),
              let json = String(data: data, encoding: .utf8) else { return "[]" }
        return json
    }

    // MARK: - Firestore

    /// Nil se il documento non ha il campo.
    static func list(fromFirestore raw: Any?, familyId: String) -> [VehicleCustomDeadline]? {
        guard let array = raw as? [Any] else { return nil }
        let uid = Auth.auth().currentUser?.uid ?? ""
        return array.compactMap { entry in
            guard let map = entry as? [String: Any],
                  let id = map["id"] as? String, !id.isEmpty,
                  let date = (map["date"] as? Timestamp)?.dateValue() else { return nil }
            var title = map["title"] as? String ?? ""
            var unreadable: String?
            if title.isEmpty, let enc = map["titleEnc"] as? String, !enc.isEmpty {
                if let plain = try? NoteCryptoService.decryptString(enc, familyId: familyId, userId: uid) {
                    title = plain
                } else {
                    unreadable = enc
                }
            }
            let offsets = (map["reminderOffsets"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
                ?? VehicleReminderOffsets.defaultOffsets
            return VehicleCustomDeadline(id: id, title: title, date: date,
                                         reminderOffsets: offsets, titleEnc: unreadable,
                                         repeatUnit: map["repeatUnit"] as? String,
                                         repeatEvery: (map["repeatEvery"] as? NSNumber)?.intValue)
        }
    }

    func firestoreMap(familyId: String) -> [String: Any] {
        var map: [String: Any] = [
            "id": id,
            "date": Timestamp(date: date),
            "reminderOffsets": reminderOffsets,
        ]
        if let recurrence {
            map["repeatUnit"] = recurrence.unit.rawValue
            map["repeatEvery"] = recurrence.every
        }
        if title.isEmpty {
            if let titleEnc { map["titleEnc"] = titleEnc }
        } else if let uid = Auth.auth().currentUser?.uid,
                  let enc = try? NoteCryptoService.encryptString(title, familyId: familyId, userId: uid) {
            map["titleEnc"] = enc
        } else {
            map["title"] = title
        }
        return map
    }
}

extension KBVehicle {
    /// Scadenze libere, dalla più vicina.
    var customDeadlines: [VehicleCustomDeadline] {
        get { VehicleCustomDeadline.decodeList(customDeadlinesJson).sorted { $0.upcomingDate < $1.upcomingDate } }
        set { customDeadlinesJson = VehicleCustomDeadline.encodeList(newValue) }
    }

    // MARK: Ripetizione delle scadenze fisse

    static let fixedDeadlineKinds = ["insurance", "revision", "tax", "service"]

    var deadlineRepeats: [String: String] {
        guard let data = deadlineRepeatsJson?.data(using: .utf8),
              let map = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return map
    }

    func recurrence(forKind kind: String) -> VehicleDeadlineRecurrence? {
        VehicleDeadlineRecurrence(encoded: deadlineRepeats[kind])
    }

    /// Scrive sempre tutte e quattro le chiavi ("" = non si ripete): Firestore
    /// in merge fonde le mappe, e una chiave tolta resterebbe com'era.
    func setRecurrence(_ rule: VehicleDeadlineRecurrence?, forKind kind: String) {
        guard rule != nil || deadlineRepeatsJson != nil else { return }
        var map = deadlineRepeats
        for key in Self.fixedDeadlineKinds where map[key] == nil { map[key] = "" }
        map[kind] = rule?.encoded ?? ""
        guard let data = try? JSONEncoder().encode(map) else { return }
        deadlineRepeatsJson = String(data: data, encoding: .utf8)
    }

    /// La prossima data di una scadenza fissa, tenendo conto della ripetizione.
    func upcomingDate(_ anchor: Date?, kind: String) -> Date? {
        anchor.map { VehicleDeadlineRecurrence.upcoming($0, recurrence(forKind: kind)) }
    }

    var hasAnyDeadline: Bool {
        insuranceExpiryDate != nil || revisionExpiryDate != nil || taxExpiryDate != nil
            || nextServiceDate != nil || !customDeadlines.isEmpty
    }
}
