//
//  SettingsView.swift
//  KidBox
//

import SwiftUI
import SwiftData
import Combine
import FirebaseAuth
internal import os

/// App settings screen.
struct SettingsView: View {
    @EnvironmentObject private var coordinator: AppCoordinator
    @StateObject private var vm = SettingsViewModel()
    @Environment(\.colorScheme) private var colorScheme
    
    // MARK: - Dynamic theme (same as LoginView)
    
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
    
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }
    
    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

#if DEBUG
    @State private var updateTestReport: String?
#endif
    
    @Query private var families: [KBFamily]
    /// «Sicurezza» compare con la cassaforte v2 accesa per l'utente (config/keyVault).
    @State private var showSecurity = false

    @AppStorage(KBHomeDashboardPreference.key) private var showHomeDashboard = false
    @AppStorage(KBHomeWeatherPreference.key) private var showHomeWeather = false
    @AppStorage(TodoCompletedRetention.key) private var todoCompletedRetention = TodoCompletedRetention.default.rawValue

    var body: some View {
        settingsList
            .task {
                guard let uid = Auth.auth().currentUser?.uid else { return }
                showSecurity = await FamilyKeyVault.flags(uid: uid).active
            }
    }

    private var settingsList: some View {
        List {
            // La famiglia sta in una card sua, sopra l'elenco: è la prima cosa
            // che si viene a cercare qui, e una riga fra le altre non lo diceva.
            Section {
                SettingsFamilyCard()
                    .listRowBackground(cardBackground)
            }

            // Le impostazioni vere e proprie: tutto quello che cambia come
            // l'app si comporta su questo dispositivo.
            Section {
                NavigationLink {
                    AppearanceSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: coordinator.appearanceMode.icon)
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tema")
                                .foregroundStyle(.primary)
                            Text(coordinator.appearanceMode.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    WidgetSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "rectangle.3.group.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Widget")
                                .foregroundStyle(.primary)
                            Text(WidgetSettingsView.summary(dashboard: showHomeDashboard, weather: showHomeWeather))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    LanguageSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "globe")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lingua")
                                .foregroundStyle(.primary)
                            Text(LanguageManager.shared.current.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    TodoCompletedSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "checklist.checked")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("To-do completati")
                                .foregroundStyle(.primary)
                            Text((TodoCompletedRetention(rawValue: todoCompletedRetention) ?? .default).label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    MessageSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "message.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Messaggi")
                            .foregroundStyle(.primary)
                    }
                }
                .listRowBackground(cardBackground)
            
                NavigationLink {
                    AISettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "sparkles")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Assistente AI")
                            .foregroundStyle(.primary)
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    NewsSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "newspaper.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Notizie")
                                .foregroundStyle(.primary)
                            Text("Argomenti, città e offerte su misura")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)
            
                // La skill esiste solo in italiano: vedi `AlexaAvailability`.
                if AlexaAvailability.isAvailable {
                    NavigationLink {
                        AlexaSettingsView()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "hifispeaker.fill")
                                .foregroundStyle(KBTheme.bubbleTint)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Alexa")
                                    .foregroundStyle(.primary)
                                Text("Spesa e promemoria a voce sugli Echo")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(cardBackground)
                }

                NavigationLink {
                    NotificationSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "bell.badge")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Notifiche")
                            .foregroundStyle(.primary)
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    DevicesSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer.and.iphone")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Dispositivi collegati")
                                .foregroundStyle(.primary)
                            Text("Dove hai fatto l'accesso, e come uscirne")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    PrivacySettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "hand.raised.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Privacy")
                                .foregroundStyle(.primary)
                            Text("Report errori e log tecnici")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    PermissionsSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark.shield.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Permessi")
                                .foregroundStyle(.primary)
                            Text("Posizione, fotocamera, microfono, foto e altro")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    AutoFillSettingsView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "key.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Password")
                                .foregroundStyle(.primary)
                            Text("AutoFill e compilazione automatica")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                if showSecurity {
                    NavigationLink {
                        SecuritySettingsView(familyIds: families.map(\.id))
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(KBTheme.bubbleTint)
                                .frame(width: 22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Sicurezza")
                                    .foregroundStyle(.primary)
                                Text("Chiave della famiglia e nuovi dispositivi")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowBackground(cardBackground)
                }

                NavigationLink {
                    StorageUsageView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "externaldrive.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Utilizzo spazio")
                            .foregroundStyle(.primary)
                    }
                }
                .listRowBackground(cardBackground)
            } header: {
                Text("Impostazioni app")
            }

            // Supporto, guida, sito e recensione: non cambiano niente
            // dell'app, quindi stanno fuori dall'elenco qui sopra.
            Section {
                NavigationLink {
                    SupportChatView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "lifepreserver.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Assistente & Supporto")
                                .foregroundStyle(.primary)
                            Text("Domande, problemi e suggerimenti")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(cardBackground)

                // Sempre visibile, a differenza del popup di `ReviewPrompter` che
                // decide il sistema. Chi è scontento ha la voce qui sopra.
                Link(destination: ReviewPrompter.writeReviewURL) {
                    HStack(spacing: 12) {
                        Image(systemName: "star.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Valuta KidBox")
                                .foregroundStyle(.primary)
                            Text("Lascia una recensione sull'App Store")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listRowBackground(cardBackground)

                NavigationLink {
                    UserGuideWebView()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "book.fill")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Guida all'utilizzo")
                            .foregroundStyle(.primary)
                    }
                }
                .listRowBackground(cardBackground)

                // Apex e non www: `www.kidboxapp.com` risponde con un 301 verso
                // questo indirizzo, quindi si evita il rimbalzo.
                Link(destination: URL(string: "https://kidboxapp.com")!) {
                    HStack(spacing: 12) {
                        Image(systemName: "globe")
                            .foregroundStyle(KBTheme.bubbleTint)
                            .frame(width: 22)
                        Text("Sito web")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .listRowBackground(cardBackground)
            } header: {
                Text("Supporto")
            }

            // Versione/build/test: dentro la List così scorrono con il resto della pagina.
            Section {
                VStack(spacing: 6) {
                    Text("Versione \(appVersion)")
                    Text("Build \(appBuild)")
#if DEBUG
                    Button("Test aggiornamento") {
                        Task { updateTestReport = await AppUpdateChecker.shared.runDebugCheck() }
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 4)
                    if let updateTestReport {
                        Text(updateTestReport)
                            .font(.caption2)
                    }
#endif
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Versione \(appVersion), build \(appBuild)")
            }
            .listRowBackground(Color.clear)
        }
        .scrollContentBackground(.hidden)
        .background(backgroundColor)
        .navigationTitle("Impostazioni")
        .tint(.primary)
    }
}
