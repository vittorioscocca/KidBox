//
//  PediatricTreatmentEditView.swift
//  KidBox
//
//  Restyled: dynamic light/dark theme matching LoginView.
//

import SwiftUI
import SwiftData
import FirebaseAuth
import UserNotifications
import UniformTypeIdentifiers

struct PediatricTreatmentEditView: View {
    
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    
    let familyId: String
    let childId: String
    let childName: String
    let treatmentId: String?
    /// Se non vuoto, nuova cura per animale (`KBPet.id`); in quel caso `childId` in ingresso è tipicamente vuoto.
    let initialPetId: String
    var onSaved: ((String) -> Void)? = nil
    @State private var reminderEnabled = false
    
    // Step 1 - Farmaco
    @State private var drugName         = ""
    @State private var activeIngredient = ""
    
    // Step 2 - Dose e frequenza
    @State private var dosageValue    = 0.0
    @State private var dosageUnit     = "ml"
    @State private var isLongTerm     = false
    @State private var durationDays   = 5
    /// La durata si scrive in giorni o in mesi: i due valori restano separati,
    /// così cambiare unità non tocca quello già impostato nell'altra.
    @State private var durationInMonths = false
    @State private var durationMonths   = 1
    @State private var dailyFrequency = 1
    /// 0 = uso di `dailyFrequency` (volte al giorno); >0 = una dose ogni N giorni.
    @State private var intervalBetweenDosesDays = 0
    @State private var notifGranted   = false
    @State private var pendingAttachmentURLs: [URL] = []
    
    // Step 3 - Orari e data inizio
    @State private var startDate = Date()
    @State private var times: [String] = ["08:00"]
    
    // Step 4 - Conferma e note
    @State private var notes = ""
    
    @State private var currentStep = 0
    private let totalSteps = 4

    /// Copia locale dell’id animale (da `initialPetId` o da cura esistente in modifica).
    @State private var petIdForSave: String = ""
    
    @State private var showAttachmentDialog   = false
    @State private var showAttachmentImporter = false
    @State private var showAttachmentGallery  = false
    @State private var showAttachmentCamera   = false
    @State private var showKidBoxPicker       = false
    @State private var showStorageUpgrade     = false
    @State private var showCustomIntervalSheet = false
    @State private var customIntervalDaysDraft = 30
    @State private var customIntervalYearsDraft = 1
    
    private let tint        = KBTheme.tint
    private let units       = ["ml", "mg", "gocce", "compresse", "bustine"]
    private let freqOptions = [(1, String(localized: "1 volta al giorno"),   String(localized: "mattina")),
                               (2, String(localized: "2 volte al giorno"),   String(localized: "mattina, sera")),
                               (3, String(localized: "3 volte al giorno"),   String(localized: "mattina, pranzo, sera")),
                               (4, String(localized: "4 volte al giorno"),   String(localized: "mattina, pranzo, sera, notte"))]
    
    private var defaultTimes: [String] {
        switch dailyFrequency {
        case 1:  return ["08:00"]
        case 2:  return ["08:00", "20:00"]
        case 3:  return ["08:00", "14:00", "20:00"]
        case 4:  return ["08:00", "13:00", "18:00", "23:00"]
        default: return ["08:00"]
        }
    }
    
    /// Giorni da salvare, qualunque sia l'unità. In mesi dipendono dalla data d'inizio.
    private var effectiveDurationDays: Int {
        durationInMonths
        ? KBTreatmentDuration.days(months: durationMonths, from: startDate)
        : durationDays
    }

    private var durationValueLabel: String {
        durationInMonths
        ? KBTreatmentDuration.monthsLabel(durationMonths)
        : KBTreatmentDuration.daysLabel(durationDays)
    }

    private var endDate: Date {
        Calendar.current.date(byAdding: .day, value: effectiveDurationDays - 1, to: startDate) ?? startDate
    }
    
    private var totalDoses: Int {
        if intervalBetweenDosesDays > 0 {
            let n = intervalBetweenDosesDays
            return max(1, (effectiveDurationDays + n - 1) / n)
        }
        return dailyFrequency * effectiveDurationDays
    }
    private var isEditing: Bool { treatmentId != nil }

    private var resolvedChildIdForSave: String { petIdForSave.isEmpty ? childId : "" }
    private var resolvedPetIdForSave: String { petIdForSave }
    
    private var isPetTreatment: Bool { !petIdForSave.isEmpty }

    /// Bozza arrivata da un altro dispositivo (solo cura nuova di una persona).
    private var incomingDraft: KBHandoffDraft? = nil

    func handoff(_ draft: KBHandoffDraft?) -> Self {
        var copy = self
        copy.incomingDraft = draft
        return copy
    }

    /// Handoff: la cura nuova che si sta scrivendo continua sull'altro
    /// dispositivo, allo stesso passo. Quelle degli animali no: vivono altrove.
    private var handoffDraft: KBHandoffDraft? {
        guard treatmentId == nil, initialPetId.isEmpty else { return nil }
        let typed = [drugName, activeIngredient, notes]
            .contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard typed else { return nil }
        return KBHandoffDraft(kind: .treatment, fields: [
            "childId": childId, "drug": drugName, "ingredient": activeIngredient,
            "dosage": dosageValue > 0 ? String(dosageValue) : nil, "unit": dosageUnit,
            "longTerm": isLongTerm ? "1" : nil, "days": String(effectiveDurationDays),
            "perDay": String(dailyFrequency), "start": KBHandoffDraft.dateString(startDate),
            "times": times.joined(separator: " "), "notes": notes,
            "step": String(currentStep),
        ])
    }

    private func applyHandoff() {
        guard treatmentId == nil, let d = incomingDraft else { return }
        drugName = d.fields["drug"] ?? ""
        activeIngredient = d.fields["ingredient"] ?? ""
        if let v = d.fields["dosage"].flatMap(Double.init) { dosageValue = v }
        if let u = d.fields["unit"] { dosageUnit = u }
        isLongTerm = d.fields["longTerm"] == "1"
        if let v = d.fields["perDay"].flatMap(Int.init), v > 0 { dailyFrequency = v }
        if let date = d.date("start") { startDate = date }
        // Dopo la data d'inizio: serve a riconoscere se sono mesi interi.
        if let v = d.fields["days"].flatMap(Int.init), v > 0 { adoptDuration(days: v) }
        if let t = d.fields["times"]?.split(separator: " ").map(String.init), !t.isEmpty { times = t }
        notes = d.fields["notes"] ?? ""
        if let step = d.fields["step"].flatMap(Int.init) { currentStep = max(0, step) }
    }

    init(
        familyId: String,
        childId: String,
        childName: String,
        treatmentId: String?,
        initialPetId: String = "",
        onSaved: ((String) -> Void)? = nil
    ) {
        self.familyId = familyId
        self.childId = childId
        self.childName = childName
        self.treatmentId = treatmentId
        self.initialPetId = initialPetId
        self.onSaved = onSaved
        _petIdForSave = State(initialValue: initialPetId)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // In edit mode: form diretto senza wizard a step
                // In create mode: wizard a step
                if isEditing {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            editForm
                        }
                        .padding()
                    }
                    .background(KBTheme.background(colorScheme))
                } else {
                    progressBar
                        .background(KBTheme.background(colorScheme))
                    
                    ScrollView {
                        VStack(alignment: .leading, spacing: 24) {
                            switch currentStep {
                            case 0:  step0_drug
                            case 1:  step1_dose
                            case 2:  step2_schedule
                            default: step3_confirm
                            }
                        }
                        .padding()
                    }
                    .background(KBTheme.background(colorScheme))
                    
                    bottomBar
                        .background(KBTheme.background(colorScheme))
                }
            }
            .background(KBTheme.background(colorScheme).ignoresSafeArea())
            .environment(\.locale, kbDeviceLocale())
            .environment(\.calendar, kbDeviceCalendar())
            .navigationTitle(isEditing ? "Modifica Cura" : "Nuova Cura")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Annulla") { dismiss() } }
                if isEditing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Salva") { save() }
                            .font(.headline)
                            .foregroundStyle(KBTheme.tint)
                    }
                }
            }
            .handoffDraft(handoffDraft)
            .onAppear {
                loadIfEditing()
                applyHandoff()
                ensureScheduleTimesMatchesFrequency()
                Task {
                    let s = await UNUserNotificationCenter.current().notificationSettings()
                    notifGranted = s.authorizationStatus == .authorized
                }
            }
            .onChange(of: currentStep) { _, step in
                if step == 2 { ensureScheduleTimesMatchesFrequency() }
            }
            .sheet(isPresented: $showAttachmentDialog) {
                AttachmentSourcePickerSheet(
                    onCamera:   { showAttachmentDialog = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showAttachmentCamera   = true } },
                    onGallery:  { showAttachmentDialog = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showAttachmentGallery  = true } },
                    onDocument: { showAttachmentDialog = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showAttachmentImporter = true } },
                    onKidBoxDocument: { showAttachmentDialog = false; DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { showKidBoxPicker = true } }
                )
            }
            .sheet(isPresented: $showKidBoxPicker) {
                KidBoxDocumentPickerSheet(familyId: familyId) { url in
                    pendingAttachmentURLs.append(url)
                }
            }
            .fileImporter(isPresented: $showAttachmentImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if let urls = try? result.get() { pendingAttachmentURLs.append(contentsOf: urls) }
            }
            .sheet(isPresented: $showAttachmentGallery) {
                ImagePickerView(sourceType: .photoLibrary) { image in
                    if let url = saveImageToTemp(image) { pendingAttachmentURLs.append(url) }
                }
            }
            .sheet(isPresented: $showAttachmentCamera) {
                ImagePickerView(sourceType: .camera) { image in
                    if let url = saveImageToTemp(image) { pendingAttachmentURLs.append(url) }
                }
            }
            .storageUpgradeSheet($showStorageUpgrade)
            .sheet(isPresented: $showCustomIntervalSheet) {
                treatmentCustomIntervalSheet
            }
        }
    }
    
    // MARK: - Progress bar
    
    private var progressBar: some View {
        HStack(spacing: 4) {
            ForEach(0..<totalSteps, id: \.self) { i in
                Capsule()
                    .fill(i <= currentStep ? tint : KBTheme.inputBackground(colorScheme))
                    .frame(height: 4)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }
    
    // MARK: - Edit Form (modalità modifica — form diretto, no wizard)
    
    private var editForm: some View {
        VStack(alignment: .leading, spacing: 20) {
            Color.clear.frame(width: 0, height: 0)
                .onAppear { ensureScheduleTimesMatchesFrequency() }
            
            // ── Farmaco ──────────────────────────────────────────────────────
            styledGroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Farmaco", systemImage: "pills.fill")
                        .font(.subheadline.bold()).foregroundStyle(KBTheme.tint)
                    TextField("Nome farmaco", text: $drugName)
                        .padding(10)
                        .background(KBTheme.inputBackground(colorScheme))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    TextField("Principio attivo (opzionale)", text: $activeIngredient)
                        .padding(10)
                        .background(KBTheme.inputBackground(colorScheme))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            
            // ── Dosaggio ─────────────────────────────────────────────────────
            styledGroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Dosaggio", systemImage: "drop.fill")
                        .font(.subheadline.bold()).foregroundStyle(.blue)
                    HStack(spacing: 8) {
                        TextField("0", value: $dosageValue, format: .number)
                            .keyboardType(.decimalPad)
                            .frame(width: 80)
                            .padding(10)
                            .background(KBTheme.inputBackground(colorScheme))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        Picker("Unità", selection: $dosageUnit) {
                            ForEach(units, id: \.self) { Text(LocalizedStringKey($0)).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                }
            }
            
            // ── Durata ───────────────────────────────────────────────────────
            treatmentDurationGroup
            
            // ── Frequenza ────────────────────────────────────────────────────
            treatmentFrequencyGroup

            // ── Orari ────────────────────────────────────────────────────────
            styledGroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Orari somministrazione", systemImage: "clock.badge.checkmark")
                        .font(.subheadline.bold()).foregroundStyle(tint)
                    if intervalBetweenDosesDays > 0 {
                        Text("Un solo orario: una dose ogni \(intervalBetweenDosesDays) giorni.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(0..<scheduleSlotCount, id: \.self) { i in
                        let t = times[i]
                        HStack(spacing: 8) {
                            if let p = schedulePeriodForTime(t, slotIndexFallback: i) {
                                TreatmentPeriodBadge(period: p)
                            } else {
                                NeutralPeriodBadge(text: schedulePeriodLabel(t, slotIndexFallback: i))
                            }
                            Spacer()
                            TimePickerField(timeString: $times[i])
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            
            // ── Data inizio ──────────────────────────────────────────────────
            styledGroupBox {
                DatePicker("Data inizio", selection: $startDate, displayedComponents: .date)
                    .environment(\.locale, kbDeviceLocale())
                    .environment(\.calendar, kbDeviceCalendar())
            }
            
            // ── Note ─────────────────────────────────────────────────────────
            GroupBox("Note") {
                TextField("Note aggiuntive (opzionale)", text: $notes, axis: .vertical)
                    .lineLimit(2...5)
            }
        }
    }
    
    // MARK: - Step 0 — Farmaco
    
    private var step0_drug: some View {
        DrugSelectorStep(
            drugName: $drugName,
            activeIngredient: $activeIngredient,
            audience: isPetTreatment ? .pet : .pediatric,
        )
    }
    
    // MARK: - Step 1 — Dose e frequenza
    
    private var step1_dose: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Configura dose")
                .font(.title3.bold())
                .foregroundStyle(KBTheme.primaryText(colorScheme))
            
            // Farmaco header
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.red.opacity(0.1)).frame(width: 44, height: 44)
                    Image(systemName: "thermometer.medium").foregroundStyle(.red)
                }
                VStack(alignment: .leading) {
                    Text(drugName.isEmpty ? "Farmaco" : drugName).font(.subheadline.bold())
                    if !activeIngredient.isEmpty {
                        Text(activeIngredient).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding()
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(colorScheme == .dark ? Color.red.opacity(0.10) : Color.red.opacity(0.05))
            )
            
            // Dosaggio
            styledGroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Dosaggio", systemImage: "drop.fill")
                        .font(.subheadline.bold()).foregroundStyle(.blue)
                    HStack(spacing: 8) {
                        TextField("0", value: $dosageValue, format: .number)
                            .keyboardType(.decimalPad)
                            .frame(width: 80)
                            .padding(10)
                            .background(KBTheme.inputBackground(colorScheme))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        Picker("Unità", selection: $dosageUnit) {
                            ForEach(units, id: \.self) { Text(LocalizedStringKey($0)).tag($0) }
                        }
                        .pickerStyle(.menu)
                    }
                }
            }
            
            // Durata
            treatmentDurationGroup
            
            // Frequenza
            treatmentFrequencyGroup
        }
    }
    
    // MARK: - Step 2 — Orari
    
    private var step2_schedule: some View {
        VStack(alignment: .leading, spacing: 20) {
            Color.clear.frame(width: 0, height: 0)
                .onAppear { ensureScheduleTimesMatchesFrequency() }
            Text("Configura orari")
                .font(.title3.bold())
                .foregroundStyle(KBTheme.primaryText(colorScheme))
            
            styledGroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    DatePicker("Data inizio", selection: $startDate, displayedComponents: .date)
                        .environment(\.locale, kbDeviceLocale())
                        .environment(\.calendar, kbDeviceCalendar())
                    Divider()
                    Text("Orari somministrazione").font(.subheadline.bold())
                    Text(
                        intervalBetweenDosesDays > 0
                        ? "Un orario per le giornate di assunzione (ogni \(intervalBetweenDosesDays) giorni da data inizio)."
                        : "Imposta gli orari per \(dailyFrequency) dos\(dailyFrequency == 1 ? "e" : "i") giornalier\(dailyFrequency == 1 ? "a" : "e")"
                    )
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(0..<scheduleSlotCount, id: \.self) { i in
                        let t = times[i]
                        HStack(spacing: 8) {
                            if let p = schedulePeriodForTime(t, slotIndexFallback: i) {
                                TreatmentPeriodBadge(period: p)
                            } else {
                                NeutralPeriodBadge(text: schedulePeriodLabel(t, slotIndexFallback: i))
                            }
                            Spacer()
                            TimePickerField(timeString: $times[i])
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            
            styledGroupBox(title: "Riepilogo") {
                VStack(spacing: 6) {
                    summaryRow(label: "Durata",      value: isLongTerm ? String(localized: "A lungo termine (senza fine)") : durationValueLabel)
                    summaryRow(label: "Data inizio", value: localizedDayMonthYear(startDate))
                    if isLongTerm {
                        summaryRow(label: "Data fine", value: String(localized: "Nessuna — cura permanente"))
                    } else {
                        summaryRow(label: "Data fine",   value: localizedDayMonthYear(endDate))
                        summaryRow(label: "Dosi totali", value: "\(totalDoses)")
                    }
                }
            }
        }
    }
    
    // MARK: - Step 3 — Conferma
    
    private var step3_confirm: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Conferma cura")
                .font(.title3.bold())
                .foregroundStyle(KBTheme.primaryText(colorScheme))
            
            styledGroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().fill(tint.opacity(0.12)).frame(width: 44, height: 44)
                            Image(systemName: "pills.fill").foregroundStyle(tint)
                        }
                        VStack(alignment: .leading) {
                            Text(drugName.isEmpty ? "Farmaco" : drugName).font(.subheadline.bold())
                            if !activeIngredient.isEmpty {
                                Text(activeIngredient).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Divider()
                    summaryRow(label: "Dosaggio",  value: "\(dosageValue, default: "%.0f") \(dosageUnit)")
                    summaryRow(label: "Tipo", value: isLongTerm ? String(localized: "A lungo termine ∞") : durationValueLabel)
                    if isLongTerm {
                        summaryRow(label: "Fine", value: String(localized: "Senza fine — cura permanente"))
                    }
                    summaryRow(label: "Frequenza", value: frequencySummaryLabel)
                    Divider()
                    Text("Orari somministrazione:").font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(times.prefix(scheduleSlotCount).enumerated()), id: \.offset) { i, time in
                        HStack(spacing: 8) {
                            if let p = schedulePeriodForTime(time, slotIndexFallback: i) {
                                TreatmentPeriodBadge(period: p)
                            } else {
                                NeutralPeriodBadge(text: schedulePeriodLabel(time, slotIndexFallback: i))
                            }
                            Spacer()
                            Text(time).foregroundStyle(tint).bold()
                        }
                        .font(.subheadline)
                    }
                    if !isLongTerm {
                        Divider()
                        summaryRow(label: "Prima dose", value: "\(localizedDayMonthYear(startDate)), \(times.prefix(scheduleSlotCount).first ?? "")")
                        summaryRow(label: "Ultima dose", value: "\(localizedDayMonthYear(endDate)), \(times.prefix(scheduleSlotCount).first ?? "")")
                        summaryRow(label: "Dosi totali", value: "\(totalDoses)")
                    }
                }
            }
            
            // Promemoria
            styledGroupBox {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Promemoria", systemImage: "bell.fill")
                        .font(.subheadline.bold()).foregroundStyle(tint)
                    
                    if !notifGranted {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Notifiche disabilitate").font(.caption.bold())
                                Text("Abilita le notifiche nelle Impostazioni per ricevere i promemoria.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
                        Button("Apri Impostazioni") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.caption).foregroundStyle(tint)
                    } else {
                        Toggle(isOn: $reminderEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Attiva promemoria")
                                Text(intervalBetweenDosesDays > 0 ? "Riceverai una notifica nei giorni di assunzione" : "Riceverai una notifica per ogni dose")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tint(tint)
                        
                        if reminderEnabled {
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                Text(intervalBetweenDosesDays > 0 ? "Orario notifica (giorni di dose):" : "Notifiche schedulate per:").font(.caption).foregroundStyle(.secondary)
                                ForEach(Array(times.prefix(scheduleSlotCount)), id: \.self) { t in
                                    HStack(spacing: 6) {
                                        Image(systemName: "bell.fill").font(.caption2).foregroundStyle(tint)
                                        Text(t).font(.caption.bold())
                                    }
                                }
                            }
                        }
                    }
                }
            }
            
            GroupBox("Note") {
                TextField("Note aggiuntive (opzionale)", text: $notes, axis: .vertical)
                    .lineLimit(2...4)
            }
            
            TreatmentAttachmentPicker(
                pendingURLs: $pendingAttachmentURLs,
                onAddTapped: {
                    checkUploadAllowed(modelContext: modelContext, familyId: familyId, showUpgrade: $showStorageUpgrade) {
                        showAttachmentDialog = true
                    }
                }
            )
        }
    }
    
    // MARK: - Bottom bar
    
    private var bottomBar: some View {
        HStack(spacing: 12) {
            if currentStep > 0 {
                Button { currentStep -= 1 } label: {
                    Label("Indietro", systemImage: "chevron.left")
                        .frame(maxWidth: .infinity).padding()
                        .background(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(KBTheme.separator(colorScheme))
                        )
                        .foregroundStyle(KBTheme.primaryText(colorScheme))
                }
                .buttonStyle(.plain)
            }
            
            if currentStep < totalSteps - 1 {
                Button { currentStep += 1 } label: {
                    HStack { Text("Avanti"); Image(systemName: "chevron.right") }
                        .frame(maxWidth: .infinity).padding()
                        .background(RoundedRectangle(cornerRadius: 14).fill(canAdvance ? tint : KBTheme.inputBackground(colorScheme)))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(!canAdvance)
            } else {
                Button { save() } label: {
                    Label("Inizio", systemImage: "checkmark")
                        .frame(maxWidth: .infinity).padding()
                        .background(RoundedRectangle(cornerRadius: 14).fill(tint))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
        }
        .padding()
    }
    
    private var canAdvance: Bool {
        switch currentStep {
        case 0: return !drugName.trimmingCharacters(in: .whitespaces).isEmpty
        default: return true
        }
    }
    
    /// Numero di slot orari in UI (in modalità intervallo: un solo orario).
    private var scheduleSlotCount: Int { intervalBetweenDosesDays > 0 ? 1 : dailyFrequency }
    
    private var frequencySummaryLabel: String {
        if intervalBetweenDosesDays > 0 { return "Ogni \(intervalBetweenDosesDays) giorni" }
        return "\(dailyFrequency) volt\(dailyFrequency == 1 ? "a" : "e") al giorno"
    }
    
    private func ensureScheduleTimesMatchesFrequency() {
        let n = scheduleSlotCount
        if times.count < n {
            let def = defaultTimes
            var t = times
            while t.count < n {
                let idx = t.count
                t.append(idx < def.count ? def[idx] : "08:00")
            }
            times = t
        } else if times.count > n {
            times = Array(times.prefix(n))
        }
    }
    
    private func normalizedScheduleTimesForSave() -> [String] {
        ensureScheduleTimesMatchesFrequency()
        if intervalBetweenDosesDays > 0 {
            return [times.first ?? "08:00"]
        }
        return Array(times.prefix(dailyFrequency))
    }
    
    private func applyIntervalDays(_ n: Int) {
        let capped = min(7300, max(1, n))
        intervalBetweenDosesDays = capped
        dailyFrequency = 1
        if times.isEmpty { times = ["08:00"] }
        else { times = [times[0]] }
        showCustomIntervalSheet = false
    }
    
    private var treatmentFrequencyGroup: some View {
        styledGroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Label("Frequenza", systemImage: "clock")
                    .font(.subheadline.bold()).foregroundStyle(tint)
                ForEach(freqOptions, id: \.0) { (freq, label, sub) in
                    HStack {
                        ZStack {
                            Circle()
                                .fill(intervalBetweenDosesDays == 0 && dailyFrequency == freq ? tint : KBTheme.inputBackground(colorScheme))
                                .frame(width: 30, height: 30)
                            Text("\(freq)x")
                                .font(.caption.bold())
                                .foregroundStyle(intervalBetweenDosesDays == 0 && dailyFrequency == freq ? .white : .secondary)
                        }
                        VStack(alignment: .leading) {
                            Text(label).font(.subheadline)
                            Text(sub).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if intervalBetweenDosesDays == 0 && dailyFrequency == freq {
                            Image(systemName: "checkmark").foregroundStyle(tint)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        intervalBetweenDosesDays = 0
                        dailyFrequency = freq
                        times = defaultTimes
                    }
                    .padding(.vertical, 4)
                }
                
                Divider().padding(.vertical, 4)
                
                if intervalBetweenDosesDays > 0 {
                    HStack {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(tint)
                        Text("Ogni \(intervalBetweenDosesDays) giorni")
                            .font(.subheadline.bold())
                        Spacer()
                        Button("Modifica") {
                            customIntervalDaysDraft = intervalBetweenDosesDays
                            customIntervalYearsDraft = max(1, min(20, (intervalBetweenDosesDays + 182) / 365))
                            showCustomIntervalSheet = true
                        }
                        .font(.subheadline)
                        .foregroundStyle(tint)
                    }
                    .padding(.vertical, 4)
                }
                
                Button {
                    customIntervalDaysDraft = intervalBetweenDosesDays > 0 ? intervalBetweenDosesDays : 30
                    customIntervalYearsDraft = max(1, min(20, (intervalBetweenDosesDays + 182) / 365))
                    showCustomIntervalSheet = true
                } label: {
                    Label("Personalizza frequenza assunzione", systemImage: "calendar.badge.clock")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).stroke(tint.opacity(0.45)))
                }
                .buttonStyle(.plain)
                .foregroundStyle(tint)
            }
        }
    }
    
    private var treatmentCustomIntervalSheet: some View {
        NavigationStack {
            List {
                Section {
                    Text("Indica ogni quanti giorni assumere una dose. È previsto un solo orario al giorno di assunzione.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Section("Preimpostate") {
                    Button("Ogni 7 giorni") { applyIntervalDays(7) }
                    Button("Ogni 15 giorni") { applyIntervalDays(15) }
                    Button("Circa 2 volte al mese (~15 giorni)") { applyIntervalDays(15) }
                    Button("Circa 1 volta al mese (~30 giorni)") { applyIntervalDays(30) }
                    Button("Una volta all'anno (~365 giorni)") { applyIntervalDays(365) }
                }
                Section("Personalizzato") {
                    Stepper(value: $customIntervalDaysDraft, in: 1...730) {
                        Text("Ogni \(customIntervalDaysDraft) giorni")
                    }
                    Button("Usa questo intervallo") {
                        applyIntervalDays(customIntervalDaysDraft)
                    }
                    .font(.headline)
                }
                Section("Anni") {
                    Stepper(value: $customIntervalYearsDraft, in: 1...20) {
                        Text(customIntervalYearsDraft == 1 ? "Ogni 1 anno" : "Ogni \(customIntervalYearsDraft) anni")
                    }
                    Button("Usa questo intervallo") {
                        applyIntervalDays(customIntervalYearsDraft * 365)
                    }
                    .font(.headline)
                }
            }
            .navigationTitle("Frequenza assunzione")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Chiudi") { showCustomIntervalSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
    
    // MARK: - Durata (comune a wizard e modifica)

    private var treatmentDurationGroup: some View {
        styledGroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Label("Durata", systemImage: "calendar")
                    .font(.subheadline.bold()).foregroundStyle(.orange)
                Toggle("Cura a lungo termine", isOn: $isLongTerm)
                if !isLongTerm {
                    Picker("Durata", selection: $durationInMonths) {
                        Text("Giorni").tag(false)
                        Text("Mesi").tag(true)
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        Button { stepDuration(by: -1) } label: {
                            Image(systemName: "minus.circle.fill").font(.title2).foregroundStyle(tint)
                        }
                        Text("\(durationInMonths ? durationMonths : durationDays)")
                            .font(.title2.bold()).foregroundStyle(tint).frame(minWidth: 40)
                        Button { stepDuration(by: 1) } label: {
                            Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(tint)
                        }
                        durationUnitText.foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Un `Text` per ramo: con un ternario di letterali SwiftUI non traduce.
    @ViewBuilder
    private var durationUnitText: some View {
        if durationInMonths {
            if durationMonths == 1 { Text("mese") } else { Text("mesi") }
        } else {
            if durationDays == 1 { Text("giorno") } else { Text("giorni") }
        }
    }

    private func stepDuration(by delta: Int) {
        guard durationInMonths else {
            durationDays = max(1, durationDays + delta)
            return
        }
        // Il tetto vale solo in salita: una cura più lunga non si accorcia da sola.
        if delta > 0 && durationMonths >= KBTreatmentDuration.maxMonths { return }
        durationMonths = max(1, durationMonths + delta)
    }

    /// Riprende una durata già salvata: se copre mesi interi si mostra in mesi.
    private func adoptDuration(days: Int) {
        durationDays = days
        if let months = KBTreatmentDuration.wholeMonths(days: days, from: startDate) {
            durationInMonths = true
            durationMonths = months
        } else {
            durationInMonths = false
        }
    }
    
    // MARK: - Reusable styled GroupBox
    
    @ViewBuilder
    private func styledGroupBox<Content: View>(title: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(.subheadline.bold())
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
            content()
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(KBTheme.cardBackground(colorScheme))
                .shadow(color: KBTheme.shadow(colorScheme), radius: 5, x: 0, y: 2)
        )
    }
    
    private func summaryRow(label: LocalizedStringKey, value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).bold()
        }
        .font(.subheadline)
    }
    
    // MARK: - Helpers
    
    private func saveImageToTemp(_ image: UIImage) -> URL? {
        guard let data = image.jpegData(compressionQuality: 0.85) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try? data.write(to: url)
        return url
    }
    
    // MARK: - Load & Save
    
    private func loadIfEditing() {
        guard let tid = treatmentId else { return }
        let desc = FetchDescriptor<KBTreatment>(predicate: #Predicate { $0.id == tid })
        guard let t = try? modelContext.fetch(desc).first else { return }
        drugName         = t.drugName
        activeIngredient = t.activeIngredient ?? ""
        dosageValue      = t.dosageValue
        dosageUnit       = t.dosageUnit
        isLongTerm       = t.isLongTerm
        dailyFrequency   = t.dailyFrequency
        intervalBetweenDosesDays = t.intervalBetweenDosesDays
        startDate        = t.startDate
        adoptDuration(days: t.durationDays)
        times            = t.scheduleTimes.isEmpty ? defaultTimes : t.scheduleTimes
        if intervalBetweenDosesDays > 0 {
            times = Array(times.prefix(1))
            if times.isEmpty { times = ["08:00"] }
        }
        notes            = t.notes ?? ""
        currentStep      = 0
        petIdForSave     = t.petId
    }
    
    @MainActor
    private func save() {
        let uid = Auth.auth().currentUser?.uid ?? "local"
        let now = Date()
        let ed  = isLongTerm ? nil : endDate
        
        let treatment: KBTreatment
        let isNewTreatment = treatmentId == nil
        let analyticsType = resolvedPetIdForSave.isEmpty ? "health" : "pets"
        let isFirstTreatment = isNewTreatment && ((try? modelContext.fetchCount(FetchDescriptor<KBTreatment>(predicate: #Predicate<KBTreatment> {
            $0.familyId == familyId && $0.isDeleted == false
        }))) ?? 0) == 0

        if let tid = treatmentId {
            let desc = FetchDescriptor<KBTreatment>(predicate: #Predicate { $0.id == tid })
            guard let t = try? modelContext.fetch(desc).first else { return }
            applyFields(to: t, uid: uid, now: now, endDate: ed)
            treatment = t
        } else {
            let t = KBTreatment(
                familyId: familyId,
                childId: resolvedChildIdForSave,
                petId: resolvedPetIdForSave,
                drugName: drugName,
                activeIngredient: activeIngredient.isEmpty ? nil : activeIngredient,
                dosageValue: dosageValue, dosageUnit: dosageUnit,
                isLongTerm: isLongTerm, durationDays: effectiveDurationDays,
                startDate: startDate, endDate: ed,
                dailyFrequency: dailyFrequency,
                intervalBetweenDosesDays: intervalBetweenDosesDays,
                scheduleTimes: normalizedScheduleTimesForSave(),
                isActive: true, notes: notes.isEmpty ? nil : notes,
                reminderEnabled: false,
                createdAt: now, updatedAt: now, updatedBy: uid, createdBy: uid
            )
            modelContext.insert(t)
            treatment = t
        }
        
        treatment.reminderEnabled = reminderEnabled
        
        do {
            try modelContext.save()
            SyncCenter.shared.enqueueTreatmentUpsert(treatmentId: treatment.id, familyId: familyId, modelContext: modelContext)
            SyncCenter.shared.flushGlobal(modelContext: modelContext)
            if isNewTreatment {
                AppAnalytics.contentCreated(type: analyticsType)
                if isFirstTreatment {
                    AppAnalytics.featureFirstUse(feature: analyticsType)
                }
            }
        } catch { return }
        
        if reminderEnabled {
            Task {
                let granted = await TreatmentNotificationManager.requestAuthorization()
                if granted { TreatmentNotificationManager.schedule(treatment: treatment, childName: childName) }
            }
        } else {
            TreatmentNotificationManager.cancel(treatmentId: treatment.id)
        }
        
        if !pendingAttachmentURLs.isEmpty {
            KBEventBus.shared.emit(.treatmentAttachmentPending(
                urls: pendingAttachmentURLs,
                treatmentId: treatment.id,
                familyId: familyId,
                childId: resolvedChildIdForSave
            ))
        }
        onSaved?(treatment.id)
        dismiss()
    }
    
    private func applyFields(to t: KBTreatment, uid: String, now: Date, endDate: Date?) {
        t.drugName         = drugName
        t.activeIngredient = activeIngredient.isEmpty ? nil : activeIngredient
        t.dosageValue      = dosageValue
        t.dosageUnit       = dosageUnit
        t.isLongTerm       = isLongTerm
        t.durationDays     = effectiveDurationDays
        t.startDate        = startDate
        t.endDate          = endDate
        t.dailyFrequency   = dailyFrequency
        t.intervalBetweenDosesDays = intervalBetweenDosesDays
        t.scheduleTimes    = normalizedScheduleTimesForSave()
        t.notes            = notes.isEmpty ? nil : notes
        t.updatedBy        = uid
        t.updatedAt        = now
        t.childId          = resolvedChildIdForSave
        t.petId            = resolvedPetIdForSave
    }
}

// MARK: - TimePickerField

struct TimePickerField: View {
    @Binding var timeString: String
    
    private var date: Binding<Date> {
        Binding(
            get: {
                let comps = timeString.split(separator: ":").compactMap { Int($0) }
                var dc = DateComponents()
                dc.hour   = comps[safe: 0] ?? 8
                dc.minute = comps[safe: 1] ?? 0
                return Calendar.current.date(from: dc) ?? Date()
            },
            set: { d in
                let h = Calendar.current.component(.hour, from: d)
                let m = Calendar.current.component(.minute, from: d)
                timeString = String(format: "%02d:%02d", h, m)
            }
        )
    }
    
    var body: some View {
        DatePicker("", selection: date, displayedComponents: .hourAndMinute)
            .labelsHidden()
            .environment(\.locale, kbDeviceLocale())
            .environment(\.calendar, kbDeviceCalendar())
    }
}

// MARK: - Safe subscript

extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

private func localizedDayMonthYear(_ date: Date) -> String {
    return date.formatted(
        Date.FormatStyle()
            .day()
            .month(.abbreviated)
            .year()
            .locale(kbDeviceLocale())
    )
}
