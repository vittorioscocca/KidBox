//
//  VehicleDeadlineFormView.swift
//  KidBox
//

import SwiftUI
import SwiftData
import FirebaseAuth

/// Le quattro scadenze fisse del veicolo, più quella col nome libero.
enum VehicleDeadlineKind: String, CaseIterable, Identifiable {
    case insurance, revision, tax, service, custom

    var id: String { rawValue }

    static let fixed: [VehicleDeadlineKind] = [.insurance, .revision, .tax, .service]

    var title: LocalizedStringKey {
        switch self {
        case .insurance: return "Assicurazione"
        case .revision: return "Revisione"
        case .tax: return "Bollo"
        case .service: return "Prossimo tagliando"
        case .custom: return "Altra"
        }
    }

    /// Data già impostata sul veicolo; nil per `.custom`, che può averne molte.
    func date(of v: KBVehicle) -> Date? {
        switch self {
        case .insurance: return v.insuranceExpiryDate
        case .revision: return v.revisionExpiryDate
        case .tax: return v.taxExpiryDate
        case .service: return v.nextServiceDate
        case .custom: return nil
        }
    }

    fileprivate func setDate(_ date: Date?, on v: KBVehicle) {
        switch self {
        case .insurance: v.insuranceExpiryDate = date
        case .revision: v.revisionExpiryDate = date
        case .tax: v.taxExpiryDate = date
        case .service: v.nextServiceDate = date
        case .custom: break
        }
    }
}

/// Le scelte del menu «Ripeti».
private enum VehicleRepeatChoice: String, CaseIterable, Identifiable {
    case never, daily, weekly, monthly, yearly, custom

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .never: return "Non si ripete"
        case .daily: return "Ogni giorno"
        case .weekly: return "Ogni settimana"
        case .monthly: return "Ogni mese"
        case .yearly: return "Ogni anno"
        case .custom: return "Personalizzata"
        }
    }

    var presetUnit: VehicleDeadlineRecurrence.Unit? {
        switch self {
        case .daily: return .day
        case .weekly: return .week
        case .monthly: return .month
        case .yearly: return .year
        case .never, .custom: return nil
        }
    }

    init(_ rule: VehicleDeadlineRecurrence?) {
        guard let rule else { self = .never; return }
        guard rule.every == 1 else { self = .custom; return }
        switch rule.unit {
        case .day: self = .daily
        case .week: self = .weekly
        case .month: self = .monthly
        case .year: self = .yearly
        }
    }
}

private extension VehicleDeadlineRecurrence.Unit {
    var pickerTitle: LocalizedStringKey {
        switch self {
        case .day: return "Giorni"
        case .week: return "Settimane"
        case .month: return "Mesi"
        case .year: return "Anni"
        }
    }
}

/// Cosa apre il form: una scadenza nuova o una già scritta.
struct VehicleDeadlineTarget: Identifiable {
    let id = UUID()
    var kind: VehicleDeadlineKind
    var customId: String? = nil
    var isEditing: Bool = false
}

struct VehicleDeadlineFormView: View {
    let vehicle: KBVehicle
    let target: VehicleDeadlineTarget

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    @State private var kind: VehicleDeadlineKind
    @State private var name: String
    @State private var date: Date
    @State private var offsets: Set<Int>
    @State private var showDelete = false
    @State private var repeatChoice: VehicleRepeatChoice
    @State private var everyText: String
    @State private var unit: VehicleDeadlineRecurrence.Unit

    init(vehicle: KBVehicle, target: VehicleDeadlineTarget) {
        self.vehicle = vehicle
        self.target = target
        let custom = vehicle.customDeadlines.first { $0.id == target.customId }
        let initial = Self.values(of: target.kind, vehicle: vehicle, custom: custom)
        _kind = State(initialValue: target.kind)
        _name = State(initialValue: custom?.title ?? "")
        _date = State(initialValue: initial.date)
        _offsets = State(initialValue: initial.offsets)
        _repeatChoice = State(initialValue: VehicleRepeatChoice(initial.recurrence))
        _everyText = State(initialValue: String(initial.recurrence?.every ?? 2))
        _unit = State(initialValue: initial.recurrence?.unit ?? .month)
    }

    private var backgroundColor: Color {
        colorScheme == .dark
            ? Color(red: 0.13, green: 0.13, blue: 0.13)
            : Color(red: 0.961, green: 0.957, blue: 0.945)
    }

    private var accentOrange: Color { Color(hex: "#FF6B00") ?? .orange }

    private var existingCustom: VehicleCustomDeadline? {
        vehicle.customDeadlines.first { $0.id == target.customId }
    }

    /// Intervallo della ripetizione personalizzata, se scritto bene.
    private var customEvery: Int? {
        guard let n = Int(everyText.trimmingCharacters(in: .whitespaces)), (1...999).contains(n) else { return nil }
        return n
    }

    private var recurrence: VehicleDeadlineRecurrence? {
        if repeatChoice == .custom {
            return customEvery.map { VehicleDeadlineRecurrence(unit: unit, every: $0) }
        }
        return repeatChoice.presetUnit.map { VehicleDeadlineRecurrence(unit: $0) }
    }

    private var canSave: Bool {
        if repeatChoice == .custom && customEvery == nil { return false }
        guard kind == .custom else { return true }
        // Nome che non si apre (manca la chiave): la data si può cambiare lo stesso.
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || existingCustom?.titleEnc != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !target.isEditing {
                        Picker("Tipo", selection: $kind) {
                            ForEach(VehicleDeadlineKind.allCases) { k in
                                Text(k.title).tag(k)
                            }
                        }
                    }
                    if kind == .custom {
                        TextField("Nome scadenza", text: $name)
                    } else if target.isEditing {
                        Text(kind.title)
                    }
                    DatePicker("Scadenza", selection: $date, displayedComponents: .date)
                    Picker("Ripeti", selection: $repeatChoice) {
                        ForEach(VehicleRepeatChoice.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                    if repeatChoice == .custom {
                        HStack {
                            Text("Ogni")
                            TextField("2", text: $everyText)
                                .keyboardType(.numberPad)
                                .multilineTextAlignment(.trailing)
                            Picker("Unità", selection: $unit) {
                                ForEach(VehicleDeadlineRecurrence.Unit.allCases) { u in
                                    Text(u.pickerTitle).tag(u)
                                }
                            }
                            .labelsHidden()
                        }
                    }
                    VehicleReminderOffsetPicker(selected: $offsets, accentColor: accentOrange)
                } footer: {
                    if !target.isEditing && kind.date(of: vehicle) != nil {
                        Text("Salvando aggiorni la scadenza già impostata.")
                    }
                }
                if target.isEditing {
                    Section {
                        Button("Elimina scadenza", role: .destructive) { showDelete = true }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(backgroundColor)
            .navigationTitle(target.isEditing ? Text("Modifica scadenza") : Text("Nuova scadenza"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Annulla") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Salva") { save() }
                        .fontWeight(.semibold)
                        .disabled(!canSave)
                        .tint(accentOrange)
                }
            }
            .onChange(of: kind) { _, newKind in
                let values = Self.values(of: newKind, vehicle: vehicle, custom: nil)
                date = values.date
                offsets = values.offsets
                repeatChoice = VehicleRepeatChoice(values.recurrence)
                everyText = String(values.recurrence?.every ?? 2)
                unit = values.recurrence?.unit ?? .month
            }
            .alert("Eliminare questa scadenza?", isPresented: $showDelete) {
                Button("Annulla", role: .cancel) {}
                Button("Elimina", role: .destructive) { delete() }
            }
        }
    }

    private static func values(of kind: VehicleDeadlineKind, vehicle: KBVehicle,
                               custom: VehicleCustomDeadline?)
        -> (date: Date, offsets: Set<Int>, recurrence: VehicleDeadlineRecurrence?) {
        if let custom { return (custom.date, Set(custom.reminderOffsets), custom.recurrence) }
        guard let current = kind.date(of: vehicle) else {
            return (Date(), Set(VehicleReminderOffsets.defaultOffsets), nil)
        }
        let saved = VehicleReminderOffsets.decode(json: vehicle.reminderOffsetsJson)
        return (current, Set(saved.offsets(forKind: kind.rawValue)),
                vehicle.recurrence(forKind: kind.rawValue))
    }

    private func save() {
        let sorted = offsets.sorted()
        if kind == .custom {
            var list = vehicle.customDeadlines
            let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = list.firstIndex(where: { $0.id == target.customId }) {
                list[index].title = title
                list[index].date = date
                list[index].reminderOffsets = sorted
                list[index].recurrence = recurrence
                if !title.isEmpty { list[index].titleEnc = nil }
            } else {
                var created = VehicleCustomDeadline(title: title, date: date, reminderOffsets: sorted)
                created.recurrence = recurrence
                list.append(created)
            }
            vehicle.customDeadlines = list
        } else {
            kind.setDate(date, on: vehicle)
            vehicle.setRecurrence(recurrence, forKind: kind.rawValue)
            var saved = VehicleReminderOffsets.decode(json: vehicle.reminderOffsetsJson)
            switch kind {
            case .insurance: saved.insurance = sorted
            case .revision: saved.revision = sorted
            case .tax: saved.tax = sorted
            case .service: saved.service = sorted
            case .custom: break
            }
            vehicle.reminderOffsetsJson = saved.encoded()
        }
        persist()
    }

    private func delete() {
        if kind == .custom {
            vehicle.customDeadlines = vehicle.customDeadlines.filter { $0.id != target.customId }
        } else {
            kind.setDate(nil, on: vehicle)
            vehicle.setRecurrence(nil, forKind: kind.rawValue)
        }
        persist()
    }

    private func persist() {
        vehicle.reminderEnabled = vehicle.hasAnyDeadline
        vehicle.updatedAt = Date()
        vehicle.updatedBy = Auth.auth().currentUser?.uid ?? "local"
        vehicle.syncState = .pendingUpsert
        vehicle.lastSyncError = nil
        try? modelContext.save()
        SyncCenter.shared.enqueueVehicleUpsert(vehicleId: vehicle.id, familyId: vehicle.familyId, modelContext: modelContext)
        let saved = vehicle
        Task { await VehicleReminderService.shared.scheduleReminders(for: saved) }
        SyncCenter.shared.flushGlobal(modelContext: modelContext)
        dismiss()
    }
}
