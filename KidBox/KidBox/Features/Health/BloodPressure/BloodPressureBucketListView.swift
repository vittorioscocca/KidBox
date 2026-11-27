//
//  BloodPressureBucketListView.swift
//  KidBox
//
//  La lista delle misurazioni di un punto del grafico (un giorno, o un mese
//  nella vista Anno): si apre toccando il tooltip del grafico.
//

import SwiftUI
import SwiftData

/// Cosa aprire: solo valori, così la destinazione si ricarica da sola dai dati
/// locali e una modifica o una cancellazione si vede subito.
struct BPBucketListRoute: Hashable {
    let title: String
    let start: Date
    let end: Date
}

struct BloodPressureBucketListView: View {

    @Environment(\.colorScheme) private var colorScheme

    let familyId: String
    let childId: String
    let route: BPBucketListRoute
    let colorsByCategory: Bool

    @Query private var entries: [KBBloodPressureEntry]
    @State private var editing: KBBloodPressureEntry?

    init(familyId: String, childId: String, route: BPBucketListRoute, colorsByCategory: Bool) {
        self.familyId = familyId
        self.childId = childId
        self.route = route
        self.colorsByCategory = colorsByCategory
        let fid = familyId
        let cid = childId
        let start = route.start
        let end = route.end
        _entries = Query(
            filter: #Predicate<KBBloodPressureEntry> {
                $0.familyId == fid && $0.childId == cid && $0.isDeleted == false
                    && $0.measuredAt >= start && $0.measuredAt < end
            },
            sort: \.measuredAt, order: .reverse
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: route.title)
                    .font(.largeTitle.bold())
                    .padding(.top, 8)
                    .padding(.bottom, 12)

                if entries.isEmpty {
                    Text("Nessuna misurazione in questo periodo")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 20)
                } else {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        row(entry)
                        if index < entries.count - 1 { Divider() }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 40)
        }
        .background(KBTheme.background(colorScheme).ignoresSafeArea())
        .navigationTitle("Pressione")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editing) { entry in
            BloodPressureEntryEditView(familyId: familyId, childId: childId, entry: entry)
        }
    }

    private func row(_ entry: KBBloodPressureEntry) -> some View {
        Button { editing = entry } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.measuredAt, format: .dateTime.day().month(.abbreviated).year().hour().minute().locale(kbDeviceLocale()))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Circle()
                        .fill(colorsByCategory ? entry.category.color : KBTheme.tint)
                        .frame(width: 14, height: 14)
                    Text(verbatim: "\(entry.avgSystolic)/\(entry.avgDiastolic) mmHg")
                        .font(.title3.weight(.semibold).monospacedDigit())
                    Spacer()
                    if let pulse = entry.avgPulse {
                        Text(verbatim: "\(pulse) bpm")
                            .font(.title3.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                if entry.readings.count > 1 {
                    Text("Media di \(entry.readings.count) misurazioni")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let note = entry.notes, !note.isEmpty {
                    Text(verbatim: note)
                        .font(.subheadline).italic()
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
