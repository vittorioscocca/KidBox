//
//  BloodPressureSessionView.swift
//  KidBox
//
//  Misurazione guidata:
//    riposo da seduti (5 min) → lettura 1 → pausa (1 min) → lettura 2 → …
//    → riepilogo con la media → salvataggio.
//
//  I timer si basano su una data di fine, non su un contatore: sopravvivono
//  allo schermo bloccato e al passaggio in background. A fine timer suona una
//  notifica locale se l'app non è in primo piano.
//

import SwiftUI
import SwiftData
import Combine
import UIKit
import FirebaseAuth

struct BloodPressureSessionView: View {

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let familyId: String
    let childId: String
    let subjectName: String
    let colorsByCategory: Bool
    /// Programma da cui nasce la sessione (numero di letture e legame con la misurazione).
    let plan: KBBloodPressurePlan?

    private enum Phase { case intro, rest, reading, gap, summary }

    private static let restSeconds = BloodPressureProtocol.restSeconds
    private static let gapSeconds = BloodPressureProtocol.gapSeconds

    @State private var phase: Phase = .intro
    @State private var total = 3
    @State private var readings: [BPReading] = []
    @State private var firstReadingAt: Date?

    @State private var endsAt: Date?
    @State private var duration: TimeInterval = 1
    @State private var now = Date()

    @State private var systolic = 120
    @State private var diastolic = 80
    @State private var pulse: Int?
    @State private var notes = ""
    @State private var confirmClose = false

    // Apple Salute: se chi misura è il titolare del telefono, durante ogni
    // lettura si cerca in Salute una misura nuova (es. Withings via Health Mate)
    // e si riempiono le rotelle. Resta da confermare a mano.
    @State private var sessionStartedAt = Date()
    @State private var healthSince = Date()
    @State private var usedHealthIds: Set<UUID> = []
    @State private var healthFound: KBHealthBloodPressureSample?
    @State private var lastHealthPoll = Date.distantPast
    @State private var healthPolling = false

    /// I dati di Salute sono del titolare del telefono: si usano solo quando
    /// la sessione è sua, mai per un figlio o un altro adulto della famiglia.
    private var healthEnabled: Bool {
        KBHealthKitService.shared.isAvailable && childId == Auth.auth().currentUser?.uid
    }

    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var remaining: TimeInterval { max(0, (endsAt ?? now).timeIntervalSince(now)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    switch phase {
                    case .intro:   introView
                    case .rest:    timerView(
                        title: "Riposo",
                        message: "Siediti con la schiena appoggiata e i piedi a terra, il braccio appoggiato all'altezza del cuore. Respira con calma e non parlare.",
                        skip: "Salta il riposo")
                    case .reading: readingView
                    case .gap:     timerView(
                        title: "Pausa",
                        message: "Resta seduto, non muoverti e non parlare. Fra poco la misurazione \(readings.count + 1) di \(total).",
                        skip: "Salta la pausa")
                    case .summary: summaryView
                    }
                }
                .padding(20)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .background(KBTheme.background(colorScheme).ignoresSafeArea())
            .navigationTitle("Misura la pressione")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { requestClose() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel(Text("Chiudi"))
                }
            }
            .confirmationDialog("Chiudere la misurazione?", isPresented: $confirmClose, titleVisibility: .visible) {
                if !readings.isEmpty {
                    Button("Salva le misurazioni fatte") { save() }
                }
                Button("Esci senza salvare", role: .destructive) { finish() }
                Button("Continua", role: .cancel) { }
            }
        }
        .interactiveDismissDisabled(phase != .intro)
        .onReceive(ticker) { date in
            now = date
            tick()
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if let plan { total = min(max(plan.readingsPerSession, 1), 3) }
            seedDefaults()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            BloodPressureReminderService.cancelTimerEnd()
        }
    }

    // MARK: - Intro

    private var introView: some View {
        VStack(spacing: 20) {
            Image(systemName: "heart.text.square.fill")
                .font(.system(size: 56))
                .foregroundStyle(KBTheme.tint)
                .padding(.top, 8)

            VStack(spacing: 6) {
                Text("Misurazione guidata")
                    .font(.title2.bold())
                Text(verbatim: subjectName)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 14) {
                stepRow(number: 1, text: "5 minuti di riposo da seduti, senza parlare")
                stepRow(number: 2, text: "Prima misurazione col tuo misuratore: inserisci i valori")
                stepRow(number: 3, text: "1 minuto di pausa, immobile, poi la misurazione successiva")
                stepRow(number: 4, text: "Alla fine salvo la media delle misurazioni")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))

            VStack(alignment: .leading, spacing: 8) {
                Text("Quante misurazioni")
                    .font(.subheadline.weight(.semibold))
                Picker("Quante misurazioni", selection: $total) {
                    Text(verbatim: "1").tag(1)
                    Text(verbatim: "2").tag(2)
                    Text(verbatim: "3").tag(3)
                }
                .pickerStyle(.segmented)
            }

            Button { startRest() } label: {
                Text("Inizia")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.tint))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
    }

    private func stepRow(number: Int, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(verbatim: "\(number)")
                .font(.caption.bold())
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Circle().fill(KBTheme.tint))
            Text(text).font(.subheadline)
        }
    }

    // MARK: - Timer (riposo e pausa)

    private func timerView(title: LocalizedStringKey, message: LocalizedStringKey, skip: LocalizedStringKey) -> some View {
        VStack(spacing: 24) {
            Text(title)
                .font(.title2.bold())
                .padding(.top, 8)

            ZStack {
                Circle().stroke(KBTheme.tint.opacity(0.15), lineWidth: 14)
                Circle()
                    .trim(from: 0, to: CGFloat(1 - remaining / max(duration, 1)))
                    .stroke(KBTheme.tint, style: StrokeStyle(lineWidth: 14, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.5), value: remaining)
                Text(verbatim: clock(remaining))
                    .font(.system(size: 56, weight: .semibold, design: .rounded).monospacedDigit())
            }
            .frame(width: 240, height: 240)

            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)

            progressDots

            Button(skip) { advanceFromTimer() }
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Lettura

    private var readingView: some View {
        VStack(spacing: 20) {
            VStack(spacing: 6) {
                Text("Misurazione \(readings.count + 1) di \(total)")
                    .font(.title2.bold())
                Text("Esegui ora la misurazione col tuo misuratore, poi inserisci i valori.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 8)

            progressDots

            if healthEnabled { healthStatus }

            VStack(spacing: 6) {
                BPReadingWheel(systolic: $systolic, diastolic: $diastolic, pulse: $pulse)
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))

            Button { confirmReading() } label: {
                Group {
                    if readings.count + 1 < total { Text("Conferma e continua") } else { Text("Conferma") }
                }
                .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.tint))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var healthStatus: some View {
        Group {
            if let found = healthFound {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Letta da Apple Salute").font(.subheadline.weight(.semibold))
                        Text(verbatim: "\(found.sourceName) · \(found.measuredAt.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("In attesa della misura da Apple Salute…").font(.subheadline.weight(.semibold))
                        Text("Se il misuratore scrive in Salute (per esempio Withings con Health Mate), i valori compaiono qui da soli. Altrimenti inseriscili a mano.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.cardBackground(colorScheme)))
    }

    private var progressDots: some View {
        HStack(spacing: 8) {
            ForEach(0..<total, id: \.self) { i in
                Circle()
                    .fill(i < readings.count ? KBTheme.tint : KBTheme.tint.opacity(0.2))
                    .frame(width: 10, height: 10)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Riepilogo

    private var summaryView: some View {
        let avg = BPReadings.average(readings)
        return VStack(spacing: 20) {
            Text("Misurazione completata")
                .font(.title2.bold())
                .padding(.top, 8)

            if let avg {
                VStack(spacing: 8) {
                    Group {
                        if readings.count > 1 { Text("Valore medio") } else { Text("Valore") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: "\(avg.systolic)/\(avg.diastolic)")
                        .font(.system(size: 54, weight: .bold, design: .rounded).monospacedDigit())
                    Text(verbatim: "mmHg").font(.subheadline).foregroundStyle(.secondary)
                    if let pulse = avg.pulse {
                        Label {
                            Text(verbatim: "\(pulse)")
                        } icon: {
                            Image(systemName: "heart.fill")
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    if colorsByCategory {
                        let cat = BPCategory.of(systolic: avg.systolic, diastolic: avg.diastolic)
                        Text(cat.title)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .background(Capsule().fill(cat.color.opacity(0.2)))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(20)
                .background(RoundedRectangle(cornerRadius: 18).fill(KBTheme.cardBackground(colorScheme)))
            }

            if readings.count > 1 {
                VStack(spacing: 0) {
                    ForEach(Array(readings.enumerated()), id: \.element.id) { i, r in
                        HStack {
                            Text("Misurazione \(i + 1)").font(.subheadline)
                            Spacer()
                            Text(verbatim: "\(r.systolic)/\(r.diastolic)")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                            if let p = r.pulse {
                                Text(verbatim: "· \(p)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 10)
                        if i < readings.count - 1 { Divider() }
                    }
                }
                .padding(.horizontal, 16)
                .background(RoundedRectangle(cornerRadius: 16).fill(KBTheme.cardBackground(colorScheme)))
            }

            TextField("Note (facoltative)", text: $notes, axis: .vertical)
                .lineLimit(1...4)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.cardBackground(colorScheme)))

            Button { save() } label: {
                Text("Salva")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(RoundedRectangle(cornerRadius: 14).fill(KBTheme.tint))
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Flusso

    private func startRest() {
        sessionStartedAt = Date()
        healthSince = sessionStartedAt
        if healthEnabled {
            Task { _ = await KBHealthKitService.shared.requestBloodPressureAuthorization() }
        }
        beginTimer(Self.restSeconds,
                   notificationTitle: "Riposo finito",
                   notificationBody: "È il momento della prima misurazione.")
        phase = .rest
    }

    private func beginTimer(_ seconds: TimeInterval, notificationTitle: String, notificationBody: String) {
        duration = seconds
        now = Date()
        endsAt = now.addingTimeInterval(seconds)
        Task { await BloodPressureReminderService.scheduleTimerEnd(after: seconds, titleKey: notificationTitle, bodyKey: notificationBody) }
    }

    private func tick() {
        pollHealthIfNeeded()
        guard phase == .rest || phase == .gap, let endsAt, now >= endsAt else { return }
        advanceFromTimer()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func advanceFromTimer() {
        BloodPressureReminderService.cancelTimerEnd()
        endsAt = nil
        healthFound = nil
        lastHealthPoll = .distantPast
        phase = .reading
    }

    /// Ogni 4 secondi durante la lettura: la misura più vecchia non ancora
    /// usata, presa dopo la lettura precedente. Health Mate scrive in Salute
    /// quando sincronizza, quindi a volte serve aprirla un momento.
    private func pollHealthIfNeeded() {
        guard phase == .reading, healthEnabled, healthFound == nil, !healthPolling,
              now.timeIntervalSince(lastHealthPoll) >= 4 else { return }
        healthPolling = true
        lastHealthPoll = now
        let since = healthSince
        Task {
            let samples = await KBHealthKitService.shared.bloodPressureSamples(since: since)
            healthPolling = false
            guard phase == .reading, healthFound == nil,
                  let sample = samples.filter({ !usedHealthIds.contains($0.id) })
                                      .min(by: { $0.measuredAt < $1.measuredAt })
            else { return }
            healthFound = sample
            systolic = sample.systolic
            diastolic = sample.diastolic
            pulse = sample.pulse
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    private func confirmReading() {
        readings.append(BPReading(systolic: systolic, diastolic: diastolic, pulse: pulse))
        if let found = healthFound {
            usedHealthIds.insert(found.id)
            healthSince = found.measuredAt.addingTimeInterval(1)
            if firstReadingAt == nil { firstReadingAt = found.measuredAt }
        } else {
            healthSince = Date()
        }
        healthFound = nil
        if firstReadingAt == nil { firstReadingAt = Date() }
        if readings.count >= total {
            phase = .summary
        } else {
            beginTimer(Self.gapSeconds,
                       notificationTitle: "Pausa finita",
                       notificationBody: "È il momento della misurazione successiva.")
            phase = .gap
        }
    }

    private func requestClose() {
        if phase == .intro { finish() } else { confirmClose = true }
    }

    private func save() {
        guard !readings.isEmpty else { finish(); return }
        BloodPressureRepository.createEntry(
            familyId: familyId,
            childId: childId,
            measuredAt: firstReadingAt ?? Date(),
            readings: readings,
            notes: notes,
            planId: plan?.id,
            context: modelContext
        )
        finish()
    }

    private func finish() {
        BloodPressureReminderService.cancelTimerEnd()
        dismiss()
    }

    // MARK: - Util

    /// Dall'ultima misurazione di questa persona, se c'è: le rotelle partono vicino al suo valore.
    private func seedDefaults() {
        let cid = childId
        var descriptor = FetchDescriptor<KBBloodPressureEntry>(
            predicate: #Predicate { $0.childId == cid && $0.isDeleted == false },
            sortBy: [SortDescriptor(\.measuredAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        if let last = (try? modelContext.fetch(descriptor))?.first {
            systolic = last.avgSystolic
            diastolic = last.avgDiastolic
            pulse = last.avgPulse
        }
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let s = Int(seconds.rounded(.up))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
