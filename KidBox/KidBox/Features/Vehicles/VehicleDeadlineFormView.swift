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

    init(vehicle: KBVehicle, target: VehicleDeadlineTarget) {
        self.vehicle = vehicle
        self.target = target
        let custom = vehicle.customDeadlines.first { $0.id == target.customId }
        let initial = Self.values(of: target.kind, vehicle: vehicle, custom: custom)
        _kind = State(initialValue: target.kind)
        _name = State(initialValue: custom?.title ?? "")
        _date = State(initialValue: initial.date)
        _offsets = State(initialValue: initial.offsets)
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

    private var canSave: Bool {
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
            }
            .alert("Eliminare questa scadenza?", isPresented: $showDelete) {
                Button("Annulla", role: .cancel) {}
                Button("Elimina", role: .destructive) { delete() }
            }
        }
    }

    private static func values(of kind: VehicleDeadlineKind, vehicle: KBVehicle,
                               custom: VehicleCustomDeadline?) -> (date: Date, offsets: Set<Int>) {
        if let custom { return (custom.date, Set(custom.reminderOffsets)) }
        guard let current = kind.date(of: vehicle) else {
            return (Date(), Set(VehicleReminderOffsets.defaultOffsets))
        }
        let saved = VehicleReminderOffsets.decode(json: vehicle.reminderOffsetsJson)
        return (current, Set(saved.offsets(forKind: kind.rawValue)))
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
                if !title.isEmpty { list[index].titleEnc = nil }
            } else {
                list.append(VehicleCustomDeadline(title: title, date: date, reminderOffsets: sorted))
            }
            vehicle.customDeadlines = list
        } else {
            kind.setDate(date, on: vehicle)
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
