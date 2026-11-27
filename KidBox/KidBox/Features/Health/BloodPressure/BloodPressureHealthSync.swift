//
//  BloodPressureHealthSync.swift
//  KidBox
//
//  Importazione automatica da Apple Salute: all'apertura della scheda Pressione
//  (e al ritorno in app) le misure degli ultimi 30 giorni che il diario non ha
//  vengono salvate. Cosa è nuovo lo decide `BloodPressureHealthImport`.
//
//  Solo per il profilo del titolare del telefono: i dati di Salute sono suoi.
//  Le misurazioni salvate le vede la famiglia, come quelle inserite a mano.
//

import Foundation
import SwiftData
import FirebaseAuth

@MainActor
enum BloodPressureHealthSync {

    enum Outcome: Equatable {
        /// Misurazioni create o completate in questo giro.
        case imported(Int)
        /// Niente di nuovo; `found` dice se in Salute c'è almeno una misura
        /// (HealthKit non dice se la lettura è negata: torna vuoto e basta).
        case upToDate(found: Bool)
        /// Senza il controllo sul server non si scrive: si riprova dopo.
        case offline
    }

    private struct LedgerItem: Codable {
        /// Id della misurazione creata da qui, o vuoto.
        let entry: String
        let at: Date
    }

    private static var isRunning = false

    // MARK: Interruttore

    private static func enabledKey(_ uid: String) -> String { "kb.bp.health.auto.\(uid)" }

    /// Acceso finché non lo si spegne dalla scheda.
    static var isEnabled: Bool {
        get {
            guard let uid = Auth.auth().currentUser?.uid else { return false }
            return UserDefaults.standard.object(forKey: enabledKey(uid)) as? Bool ?? true
        }
        set {
            guard let uid = Auth.auth().currentUser?.uid else { return }
            UserDefaults.standard.set(newValue, forKey: enabledKey(uid))
        }
    }

    /// La persona della scheda è il titolare del telefono e c'è Apple Salute.
    static func isAvailable(childId: String) -> Bool {
        KBHealthKitService.shared.isAvailable && childId == Auth.auth().currentUser?.uid
    }

    // MARK: Importazione

    /// `nil` se non c'era niente da fare (spento, altro profilo, giro in corso).
    static func run(familyId: String, childId: String, modelContext: ModelContext) async -> Outcome? {
        guard isAvailable(childId: childId), isEnabled, !isRunning else { return nil }
        isRunning = true
        defer { isRunning = false }

        let health = KBHealthKitService.shared
        // La richiesta compare solo la prima volta: poi HealthKit non mostra niente.
        _ = await health.requestBloodPressureAuthorization()
        let since = Date().addingTimeInterval(-BloodPressureHealthImport.lookback)
        let found = await health.bloodPressureHistory(since: since)
        guard !found.isEmpty else { return .upToDate(found: false) }

        var ledger = loadLedger(familyId: familyId, childId: childId)
        let freshIds = Set(found.map { $0.id.uuidString }).subtracting(ledger.keys)
        // Il caso di tutti i giorni: niente di nuovo, nessuna lettura dal server.
        guard !freshIds.isEmpty else { return .upToDate(found: true) }

        let remote: [RemoteBPEntryDTO]
        do {
            // Un giorno di margine: un'ora ritoccata a mano resta nel confronto.
            remote = try await BloodPressureRemoteStore().fetchEntries(
                familyId: familyId, childId: childId, since: since.addingTimeInterval(-24 * 3600))
        } catch {
            KBLog.sync.kbInfo("BP health import rimandato: \(error.localizedDescription)")
            return .offline
        }

        var samples: [BloodPressureHealthImport.Sample] = []
        for item in found {
            let id = item.id.uuidString
            let pulse = freshIds.contains(id) ? await health.heartRate(near: item.measuredAt) : nil
            samples.append(.init(
                id: id,
                systolic: item.systolic.clamped(to: 60...260),
                diastolic: item.diastolic.clamped(to: 30...160),
                pulse: pulse.map { $0.clamped(to: 30...220) },
                measuredAt: item.measuredAt))
        }
        // Interruttore spento mentre si leggeva: non si scrive niente.
        guard isEnabled else { return nil }

        // Diario = server più copia locale (che ha anche ciò che non è ancora salito).
        let local = localEntries(familyId: familyId, childId: childId, context: modelContext)
        var existing: [String: BloodPressureHealthImport.Existing] = [:]
        for dto in remote {
            existing[dto.id] = .init(id: dto.id, measuredAt: dto.measuredAt,
                                     readings: BPReadings.decode(dto.readingsJSON), isDeleted: dto.isDeleted)
        }
        for entry in local {
            let deletedOnServer = existing[entry.id]?.isDeleted ?? false
            existing[entry.id] = .init(id: entry.id, measuredAt: entry.measuredAt, readings: entry.readings,
                                       isDeleted: entry.isDeleted || deletedOnServer)
        }

        var plan = BloodPressureHealthImport.plan(
            samples: samples,
            ledger: ledger.mapValues(\.entry),
            existing: Array(existing.values))
        var written = 0

        for new in plan.creates {
            BloodPressureRepository.createEntry(
                id: new.id,
                familyId: familyId,
                childId: childId,
                measuredAt: new.samples[0].measuredAt,
                readings: new.samples.map(reading),
                notes: nil,
                planId: nil,
                context: modelContext)
            written += 1
        }
        for append in plan.appends {
            guard let entry = local.first(where: { $0.id == append.entryId && !$0.isDeleted }) else {
                // La copia locale non è ancora arrivata: si riprova al giro dopo.
                for sample in append.samples { plan.handled[sample.id] = nil }
                continue
            }
            BloodPressureRepository.update(
                entry,
                measuredAt: entry.measuredAt,
                readings: entry.readings + append.samples.map(reading),
                notes: entry.notes,
                context: modelContext)
            written += 1
        }

        let times = Dictionary(samples.map { ($0.id, $0.measuredAt) }, uniquingKeysWith: { a, _ in a })
        for (sampleId, entryId) in plan.handled {
            ledger[sampleId] = LedgerItem(entry: entryId, at: times[sampleId] ?? Date())
        }
        saveLedger(ledger, familyId: familyId, childId: childId)
        KBLog.sync.kbInfo("BP health import: trovate=\(samples.count) scritte=\(written)")
        return written > 0 ? .imported(written) : .upToDate(found: true)
    }

    private static func reading(_ sample: BloodPressureHealthImport.Sample) -> BPReading {
        BPReading(systolic: sample.systolic, diastolic: sample.diastolic, pulse: sample.pulse)
    }

    private static func localEntries(
        familyId: String, childId: String, context: ModelContext
    ) -> [KBBloodPressureEntry] {
        let fid = familyId, cid = childId
        let descriptor = FetchDescriptor<KBBloodPressureEntry>(
            predicate: #Predicate { $0.familyId == fid && $0.childId == cid })
        return (try? context.fetch(descriptor)) ?? []
    }

    // MARK: Registro delle misure già sistemate (di questo dispositivo)

    private static func ledgerKey(familyId: String, childId: String) -> String {
        "kb.bp.health.ledger.\(familyId).\(childId)"
    }

    private static func loadLedger(familyId: String, childId: String) -> [String: LedgerItem] {
        guard let data = UserDefaults.standard.data(forKey: ledgerKey(familyId: familyId, childId: childId)),
              let ledger = try? JSONDecoder().decode([String: LedgerItem].self, from: data) else { return [:] }
        return ledger
    }

    /// Le misure uscite dalla finestra non servono più (una settimana di margine).
    private static func saveLedger(_ ledger: [String: LedgerItem], familyId: String, childId: String) {
        let cutoff = Date().addingTimeInterval(-BloodPressureHealthImport.lookback - 7 * 24 * 3600)
        let kept = ledger.filter { $0.value.at >= cutoff }
        guard let data = try? JSONEncoder().encode(kept) else { return }
        UserDefaults.standard.set(data, forKey: ledgerKey(familyId: familyId, childId: childId))
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(Swift.max(self, range.lowerBound), range.upperBound) }
}
