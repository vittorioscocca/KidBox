//
//  KBHealthKitService.swift
//  KidBox
//

import Foundation
import HealthKit

enum KBHealthKitError: LocalizedError {
    case notAvailable
    case authorizationDenied

    var errorDescription: String? {
        switch self {
        case .notAvailable:
            return "Salute non è disponibile su questo dispositivo."
        case .authorizationDenied:
            return "Per importare i dati, consenti l'accesso ad Apple Salute nelle impostazioni."
        }
    }
}

@MainActor
final class KBHealthKitService {

    static let shared = KBHealthKitService()

    private let store = HKHealthStore()

    private var readTypes: Set<HKObjectType> {
        var types = Set<HKObjectType>()
        if let heart = HKQuantityType.quantityType(forIdentifier: .heartRate) { types.insert(heart) }
        if let steps = HKQuantityType.quantityType(forIdentifier: .stepCount) { types.insert(steps) }
        if let energy = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned) { types.insert(energy) }
        if let weight = HKQuantityType.quantityType(forIdentifier: .bodyMass) { types.insert(weight) }
        if let height = HKQuantityType.quantityType(forIdentifier: .height) { types.insert(height) }
        if let blood = HKObjectType.characteristicType(forIdentifier: .bloodType) { types.insert(blood) }
        if let dob = HKObjectType.characteristicType(forIdentifier: .dateOfBirth) { types.insert(dob) }
        if let sys = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic) { types.insert(sys) }
        if let dia = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic) { types.insert(dia) }
        if let spo2 = HKQuantityType.quantityType(forIdentifier: .oxygenSaturation) { types.insert(spo2) }
        if let resting = HKQuantityType.quantityType(forIdentifier: .restingHeartRate) { types.insert(resting) }
        if let vo2 = HKQuantityType.quantityType(forIdentifier: .vo2Max) { types.insert(vo2) }
        if let exercise = HKQuantityType.quantityType(forIdentifier: .appleExerciseTime) { types.insert(exercise) }
        if let hrv = HKQuantityType.quantityType(forIdentifier: .heartRateVariabilitySDNN) { types.insert(hrv) }
        // Distanze: senza queste, `statistics(for:)` sull'allenamento non
        // restituisce i chilometri nemmeno per una corsa registrata dall'orologio.
        for identifier in Self.distanceIdentifiers {
            if let type = HKQuantityType.quantityType(forIdentifier: identifier) { types.insert(type) }
        }
        types.insert(HKObjectType.workoutType())
        if #available(iOS 14.0, *) {
            types.insert(HKObjectType.electrocardiogramType())
        }
        return types
    }

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    /// HealthKit segnala l'assenza di campioni per il periodo richiesto come un
    /// "errore" (`HKError.errorNoData`), non come risultato vuoto — es. passi di
    /// oggi prima di mezzanotte, o media di 90 giorni per una metrica mai
    /// registrata (VO2 max, HRV…). Non è un vero fallimento: se non gestito qui,
    /// fa fallire l'intera `fetchSnapshot()` (tutte le query sono in `try await`
    /// insieme) anche quando il resto dei dati Salute è disponibile.
    /// I tipi di distanza che possono essere associati a un allenamento: uno
    /// solo di questi è valorizzato, a seconda della disciplina.
    private static let distanceIdentifiers: [HKQuantityTypeIdentifier] = [
        .distanceWalkingRunning,
        .distanceCycling,
        .distanceSwimming,
        .distanceWheelchair,
        .distanceDownhillSnowSports,
    ]

    /// Metri percorsi nell'allenamento, dal primo tipo di distanza che ne ha.
    /// Vale zero per palestra, yoga e simili: lì la distanza non esiste e la
    /// riga non deve mostrarla.
    ///
    /// Le statistiche per tipo esistono solo per gli allenamenti costruiti con
    /// `HKWorkoutBuilder` (Apple Watch); le app di terze parti che scrivono
    /// direttamente l'`HKWorkout` valorizzano solo `totalDistance`, che resta
    /// l'ultima risorsa.
    private static func distanceMeters(of workout: HKWorkout) -> Double? {
        for identifier in distanceIdentifiers {
            guard
                let type = HKQuantityType.quantityType(forIdentifier: identifier),
                let meters = workout.statistics(for: type)?.sumQuantity()?
                    .doubleValue(for: .meter()),
                meters > 0
            else { continue }
            return meters
        }
        if let meters = workout.totalDistance?.doubleValue(for: .meter()), meters > 0 {
            return meters
        }
        return nil
    }

    private static func isNoDataError(_ error: Error) -> Bool {
        (error as NSError).domain == HKErrorDomain
            && (error as NSError).code == HKError.Code.errorNoData.rawValue
    }

    func requestAuthorization() async throws {
        guard isAvailable else { throw KBHealthKitError.notAvailable }
        try await store.requestAuthorization(toShare: [], read: readTypes)
    }

    /// Chiede i tipi di lettura aggiunti dopo che la persona aveva già
    /// collegato Salute (oggi: le distanze). HealthKit non rivela cosa è stato
    /// concesso in lettura, ma dice se una richiesta è ancora da fare: per i
    /// tipi già decisi la chiamata è silenziosa, quindi la schermata compare
    /// una volta sola e solo con le voci nuove.
    ///
    /// Non tocca chi non ha mai collegato Salute: per quella persona il
    /// permesso si chiede solo da un gesto esplicito, non da una
    /// sincronizzazione in sottofondo.
    func requestAuthorizationForNewTypesIfLinked() async {
        guard isAvailable else { return }
        let workoutOnly: Set<HKObjectType> = [HKObjectType.workoutType()]
        guard
            let linked = try? await store.statusForAuthorizationRequest(toShare: [], read: workoutOnly),
            linked == .unnecessary,
            let status = try? await store.statusForAuthorizationRequest(toShare: [], read: readTypes),
            status == .shouldRequest
        else { return }
        do {
            try await store.requestAuthorization(toShare: [], read: readTypes)
        } catch {
            KBLog.sync.kbError("requestAuthorizationForNewTypesIfLinked FAIL err=\(error.localizedDescription)")
        }
    }

    func fetchSnapshot() async throws -> KBHealthImportSnapshot {
        guard isAvailable else { throw KBHealthKitError.notAvailable }

        let heartType = HKQuantityType.quantityType(forIdentifier: .heartRate)!
        let stepsType = HKQuantityType.quantityType(forIdentifier: .stepCount)!
        let energyType = HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)!
        let weightType = HKQuantityType.quantityType(forIdentifier: .bodyMass)!
        let heightType = HKQuantityType.quantityType(forIdentifier: .height)!
        let bpmUnit = HKUnit.count().unitDivided(by: .minute())
        let mmHg = HKUnit.millimeterOfMercury()
        let percent = HKUnit.percent()
        let vo2Unit = HKUnit.literUnit(with: .milli)
            .unitDivided(by: .gramUnit(with: .kilo))
            .unitDivided(by: .minute())

        async let heartRates = recentHeartRates(type: heartType, unit: bpmUnit, limit: 15)
        // Senza finestra temporale: peso e altezza si inseriscono di rado, e
        // l'ultimo valore vale finché non ne arriva un altro.
        async let weight = latestQuantitySample(type: weightType, unit: .gramUnit(with: .kilo), lookbackDays: nil)
        // In centimetri: l'altezza in Salute è in metri, ma nella scheda si legge
        // "172 cm", non "1,72 m".
        async let height = latestQuantitySample(type: heightType, unit: .meterUnit(with: .centi), lookbackDays: nil)
        async let steps = stepsToday(type: stepsType)
        async let energy = sumToday(type: energyType, unit: .kilocalorie())
        async let daily = dailyActivityLastDays(days: 7, stepsType: stepsType, energyType: energyType)
        async let workouts = recentWorkouts(limit: 25)
        async let ecgs = recentECGs(limit: 10)
        async let resting = latestQuantityOptional(
            identifier: .restingHeartRate, unit: bpmUnit
        )
        async let spo2 = latestQuantityOptional(
            identifier: .oxygenSaturation, unit: percent
        )
        async let vo2 = latestQuantityOptional(
            identifier: .vo2Max, unit: vo2Unit
        )
        async let bp = latestBloodPressure()
        async let restingAvg90 = averageQuantityOverDays(identifier: .restingHeartRate, unit: bpmUnit, days: 90)
        async let vo2Avg90 = averageQuantityOverDays(identifier: .vo2Max, unit: vo2Unit, days: 90)
        async let hrvAvg90 = averageQuantityOverDays(identifier: .heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), days: 90)
        async let nightlySpO2 = averageNightlySpO2Percent(days: 90)
        async let daily90 = dailyActivityLastDays(days: 90, stepsType: stepsType, energyType: energyType)
        async let weeklyExercise = averageWeeklyExerciseMinutes(days: 90)

        let (
            heartList,
            weightSample,
            heightSample,
            stepsCount,
            energySum,
            dailyList,
            workoutList,
            ecgList,
            restingSample,
            spo2Sample,
            vo2Sample,
            bpSample,
            restingAvg90Val,
            vo2Avg90Val,
            hrvAvg90Val,
            nightlySpO2Val,
            daily90List,
            weeklyExerciseVal
        ) = try await (
            heartRates, weight, height, steps, energy, daily, workouts, ecgs, resting, spo2, vo2, bp,
            restingAvg90, vo2Avg90, hrvAvg90, nightlySpO2, daily90, weeklyExercise
        )

        let latestHeart = heartList.first

        var snapshot = KBHealthImportSnapshot(
            weightKg: weightSample?.value,
            weightMeasuredAt: weightSample?.date,
            heightCm: heightSample?.value,
            heightMeasuredAt: heightSample?.date,
            heartRateBpm: latestHeart?.bpm,
            heartRateMeasuredAt: latestHeart?.measuredAt,
            restingHeartRateBpm: restingSample?.value,
            restingHeartRateMeasuredAt: restingSample?.date,
            bloodPressureSystolic: bpSample?.systolic,
            bloodPressureDiastolic: bpSample?.diastolic,
            bloodPressureMeasuredAt: bpSample?.date,
            oxygenSaturationPercent: spo2Sample.map { $0.value * 100 },
            oxygenMeasuredAt: spo2Sample?.date,
            vo2Max: vo2Sample?.value,
            vo2MaxMeasuredAt: vo2Sample?.date,
            stepsToday: stepsCount,
            activeEnergyKcal: energySum,
            recentHeartRates: heartList,
            recentDailyActivity: dailyList,
            recentWorkouts: workoutList,
            recentECGs: ecgList,
            syncedAt: Date(),
            restingHeartRateAvg90d: restingAvg90Val ?? restingSample?.value,
            vo2MaxRecent: vo2Avg90Val ?? vo2Sample?.value,
            weeklyExerciseMinutesAvg: weeklyExerciseVal,
            spo2NightlyAvgPercent: nightlySpO2Val ?? spo2Sample.map { $0.value * 100 },
            stepsDailyAvg90d: averageSteps(from: daily90List.isEmpty ? dailyList : daily90List),
            hrvSdnnMsAvg90d: hrvAvg90Val,
            wearablePeriodStart: Calendar.current.date(byAdding: .day, value: -90, to: Date()),
            wearablePeriodEnd: Date()
        )

        if let bloodObject = try? store.bloodType(),
           let mapped = Self.mapBloodType(bloodObject.bloodType) {
            snapshot.bloodGroup = mapped
        }

        if let comps = try? store.dateOfBirthComponents(),
           let dob = Calendar.current.date(from: comps) {
            snapshot.birthDate = dob
        }

        return snapshot
    }

    private struct BloodPressurePoint {
        let systolic: Double
        let diastolic: Double
        let date: Date
    }

    private func latestQuantityOptional(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit
    ) async throws -> QuantityPoint? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return nil }
        return try await latestQuantitySample(type: type, unit: unit)
    }

    private func latestBloodPressure() async throws -> BloodPressurePoint? {
        guard let sysType = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic),
              let diaType = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic) else {
            return nil
        }
        let mmHg = HKUnit.millimeterOfMercury()
        async let sys = latestQuantitySample(type: sysType, unit: mmHg, lookbackDays: 90)
        async let dia = latestQuantitySample(type: diaType, unit: mmHg, lookbackDays: 90)
        let (s, d) = try await (sys, dia)
        guard let s, let d else { return nil }
        return BloodPressurePoint(
            systolic: s.value,
            diastolic: d.value,
            date: max(s.date, d.date)
        )
    }

    // MARK: - Queries

    private struct QuantityPoint {
        let value: Double
        let date: Date
    }

    private func recentHeartRates(
        type: HKQuantityType,
        unit: HKUnit,
        limit: Int
    ) async throws -> [KBHealthHeartRateReading] {
        let points = try await recentQuantitySamples(type: type, unit: unit, limit: limit)
        return points.map { point in
            KBHealthHeartRateReading(
                id: String(point.date.timeIntervalSince1970),
                bpm: point.value,
                measuredAt: point.date
            )
        }
    }

    /// - Parameter lookbackDays: `nil` = nessun limite indietro nel tempo. Serve
    ///   alle misure del corpo (peso, altezza), che si registrano una volta ogni
    ///   tanto: con una finestra di 30 giorni un peso di due mesi fa non esiste,
    ///   e la scheda mostra un trattino pur avendo il dato in Salute.
    private func recentQuantitySamples(
        type: HKQuantityType,
        unit: HKUnit,
        limit: Int,
        lookbackDays: Int? = 30
    ) async throws -> [QuantityPoint] {
        let end = Date()
        let predicate: NSPredicate? = {
            guard let lookbackDays else { return nil }
            let start = Calendar.current.date(byAdding: .day, value: -lookbackDays, to: end) ?? end
            return HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)
        }()
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)]

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: type,
                predicate: predicate,
                limit: limit,
                sortDescriptors: sort
            ) { _, samples, error in
                if let error, !Self.isNoDataError(error) {
                    continuation.resume(throwing: error)
                    return
                }
                let points = (samples as? [HKQuantitySample] ?? []).map { sample in
                    QuantityPoint(
                        value: sample.quantity.doubleValue(for: unit),
                        date: sample.endDate
                    )
                }
                continuation.resume(returning: points)
            }
            store.execute(query)
        }
    }

    private func latestQuantitySample(
        type: HKQuantityType,
        unit: HKUnit,
        lookbackDays: Int? = 30
    ) async throws -> QuantityPoint? {
        try await recentQuantitySamples(type: type, unit: unit, limit: 1, lookbackDays: lookbackDays).first
    }

    private func dailyActivityLastDays(
        days: Int,
        stepsType: HKQuantityType,
        energyType: HKQuantityType
    ) async throws -> [KBHealthDailyActivity] {
        let cal = Calendar.current
        var entries: [KBHealthDailyActivity] = []

        for offset in 0..<days {
            guard let dayStart = cal.date(byAdding: .day, value: -offset, to: cal.startOfDay(for: Date())),
                  let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) else { continue }

            async let stepCount = sumBetween(type: stepsType, unit: .count(), start: dayStart, end: dayEnd)
            async let kcal = sumBetween(type: energyType, unit: .kilocalorie(), start: dayStart, end: dayEnd)
            let (steps, energy) = try await (stepCount, kcal)

            let id = ISO8601DateFormatter().string(from: dayStart)
            entries.append(KBHealthDailyActivity(
                id: id,
                day: dayStart,
                steps: steps.map { Int($0) },
                activeEnergyKcal: energy
            ))
        }

        return entries.filter { ($0.steps ?? 0) > 0 || ($0.activeEnergyKcal ?? 0) > 0 }
    }

    private func sumBetween(
        type: HKQuantityType,
        unit: HKUnit,
        start: Date,
        end: Date
    ) async throws -> Double? {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .cumulativeSum
            ) { _, stats, error in
                if let error, !Self.isNoDataError(error) {
                    continuation.resume(throwing: error)
                    return
                }
                guard let qty = stats?.sumQuantity() else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: qty.doubleValue(for: unit))
            }
            store.execute(query)
        }
    }

    /// Allenamenti registrati da una data in poi, per la riconciliazione del
    /// Piano Fitness: non serve l'intero snapshot, solo la finestra di giorni
    /// che il piano deve chiudere.
    func workouts(since startDate: Date, limit: Int = 60) async -> [KBHealthWorkoutEntry] {
        guard isAvailable else { return [] }
        do {
            return try await fetchWorkouts(since: startDate, limit: limit)
        } catch {
            KBLog.sync.kbError("workouts(since:) FAIL err=\(error.localizedDescription)")
            return []
        }
    }

    /// Non blocca l'import se Salute nega o non ci sono allenamenti.
    private func recentWorkouts(limit: Int) async -> [KBHealthWorkoutEntry] {
        do {
            return try await fetchRecentWorkouts(limit: limit)
        } catch {
            KBLog.sync.kbError("recentWorkouts FAIL err=\(error.localizedDescription)")
            return []
        }
    }

    private func fetchRecentWorkouts(limit: Int) async throws -> [KBHealthWorkoutEntry] {
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -365, to: end) ?? end
        return try await fetchWorkouts(from: start, to: end, limit: limit)
    }

    private func fetchWorkouts(since startDate: Date, limit: Int) async throws -> [KBHealthWorkoutEntry] {
        try await fetchWorkouts(from: startDate, to: Date(), limit: limit)
    }

    private func fetchWorkouts(from start: Date, to end: Date, limit: Int) async throws -> [KBHealthWorkoutEntry] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: HKObjectType.workoutType(),
                predicate: predicate,
                limit: limit,
                sortDescriptors: sort
            ) { _, samples, error in
                if let error, !Self.isNoDataError(error) {
                    continuation.resume(throwing: error)
                    return
                }
                let bpmUnit = HKUnit.count().unitDivided(by: .minute())
                let heartRateType = HKQuantityType.quantityType(forIdentifier: .heartRate)
                let workouts = (samples as? [HKWorkout] ?? []).map { workout -> KBHealthWorkoutEntry in
                    let minutes = max(1, Int(round(workout.duration / 60)))
                    let kcal = workout.totalEnergyBurned?.doubleValue(for: .kilocalorie())
                    // La media dei battiti è già calcolata da HealthKit sui
                    // campioni associati all'allenamento: non serve una query a
                    // parte, e per gli allenamenti dell'orologio c'è sempre.
                    let bpm = heartRateType
                        .flatMap { workout.statistics(for: $0)?.averageQuantity() }?
                        .doubleValue(for: bpmUnit)
                    return KBHealthWorkoutEntry(
                        id: workout.uuid.uuidString,
                        title: Self.workoutTitle(workout.workoutActivityType),
                        startedAt: workout.startDate,
                        durationMinutes: minutes,
                        activeEnergyKcal: kcal,
                        averageHeartRateBpm: bpm,
                        distanceMeters: Self.distanceMeters(of: workout)
                    )
                }
                continuation.resume(returning: workouts)
            }
            store.execute(query)
        }
    }

    @available(iOS 14.0, *)
    private func fetchRecentECGs(limit: Int) async throws -> [KBHealthECGEntry] {
        let ecgType = HKObjectType.electrocardiogramType()

        let end = Date()
        let start = Calendar.current.date(byAdding: .year, value: -2, to: end) ?? end
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictEndDate)
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKSampleQuery(
                sampleType: ecgType,
                predicate: predicate,
                limit: limit,
                sortDescriptors: sort
            ) { _, samples, error in
                if let error, !Self.isNoDataError(error) {
                    continuation.resume(throwing: error)
                    return
                }
                let bpmUnit = HKUnit.count().unitDivided(by: .minute())
                let entries = (samples as? [HKElectrocardiogram] ?? []).map { ecg -> KBHealthECGEntry in
                    let avg = ecg.averageHeartRate?.doubleValue(for: bpmUnit)
                    return KBHealthECGEntry(
                        id: ecg.uuid.uuidString,
                        recordedAt: ecg.startDate,
                        classificationLabel: Self.mapECGClassification(ecg.classification),
                        averageHeartRateBpm: avg
                    )
                }
                continuation.resume(returning: entries)
            }
            store.execute(query)
        }
    }

    private func recentECGs(limit: Int) async throws -> [KBHealthECGEntry] {
        if #available(iOS 14.0, *) {
            return try await fetchRecentECGs(limit: limit)
        }
        return []
    }

    private func averageSteps(from daily: [KBHealthDailyActivity]) -> Double? {
        let vals = daily.compactMap(\.steps).filter { $0 > 0 }
        guard !vals.isEmpty else { return nil }
        return Double(vals.reduce(0, +)) / Double(vals.count)
    }

    private func averageQuantityOverDays(
        identifier: HKQuantityTypeIdentifier,
        unit: HKUnit,
        days: Int
    ) async throws -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return nil }
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -days, to: end) ?? end
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)

        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsQuery(
                quantityType: type,
                quantitySamplePredicate: predicate,
                options: .discreteAverage
            ) { _, stats, error in
                if let error, !Self.isNoDataError(error) {
                    continuation.resume(throwing: error)
                    return
                }
                guard let avg = stats?.averageQuantity() else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: avg.doubleValue(for: unit))
            }
            store.execute(query)
        }
    }

    private func averageNightlySpO2Percent(days: Int) async throws -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .oxygenSaturation) else { return nil }
        let samples = try await recentQuantitySamples(
            type: type,
            unit: .percent(),
            limit: 800,
            lookbackDays: days
        )
        let cal = Calendar.current
        let nightly = samples.filter {
            let h = cal.component(.hour, from: $0.date)
            return h >= 22 || h < 8
        }
        let pool = nightly.isEmpty ? samples : nightly
        guard !pool.isEmpty else { return nil }
        let avg = pool.map(\.value).reduce(0, +) / Double(pool.count)
        return avg * 100
    }

    private func averageWeeklyExerciseMinutes(days: Int) async throws -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .appleExerciseTime) else { return nil }
        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -days, to: end) ?? end
        let cal = Calendar.current
        var weekTotals: [Int: Double] = [:]

        var cursor = start
        while cursor < end {
            guard let dayEnd = cal.date(byAdding: .day, value: 1, to: cursor) else { break }
            let minutes = try await sumBetween(type: type, unit: .minute(), start: cursor, end: min(dayEnd, end))
            if let minutes, minutes > 0 {
                let week = cal.component(.weekOfYear, from: cursor)
                let year = cal.component(.yearForWeekOfYear, from: cursor)
                let key = year * 100 + week
                weekTotals[key, default: 0] += minutes
            }
            cursor = dayEnd
        }
        let totals = Array(weekTotals.values)
        guard !totals.isEmpty else { return nil }
        return totals.reduce(0, +) / Double(totals.count)
    }

    private func stepsToday(type: HKQuantityType) async throws -> Int? {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        let value = try await sumBetween(type: type, unit: .count(), start: start, end: Date())
        return value.map { Int($0) }
    }

    private func sumToday(type: HKQuantityType, unit: HKUnit) async throws -> Double? {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        return try await sumBetween(type: type, unit: unit, start: start, end: Date())
    }

    // MARK: - Labels

    static func workoutTitle(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "Corsa"
        case .walking: return "Camminata"
        case .cycling: return "Ciclismo"
        case .swimming: return "Nuoto"
        case .hiking: return "Escursionismo"
        case .yoga: return "Yoga"
        case .functionalStrengthTraining, .traditionalStrengthTraining: return "Forza"
        case .highIntensityIntervalTraining: return "HIIT"
        case .dance: return "Danza"
        case .elliptical: return "Ellittica"
        case .stairClimbing: return "Scale"
        case .rowing: return "Remo"
        case .mindAndBody: return "Mente e corpo"
        case .mixedCardio: return "Cardio misto"
        case .coreTraining: return "Core"
        case .flexibility: return "Flessibilità"
        case .cooldown: return "Defaticamento"
        case .preparationAndRecovery: return "Recupero"
        case .crossTraining: return "Cross training"
        case .soccer: return "Calcio"
        case .tennis: return "Tennis"
        case .basketball: return "Basket"
        case .other: return "Allenamento"
        @unknown default: return "Allenamento"
        }
    }

    @available(iOS 14.0, *)
    static func mapECGClassification(_ classification: HKElectrocardiogram.Classification) -> String {
        switch classification {
        case .sinusRhythm: return "Ritmo sinusale"
        case .atrialFibrillation: return "Fibrillazione atriale"
        case .inconclusiveHighHeartRate: return "Inconclusivo (frequenza alta)"
        case .inconclusiveLowHeartRate: return "Inconclusivo (frequenza bassa)"
        case .inconclusivePoorReading: return "Inconclusivo (lettura scarsa)"
        case .unrecognized: return "Non riconosciuto"
        case .notSet: return "Non impostato"
        @unknown default: return "Sconosciuto"
        }
    }

    // MARK: - Blood type

    static func mapBloodType(_ type: HKBloodType) -> String? {
        switch type {
        case .aPositive:  return "A+"
        case .aNegative:  return "A-"
        case .bPositive:  return "B+"
        case .bNegative:  return "B-"
        case .abPositive: return "AB+"
        case .abNegative: return "AB-"
        case .oPositive:  return "O+"
        case .oNegative:  return "O-"
        case .notSet:
            return nil
        @unknown default:
            return nil
        }
    }
}

// MARK: - Pressione per la misurazione guidata

/// Una misura di pressione trovata in Apple Salute (per esempio scritta da
/// Health Mate dopo una misura col Withings BPM Connect).
struct KBHealthBloodPressureSample: Equatable {
    let id: UUID
    let systolic: Int
    let diastolic: Int
    let pulse: Int?
    let measuredAt: Date
    let sourceName: String
}

extension KBHealthKitService {

    private var bloodPressureReadTypes: Set<HKObjectType> {
        var types = Set<HKObjectType>()
        if let sys = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic) { types.insert(sys) }
        if let dia = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic) { types.insert(dia) }
        if let heart = HKQuantityType.quantityType(forIdentifier: .heartRate) { types.insert(heart) }
        return types
    }

    /// Chiede la lettura di pressione e battito. Va chiamata da un gesto
    /// esplicito (l'avvio della sessione): se i tipi sono già stati decisi
    /// HealthKit non mostra niente. HealthKit non dice se la lettura è stata
    /// concessa: se è negata, le query tornano semplicemente vuote.
    func requestBloodPressureAuthorization() async -> Bool {
        guard isAvailable else { return false }
        do {
            try await store.requestAuthorization(toShare: [], read: bloodPressureReadTypes)
            return true
        } catch {
            KBLog.sync.kbError("requestBloodPressureAuthorization FAIL err=\(error.localizedDescription)")
            return false
        }
    }

    /// Misure di pressione con l'orario di misura dopo `since`, dalla più recente.
    /// Sistolica e diastolica arrivano come correlazione `bloodPressure`, così
    /// la coppia è sempre quella giusta; il battito è il campione più vicino
    /// entro un minuto (Health Mate lo scrive con lo stesso orario).
    func bloodPressureSamples(since: Date) async -> [KBHealthBloodPressureSample] {
        guard isAvailable,
              let corrType = HKCorrelationType.correlationType(forIdentifier: .bloodPressure),
              let sysType = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic),
              let diaType = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic)
        else { return [] }

        let predicate = HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        let sort = [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]
        let correlations: [HKCorrelation] = await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: corrType, predicate: predicate, limit: 10, sortDescriptors: sort) { _, samples, _ in
                continuation.resume(returning: samples as? [HKCorrelation] ?? [])
            }
            store.execute(query)
        }
        guard !correlations.isEmpty else { return [] }

        let mmHg = HKUnit.millimeterOfMercury()
        let pulses = await heartRates(from: since.addingTimeInterval(-60))
        return correlations.compactMap { corr in
            guard let s = corr.objects(for: sysType).first as? HKQuantitySample,
                  let d = corr.objects(for: diaType).first as? HKQuantitySample else { return nil }
            let at = corr.startDate
            let pulse = pulses
                .filter { abs($0.date.timeIntervalSince(at)) <= 60 }
                .min { abs($0.date.timeIntervalSince(at)) < abs($1.date.timeIntervalSince(at)) }
            return KBHealthBloodPressureSample(
                id: corr.uuid,
                systolic: Int(s.quantity.doubleValue(for: mmHg).rounded()),
                diastolic: Int(d.quantity.doubleValue(for: mmHg).rounded()),
                pulse: pulse.map { Int($0.value.rounded()) },
                measuredAt: at,
                sourceName: corr.sourceRevision.source.name
            )
        }
    }

    /// Tutte le misure di pressione dopo `since`, per l'importazione automatica:
    /// senza limite di numero e senza battito, che si cerca solo per quelle da
    /// scrivere (`heartRate(near:)`): con un orologio al polso i campioni di un
    /// mese sono decine di migliaia.
    func bloodPressureHistory(since: Date) async -> [KBHealthBloodPressureSample] {
        guard isAvailable,
              let corrType = HKCorrelationType.correlationType(forIdentifier: .bloodPressure),
              let sysType = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic),
              let diaType = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic)
        else { return [] }

        let predicate = HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        let correlations: [HKCorrelation] = await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: corrType, predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                continuation.resume(returning: samples as? [HKCorrelation] ?? [])
            }
            store.execute(query)
        }
        let mmHg = HKUnit.millimeterOfMercury()
        return correlations.compactMap { corr in
            guard let s = corr.objects(for: sysType).first as? HKQuantitySample,
                  let d = corr.objects(for: diaType).first as? HKQuantitySample else { return nil }
            return KBHealthBloodPressureSample(
                id: corr.uuid,
                systolic: Int(s.quantity.doubleValue(for: mmHg).rounded()),
                diastolic: Int(d.quantity.doubleValue(for: mmHg).rounded()),
                pulse: nil,
                measuredAt: corr.startDate,
                sourceName: corr.sourceRevision.source.name
            )
        }
    }

    /// Il battito più vicino a `date`, entro un minuto.
    func heartRate(near date: Date) async -> Int? {
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return nil }
        let unit = HKUnit.count().unitDivided(by: .minute())
        let predicate = HKQuery.predicateForSamples(
            withStart: date.addingTimeInterval(-60), end: date.addingTimeInterval(61), options: [])
        let samples: [HKQuantitySample] = await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, _ in
                continuation.resume(returning: samples as? [HKQuantitySample] ?? [])
            }
            store.execute(query)
        }
        return samples
            .filter { abs($0.startDate.timeIntervalSince(date)) <= 60 }
            .min { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }
            .map { Int($0.quantity.doubleValue(for: unit).rounded()) }
    }

    private func heartRates(from start: Date) async -> [QuantityPoint] {
        guard let type = HKQuantityType.quantityType(forIdentifier: .heartRate) else { return [] }
        let unit = HKUnit.count().unitDivided(by: .minute())
        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: .strictStartDate)
        return await withCheckedContinuation { continuation in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: 50, sortDescriptors: nil) { _, samples, _ in
                let points = (samples as? [HKQuantitySample] ?? []).map {
                    QuantityPoint(value: $0.quantity.doubleValue(for: unit), date: $0.startDate)
                }
                continuation.resume(returning: points)
            }
            store.execute(query)
        }
    }
}
