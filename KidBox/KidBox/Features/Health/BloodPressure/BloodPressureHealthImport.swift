//
//  BloodPressureHealthImport.swift
//  KidBox
//
//  La regola dell'importazione automatica da Apple Salute: quali misure
//  diventano misurazioni nuove, quali si aggiungono a una già importata e quali
//  si lasciano stare. Funzione pura, gemella di
//  `BloodPressureHealthImport.plan` su Android: si cambiano insieme.
//
//  Le tre cose che non devono succedere:
//  - un doppione di ciò che è già nel diario (inserito a mano o con la
//    misurazione guidata, dove l'ora è quella in cui si digita);
//  - una misurazione eliminata che ricompare;
//  - una lettura tolta a mano che torna al giro dopo.
//

import Foundation

enum BloodPressureHealthImport {

    /// Quanto indietro si importa. È anche il limite di Health Connect senza il
    /// permesso sullo storico, così le due app si comportano allo stesso modo.
    static let lookback: TimeInterval = 30 * 24 * 3600

    /// Le misure prese entro questi secondi dalla prima sono una sola misurazione.
    static let groupWindow: TimeInterval = 10 * 60

    /// Con quest'ora in comune è la stessa misura, qualunque siano i valori.
    private static let sameTime: TimeInterval = 2 * 60
    /// Con valori identici, la stessa misura digitata a mano anche molto dopo.
    private static let sameValues: TimeInterval = 60 * 60

    /// Prefisso dell'id delle misurazioni importate: l'id nasce dalla prima
    /// misura, così due dispositivi con gli stessi dati non ne creano due e una
    /// misurazione eliminata (resta sul server come cancellata) non ritorna.
    static let idPrefix = "AH-"

    struct Sample: Equatable {
        let id: String
        let systolic: Int
        let diastolic: Int
        var pulse: Int?
        let measuredAt: Date
    }

    /// Una misurazione già nel diario, comprese quelle cancellate.
    struct Existing {
        let id: String
        let measuredAt: Date
        let readings: [BPReading]
        let isDeleted: Bool
    }

    struct NewEntry: Equatable {
        let id: String
        /// In ordine di tempo; la prima dà l'ora alla misurazione.
        let samples: [Sample]
    }

    struct Append: Equatable {
        let entryId: String
        let samples: [Sample]
    }

    struct Plan: Equatable {
        var creates: [NewEntry] = []
        var appends: [Append] = []
        /// Misure sistemate in questo giro → id della misurazione creata da
        /// questo dispositivo, o stringa vuota se non ne è nata nessuna.
        var handled: [String: String] = [:]
    }

    /// - Parameters:
    ///   - samples: tutte le misure di Salute nella finestra, anche già viste.
    ///   - ledger: le misure già sistemate da questo dispositivo (vedi `Plan.handled`).
    ///   - existing: le misurazioni della persona, comprese le cancellate.
    static func plan(samples: [Sample], ledger: [String: String], existing: [Existing]) -> Plan {
        var byId: [String: Existing] = [:]
        for entry in existing { byId[entry.id] = entry }
        // Le misurazioni create da qui non servono a riconoscere i doppioni:
        // due sedute distinte possono avere gli stessi numeri.
        let ownIds = Set(ledger.values.filter { !$0.isEmpty })
        let others = existing.filter { !ownIds.contains($0.id) }

        func isKnown(_ sample: Sample) -> Bool {
            others.contains { matches(sample, $0) }
        }

        var plan = Plan()
        for cluster in clusters(samples) {
            let fresh = cluster.filter { ledger[$0.id] == nil }
            guard let first = fresh.first, let clusterFirst = cluster.first else { continue }

            if let ownId = cluster.compactMap({ ledger[$0.id] }).first(where: { !$0.isEmpty }) {
                // Altre misure di una seduta già importata da qui: si aggiungono,
                // salvo che l'utente abbia eliminato la misurazione.
                if let target = byId[ownId], !target.isDeleted {
                    plan.appends.append(Append(entryId: ownId, samples: fresh))
                    for s in fresh { plan.handled[s.id] = ownId }
                } else {
                    for s in fresh { plan.handled[s.id] = "" }
                }
            } else if cluster.contains(where: { ledger[$0.id] != nil }) {
                // Seduta già riconosciuta nel diario: restano solo le misure che
                // lì non ci sono. Se l'ha importata un altro dispositivo, ci pensa lui.
                let elsewhere = byId[idPrefix + clusterFirst.id] != nil
                let missing = elsewhere ? [] : fresh.filter { !isKnown($0) }
                for s in fresh { plan.handled[s.id] = "" }
                if let head = missing.first {
                    let id = idPrefix + head.id
                    if byId[id] == nil {
                        plan.creates.append(NewEntry(id: id, samples: missing))
                        for s in missing { plan.handled[s.id] = id }
                    }
                }
            } else {
                let id = idPrefix + first.id
                if byId[id] != nil || fresh.contains(where: isKnown) {
                    for s in fresh { plan.handled[s.id] = "" }
                } else {
                    plan.creates.append(NewEntry(id: id, samples: fresh))
                    for s in fresh { plan.handled[s.id] = id }
                }
            }
        }
        return plan
    }

    /// Le sedute: misure in ordine di tempo, ognuna entro dieci minuti dalla prima.
    static func clusters(_ samples: [Sample]) -> [[Sample]] {
        var seen = Set<String>()
        let sorted = samples
            .filter { seen.insert($0.id).inserted }
            .sorted { ($0.measuredAt, $0.id) < ($1.measuredAt, $1.id) }
        var out: [[Sample]] = []
        for sample in sorted {
            if let head = out.last?.first, sample.measuredAt.timeIntervalSince(head.measuredAt) <= groupWindow {
                out[out.count - 1].append(sample)
            } else {
                out.append([sample])
            }
        }
        return out
    }

    private static func matches(_ sample: Sample, _ entry: Existing) -> Bool {
        let distance = abs(sample.measuredAt.timeIntervalSince(entry.measuredAt))
        if distance <= sameTime { return true }
        guard distance <= sameValues else { return false }
        return entry.readings.contains { reading in
            reading.systolic == sample.systolic && reading.diastolic == sample.diastolic
                && (reading.pulse == nil || sample.pulse == nil || reading.pulse == sample.pulse)
        }
    }
}
