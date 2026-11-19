//
//  BloodPressureEntryEditView.swift
//  KidBox
//
//  Inserimento e modifica di una misurazione: una o più letture ravvicinate,
//  data e ora, note. La media si aggiorna mentre si compila.
//

import SwiftUI
import SwiftData

// MARK: - Rotelle Sys / Dia + frequenza

/// Valori con le rotelle: sistolica a sinistra, diastolica a destra, sotto la frequenza.
struct BPReadingWheel: View {

    @Binding var systolic: Int
    @Binding var diastolic: Int
    @Binding var pulse: Int?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 0) {
                wheel(selection: $systolic, range: 60...260, caption: "Sys")
                wheel(selection: $diastolic, range: 30...160, caption: "Dia")
            }
            .frame(height: 132)

            HStack {
                Text("Frequenza cardiaca")
                    .font(.subheadline)
                Spacer()
                if let value = pulse {
                    Stepper(value: Binding(get: { value }, set: { pulse = $0 }), in: 30...220) {
                        Text(verbatim: "\(value)")
                            .font(.body.monospacedDigit().weight(.semibold))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                    .fixedSize()
                    Button {
                        pulse = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Rimuovi la frequenza"))
                } else {
                    Button("Aggiungi") { pulse = 70 }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    private func wheel(selection: Binding<Int>, range: ClosedRange<Int>, caption: String) -> some View {
        HStack(spacing: 4) {
            Picker(selection: selection) {
                ForEach(Array(range), id: \.self) { v in
                    Text(verbatim: "\(v)").tag(v)
                }
            } label: { EmptyView() }
            .pickerStyle(.wheel)
            .labelsHidden()
            Text(verbatim: caption)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .leading)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Form

struct BloodPressureEntryEditView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let familyId: String
    let childId: String
    /// `nil` = nuova misurazione.
    let entry: KBBloodPressureEntry?

    struct Row: Identifiable {
        let id = UUID()
        var systolic: Int
        var diastolic: Int
        var pulse: Int?
    }

    @State private var rows: [Row] = []
    @State private var date = Date()
    @State private var notes = ""
    @State private var confirmDelete = false

    private var average: (systolic: Int, diastolic: Int, pulse: Int?)? {
        BPReadings.average(rows.map { BPReading(systolic: $0.systolic, diastolic: $0.diastolic, pulse: $0.pulse) })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        readingCard(index: index, row: row)
                    }

                    Button {
                        let last = rows.last
                        withAnimation {
                            rows.append(Row(systolic: last?.systolic ?? 120,
                                            diastolic: last?.diastolic ?? 80,
                                            pulse: last?.pulse))
                        }
                    } label: {
                        Label("Aggiungi una misurazione ravvicinata", systemImage: "plus.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.tint.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(KBTheme.tint)

                    if rows.count > 1, let avg = average {
                        averageCard(avg)
                    }

                    VStack(spacing: 0) {
                        DatePicker("Data", selection: $date, in: ...Date().addingTimeInterval(60))
                            .padding(.vertical, 6)
                        Divider()
                        TextField("Note (facoltative)", text: $notes, axis: .vertical)
                            .lineLimit(1...4)
                            .padding(.vertical, 10)
                    }
                    .padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))

                    if entry != nil {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Text("Elimina misurazione").frame(maxWidth: .infinity)
                        }
                        .padding(.top, 8)
                    }
                }
                .padding(16)
            }
            .background(KBTheme.background(colorScheme).ignoresSafeArea())
            .navigationTitle(entry == nil ? LocalizedStringKey("Nuova misurazione") : LocalizedStringKey("Misurazione"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annulla") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salva") { save() }
                        .disabled(rows.isEmpty)
                }
            }
            .confirmationDialog("Eliminare questa misurazione?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Elimina", role: .destructive) {
                    if let entry { BloodPressureRepository.delete(entry, context: modelContext) }
                    dismiss()
                }
                Button("Annulla", role: .cancel) { }
            } message: {
                Text("Verrà rimossa da tutti i dispositivi.")
            }
        }
        .onAppear(perform: load)
    }

    // MARK: Pezzi

    private func readingCard(index: Int, row: Row) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text("Misurazione \(index + 1)")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(verbatim: "\(row.systolic)/\(row.diastolic)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if rows.count > 1 {
                    Button {
                        withAnimation { rows.removeAll { $0.id == row.id } }
                    } label: {
                        Image(systemName: "trash").foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Rimuovi misurazione"))
                }
            }
            BPReadingWheel(
                systolic: binding(row.id, \.systolic),
                diastolic: binding(row.id, \.diastolic),
                pulse: Binding(
                    get: { rows.first { $0.id == row.id }?.pulse },
                    set: { new in if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i].pulse = new } }
                )
            )
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
    }

    private func binding(_ id: UUID, _ keyPath: WritableKeyPath<Row, Int>) -> Binding<Int> {
        Binding(
            get: { rows.first { $0.id == id }?[keyPath: keyPath] ?? 0 },
            set: { new in if let i = rows.firstIndex(where: { $0.id == id }) { rows[i][keyPath: keyPath] = new } }
        )
    }

    private func averageCard(_ avg: (systolic: Int, diastolic: Int, pulse: Int?)) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Media di \(rows.count) misurazioni")
                    .font(.caption).foregroundStyle(.secondary)
                Text(verbatim: "\(avg.systolic)/\(avg.diastolic) mmHg")
                    .font(.title3.bold().monospacedDigit())
            }
            Spacer()
            if let pulse = avg.pulse {
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Battito").font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: "\(pulse)").font(.title3.bold().monospacedDigit())
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.tint.opacity(0.12)))
    }

    // MARK: Load / save

    private func load() {
        guard rows.isEmpty else { return }
        if let entry {
            rows = entry.readings.map { Row(systolic: $0.systolic, diastolic: $0.diastolic, pulse: $0.pulse) }
            date = entry.measuredAt
            notes = entry.notes ?? ""
        }
        if rows.isEmpty {
            // Come punto di partenza, l'ultima misurazione di questa persona.
            let cid = childId
            var descriptor = FetchDescriptor<KBBloodPressureEntry>(
                predicate: #Predicate { $0.childId == cid && $0.isDeleted == false },
                sortBy: [SortDescriptor(\.measuredAt, order: .reverse)]
            )
            descriptor.fetchLimit = 1
            let last = (try? modelContext.fetch(descriptor))?.first
            rows = [Row(systolic: last?.avgSystolic ?? 120, diastolic: last?.avgDiastolic ?? 80, pulse: last?.avgPulse)]
        }
    }

    private func save() {
        let readings = rows.map { BPReading(systolic: $0.systolic, diastolic: $0.diastolic, pulse: $0.pulse) }
        if let entry {
            BloodPressureRepository.update(entry, measuredAt: date, readings: readings, notes: notes, context: modelContext)
        } else {
            BloodPressureRepository.createEntry(
                familyId: familyId, childId: childId, measuredAt: date,
                readings: readings, notes: notes, planId: nil, context: modelContext
            )
        }
        dismiss()
    }
}
