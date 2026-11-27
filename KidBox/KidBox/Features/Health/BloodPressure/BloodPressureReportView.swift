//
//  BloodPressureReportView.swift
//  KidBox
//
//  Foglio «Esporta rapporto»: si sceglie il periodo e si apre l'anteprima del
//  PDF, da cui si condivide, si stampa o si salva in File.
//

import SwiftUI

struct BloodPressureReportView: View {

    @Environment(\.dismiss) private var dismiss

    let subjectName: String
    let birthDate: Date?
    let colorsByCategory: Bool
    /// Tutte le misurazioni della persona.
    let entries: [KBBloodPressureEntry]

    @State private var range: BPReportRange = .threeMonths
    @State private var customFrom = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var customTo = Date()
    @State private var preview: PreviewFile?
    @State private var failed = false

    private struct PreviewFile: Identifiable {
        let url: URL
        var id: URL { url }
    }

    private var interval: DateInterval? {
        range.interval(customFrom: customFrom, customTo: customTo)
    }

    /// Le misurazioni che finiranno nel rapporto, dalla più recente.
    private var selected: [KBBloodPressureEntry] {
        let alive = entries.filter { !$0.isDeleted }
        let inRange = interval.map { window in
            alive.filter { $0.measuredAt >= window.start && $0.measuredAt < window.end }
        } ?? alive
        return inRange.sorted { $0.measuredAt > $1.measuredAt }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Periodo del rapporto", selection: $range) {
                        Text("Ultimo mese").tag(BPReportRange.month)
                        Text("Ultimi 3 mesi").tag(BPReportRange.threeMonths)
                        Text("Ultimi 6 mesi").tag(BPReportRange.sixMonths)
                        Text("Ultimo anno").tag(BPReportRange.year)
                        Text("Tutte le misurazioni").tag(BPReportRange.all)
                        Text("Scegli le date").tag(BPReportRange.custom)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()

                    if range == .custom {
                        DatePicker("Dal", selection: $customFrom, in: ...Date(), displayedComponents: .date)
                        DatePicker("Al", selection: $customTo, in: ...Date(), displayedComponents: .date)
                    }
                } header: {
                    Text("Periodo del rapporto")
                } footer: {
                    if selected.isEmpty {
                        Text("Nessuna misurazione in questo periodo")
                    } else {
                        Text("Misurazioni: \(selected.count)")
                    }
                }

                Section {
                    Button(action: export) {
                        Label("Crea rapporto PDF", systemImage: "doc.richtext")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(selected.isEmpty)
                } footer: {
                    Text("Il PDF contiene medie, valori più alti e tutte le misurazioni con giorno e ora. Dall'anteprima puoi inviarlo al medico, stamparlo o salvarlo.")
                }
            }
            .navigationTitle("Esporta rapporto")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Chiudi") { dismiss() }
                }
            }
            .sheet(item: $preview, onDismiss: removeTemporaryFile) { file in
                QuickLookPreview(urls: [file.url], initialIndex: 0)
                    .ignoresSafeArea()
            }
            .alert("Non sono riuscito a creare il PDF", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            }
        }
    }

    private func export() {
        let list = selected
        guard let newest = list.first, let oldest = list.last else { return }
        // Con un periodo scelto la testata riporta quello, non il primo e l'ultimo valore.
        let from = interval?.start ?? oldest.measuredAt
        let to = interval.map { $0.end.addingTimeInterval(-1) } ?? newest.measuredAt
        let age = birthDate.flatMap {
            Calendar.current.dateComponents([.year], from: $0, to: Date()).year
        }
        let data = BPReportData(
            subjectName: subjectName,
            age: age,
            from: from,
            to: to,
            showsCategories: colorsByCategory,
            rows: list.map {
                BPReportData.Row(
                    date: $0.measuredAt,
                    systolic: $0.avgSystolic,
                    diastolic: $0.avgDiastolic,
                    pulse: $0.avgPulse,
                    readings: $0.readings,
                    notes: $0.notes
                )
            }
        )
        let pdf = BloodPressureReportPDF.render(data, locale: kbDeviceLocale())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName())
        do {
            try pdf.write(to: url, options: [.atomic, .completeFileProtection])
            preview = PreviewFile(url: url)
        } catch {
            failed = true
        }
    }

    /// Il nome con cui il medico riceve il file: «Pressione Mario Rossi 2026-11-27.pdf».
    private func fileName() -> String {
        let day = Date().formatted(.iso8601.year().month().day())
        let base = [NSLocalizedString("Pressione", comment: ""), subjectName, day]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let safe = base.components(separatedBy: CharacterSet(charactersIn: "/\\:")).joined(separator: "-")
        return safe + ".pdf"
    }

    /// Sono dati sanitari: chiusa l'anteprima, la copia temporanea non serve più.
    private func removeTemporaryFile() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName())
        try? FileManager.default.removeItem(at: url)
    }
}
