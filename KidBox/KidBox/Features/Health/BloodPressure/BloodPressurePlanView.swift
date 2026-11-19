//
//  BloodPressurePlanView.swift
//  KidBox
//
//  Programma di misurazione: per quanto tempo, quante letture per sessione
//  (2 o 3, su cui si calcola la media) e a che ore ricordarlo.
//

import SwiftUI
import SwiftData

extension BPPlanDuration {
    var title: LocalizedStringKey {
        switch self {
        case .week:     return "1 settimana"
        case .month:    return "1 mese"
        case .year:     return "1 anno"
        case .twoYears: return "2 anni"
        case .forever:  return "Per sempre"
        }
    }
}

struct BloodPressurePlanView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let familyId: String
    let childId: String
    let subjectName: String
    /// `nil` = nuovo programma.
    let plan: KBBloodPressurePlan?

    @State private var duration: BPPlanDuration = .week
    @State private var readingsPerSession = 3
    @State private var reminderOn = true
    @State private var times: [Date] = []
    @State private var confirmEnd = false

    private let maxTimes = 6

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if plan == nil {
                        Picker("Durata", selection: $duration) {
                            ForEach(BPPlanDuration.allCases, id: \.self) { d in
                                Text(d.title).tag(d)
                            }
                        }
                    } else {
                        LabeledContent("Durata") { Text(duration.title) }
                        if let end = plan?.endDate {
                            LabeledContent("Fino al") {
                                Text(end.addingTimeInterval(-1), format: .dateTime.day().month().year().locale(kbDeviceLocale()))
                            }
                        }
                    }
                } footer: {
                    if plan != nil {
                        Text("La durata non si cambia: per un'altra durata crea un nuovo programma.")
                    }
                }

                Section {
                    Picker("Misurazioni per sessione", selection: $readingsPerSession) {
                        Text(verbatim: "2").tag(2)
                        Text(verbatim: "3").tag(3)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Misurazioni per sessione")
                } footer: {
                    Text("Ogni sessione parte con 4 minuti di riposo da seduti; poi le misurazioni sono distanziate da 2 minuti di pausa e il valore salvato è la loro media.")
                }

                Section {
                    Toggle("Promemoria", isOn: $reminderOn.animation())
                    if reminderOn {
                        ForEach(times.indices, id: \.self) { i in
                            HStack {
                                DatePicker(selection: $times[i], displayedComponents: .hourAndMinute) {
                                    Text("Orario \(i + 1)")
                                }
                                if times.count > 1 {
                                    Button {
                                        withAnimation { _ = times.remove(at: i) }
                                    } label: {
                                        Image(systemName: "minus.circle.fill").foregroundStyle(.red)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text("Rimuovi orario"))
                                }
                            }
                        }
                        if times.count < maxTimes {
                            Button {
                                withAnimation { times.append(nextSuggestedTime()) }
                            } label: {
                                Label("Aggiungi orario", systemImage: "plus.circle.fill")
                            }
                        }
                    }
                } header: {
                    Text("Promemoria")
                } footer: {
                    if reminderOn {
                        Text("I promemoria sono urgenti: suonano come una sveglia, anche in silenzioso, su questo dispositivo. «Misura ora» apre la misurazione guidata.")
                    }
                }

                if plan != nil {
                    Section {
                        Button(role: .destructive) { confirmEnd = true } label: {
                            Text("Termina programma")
                        }
                    }
                }
            }
            .navigationTitle(plan == nil ? LocalizedStringKey("Nuovo programma") : LocalizedStringKey("Programma"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annulla") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salva") { save() }
                        .disabled(reminderOn && times.isEmpty)
                }
            }
            .confirmationDialog("Terminare il programma?", isPresented: $confirmEnd, titleVisibility: .visible) {
                Button("Termina", role: .destructive) {
                    if let plan { BloodPressureRepository.endPlan(plan, context: modelContext) }
                    dismiss()
                }
                Button("Annulla", role: .cancel) { }
            } message: {
                Text("I promemoria si spengono. Le misurazioni già registrate restano.")
            }
        }
        .onAppear(perform: load)
    }

    // MARK: Load / save

    private func load() {
        guard times.isEmpty else { return }
        if let plan {
            duration = plan.duration
            readingsPerSession = plan.readingsPerSession
            reminderOn = plan.reminderOn
            times = plan.reminderMinutes.sorted().map(date(forMinutes:))
        }
        if times.isEmpty {
            times = [8 * 60, 20 * 60].map(date(forMinutes:))
        }
    }

    private func save() {
        let minutes = Array(Set(times.map(minutes(of:)))).sorted()
        if let plan {
            BloodPressureRepository.updatePlan(
                plan,
                readingsPerSession: readingsPerSession,
                reminderMinutes: minutes,
                reminderOn: reminderOn,
                subjectName: subjectName,
                context: modelContext
            )
        } else {
            BloodPressureRepository.createPlan(
                familyId: familyId,
                childId: childId,
                duration: duration,
                readingsPerSession: readingsPerSession,
                reminderMinutes: minutes,
                reminderOn: reminderOn,
                subjectName: subjectName,
                context: modelContext
            )
        }
        dismiss()
    }

    // MARK: Util

    private func date(forMinutes m: Int) -> Date {
        Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
    }

    private func minutes(of date: Date) -> Int {
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        return (c.hour ?? 0) * 60 + (c.minute ?? 0)
    }

    /// Un orario nuovo a quattro ore dall'ultimo, per non partire da mezzanotte.
    private func nextSuggestedTime() -> Date {
        let last = times.map(minutes(of:)).max() ?? 8 * 60
        return date(forMinutes: min(last + 4 * 60, 23 * 60))
    }
}
