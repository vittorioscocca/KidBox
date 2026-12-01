//
//  PermissionsSettingsView.swift
//  KidBox
//
//  Impostazioni → Permessi: riepilogo di tutti i permessi di sistema che
//  KidBox usa, con lo stato su questo dispositivo.
//
//  iOS non lascia a un'app revocare un permesso, né richiederlo una seconda
//  volta dopo un «Non consentire»: il popup di sistema compare solo finché lo
//  stato è «non deciso». Quindi:
//  - non ancora chiesto → «Consenti» fa partire la richiesta di sistema;
//  - già deciso (concesso o negato) → «Impostazioni» apre la pagina di
//    KidBox nell'app Impostazioni, dove si concede o si revoca.
//  Al rientro in primo piano gli stati si rileggono.
//
//  Salute è un caso a parte: HealthKit non dice mai se la lettura è stata
//  concessa (per privacy), solo se la richiesta è già stata fatta.
//

import SwiftUI
import Combine
import AVFoundation
import Photos
import CoreLocation
import EventKit
import Contacts
import UserNotifications
import HealthKit
#if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
import AlarmKit
#endif

// MARK: - Modello

enum KBPermissionKind: String, CaseIterable, Identifiable {
    case notifications, alarms, location, camera, photos, microphone, calendars, contacts, health

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .notifications: "Notifiche"
        case .alarms:        "Sveglie"
        case .location:      "Posizione"
        case .camera:        "Fotocamera"
        case .photos:        "Foto"
        case .microphone:    "Microfono"
        case .calendars:     "Calendari"
        case .contacts:      "Contatti"
        case .health:        "Salute"
        }
    }

    var purpose: LocalizedStringKey {
        switch self {
        case .notifications: "Messaggi, promemoria e avvisi della famiglia"
        case .alarms:        "Promemoria urgenti che suonano come una sveglia"
        case .location:      "Condivisione della posizione e avvisi di zona"
        case .camera:        "Foto, scansione di documenti e codici QR"
        case .photos:        "Allegare e salvare foto e video"
        case .microphone:    "Messaggi vocali in chat"
        case .calendars:     "Mostrare in KidBox gli eventi del telefono"
        case .contacts:      "Salvare in rubrica un contatto ricevuto in chat"
        case .health:        "Allenamenti, passi e pressione da Apple Salute"
        }
    }

    var icon: String {
        switch self {
        case .notifications: "bell.badge.fill"
        case .alarms:        "alarm.fill"
        case .location:      "location.fill"
        case .camera:        "camera.fill"
        case .photos:        "photo.on.rectangle"
        case .microphone:    "mic.fill"
        case .calendars:     "calendar"
        case .contacts:      "person.crop.circle"
        case .health:        "heart.fill"
        }
    }
}

enum KBPermissionState: Equatable {
    case notDetermined
    case granted
    /// Concesso con un limite: posizione solo in uso, foto selezionate…
    case partial(LocalizedStringKey)
    case denied
    /// Bloccato da Tempo di utilizzo o da un profilo: l'utente non può cambiarlo.
    case restricted
    /// Salute: richiesta fatta, ma iOS non dice cosa è stato concesso.
    case asked
    case unavailable

    var label: LocalizedStringKey {
        switch self {
        case .notDetermined:      "Non ancora chiesto"
        case .granted:            "Consentito"
        case .partial(let text):  text
        case .denied:             "Non consentito"
        case .restricted:         "Limitato dal dispositivo"
        case .asked:              "Gestito in Salute"
        case .unavailable:        "Non disponibile"
        }
    }

    var color: Color {
        switch self {
        case .granted:                 .green
        case .partial, .asked:         .orange
        case .denied, .restricted:     .red
        case .notDetermined, .unavailable: .secondary
        }
    }
}

@MainActor
final class KBPermissionsModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var states: [KBPermissionKind: KBPermissionState] = [:]

    private let locationManager = CLLocationManager()

    override init() {
        super.init()
        locationManager.delegate = self
    }

    var visibleKinds: [KBPermissionKind] {
        KBPermissionKind.allCases.filter { states[$0] != .unavailable }
    }

    func refresh() async {
        var s: [KBPermissionKind: KBPermissionState] = [:]

        // Notifiche
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .ephemeral: s[.notifications] = .granted
        case .provisional:            s[.notifications] = .partial("Consegna silenziosa")
        case .denied:                 s[.notifications] = .denied
        case .notDetermined:          s[.notifications] = .notDetermined
        @unknown default:             s[.notifications] = .notDetermined
        }

        // Sveglie (AlarmKit, non su Mac)
        #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        switch AlarmManager.shared.authorizationState {
        case .authorized:    s[.alarms] = .granted
        case .denied:        s[.alarms] = .denied
        case .notDetermined: s[.alarms] = .notDetermined
        @unknown default:    s[.alarms] = .notDetermined
        }
        #else
        s[.alarms] = .unavailable
        #endif

        // Posizione
        switch locationManager.authorizationStatus {
        case .authorizedAlways:
            s[.location] = locationManager.accuracyAuthorization == .reducedAccuracy
                ? .partial("Sempre, ma approssimata") : .granted
        case .authorizedWhenInUse:
            s[.location] = .partial("Solo mentre usi l'app")
        case .denied:        s[.location] = .denied
        case .restricted:    s[.location] = .restricted
        case .notDetermined: s[.location] = .notDetermined
        @unknown default:    s[.location] = .notDetermined
        }

        // Fotocamera e microfono
        s[.camera] = Self.map(AVCaptureDevice.authorizationStatus(for: .video))
        #if targetEnvironment(macCatalyst)
        s[.microphone] = Self.map(AVCaptureDevice.authorizationStatus(for: .audio))
        #else
        switch AVAudioApplication.shared.recordPermission {
        case .granted:      s[.microphone] = .granted
        case .denied:       s[.microphone] = .denied
        case .undetermined: s[.microphone] = .notDetermined
        @unknown default:   s[.microphone] = .notDetermined
        }
        #endif

        // Foto
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized:    s[.photos] = .granted
        case .limited:       s[.photos] = .partial("Solo le foto selezionate")
        case .denied:        s[.photos] = .denied
        case .restricted:    s[.photos] = .restricted
        case .notDetermined: s[.photos] = .notDetermined
        @unknown default:    s[.photos] = .notDetermined
        }

        // Calendari
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:    s[.calendars] = .granted
        case .writeOnly:     s[.calendars] = .partial("Solo aggiunta di eventi")
        case .denied:        s[.calendars] = .denied
        case .restricted:    s[.calendars] = .restricted
        case .notDetermined: s[.calendars] = .notDetermined
        @unknown default:    s[.calendars] = .notDetermined
        }

        // Contatti
        switch CNContactStore.authorizationStatus(for: .contacts) {
        case .authorized:    s[.contacts] = .granted
        case .limited:       s[.contacts] = .partial("Solo i contatti selezionati")
        case .denied:        s[.contacts] = .denied
        case .restricted:    s[.contacts] = .restricted
        case .notDetermined: s[.contacts] = .notDetermined
        @unknown default:    s[.contacts] = .notDetermined
        }

        // Salute: si sa solo se la richiesta è già stata fatta.
        if HKHealthStore.isHealthDataAvailable() {
            let workout: Set<HKObjectType> = [HKObjectType.workoutType()]
            let status = try? await HKHealthStore().statusForAuthorizationRequest(toShare: [], read: workout)
            s[.health] = status == .unnecessary ? .asked : .notDetermined
        } else {
            s[.health] = .unavailable
        }

        states = s
    }

    /// Popup di sistema, solo per i permessi ancora da decidere.
    func request(_ kind: KBPermissionKind) async {
        switch kind {
        case .notifications:
            _ = await KBReminderPermission.requestIfNeeded()
        case .alarms:
            _ = await KBUrgentAlarmService.ensureAuthorization()
        case .location:
            // La risposta arriva al delegate, che rilegge gli stati.
            locationManager.requestWhenInUseAuthorization()
            return
        case .camera:
            _ = await AVCaptureDevice.requestAccess(for: .video)
        case .photos:
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        case .microphone:
            #if targetEnvironment(macCatalyst)
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            #else
            _ = await AVAudioApplication.requestRecordPermission()
            #endif
        case .calendars:
            _ = try? await EKEventStore().requestFullAccessToEvents()
        case .contacts:
            _ = try? await CNContactStore().requestAccess(for: .contacts)
        case .health:
            try? await KBHealthKitService.shared.requestAuthorization()
        }
        await refresh()
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in await self.refresh() }
    }

    private static func map(_ status: AVAuthorizationStatus) -> KBPermissionState {
        switch status {
        case .authorized:    .granted
        case .denied:        .denied
        case .restricted:    .restricted
        case .notDetermined: .notDetermined
        @unknown default:    .notDetermined
        }
    }
}

// MARK: - Vista

struct PermissionsSettingsView: View {
    @StateObject private var model = KBPermissionsModel()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    private var backgroundColor: Color {
        colorScheme == .dark
            ? Color(red: 0.13, green: 0.13, blue: 0.13)
            : Color(red: 0.961, green: 0.957, blue: 0.945)
    }

    private var cardBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.18, green: 0.18, blue: 0.18)
            : Color(.systemBackground)
    }

    var body: some View {
        List {
            Section {
                Text("Qui vedi cosa KidBox può usare su questo dispositivo. Un permesso mai chiesto si concede da qui; per revocarlo o riattivarlo, iOS ti porta nelle Impostazioni di KidBox.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(cardBackground)

            Section {
                ForEach(model.visibleKinds) { kind in
                    row(kind)
                }
            }
            .listRowBackground(cardBackground)

            Section {
                Button {
                    openSettings()
                } label: {
                    Label("Apri le Impostazioni di KidBox", systemImage: "gear")
                }
            } footer: {
                Text("Apple Salute non dice alle app quali dati hai concesso: per cambiarli apri Salute → profilo → App → KidBox.")
            }
            .listRowBackground(cardBackground)
        }
        .scrollContentBackground(.hidden)
        .background(backgroundColor)
        .navigationTitle("Permessi")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refresh() } }
        }
    }

    @ViewBuilder
    private func row(_ kind: KBPermissionKind) -> some View {
        let state = model.states[kind] ?? .notDetermined
        HStack(spacing: 12) {
            Image(systemName: kind.icon)
                .foregroundStyle(KBTheme.bubbleTint)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(kind.title)
                    .foregroundStyle(.primary)
                Text(kind.purpose)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Circle().fill(state.color).frame(width: 7, height: 7)
                    Text(state.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(state.color == .secondary ? Color.secondary : state.color)
                }
                .padding(.top, 1)
            }
            Spacer(minLength: 8)
            actionButton(kind, state: state)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func actionButton(_ kind: KBPermissionKind, state: KBPermissionState) -> some View {
        switch state {
        case .notDetermined:
            Button("Consenti") {
                Task { await model.request(kind) }
            }
            .buttonStyle(.borderedProminent)
            .tint(KBTheme.bubbleTint)
            .controlSize(.small)
        case .restricted, .unavailable:
            EmptyView()
        default:
            // Un Button per ramo: il ternario fra due letterali diventa String
            // e salta il catalogo.
            Group {
                if state == .denied {
                    Button("Attiva") { openSettings() }
                } else {
                    Button("Gestisci") { openSettings() }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}

#Preview {
    NavigationStack {
        PermissionsSettingsView()
    }
}
