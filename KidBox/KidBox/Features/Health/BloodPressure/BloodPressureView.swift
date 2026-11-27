//
//  BloodPressureView.swift
//  KidBox
//
//  Scheda «Pressione» di Salute: grafico per settimana / mese / anno, medie,
//  valori più alti, programma di misurazione e storico.
//

import SwiftUI
import SwiftData

struct BloodPressureView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    let familyId: String
    let childId: String
    /// Aperta da un promemoria: parte subito la misurazione guidata.
    var startSession: Bool = false

    @Query private var entries: [KBBloodPressureEntry]
    @Query private var plans: [KBBloodPressurePlan]
    @Query private var children: [KBChild]
    @Query private var members: [KBFamilyMember]

    @State private var period: BPPeriod = .week
    @State private var offset = 0
    @State private var sheet: Sheet?
    @State private var didAutoStart = false
    /// L'elenco parte chiuso: la scheda mostra grafico e medie, le misurazioni si aprono a richiesta.
    @State private var historyExpanded = false
    @State private var selectedBucketId: Int?
    @State private var listRoute: BPBucketListRoute?
    @State private var healthAuto = true
    @State private var healthImporting = false
    @State private var healthOutcome: BloodPressureHealthSync.Outcome?

    private enum Sheet: Identifiable {
        case newEntry
        case editEntry(KBBloodPressureEntry)
        case session
        case plan(KBBloodPressurePlan?)
        case report

        var id: String {
            switch self {
            case .newEntry:            return "new"
            case .editEntry(let e):    return "edit-\(e.id)"
            case .session:             return "session"
            case .plan(let p):         return "plan-\(p?.id ?? "new")"
            case .report:              return "report"
            }
        }
    }

    init(familyId: String, childId: String, startSession: Bool = false) {
        self.familyId = familyId
        self.childId = childId
        self.startSession = startSession
        let fid = familyId
        let cid = childId
        _entries = Query(
            filter: #Predicate<KBBloodPressureEntry> {
                $0.familyId == fid && $0.childId == cid && $0.isDeleted == false
            },
            sort: \.measuredAt, order: .reverse
        )
        _plans = Query(filter: #Predicate<KBBloodPressurePlan> {
            $0.familyId == fid && $0.childId == cid && $0.isDeleted == false && $0.isActive == true
        })
        _children = Query(filter: #Predicate<KBChild> { $0.id == cid })
        _members = Query(filter: #Predicate<KBFamilyMember> { $0.userId == cid })
    }

    // MARK: Dati derivati

    private var subjectName: String { children.first?.name ?? members.first?.displayName ?? "" }
    /// Le fasce di colore sono quelle degli adulti: sui figli il grafico resta neutro.
    private var colorsByCategory: Bool { children.isEmpty }
    /// Per l'età nel rapporto: sui figli è nella scheda, sugli adulti arriva da Apple Salute.
    private var subjectBirthDate: Date? {
        children.first?.birthDate ?? KBHealthLinkStore.load(childId: childId)?.birthDate
    }
    private var activePlan: KBBloodPressurePlan? { plans.first { $0.isRunning() } }

    private var interval: DateInterval { BloodPressureStats.interval(for: period, offset: offset) }
    private var periodEntries: [KBBloodPressureEntry] { BloodPressureStats.entries(entries, in: interval) }
    private var buckets: [BPBucket] {
        BloodPressureStats.buckets(for: period, interval: interval, entries: periodEntries)
    }
    private var summary: BPSummary? { BloodPressureStats.summary(periodEntries) }

    // MARK: Body

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                periodPicker
                navigator

                chartBlock

                planCard

                if BloodPressureHealthSync.isAvailable(childId: childId) {
                    healthCard
                }

                if let summary {
                    averagesCard(summary)
                    highestCard(summary)
                }

                if !periodEntries.isEmpty {
                    historyBlock
                }

                // Vale per tutte le misurazioni, non solo per il periodo a schermo:
                // il rapporto chiede il suo.
                if !entries.isEmpty {
                    BloodPressureReportShareCard { sheet = .report }
                }

                Text("I valori servono a tenere traccia, non sono una diagnosi. Per qualunque dubbio parla con il medico.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .padding(.bottom, 40)
        }
        .kbRefreshable {
            await SyncCenter.shared.forceRefreshHealth(
                .bloodPressure, familyId: familyId, childId: childId, modelContext: modelContext
            )
            await importFromHealth()
        }
        .background(KBTheme.background(colorScheme).ignoresSafeArea())
        .navigationTitle("Pressione")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button { sheet = .session } label: {
                        Label("Misura ora (guidata)", systemImage: "timer")
                    }
                    Button { sheet = .newEntry } label: {
                        Label("Inserisci misurazione", systemImage: "square.and.pencil")
                    }
                    Button { sheet = .plan(activePlan) } label: {
                        if activePlan == nil {
                            Label("Crea programma", systemImage: "calendar.badge.clock")
                        } else {
                            Label("Programma", systemImage: "calendar.badge.clock")
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text("Aggiungi"))
            }
        }
        .sheet(item: $sheet) { item in
            switch item {
            case .newEntry:
                BloodPressureEntryEditView(familyId: familyId, childId: childId, entry: nil)
            case .editEntry(let entry):
                BloodPressureEntryEditView(familyId: familyId, childId: childId, entry: entry)
            case .session:
                BloodPressureSessionView(
                    familyId: familyId, childId: childId, subjectName: subjectName,
                    colorsByCategory: colorsByCategory, plan: activePlan
                )
            case .plan(let plan):
                BloodPressurePlanView(
                    familyId: familyId, childId: childId, subjectName: subjectName, plan: plan
                )
            case .report:
                BloodPressureReportView(
                    subjectName: subjectName, birthDate: subjectBirthDate,
                    colorsByCategory: colorsByCategory, entries: entries
                )
            }
        }
        .navigationDestination(item: $listRoute) { route in
            BloodPressureBucketListView(
                familyId: familyId, childId: childId, route: route, colorsByCategory: colorsByCategory
            )
        }
        .onChange(of: period) { _, _ in offset = 0; selectedBucketId = nil }
        .onChange(of: offset) { _, _ in selectedBucketId = nil }
        .onAppear {
            SyncCenter.shared.startBloodPressureRealtime(
                familyId: familyId, childId: childId, modelContext: modelContext
            )
            Task { await BloodPressureReminderService.refreshArmed(modelContext: modelContext) }
            if startSession && !didAutoStart {
                didAutoStart = true
                sheet = .session
            }
            healthAuto = BloodPressureHealthSync.isEnabled
            // Con un foglio aperto non fa niente: riparte quando si chiude.
            Task { await importFromHealth() }
        }
        // Dopo una misurazione (guidata o a mano) e al ritorno dall'app del
        // misuratore le misure nuove arrivano senza riaprire la scheda.
        .onChange(of: sheet?.id) { _, id in
            if id == nil { Task { await importFromHealth() } }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await importFromHealth() } }
        }
        .onDisappear { SyncCenter.shared.stopBloodPressureRealtime() }
    }

    // MARK: Periodo

    private var periodPicker: some View {
        Picker("Periodo del grafico", selection: $period) {
            Text("Settimana").tag(BPPeriod.week)
            Text("Mese").tag(BPPeriod.month)
            Text("Anno").tag(BPPeriod.year)
        }
        .pickerStyle(.segmented)
    }

    private var navigator: some View {
        HStack {
            navButton(systemImage: "chevron.left", label: "Periodo precedente") { offset -= 1 }
            Spacer()
            Text(verbatim: BloodPressureStats.title(for: period, interval: interval))
                .font(.headline)
            Spacer()
            navButton(systemImage: "chevron.right", label: "Periodo successivo") { offset += 1 }
                .disabled(offset >= 0)
                .opacity(offset >= 0 ? 0.35 : 1)
        }
    }

    private func navButton(systemImage: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .frame(width: 40, height: 40)
                .background(Circle().fill(KBTheme.cardBackground(colorScheme)))
                .overlay(Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
    }

    // MARK: Grafico

    private var chartBlock: some View {
        ZStack {
            BloodPressureChart(
                buckets: buckets,
                colorsByCategory: colorsByCategory,
                selectedId: $selectedBucketId,
                onOpen: { bucket in
                    listRoute = BPBucketListRoute(
                        title: bucket.listTitle,
                        start: bucket.interval.start,
                        end: bucket.interval.end
                    )
                }
            )
            if periodEntries.isEmpty {
                Group {
                    if entries.isEmpty { Text("Nessuna misurazione ancora") }
                    else { Text("Nessuna misurazione in questo periodo") }
                }
                .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Capsule().fill(KBTheme.cardBackground(colorScheme)))
            }
        }
    }

    // MARK: Apple Salute

    private var healthCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(
                get: { healthAuto },
                set: { value in
                    healthAuto = value
                    BloodPressureHealthSync.isEnabled = value
                    healthOutcome = nil
                    if value { Task { await importFromHealth() } }
                }
            )) {
                Label("Importa da Apple Salute", systemImage: "heart.circle")
                    .font(.subheadline.weight(.semibold))
            }
            .tint(KBTheme.tint)

            Group {
                if healthImporting {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Importo le misure…")
                    }
                } else {
                    switch healthOutcome {
                    case .imported(let count):
                        Text("Misurazioni importate: \(count)")
                    case .upToDate(found: true):
                        Text("Nessuna nuova misura da importare.")
                    case .upToDate(found: false):
                        Text("Non trovo misure in Apple Salute. Se ce ne sono, controlla che KidBox possa leggerle: in Salute tocca la tua foto, poi App e KidBox.")
                    case .offline:
                        Text("Senza connessione non importo: riprovo alla prossima apertura della scheda.")
                    case nil:
                        Text("Quando apri questa scheda porto qui le misure degli ultimi 30 giorni. Entrano nel diario della pressione, che vede anche la tua famiglia.")
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
    }

    private func importFromHealth() async {
        guard sheet == nil, !healthImporting,
              BloodPressureHealthSync.isAvailable(childId: childId),
              BloodPressureHealthSync.isEnabled else { return }
        healthImporting = true
        let outcome = await BloodPressureHealthSync.run(
            familyId: familyId, childId: childId, modelContext: modelContext)
        healthImporting = false
        guard let outcome else { return }
        // «Importate 3» non deve sparire al giro subito dopo che non trova niente di nuovo.
        if case .upToDate(found: true) = outcome, case .imported = healthOutcome { return }
        healthOutcome = outcome
    }

    // MARK: Programma

    @ViewBuilder
    private var planCard: some View {
        if let plan = activePlan {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Programma attivo", systemImage: "calendar.badge.clock")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("Modifica") { sheet = .plan(plan) }
                        .font(.subheadline)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("\(plan.readingsPerSession) misurazioni per sessione")
                        if plan.reminderOn, !plan.reminderMinutes.isEmpty {
                            Text(verbatim: "·")
                            Text(verbatim: plan.reminderMinutes.sorted()
                                .map { BloodPressureStats.timeString(minutes: $0) }.joined(separator: ", "))
                        }
                    }
                    if let end = plan.endDate {
                        Text("Fino al \(end.addingTimeInterval(-1).formatted(.dateTime.day().month(.abbreviated).year().locale(kbDeviceLocale())))")
                    } else {
                        Text("Senza scadenza")
                    }
                    if plan.reminderOn, !plan.reminderMinutes.isEmpty {
                        let done = BloodPressureStats.sessionsToday(plan: plan, entries: entries)
                        Text("Oggi: \(done) di \(plan.reminderMinutes.count) sessioni")
                            .foregroundStyle(done >= plan.reminderMinutes.count ? Color.green : Color.secondary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Button { sheet = .session } label: {
                    Label("Inizia misurazione", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(KBTheme.tint))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
        } else {
            VStack(spacing: 12) {
                Image(systemName: "heart.text.square")
                    .font(.largeTitle)
                    .foregroundStyle(KBTheme.tint)
                Text("Misura la pressione con metodo")
                    .font(.subheadline.weight(.semibold))
                Text("Crea un programma con gli orari e i promemoria, oppure misura subito con la procedura guidata: riposo, misurazioni ravvicinate e media.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button { sheet = .session } label: {
                        Text("Misura ora")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(RoundedRectangle(cornerRadius: 12).fill(KBTheme.tint))
                            .foregroundStyle(.white)
                    }
                    Button { sheet = .plan(nil) } label: {
                        Text("Crea programma")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(RoundedRectangle(cornerRadius: 12).fill(KBTheme.tint.opacity(0.14)))
                            .foregroundStyle(KBTheme.tint)
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
        }
    }

    // MARK: Medie e valori più alti

    private func averagesCard(_ s: BPSummary) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                stat(title: "Media sistole", value: "\(s.avgSystolic)", unit: "mmHg")
                stat(title: "Media diastole", value: "\(s.avgDiastolic)", unit: "mmHg")
                if let pulse = s.avgPulse {
                    stat(title: "Battito", value: "\(pulse)", unit: "bpm")
                }
            }
            if colorsByCategory {
                let cat = BPCategory.of(systolic: s.avgSystolic, diastolic: s.avgDiastolic)
                HStack(alignment: .top, spacing: 10) {
                    Circle().fill(cat.color).frame(width: 12, height: 12).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(cat.title).font(.subheadline.weight(.semibold)).foregroundStyle(cat.color)
                        Text(cat.verdict).font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(cat.color.opacity(0.12)))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).fill(KBTheme.cardBackground(colorScheme)))
    }

    private func stat(title: LocalizedStringKey, value: String, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(verbatim: value).font(.system(size: 32, weight: .bold, design: .rounded).monospacedDigit())
                Text(verbatim: unit).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func highestCard(_ s: BPSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Valori più alti")
                .font(.title3.bold())
                .padding(.top, 6)
            VStack(spacing: 0) {
                highestRow("Max sistole", entry: s.maxSystolic)
                Divider()
                highestRow("Max diastole", entry: s.maxDiastolic)
                Divider()
                highestRow("Min sistole", entry: s.minSystolic)
            }
            .padding(.horizontal, 16)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func highestRow(_ title: LocalizedStringKey, entry: KBBloodPressureEntry) -> some View {
        Button { sheet = .editEntry(entry) } label: {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(verbatim: "\(entry.avgSystolic)/\(entry.avgDiastolic) mmHg").fontWeight(.semibold)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Storico

    private var historyBlock: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Misurazioni")
                .font(.title3.bold())
                .padding(.top, 6)
            LazyVStack(spacing: 0) {
                historyToggle
                if historyExpanded {
                    ForEach(periodEntries) { entry in
                        Divider()
                        historyRow(entry)
                    }
                }
            }
            .padding(.horizontal, 16)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var historyToggle: some View {
        Button {
            withAnimation(.snappy) { historyExpanded.toggle() }
        } label: {
            HStack {
                Group {
                    if historyExpanded {
                        Text("Nascondi le misurazioni")
                    } else {
                        Text("Mostra le misurazioni (\(periodEntries.count))")
                    }
                }
                .font(.subheadline.weight(.semibold))
                Spacer()
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(historyExpanded ? 180 : 0))
            }
            .foregroundStyle(KBTheme.tint)
            .padding(.vertical, 15)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func historyRow(_ entry: KBBloodPressureEntry) -> some View {
        Button { sheet = .editEntry(entry) } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(colorsByCategory ? entry.category.color : KBTheme.tint)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(entry.avgSystolic)/\(entry.avgDiastolic)")
                        .font(.headline.monospacedDigit())
                    Text(entry.measuredAt, format: .dateTime.day().month(.abbreviated).year().hour().minute().locale(kbDeviceLocale()))
                        .font(.caption).foregroundStyle(.secondary)
                    if let note = entry.notes, !note.isEmpty {
                        Text(verbatim: note)
                            .font(.caption).italic()
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    if let pulse = entry.avgPulse {
                        Label {
                            Text(verbatim: "\(pulse)")
                        } icon: {
                            Image(systemName: "heart.fill")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    let n = entry.readings.count
                    if n > 1 {
                        Text("Media di \(n)").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
