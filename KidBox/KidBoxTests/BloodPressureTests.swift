//
//  BloodPressureTests.swift
//  KidBox
//

import XCTest
@testable import KidBox

final class BloodPressureTests: XCTestCase {

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        Calendar.current.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    private func entry(_ at: Date, _ readings: [(Int, Int, Int?)]) -> KBBloodPressureEntry {
        KBBloodPressureEntry(
            familyId: "f", childId: "c", measuredAt: at,
            readings: readings.map { BPReading(systolic: $0.0, diastolic: $0.1, pulse: $0.2) }
        )
    }

    // MARK: Media

    func testAverageOfThreeReadingsIsRounded() {
        let avg = BPReadings.average([
            BPReading(systolic: 120, diastolic: 80, pulse: 60),
            BPReading(systolic: 125, diastolic: 82, pulse: 64),
            BPReading(systolic: 118, diastolic: 79, pulse: nil),
        ])
        XCTAssertEqual(avg?.systolic, 121)   // 363/3
        XCTAssertEqual(avg?.diastolic, 80)   // 241/3 = 80.33
        XCTAssertEqual(avg?.pulse, 62)       // solo le letture con battito
    }

    func testAverageOfNothingIsNil() {
        XCTAssertNil(BPReadings.average([]))
    }

    func testEntryStoresAveragesAndRoundTripsReadings() {
        let e = entry(date(2026, 11, 19), [(140, 90, 70), (130, 86, 66)])
        XCTAssertEqual(e.avgSystolic, 135)
        XCTAssertEqual(e.avgDiastolic, 88)
        XCTAssertEqual(e.readings.count, 2)
        XCTAssertEqual(e.readings[0].systolic, 140)
        e.setReadings([BPReading(systolic: 110, diastolic: 70)])
        XCTAssertEqual(e.avgSystolic, 110)
        XCTAssertNil(e.avgPulse)
    }

    // MARK: Fasce

    func testCategories() {
        XCTAssertEqual(BPCategory.of(systolic: 118, diastolic: 76), .normal)
        XCTAssertEqual(BPCategory.of(systolic: 141, diastolic: 92), .elevated)
        XCTAssertEqual(BPCategory.of(systolic: 128, diastolic: 88), .elevated)   // basta la diastolica
        XCTAssertEqual(BPCategory.of(systolic: 165, diastolic: 95), .high)
        XCTAssertEqual(BPCategory.of(systolic: 130, diastolic: 101), .high)
        XCTAssertEqual(BPCategory.of(systolic: 88, diastolic: 58), .low)
    }

    // MARK: Programma

    func testPlanEndDates() {
        let start = date(2026, 11, 19, 15)
        let day = Calendar.current.startOfDay(for: start)
        XCTAssertEqual(BPPlanDuration.week.endDate(from: start), Calendar.current.date(byAdding: .day, value: 7, to: day))
        XCTAssertEqual(BPPlanDuration.twoYears.endDate(from: start), Calendar.current.date(byAdding: .year, value: 2, to: day))
        XCTAssertNil(BPPlanDuration.forever.endDate(from: start))
    }

    func testPlanRunningWindow() {
        let plan = KBBloodPressurePlan(familyId: "f", childId: "c", duration: .week, startDate: Date())
        XCTAssertTrue(plan.isRunning())
        XCTAssertFalse(plan.isRunning(at: Date().addingTimeInterval(8 * 24 * 3600)))
        plan.isActive = false
        XCTAssertFalse(plan.isRunning())
    }

    func testSessionsTodayCountsOnlyThisPlan() {
        let plan = KBBloodPressurePlan(familyId: "f", childId: "c")
        let mine = entry(Date(), [(120, 80, nil)]); mine.planId = plan.id
        let other = entry(Date(), [(120, 80, nil)]); other.planId = "altro"
        let old = entry(Date().addingTimeInterval(-3 * 24 * 3600), [(120, 80, nil)]); old.planId = plan.id
        XCTAssertEqual(BloodPressureStats.sessionsToday(plan: plan, entries: [mine, other, old]), 1)
    }

    // MARK: Periodi e bucket

    func testWeekHasSevenBucketsAndGroupsByDay() {
        let now = date(2026, 6, 10)
        let interval = BloodPressureStats.interval(for: .week, offset: 0, now: now)
        let e1 = entry(date(2026, 6, 10, 8), [(120, 80, nil)])
        let e2 = entry(date(2026, 6, 10, 20), [(130, 84, nil)])
        let list = BloodPressureStats.entries([e1, e2], in: interval)
        XCTAssertEqual(list.count, 2)
        let buckets = BloodPressureStats.buckets(for: .week, interval: interval, entries: list)
        XCTAssertEqual(buckets.count, 7)
        let filled = buckets.filter { !$0.isEmpty }
        XCTAssertEqual(filled.count, 1)
        XCTAssertEqual(filled[0].sysMax, 130)
        XCTAssertEqual(filled[0].sysMin, 120)
    }

    func testMonthAndYearBuckets() {
        let now = date(2026, 2, 10)
        let month = BloodPressureStats.interval(for: .month, offset: 0, now: now)
        XCTAssertEqual(BloodPressureStats.buckets(for: .month, interval: month, entries: []).count, 28)
        let year = BloodPressureStats.interval(for: .year, offset: 0, now: now)
        XCTAssertEqual(BloodPressureStats.buckets(for: .year, interval: year, entries: []).count, 12)
    }

    func testOffsetMovesBackwards() {
        let now = date(2026, 6, 10)
        let cur = BloodPressureStats.interval(for: .month, offset: 0, now: now)
        let prev = BloodPressureStats.interval(for: .month, offset: -1, now: now)
        XCTAssertEqual(prev.end, cur.start)
    }

    func testSummaryPicksExtremes() {
        let a = entry(date(2026, 6, 1), [(110, 70, 60)])
        let b = entry(date(2026, 6, 2), [(141, 92, 80)])
        let c = entry(date(2026, 6, 3), [(125, 95, nil)])
        let s = BloodPressureStats.summary([a, b, c])
        XCTAssertEqual(s?.maxSystolic.avgSystolic, 141)
        XCTAssertEqual(s?.maxDiastolic.avgDiastolic, 95)
        XCTAssertEqual(s?.minSystolic.avgSystolic, 110)
        XCTAssertEqual(s?.avgSystolic, 125)
        XCTAssertEqual(s?.avgPulse, 70)
        XCTAssertNil(BloodPressureStats.summary([]))
    }

    func testDeletedEntriesAreIgnored() {
        let now = date(2026, 6, 10)
        let interval = BloodPressureStats.interval(for: .week, offset: 0, now: now)
        let e = entry(now, [(120, 80, nil)]); e.isDeleted = true
        XCTAssertTrue(BloodPressureStats.entries([e], in: interval).isEmpty)
    }

    // MARK: Contesto AI

    func testProtocolTimes() {
        XCTAssertEqual(BloodPressureProtocol.restSeconds, 300)
        XCTAssertEqual(BloodPressureProtocol.gapSeconds, 60)
    }

    func testAIContextEmptyWithoutDataOrPlan() {
        XCTAssertTrue(BloodPressureAIContext.lines(entries: [], plan: nil, isAdult: true).isEmpty)
    }

    func testAIContextSummarisesAdultData() {
        let now = date(2026, 6, 20)
        let recent1 = entry(date(2026, 6, 19, 8), [(140, 90, 70), (136, 88, 68), (138, 89, nil)])
        let recent2 = entry(date(2026, 6, 10, 8), [(120, 80, 60)])
        let older = entry(date(2026, 5, 20, 8), [(110, 70, nil)])
        let older2 = entry(date(2026, 5, 15, 8), [(112, 72, nil)])
        let gone = entry(date(2026, 6, 18, 8), [(200, 120, nil)]); gone.isDeleted = true
        let text = BloodPressureAIContext.lines(
            entries: [recent1, recent2, older, older2, gone], plan: nil, isAdult: true, now: now
        ).joined(separator: "\n")
        XCTAssertTrue(text.contains("PRESSIONE SANGUIGNA (4 misurazioni)"), text)
        XCTAssertTrue(text.contains("138/89"), text)               // media dell'ultima: 138/89
        XCTAssertTrue(text.contains("media di 3 letture"), text)
        XCTAssertTrue(text.contains("Andamento"), text)            // 2 + 2 misurazioni nelle due finestre
        XCTAssertTrue(text.contains("Fascia indicativa"), text)
        XCTAssertFalse(text.contains("200/120"), text)             // cancellata
    }

    func testAIContextWarnsAboutAdultThresholdsForChildren() {
        let e = entry(Date(), [(100, 60, nil)])
        let text = BloodPressureAIContext.lines(entries: [e], plan: nil, isAdult: false).joined(separator: "\n")
        XCTAssertTrue(text.contains("minore"))
        XCTAssertFalse(text.contains("Fascia indicativa"))
    }

    func testAIContextMentionsActivePlanAndLimitsRecent() {
        let plan = KBBloodPressurePlan(familyId: "f", childId: "c", duration: .month, readingsPerSession: 2,
                                       reminderMinutes: [480, 1200])
        let list = (0..<10).map { entry(Date().addingTimeInterval(-Double($0) * 3600), [(120 + $0, 80, nil)]) }
        let text = BloodPressureAIContext.lines(entries: list, plan: plan, isAdult: true, maxRecent: 3)
            .joined(separator: "\n")
        XCTAssertTrue(text.contains("2 letture per sessione"), text)
        XCTAssertTrue(text.contains("08:00, 20:00"), text)
        XCTAssertTrue(text.contains("altre 7 misurazioni"), text)
        XCTAssertTrue(text.contains("5 minuti di riposo"), text)      // dal protocollo, non scritto a mano
        XCTAssertTrue(text.contains("a 1 minuto l'una"), text)
    }

    // MARK: Promemoria

    func testUpcomingFireDatesRespectEndAndOrder() {
        let cal = Calendar.current
        let now = date(2026, 6, 10, 9)                       // le 08:00 di oggi sono già passate
        let plan = KBBloodPressurePlan(familyId: "f", childId: "c", duration: .week,
                                       startDate: now, readingsPerSession: 3, reminderMinutes: [20 * 60, 8 * 60])
        let fires = BloodPressureStats.upcomingFireDates(for: plan, now: now, limit: 100)
        // oggi solo le 20:00, poi 6 giorni × 2: la settimana finisce a mezzanotte del 17
        XCTAssertEqual(fires.count, 13)
        XCTAssertEqual(fires.first, cal.date(bySettingHour: 20, minute: 0, second: 0, of: now))
        XCTAssertTrue(fires == fires.sorted())
        XCTAssertTrue(fires.allSatisfy { $0 < plan.endDate! })
    }

    func testUpcomingFireDatesForeverIsCappedByLimit() {
        let now = date(2026, 6, 10, 9)
        let plan = KBBloodPressurePlan(familyId: "f", childId: "c", duration: .forever,
                                       startDate: now, reminderMinutes: [8 * 60, 20 * 60])
        XCTAssertEqual(BloodPressureStats.upcomingFireDates(for: plan, now: now, limit: 12).count, 12)
    }

    func testUpcomingFireDatesEmptyWhenOffOrClosed() {
        let now = date(2026, 6, 10, 9)
        let off = KBBloodPressurePlan(familyId: "f", childId: "c", startDate: now, reminderOn: false)
        XCTAssertTrue(BloodPressureStats.upcomingFireDates(for: off, now: now).isEmpty)
        let closed = KBBloodPressurePlan(familyId: "f", childId: "c", startDate: now, isActive: false)
        XCTAssertTrue(BloodPressureStats.upcomingFireDates(for: closed, now: now).isEmpty)
    }

    // MARK: Tooltip e lista del grafico

    func testBucketTitlesAndIntervals() {
        let now = date(2026, 6, 10)
        let year = BloodPressureStats.interval(for: .year, offset: 0, now: now)
        let yb = BloodPressureStats.buckets(for: .year, interval: year, entries: [])
        let june = yb[5]
        XCTAssertEqual(june.tooltipTitle, "Giugno")
        XCTAssertEqual(june.listTitle, "Giugno 2026")
        XCTAssertEqual(june.interval.start, date(2026, 6, 1, 0))
        XCTAssertEqual(june.interval.end, date(2026, 7, 1, 0))

        let month = BloodPressureStats.interval(for: .month, offset: 0, now: now)
        let day = BloodPressureStats.buckets(for: .month, interval: month, entries: [])[9]
        XCTAssertEqual(day.listTitle, "10 giugno 2026")
        XCTAssertEqual(day.interval.end.timeIntervalSince(day.interval.start), 24 * 3600)
    }

    func testBucketIntervalContainsItsEntries() {
        let now = date(2026, 6, 10)
        let year = BloodPressureStats.interval(for: .year, offset: 0, now: now)
        let e = entry(date(2026, 6, 30, 23), [(120, 80, nil)])
        let yb = BloodPressureStats.buckets(for: .year, interval: year, entries: [e])
        let june = yb[5]
        XCTAssertEqual(june.entries.count, 1)
        XCTAssertTrue(june.interval.contains(e.measuredAt))
        XCTAssertFalse(yb[6].interval.contains(e.measuredAt))
    }

    // MARK: Importazione da Apple Salute

    private typealias Import = BloodPressureHealthImport

    private func sample(_ id: String, _ minutes: Double, _ sys: Int = 120, _ dia: Int = 80) -> Import.Sample {
        .init(id: id, systolic: sys, diastolic: dia, pulse: 60,
              measuredAt: date(2026, 11, 27, 8).addingTimeInterval(minutes * 60))
    }

    private func logged(_ id: String, _ minutes: Double, _ sys: Int = 140, _ dia: Int = 90,
                        deleted: Bool = false) -> Import.Existing {
        .init(id: id, measuredAt: date(2026, 11, 27, 8).addingTimeInterval(minutes * 60),
              readings: [BPReading(systolic: sys, diastolic: dia)], isDeleted: deleted)
    }

    func testImportGroupsCloseSamplesAndIsIdempotent() {
        let samples = [sample("c", 200), sample("a", 0), sample("b", 3)]
        let plan = Import.plan(samples: samples, ledger: [:], existing: [])
        XCTAssertEqual(plan.creates.map { $0.samples.map(\.id) }, [["a", "b"], ["c"]])
        XCTAssertEqual(plan.creates.first?.id, "AH-a")
        let again = Import.plan(samples: samples, ledger: plan.handled,
                                existing: [logged("AH-a", 0), logged("AH-c", 200)])
        XCTAssertEqual(again, Import.Plan())
    }

    func testImportAppendsLaterSamplesOfTheSameSitting() {
        let first = Import.plan(samples: [sample("a", 0)], ledger: [:], existing: [])
        let later = Import.plan(samples: [sample("a", 0), sample("b", 2)],
                                ledger: first.handled, existing: [logged("AH-a", 0)])
        XCTAssertTrue(later.creates.isEmpty)
        XCTAssertEqual(later.appends.map(\.entryId), ["AH-a"])
        XCTAssertEqual(later.appends.first?.samples.map(\.id), ["b"])
    }

    func testImportNeverBringsBackADeletedMeasurement() {
        let deleted = [logged("AH-a", 0, deleted: true)]
        // Stesso dispositivo, anche con una misura nuova della seduta.
        let same = Import.plan(samples: [sample("a", 0), sample("b", 2)], ledger: ["a": "AH-a"], existing: deleted)
        XCTAssertTrue(same.creates.isEmpty && same.appends.isEmpty)
        // App reinstallata: il registro è vuoto, resta la cancellata sul server.
        XCTAssertTrue(Import.plan(samples: [sample("a", 0)], ledger: [:], existing: deleted).creates.isEmpty)
    }

    func testImportSkipsWhatTheDiaryAlreadyHas() {
        // Misurazione guidata: l'ora è quella in cui si è digitato.
        let guided = [logged("G", 1.5, 130, 85)]
        let samples = [sample("a", 0, 130, 85), sample("b", 4, 126, 83)]
        XCTAssertTrue(Import.plan(samples: samples, ledger: [:], existing: guided).creates.isEmpty)
        // Digitata 40 minuti dopo con gli stessi numeri; oltre un'ora è un'altra misura.
        XCTAssertTrue(Import.plan(samples: [sample("a", 0, 131, 86)], ledger: [:],
                                  existing: [logged("M", 40, 131, 86)]).creates.isEmpty)
        XCTAssertEqual(Import.plan(samples: [sample("a", 0, 131, 86)], ledger: [:],
                                   existing: [logged("M", 75, 131, 86)]).creates.count, 1)
    }

    func testImportKeepsTwoSittingsWithTheSameNumbers() {
        let first = Import.plan(samples: [sample("a", 0)], ledger: [:], existing: [])
        let second = Import.plan(samples: [sample("a", 0), sample("b", 30)], ledger: first.handled,
                                 existing: [logged("AH-a", 0, 120, 80)])
        XCTAssertEqual(second.creates.map(\.id), ["AH-b"])
    }
}
