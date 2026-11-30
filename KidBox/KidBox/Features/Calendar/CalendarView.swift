//
//  CalendarView.swift
//  KidBox
//
//  Created by vscocca on 10/03/26.
//

import SwiftUI
import SwiftData
import FirebaseAuth
import Combine

// MARK: - CalendarView

struct CalendarView: View {
    
    @EnvironmentObject private var coordinator: AppCoordinator
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme)  private var colorScheme
    @State private var sharePrefillTitle: String = ""
    @State private var sharePrefillNotes: String = ""
    @State private var sharePrefillDate: Date? = nil
    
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
    private var primaryText:   Color { .primary }
    private var secondaryText: Color { .secondary }
    private var accentPrimary: Color {
        colorScheme == .dark ? .white : .black
    }
    private var overlayScrim: Color {
        colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)
    }
    
    @Query(
        sort: \KBCalendarEvent.startDate,
        order: .forward
    ) private var allEvents: [KBCalendarEvent]

    /// I promemoria del calendario **sono** to-do: stessa collezione, stesse
    /// liste, stessa visibilità. Il calendario è solo un'altra porta.
    @Query(
        sort: \KBTodoItem.dueAt,
        order: .forward
    ) private var allTodos: [KBTodoItem]
    
    var familyId: String
    var highlightEventId: String? = nil
    
    private var events: [KBCalendarEvent] {
        let uid = KBUid.current
        return allEvents.filter {
            $0.familyId == familyId && !$0.isDeleted && $0.isVisible(to: uid)
        }
    }

    /// Gli eventi delle categorie accese (di default tutte). È quello che si
    /// disegna e si cerca; `events` resta intero per i link e le notifiche, che
    /// devono trovare l'evento anche con la sua categoria spenta.
    private var visibleEvents: [KBCalendarEvent] {
        hiddenCategories.isEmpty ? events : events.filter { !hiddenCategories.contains($0.category) }
    }

    /// Solo i to-do con una scadenza: gli altri vivono nel backlog «Da fare»
    /// e non hanno un giorno in cui disegnarli. Non hanno una categoria, quindi
    /// il filtro non li tocca.
    private var reminders: [KBTodoItem] {
        let uid = KBUid.current
        return allTodos.filter {
            $0.familyId == familyId && !$0.isDeleted && $0.dueAt != nil && $0.isVisible(to: uid)
        }
    }
    
    /// Il giorno attorno a cui si espandono le ricorrenze: segue il giorno
    /// selezionato e il mese sfogliato con le frecce.
    @State private var occurrenceAnchor = Date()

    /// Gli eventi espansi nelle loro ripetizioni, per tutto quello che si
    /// disegna. Una serie senza fine non si può espandere tutta: si prende
    /// l'anno del giorno guardato con un margine, come per il telefono.
    private var occurrences: [KBEventOccurrence] {
        let window = occurrenceWindow(around: occurrenceAnchor)
        return visibleEvents
            .flatMap { $0.occurrences(in: window) }
            .sorted { $0.startDate < $1.startDate }
    }

    /// Gli eventi dei calendari del telefono, in sola lettura. Quelli già
    /// copiati in KidBox non si disegnano due volte: vince la copia, che è
    /// quella che vede la famiglia.
    private var deviceEvents: [DeviceCalendarEvent] {
        // «Importati» spenti: né telefono né calendari iscritti.
        guard !hidesImported else { return [] }
        // Telefono (solo se acceso) e calendari iscritti da link (sempre: sono
        // della famiglia). Stesso trattamento a schermo, sola lettura.
        let external = (deviceCalendars.isShowing ? deviceCalendars.events : []) + feedStore.events
        guard !external.isEmpty else { return [] }
        let copied = Set(occurrences.map {
            DeviceCalendarEvent.dedupKey(title: $0.event.title, startDate: $0.startDate, isAllDay: $0.event.isAllDay)
        })
        return external.filter { !copied.contains($0.dedupKey) }
    }

    private var datesWithEvents: Set<DateComponents> {
        var comps = Set(
            occurrences.flatMap { occ in
                calendarDayComponentsCovered(start: occ.startDate, end: occ.endDate)
            }
        )
        for event in deviceEvents {
            // Fine esclusa, come in `deviceEventOccursOnDay`.
            let end = event.endDate > event.startDate ? event.endDate.addingTimeInterval(-1) : event.endDate
            comps.formUnion(calendarDayComponentsCovered(start: event.startDate, end: end))
        }
        // Anche i promemoria accendono il pallino del giorno: un calendario
        // che dice «niente» su un giorno con un promemoria sta mentendo.
        for reminder in reminders {
            guard let due = reminder.dueAt else { continue }
            comps.insert(Calendar.current.dateComponents([.year, .month, .day], from: due))
        }
        return comps
    }
    
    /// I pallini del Mese: per ogni giorno le categorie che hanno eventi (già
    /// filtrate dalle capsule) e se c'è altro (promemoria, calendari esterni).
    private var dayMarkers: [DateComponents: KBDayMarkers] {
        var map: [DateComponents: KBDayMarkers] = [:]
        for occ in occurrences {
            for comps in calendarDayComponentsCovered(start: occ.startDate, end: occ.endDate) {
                map[comps, default: KBDayMarkers()].categories.insert(occ.event.category)
            }
        }
        for event in deviceEvents {
            // Fine esclusa, come in `deviceEventOccursOnDay`.
            let end = event.endDate > event.startDate ? event.endDate.addingTimeInterval(-1) : event.endDate
            for comps in calendarDayComponentsCovered(start: event.startDate, end: end) {
                map[comps, default: KBDayMarkers()].hasImported = true
            }
        }
        for reminder in reminders {
            guard let due = reminder.dueAt else { continue }
            let comps = Calendar.current.dateComponents([.year, .month, .day], from: due)
            map[comps, default: KBDayMarkers()].hasReminders = true
        }
        return map
    }

    /// I pallini di un anno qualsiasi della vista Anno. Quello che è già
    /// calcolato (finestra attorno al giorno guardato, telefono, promemoria)
    /// più le ripetizioni delle serie in quell'anno: la vista scorre su
    /// ottant'anni, e una serie senza fine non si può espandere tutta in una
    /// volta. Ogni anno si calcola solo quando la sua sezione compare.
    private func yearDatesProvider() -> (Int) -> Set<DateComponents> {
        let base = datesWithEvents
        let series = visibleEvents.filter { $0.recurrence != .none }
        return { year in
            let cal = Calendar.current
            guard !series.isEmpty,
                  let start = cal.date(from: DateComponents(year: year, month: 1, day: 1)),
                  let interval = cal.dateInterval(of: .year, for: start) else { return base }
            var result = base
            for occ in series.flatMap({ $0.occurrences(in: interval) }) {
                result.formUnion(calendarDayComponentsCovered(start: occ.startDate, end: occ.endDate))
            }
            return result
        }
    }

    @State private var selectedDate = Date()
    @State private var searchText = ""
    /// Le categorie **spente** nelle capsule (le stesse del form dell'evento):
    /// di default nessuna, cioè tutte accese. Quelle spente non si disegnano né
    /// si cercano nelle viste Giorno, Settimana, Mese e Anno. I promemoria e i
    /// calendari del telefono non hanno una categoria: il filtro non li tocca.
    /// È una preferenza del dispositivo, come la vista scelta: **resta** anche
    /// chiudendo la riga delle capsule e l'app (valori grezzi separati da
    /// virgola in `UserDefaults`). Con la riga chiusa il pulsante del filtro
    /// resta pieno finché c'è una capsula spenta.
    ///
    /// Oltre alle sei categorie c'è la capsula «Importati» (chiave `imported`):
    /// gli eventi dei calendari del telefono e dei calendari iscritti da link.
    @AppStorage("kb.calendar.hiddenCategories") private var hiddenRaw = ""
    private static let importedKey = "imported"
    private var hiddenKeys: Set<String> {
        get { Set(hiddenRaw.split(separator: ",").map(String.init)) }
        nonmutating set { hiddenRaw = newValue.sorted().joined(separator: ",") }
    }
    private var hiddenCategories: Set<KBEventCategory> {
        Set(hiddenKeys.compactMap { KBEventCategory(rawValue: $0) })
    }
    private var hidesImported: Bool { hiddenKeys.contains(Self.importedKey) }
    /// C'è almeno una capsula spenta: il pulsante del filtro lo dice anche a riga chiusa.
    private var isFilterActive: Bool { !hiddenCategories.isEmpty || hidesImported }
    private func toggleHidden(_ key: String) {
        var keys = hiddenKeys
        if keys.contains(key) { keys.remove(key) } else { keys.insert(key) }
        hiddenKeys = keys
    }
    /// Riga delle capsule aperta dal pulsante accanto al selettore di vista;
    /// anche questa si ricorda fra un'apertura e l'altra.
    @AppStorage("kb.calendar.filterOpen") private var isFilterOpen = false
    /// Lo spazio della schermata sotto la barra in alto: decide su quante righe
    /// stanno le capsule e quanto sono larghe prima di scorrere.
    @State private var contentSize: CGSize = .zero
    /// Tre righe dove c'è altezza (iPhone Pro Max, iPad), due sugli altri
    /// schermi: sotto devono starci il mese e il giorno scelto.
    private var filterRows: Int { contentSize.height >= 750 ? 3 : 2 }
    /// La ricerca si apre dalla lente in alto a destra, come in Calendario di
    /// Apple, invece di occupare sempre una riga sotto il titolo.
    @State private var isSearchActive = false
    @FocusState private var isSearchFocused: Bool
    @State private var addSheetDate: AddSheetDate?
    @State private var editingEvent: KBCalendarEvent?
    @State private var editingReminder: KBTodoItem?
    @State private var pendingSeriesDelete: KBCalendarEvent?

    @ObservedObject private var deviceCalendars = DeviceCalendarStore.shared
    @ObservedObject private var feedStore = CalendarFeedStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var openedDeviceEvent: DeviceCalendarEvent?
    @State private var copyPrefill: CalendarEventPrefill?
    @State private var isDeviceCalendarSettingsPresented = false
    /// L'invito a collegare i calendari si chiude una volta per sempre.
    @AppStorage("kb.calendar.device.promptDismissed") private var devicePromptDismissed = false

    private var showsDevicePrompt: Bool {
        !devicePromptDismissed && deviceCalendars.isUndetermined
    }
    /// La vista scelta sopravvive alla chiusura dell'app: chi lavora a
    /// settimana non deve rimetterla a ogni apertura. È una preferenza del
    /// dispositivo, non della famiglia, quindi resta in `UserDefaults`.
    @AppStorage("kb.calendar.viewMode") private var viewModeRaw = CalendarViewMode.month.rawValue
    private var viewMode: CalendarViewMode {
        CalendarViewMode(rawValue: viewModeRaw) ?? .month
    }
    private var viewModeBinding: Binding<CalendarViewMode> {
        Binding(
            get: { viewMode },
            set: { viewModeRaw = $0.rawValue }
        )
    }
    /// Evento già aperto dalla notifica. Una sola apertura: senza questo,
    /// chiudere la scheda la farebbe riaprire al primo aggiornamento della
    /// lista eventi. Equivale a `openedEventId` di `CalendarScreen` su Android.
    @State private var openedPushEventId: String? = nil
    /// Si sta aspettando che la sincronizzazione porti l'evento della notifica.
    /// Gemello di `waitingForEvent` su Android.
    @State private var isWaitingForPushEvent = false

    /// Wrapper Identifiable per presentare la sheet "nuovo evento" con `.sheet(item:)`,
    /// così la data iniziale viene letta sempre fresca (evita lo stale di `isPresented`).
    private struct AddSheetDate: Identifiable {
        let id = UUID()
        let date: Date
    }

    private var modePicker: some View {
        HStack(spacing: 10) {
            Picker("Vista", selection: viewModeBinding) {
                ForEach(CalendarViewMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Button { toggleCategoryFilter() } label: {
                Image(systemName: !isFilterActive
                      ? "line.3.horizontal.decrease.circle"
                      : "line.3.horizontal.decrease.circle.fill")
                    .font(.title3)
            }
            .accessibilityLabel("Filtra per categoria")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    /// La riga delle capsule c'è se la si è aperta o se la ricerca è aperta (la
    /// condivide). Chiuderla **non** tocca le scelte: restano in memoria e il
    /// pulsante del filtro, pieno, dice che qualcosa è spento.
    private var showsCategoryFilter: Bool {
        isSearchActive || isFilterOpen
    }

    private func toggleCategoryFilter() {
        withAnimation(.easeInOut(duration: 0.2)) { isFilterOpen.toggle() }
    }

    /// Le tre viste stanno qui e non nel `body`: insieme al resto della
    /// schermata il type-checker di Swift non ce la faceva più a dedurre
    /// l'espressione («unable to type-check in reasonable time»).
    @ViewBuilder
    private var currentModeView: some View {
        switch viewMode {
        case .day, .week:
            DayWeekView(
                selectedDate: $selectedDate,
                isWeek:       viewMode == .week,
                events:       occurrences,
                deviceEvents: deviceEvents,
                reminders:    reminders,
                onEditEvent:  { editingEvent = $0 },
                onOpenDeviceEvent: { openedDeviceEvent = $0 },
                onEditReminder: { editingReminder = $0 },
                onAddEvent:   { addSheetDate = AddSheetDate(date: $0) }
            )
        case .year:
            YearOverviewView(
                year:            Calendar.current.component(.year, from: selectedDate),
                datesForYear:    yearDatesProvider(),
                selectedDate:    $selectedDate,
                onSelectDate: { date in
                    selectedDate = date
                    viewModeRaw = CalendarViewMode.month.rawValue
                }
            )
        case .month:
            MonthDetailView(
                selectedDate:    $selectedDate,
                dayMarkers:      dayMarkers,
                events:          occurrences,
                deviceEvents:    deviceEvents,
                reminders:       reminders,
                cardBackground:  cardBackground,
                familyId:        familyId,
                onEditEvent:     { editingEvent = $0 },
                onOpenDeviceEvent: { openedDeviceEvent = $0 },
                onVisibleMonthChange: { month in
                    deviceCalendars.show(around: month)
                    occurrenceAnchor = month
                },
                onDeleteEvent:   { event in
                    // Non ci sono eccezioni per singola ripetizione: su una
                    // serie l'eliminazione le toglie tutte, e va detto prima.
                    if event.recurrence == .none {
                        deleteEvent(event)
                    } else {
                        pendingSeriesDelete = event
                    }
                },
                onEditReminder:  { editingReminder = $0 },
                onToggleReminder: { toggleReminderDone($0) },
                onDeleteReminder: { deleteReminder($0) },
                onAddEvent:      { addSheetDate = AddSheetDate(date: $0) }
            )
        }
    }

    // MARK: - Ricerca

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func matchesSearch(_ fields: [String?]) -> Bool {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return fields.contains { ($0 ?? "").range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    /// Titolo, note e luogo degli eventi; titolo e note dei promemoria. Le
    /// ricorrenze compaiono una volta sola, alla prossima data. Con un filtro
    /// per categoria acceso restano solo gli eventi di quelle categorie
    /// (`visibleEvents`) e nessun promemoria (`reminders` è vuoto).
    private var searchResults: some View {
        let now = Date()
        let window = DateInterval(start: now, end: now.addingTimeInterval(400 * 86_400))
        let foundEvents: [(date: Date, event: KBCalendarEvent)] = visibleEvents
            .filter { matchesSearch([$0.title, $0.notes, $0.location]) }
            .map { event in
                let next = event.recurrence != .none
                    ? event.occurrences(in: window).first?.startDate
                    : nil
                return (next ?? event.startDate, event)
            }
        let foundReminders = reminders.filter { matchesSearch([$0.title, $0.notes]) }
        let upcoming = foundEvents.filter { $0.date >= now }.sorted { $0.date < $1.date }
        let past = foundEvents.filter { $0.date < now }.sorted { $0.date > $1.date }
        return List {
            if foundEvents.isEmpty && foundReminders.isEmpty {
                Text("Nessun risultato").foregroundStyle(.secondary)
            }
            if !upcoming.isEmpty {
                Section("Prossimi") {
                    ForEach(upcoming, id: \.event.id) { item in
                        searchEventRow(item.event, date: item.date)
                    }
                }
            }
            if !past.isEmpty {
                Section("Passati") {
                    ForEach(past, id: \.event.id) { item in
                        searchEventRow(item.event, date: item.date)
                    }
                }
            }
            if !foundReminders.isEmpty {
                Section("Promemoria") {
                    ForEach(foundReminders) { todo in
                        Button { editingReminder = todo } label: {
                            CalendarReminderRow(todo: todo, onToggleDone: { toggleReminderDone(todo) })
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Cerca eventi e promemoria", text: $searchText)
                    .focused($isSearchFocused)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: Capsule())
            
            Button("Annulla") { closeSearch() }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
    
    private func openSearch() {
        withAnimation(.easeInOut(duration: 0.2)) { isSearchActive = true }
        isSearchFocused = true
    }
    
    /// Una capsula per categoria più «Importati», ognuna col suo pallino
    /// colorato: **tutte accese** di default, si spengono e si riaccendono a
    /// piacere. Vanno a capo su due o tre righe al massimo (`filterRows`): se
    /// non bastano, le righe si allungano e il blocco scorre di lato.
    private var categoryFilterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            KBFlowLayout(
                spacing: 8, lineSpacing: 8,
                maxRows: filterRows,
                visibleWidth: max(contentSize.width - 32, 0)
            ) {
                ForEach(KBEventCategory.allCases) { cat in
                    categoryFilterChip(
                        key: cat.rawValue,
                        label: cat.label,
                        tint: Color(hex: cat.color) ?? .accentColor
                    )
                }
                categoryFilterChip(
                    key: Self.importedKey,
                    label: String(localized: "Importati"),
                    tint: kbImportedColor
                )
            }
            .padding(.horizontal, 16)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .padding(.bottom, 8)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func categoryFilterChip(key: String, label: String, tint: Color) -> some View {
        let isOn = !hiddenKeys.contains(key)
        return Button {
            toggleHidden(key)
        } label: {
            HStack(spacing: 6) {
                // Acceso: pallino pieno. Spento: solo il contorno, per ritrovare il colore.
                Circle()
                    .fill(isOn ? tint : Color.clear)
                    .overlay(Circle().strokeBorder(tint, lineWidth: 1.5))
                    .frame(width: 10, height: 10)
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .strikethrough(!isOn, color: .secondary)
            }
            .foregroundStyle(isOn ? primaryText : .secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(isOn ? tint.opacity(0.20) : Color.clear))
            .overlay(Capsule().strokeBorder(isOn ? tint : primaryText.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.2), value: isOn)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private func closeSearch() {
        isSearchFocused = false
        searchText = ""
        withAnimation(.easeInOut(duration: 0.2)) { isSearchActive = false }
    }

    private func searchEventRow(_ event: KBCalendarEvent, date: Date) -> some View {
        Button { editingEvent = event } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(kbCategoryColor(event.category))
                    .frame(width: 4)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title).font(.body)
                    Text(date, format: .dateTime.weekday().day().month().year())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let loc = event.location, !loc.isEmpty {
                        Label(loc, systemImage: "mappin.and.ellipse")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if event.recurrence != .none {
                    Image(systemName: "repeat").foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
    }

    /// Il pull-to-refresh va sul contenuto sotto le capsule, **mai** su tutta
    /// la schermata: lo eredita anche lo scorrimento orizzontale delle capsule,
    /// che così si lascia trascinare pure in verticale.
    private func forceRefresh() async {
        await SyncCenter.shared.forceRefresh(modelContext: modelContext) {
            SyncCenter.shared.stopCalendarRealtime()
            SyncCenter.shared.startCalendarRealtime(familyId: familyId, modelContext: modelContext)
        }
    }

    var body: some View {
        ZStack {
            backgroundColor.ignoresSafeArea()
            
            VStack(spacing: 0) {
            if isSearchActive {
                VStack(spacing: 0) {
                    searchBar
                    categoryFilterChips
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if isSearching {
                searchResults
                    .kbRefreshable { await forceRefresh() }
            } else {
            VStack(spacing: 0) {
                if !isSearchActive {
                    modePicker
                    if showsCategoryFilter { categoryFilterChips }
                }
                if showsDevicePrompt {
                    DeviceCalendarPromptCard(
                        onConnect: {
                            Task { await deviceCalendars.requestAccess() }
                            deviceCalendars.show(around: selectedDate)
                        },
                        onDismiss: { devicePromptDismissed = true }
                    )
                }
                Divider()
                // Se l'altezza non basta, quello che avanza esce in basso.
                // Senza, la VStack più alta dello schermo viene centrata: il
                // selettore e il pulsante del filtro finiscono sotto la barra
                // e il filtro non si chiude più.
                currentModeView
                    .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                    .kbRefreshable { await forceRefresh() }
            }
            }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { contentSize = $0 }
        }
        .trackSectionPresence(.calendar, familyId: familyId)
        .navigationTitle("Calendario")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    isDeviceCalendarSettingsPresented = true
                } label: {
                    Image(systemName: (deviceCalendars.isShowing || !feedStore.feeds.isEmpty) ? "calendar.badge.checkmark" : "calendar.badge.plus")
                }
                .accessibilityLabel("Calendari collegati")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    if isSearchActive { closeSearch() } else { openSearch() }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Cerca")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    addSheetDate = AddSheetDate(date: sharePrefillDate ?? selectedDate)
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .confirmationDialog(
            "Eliminare l'evento ricorrente?",
            isPresented: Binding(
                get: { pendingSeriesDelete != nil },
                set: { if !$0 { pendingSeriesDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingSeriesDelete
        ) { event in
            Button("Elimina tutte le ripetizioni", role: .destructive) {
                deleteEvent(event)
                pendingSeriesDelete = nil
            }
            Button("Annulla", role: .cancel) { pendingSeriesDelete = nil }
        } message: { _ in
            Text("Si cancellano tutte le date della serie, passate e future.")
        }
        .sheet(isPresented: $isDeviceCalendarSettingsPresented) {
            DeviceCalendarSettingsView(familyId: familyId)
        }
        .sheet(item: $openedDeviceEvent) { event in
            DeviceCalendarEventSheet(event: event) {
                // Prima si chiude la scheda, poi si apre «Nuovo evento»: due
                // sheet non si presentano nello stesso giro.
                let prefill = CalendarEventPrefill(event)
                openedDeviceEvent = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    copyPrefill = prefill
                }
            }
        }
        .onHandoffDraft(.event) { d in
            if let eventId = d.fields["eventId"] {
                if let ev = allEvents.first(where: { $0.id == eventId }) { editingEvent = ev }
                return
            }
            guard let start = d.date("start") else { return }
            copyPrefill = CalendarEventPrefill(
                title: d.fields["title"] ?? "",
                notes: d.fields["notes"],
                location: d.fields["location"],
                startDate: start,
                endDate: d.date("end") ?? start.addingTimeInterval(3600),
                isAllDay: d.fields["allDay"] == "1",
                category: d.fields["category"].flatMap(KBEventCategory.init(rawValue:))
            )
        }
        .sheet(item: $copyPrefill) { prefill in
            CalendarEventFormView(
                familyId: familyId,
                initialDate: prefill.startDate,
                event: nil,
                prefill: prefill
            )
            .environment(\.modelContext, modelContext)
        }
        .onChange(of: selectedDate) { _, newDate in
            deviceCalendars.show(around: newDate)
            occurrenceAnchor = newDate
        }
        .onChange(of: scenePhase) { _, phase in
            // L'accesso può essere stato dato o tolto da Impostazioni.
            if phase == .active { deviceCalendars.refreshAuthorization() }
        }
        .sheet(item: $addSheetDate) { wrapper in
            CalendarNewItemSheet(
                familyId: familyId,
                childId: activeChildId,
                date: wrapper.date,
                prefillTitle: sharePrefillTitle
            )
            .environment(\.modelContext, modelContext)
        }
        .sheet(item: $editingEvent) { event in
            CalendarEventFormView(familyId: familyId, initialDate: event.startDate, event: event)
                .environment(\.modelContext, modelContext)
        }
        .sheet(item: $editingReminder) { reminder in
            CalendarReminderFormView(
                familyId: familyId,
                childId: reminder.childId,
                initialDate: reminder.dueAt ?? selectedDate,
                todo: reminder
            )
            .environment(\.modelContext, modelContext)
        }
        .onReceive(coordinator.$pendingShareEventDraft.compactMap { $0 }) { draft in
            KBLog.sync.kbInfo("CalendarView.onReceive: draft received title=\(draft.title)")
            coordinator.pendingShareEventDraft = nil
            sharePrefillTitle = draft.title
            sharePrefillNotes = draft.notes
            sharePrefillDate  = draft.startDate
            if let d = draft.startDate { selectedDate = d }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                addSheetDate = AddSheetDate(date: sharePrefillDate ?? selectedDate)
            }
        }
        // Attesa dell'evento arrivato da notifica. L'attesa vive QUI e non nel
        // coordinator: chi sa davvero se l'evento c'è è la `@Query` che disegna
        // questa schermata, non una lettura separata del contesto. È anche il
        // motivo per cui prima non si apriva nulla — il coordinator navigava
        // due volte sulla stessa rotta, la view veniva riusata senza un nuovo
        // `onAppear` e nessun trigger scattava. Come `CalendarScreen` su Android.
        .overlay {
            if isWaitingForPushEvent {
                ZStack {
                    Color.black.opacity(0.25).ignoresSafeArea()
                    HStack(spacing: 14) {
                        ProgressView()
                        Text("Apro l'evento…").font(.subheadline)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                    .shadow(radius: 12, y: 4)
                }
                .transition(.opacity)
                // Toccando fuori si rinuncia ad aspettare.
                .onTapGesture { isWaitingForPushEvent = false }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: isWaitingForPushEvent)
        // `events.count` copre l'evento che arriva dalla sync;
        // `highlightEventId` la notifica toccata con il calendario già aperto.
        .onChange(of: events.count) { _, _ in openPushEventIfNeeded() }
        .onChange(of: highlightEventId) { _, _ in startPushEventWait() }
        // Scaduta l'attesa si smette di bloccare l'utente: resta la vista mese.
        .task(id: highlightEventId) {
            guard highlightEventId?.isEmpty == false else { return }
            try? await Task.sleep(nanoseconds: Self.pushEventWaitTimeout)
            guard !Task.isCancelled, isWaitingForPushEvent else { return }
            isWaitingForPushEvent = false
            coordinator.globalBannerMessage = "Questo contenuto non è più disponibile."
            KBLog.navigation.kbError("CalendarView: evento da push mai arrivato eventId=\(highlightEventId ?? "nil")")
        }
        .onAppear {
            KBLog.sync.kbInfo("CalendarView.onAppear familyId=\(familyId)")
            deviceCalendars.refreshAuthorization()
            deviceCalendars.show(around: selectedDate)
            feedStore.start(familyId: familyId)
            Task {
                BadgeManager.shared.clearCalendar()
                await CountersService.shared.reset(familyId: familyId, field: .calendar)
            }
            startPushEventWait()
            if let pending = coordinator.pendingShareText {
                sharePrefillTitle = pending
                coordinator.pendingShareText = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    addSheetDate = AddSheetDate(date: sharePrefillDate ?? selectedDate)
                }
            }
            if let draft = coordinator.pendingShareEventDraft {
                coordinator.pendingShareEventDraft = nil
                sharePrefillTitle = draft.title
                sharePrefillNotes = draft.notes
                sharePrefillDate  = draft.startDate
                if let d = draft.startDate { selectedDate = d }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    addSheetDate = AddSheetDate(date: sharePrefillDate ?? selectedDate)
                }
            }
            #if DEBUG
            openDemoSheetIfAsked()
            #endif
        }
    }

    #if DEBUG
    /// Screenshot della landing (`-KBDemoSeed`): `-KBDemoCalendarSheet
    /// settings` apre «Calendari collegati» (`export` anche la pagina del link),
    /// `event` il primo evento di salute.
    /// La vista si sceglie con `-kb.calendar.viewMode week`.
    private func openDemoSheetIfAsked() {
        let args = CommandLine.arguments
        guard args.contains("-KBDemoSeed"),
              let i = args.firstIndex(of: "-KBDemoCalendarSheet"), args.indices.contains(i + 1) else { return }
        let what = args[i + 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            switch what {
            case "settings", "export": isDeviceCalendarSettingsPresented = true
            case "event": editingEvent = events.first { $0.categoryRaw == KBEventCategory.health.rawValue } ?? events.first
            default: break
            }
        }
    }
    #endif
    
    /// Apre la scheda dell'evento arrivato da notifica, invece di fermarsi al
    /// calendario con l'evento evidenziato sotto: la notifica parla di QUEL
    /// evento, quindi si apre quello. Come `CalendarScreen` su Android.
    private func openPushEventIfNeeded() {
        guard let eid = highlightEventId, openedPushEventId != eid else { return }
        guard let match = events.first(where: { $0.id == eid }) else { return }
        openedPushEventId = eid
        isWaitingForPushEvent = false
        // Per una serie la notifica parla della ripetizione in arrivo, non
        // della prima: si va sul giorno più vicino da ieri in avanti.
        if match.recurrence != .none {
            let from = Date().addingTimeInterval(-86_400)
            selectedDate = match.occurrences(in: DateInterval(start: from, duration: 86_400 * 800))
                .first?.startDate ?? match.startDate
        } else {
            selectedDate = match.startDate
        }
        // La sheet non si presenta durante la transizione di push: aspetta che
        // sia finita, come già fa qui sotto il draft condiviso.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            editingEvent = match
        }
        KBLog.navigation.kbInfo("CalendarView: apertura scheda evento da push eventId=\(eid)")
    }

    /// Accende l'attesa se la notifica punta a un evento non ancora in locale.
    private func startPushEventWait() {
        guard let eid = highlightEventId, !eid.isEmpty, openedPushEventId != eid else { return }
        if events.contains(where: { $0.id == eid }) {
            openPushEventIfNeeded()
        } else {
            isWaitingForPushEvent = true
        }
    }

    /// Oltre questo limite è più probabile che l'evento non arrivi mai
    /// (cancellato, non visibile) che non un ritardo della sincronizzazione.
    private static let pushEventWaitTimeout: UInt64 = 25_000_000_000

    private func deleteEvent(_ event: KBCalendarEvent) {
        guard let uid = KBUid.current else { return }
        let eventId = event.id
        let fid     = event.familyId
        if event.linkedHealthItemId != nil {
            KBHealthCalendarService.deleteLinkedHealthItem(
                event:        event,
                familyId:     fid,
                modelContext: modelContext
            )
        }
        // L'evento sparisce: il suo avviso non deve sopravvivergli.
        CalendarEventReminderService.forget(eventId: eventId)
        event.isDeleted = true
        event.updatedAt = Date()
        event.updatedBy = uid
        SyncCenter.shared.enqueueCalendarDelete(
            eventId: eventId, familyId: fid, modelContext: modelContext)
        modelContext.delete(event)
        try? modelContext.save()
        Task { @MainActor in
            SyncCenter.shared.flushGlobal(modelContext: modelContext)
        }
    }

    /// Il figlio della famiglia attiva, che i to-do pretendono ancora nel
    /// documento. Non filtra niente (i to-do sono di famiglia), ma il campo
    /// continua a essere scritto: vedi la nota in `TodoHomeView`.
    private var activeChildId: String {
        allTodos.first(where: { $0.familyId == familyId && !$0.childId.isEmpty })?.childId ?? ""
    }

    /// Spunta o despunta un promemoria dal calendario, senza aprirlo.
    private func toggleReminderDone(_ todo: KBTodoItem) {
        let uid = KBUid.current ?? "local"
        let done = !todo.isDone
        if done {
            // Un promemoria fatto non deve più suonare.
            TodoReminderService.cancel(todoId: todo.id)
            todo.reminderEnabled = false
            todo.reminderId = nil
        }
        todo.isDone = done
        todo.doneAt = done ? Date() : nil
        todo.doneBy = done ? uid : nil
        todo.updatedAt = Date()
        todo.updatedBy = uid
        todo.syncState = .pendingUpsert
        try? modelContext.save()
        SyncCenter.shared.enqueueTodoUpsert(todoId: todo.id, familyId: familyId, modelContext: modelContext)
        Task { @MainActor in
            SyncCenter.shared.flushGlobal(modelContext: modelContext)
        }
    }

    private func deleteReminder(_ todo: KBTodoItem) {
        let uid = KBUid.current ?? "local"
        TodoReminderService.cancel(todoId: todo.id)
        todo.reminderEnabled = false
        todo.reminderId = nil
        todo.isDeleted = true
        todo.updatedAt = Date()
        todo.updatedBy = uid
        todo.syncState = .pendingUpsert
        try? modelContext.save()
        SyncCenter.shared.enqueueTodoDelete(todoId: todo.id, familyId: familyId, modelContext: modelContext)
        Task { @MainActor in
            SyncCenter.shared.flushGlobal(modelContext: modelContext)
        }
    }
}

// MARK: - View Mode

private enum CalendarViewMode: String, CaseIterable, Identifiable {
    case day, week, month, year
    var id: String { rawValue }
    var label: LocalizedStringKey {
        switch self {
        case .day:   return "Giorno"
        case .week:  return "Settimana"
        case .month: return "Mese"
        case .year:  return "Anno"
        }
    }
}

// MARK: - YearOverviewView

private struct YearOverviewView: View {
    
    let year:            Int
    let datesForYear:    (Int) -> Set<DateComponents>
    @Binding var selectedDate: Date
    let onSelectDate: (Date) -> Void
    
    private static let todayYear: Int = Calendar.current.component(.year, from: Date())
    private static let firstYear: Int = todayYear - 40
    private static let lastYear:  Int = todayYear + 40
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: 3)
    
    /// Anno in cima: già quello giusto dal primo frame, senza saltarci dopo.
    @State private var scrolledYear: Int?
    /// Nascosta finché non è sull'anno giusto: con quarant'anni sopra, la prima
    /// posizione si basa su altezze stimate e cade a metà dell'anno prima.
    @State private var isPositioned = false
    
    init(year: Int, datesForYear: @escaping (Int) -> Set<DateComponents>,
         selectedDate: Binding<Date>, onSelectDate: @escaping (Date) -> Void) {
        self.year = year
        self.datesForYear = datesForYear
        self._selectedDate = selectedDate
        self.onSelectDate = onSelectDate
        _scrolledYear = State(initialValue: min(max(year, Self.firstYear), Self.lastYear))
    }
    
    /// Come la vista Anno di Calendario di Apple: l'anno grande al centro, tre
    /// colonne di mesi senza riquadri, numeri leggibili e solo le settimane
    /// che servono. Colori e pulsanti restano quelli di KidBox.
    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Self.firstYear...Self.lastYear, id: \.self) { y in
                    VStack(spacing: 14) {
                        Text(String(y))
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(y == Self.todayYear ? Color.accentColor : .primary)
                            .frame(maxWidth: .infinity)
                        let yearDates = datesForYear(y)
                        LazyVGrid(columns: columns, spacing: 22) {
                            ForEach(1...12, id: \.self) { month in
                                MiniMonthView(
                                    year:            y,
                                    month:           month,
                                    datesWithEvents: yearDates,
                                    selectedDate:    selectedDate,
                                    onSelectDate:    onSelectDate
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 8)
                    .padding(.bottom, 28)
                    .id(y)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition(id: $scrolledYear, anchor: .top)
        .opacity(isPositioned ? 1 : 0)
        .task {
            guard !isPositioned, let target = scrolledYear else { return }
            // Due passaggi: il secondo, con le righe vere misurate, corregge.
            for _ in 0..<2 {
                proxy.scrollTo(target, anchor: .top)
                try? await Task.sleep(for: .milliseconds(30))
            }
            proxy.scrollTo(target, anchor: .top)
            withAnimation(.easeOut(duration: 0.12)) { isPositioned = true }
        }
        }
    }
}

// MARK: - MiniMonthView

private struct MiniMonthView: View {
    
    let year:            Int
    let month:           Int
    let datesWithEvents: Set<DateComponents>
    let selectedDate:    Date
    let onSelectDate:    (Date) -> Void
    
    private var monthDate: Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date()
    }
    
    private var isCurrentMonth: Bool {
        let now = Calendar.current.dateComponents([.year, .month], from: Date())
        return now.year == year && now.month == month
    }
    
    // ── FIX: DateFormatter rispetta il locale di sistema ──────────────────
    private func monthAbbrev(_ date: Date) -> String {
        let locale = appLocale()
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("MMM")
        return f.string(from: date)
            .replacingOccurrences(of: ".", with: "")
            .capitalized(with: locale)
    }
    // ─────────────────────────────────────────────────────────────────────
    
    private static let weekHeight: CGFloat = 22
    private static let weekSpacing: CGFloat = 2
    
    /// Solo le settimane che hanno giorni del mese: `calendarDays` ne dà
    /// sempre sei, qui le righe vuote in fondo non servono.
    private var weeks: [[Date?]] {
        let days = calendarDays(for: monthDate)
        return stride(from: 0, to: days.count, by: 7)
            .map { Array(days[$0..<($0 + 7)]) }
            .filter { week in week.contains { $0 != nil } }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(monthAbbrev(monthDate))
                .font(.title3.weight(.bold))
                .foregroundStyle(isCurrentMonth ? Color.accentColor : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.leading, 2)
            
            VStack(spacing: Self.weekSpacing) {
                ForEach(weeks.indices, id: \.self) { w in
                    HStack(spacing: 0) {
                        ForEach(0..<7, id: \.self) { d in
                            if let date = weeks[w][d] {
                                miniDayCell(date)
                            } else {
                                Color.clear.frame(maxWidth: .infinity).frame(height: Self.weekHeight)
                            }
                        }
                    }
                }
            }
            // Sempre sei settimane di spazio, come Apple: righe di mesi
            // regolari e anni tutti alti uguali, così l'apertura cade giusta.
            .frame(height: Self.weekHeight * 6 + Self.weekSpacing * 5, alignment: .top)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { onSelectDate(monthDate) }
    }
    
    @ViewBuilder
    private func miniDayCell(_ date: Date) -> some View {
        let isSelected = Calendar.current.isDate(date, inSameDayAs: selectedDate)
        let isToday    = Calendar.current.isDateInToday(date)
        let comps      = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let hasEvent   = datesWithEvents.contains(comps)
        
        ZStack {
            // Il numero non deve mai chiedere più della sua cella: con un cerchio
            // fisso da 19 punti sette giorni ne volevano 133, e su un iPhone da
            // 402 punti la colonna ne ha 116 — i numeri sconfinavano nel mese
            // accanto. Il cerchio è uno sfondo che si adatta alla cella.
            Text(date, format: .dateTime.day())
                .font(.system(size: 11, weight: isToday ? .bold : .medium))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(isSelected ? .white : isToday ? .accentColor : .primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    if isSelected {
                        Circle()
                            .fill(Color.accentColor)
                            .aspectRatio(1, contentMode: .fit)
                            .frame(maxWidth: 19, maxHeight: 19)
                    }
                }
            
            if hasEvent && !isSelected {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 3, height: 3)
                    .offset(y: 9)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.weekHeight)
        .contentShape(Rectangle())
        .onTapGesture { onSelectDate(date) }
    }
}

// MARK: - MonthDetailView

private struct MonthDetailView: View {
    
    @Binding var selectedDate:   Date
    let dayMarkers:              [DateComponents: KBDayMarkers]
    let events:                  [KBEventOccurrence]
    let deviceEvents:            [DeviceCalendarEvent]
    let reminders:               [KBTodoItem]
    let cardBackground:          Color
    let familyId:                String
    let onEditEvent:             (KBCalendarEvent) -> Void
    let onOpenDeviceEvent:       (DeviceCalendarEvent) -> Void
    /// Le frecce del mese spostano la griglia senza cambiare il giorno
    /// selezionato: il calendario del telefono deve saperlo per leggere.
    let onVisibleMonthChange:    (Date) -> Void
    let onDeleteEvent:           (KBCalendarEvent) -> Void
    let onEditReminder:          (KBTodoItem) -> Void
    let onToggleReminder:        (KBTodoItem) -> Void
    let onDeleteReminder:        (KBTodoItem) -> Void
    let onAddEvent:              (Date) -> Void
    
    /// Mese in testa alla griglia, come indice `anno × 12 + mese − 1`: i mesi
    /// scorrono in verticale una pagina alla volta, come in Calendario di Apple.
    @State private var visibleMonth: Int?
    @State private var displayedMonth: Date
    
    private static let rowHeight: CGFloat = 52
    /// Sei settimane per ogni mese (`calendarDays` dà sempre 42 celle): pagine
    /// tutte alte uguali, quindi lo scorrimento a pagine cade sempre giusto.
    private static let gridHeight: CGFloat = rowHeight * 6
    /// Dieci anni prima e dopo oggi: la vista Anno serve per i salti più lunghi.
    private static let monthRange: ClosedRange<Int> = {
        let today = monthIndex(Date())
        return (today - 120)...(today + 120)
    }()
    
    static func monthIndex(_ date: Date) -> Int {
        let c = Calendar.current.dateComponents([.year, .month], from: date)
        return (c.year ?? 2000) * 12 + (c.month ?? 1) - 1
    }
    
    static func monthDate(_ index: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: index / 12, month: index % 12 + 1, day: 1)) ?? Date()
    }
    
    init(
        selectedDate: Binding<Date>,
        dayMarkers: [DateComponents: KBDayMarkers],
        events: [KBEventOccurrence],
        deviceEvents: [DeviceCalendarEvent],
        reminders: [KBTodoItem],
        cardBackground: Color,
        familyId: String,
        onEditEvent: @escaping (KBCalendarEvent) -> Void,
        onOpenDeviceEvent: @escaping (DeviceCalendarEvent) -> Void,
        onVisibleMonthChange: @escaping (Date) -> Void,
        onDeleteEvent: @escaping (KBCalendarEvent) -> Void,
        onEditReminder: @escaping (KBTodoItem) -> Void,
        onToggleReminder: @escaping (KBTodoItem) -> Void,
        onDeleteReminder: @escaping (KBTodoItem) -> Void,
        onAddEvent: @escaping (Date) -> Void
    ) {
        self._selectedDate = selectedDate
        self.dayMarkers = dayMarkers
        self.events = events
        self.deviceEvents = deviceEvents
        self.reminders = reminders
        self.cardBackground = cardBackground
        self.familyId = familyId
        self.onEditEvent = onEditEvent
        self.onOpenDeviceEvent = onOpenDeviceEvent
        self.onVisibleMonthChange = onVisibleMonthChange
        self.onDeleteEvent = onDeleteEvent
        self.onEditReminder = onEditReminder
        self.onToggleReminder = onToggleReminder
        self.onDeleteReminder = onDeleteReminder
        self.onAddEvent = onAddEvent
        // Già sul mese giusto dal primo frame, senza partire da dieci anni fa.
        let index = Self.monthIndex(selectedDate.wrappedValue)
        _visibleMonth = State(initialValue: index)
        _displayedMonth = State(initialValue: Self.monthDate(index))
    }
    
    private var eventsOnSelectedDate: [KBEventOccurrence] {
        events.filter { eventOccursOnDay($0, day: selectedDate) }
    }

    private var deviceEventsOnSelectedDate: [DeviceCalendarEvent] {
        deviceEvents
            .filter { deviceEventOccursOnDay($0, day: selectedDate) }
            .sorted { lhs, rhs in
                if lhs.isAllDay != rhs.isAllDay { return lhs.isAllDay }
                return lhs.startDate < rhs.startDate
            }
    }

    private var remindersOnSelectedDate: [KBTodoItem] {
        reminders
            .filter { reminderOccursOnDay($0, day: selectedDate) }
            // I fatti in fondo: restano visibili, ma non rubano la riga in
            // cima a quelli ancora da fare.
            .sorted { lhs, rhs in
                if lhs.isDone != rhs.isDone { return !lhs.isDone }
                return (lhs.dueAt ?? .distantFuture) < (rhs.dueAt ?? .distantFuture)
            }
    }
    
    private func monthName(_ date: Date) -> String {
        let locale = appLocale()
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("MMMM")
        return f.string(from: date).capitalized(with: locale)
    }
    
    private var isOnCurrentMonth: Bool {
        Self.monthIndex(displayedMonth) == Self.monthIndex(Date())
    }
    
    var body: some View {
        VStack(spacing: 0) {
            monthHeader
                .padding(.horizontal)
                .padding(.top, 8)
            weekdayHeader
                .padding(.horizontal)
                .padding(.top, 10)
                .padding(.bottom, 6)
            monthPager
            Divider().padding(.bottom, 8)
            dayEventsList
        }
        .onChange(of: displayedMonth) { _, month in onVisibleMonthChange(month) }
        .onChange(of: selectedDate) { _, newVal in
            // Giorno scelto da fuori (Anno, notifica, «Oggi»): la griglia lo raggiunge.
            let target = Self.monthIndex(newVal)
            guard target != visibleMonth, Self.monthRange.contains(target) else { return }
            withAnimation(.easeInOut(duration: 0.35)) { visibleMonth = target }
        }
    }
    
    /// «Ottobre 2026» grande a sinistra, come il titolo di Calendario; «Oggi»
    /// compare solo lontano dal mese corrente.
    private var monthHeader: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(monthName(displayedMonth))
                .font(.largeTitle.weight(.bold))
                .contentTransition(.numericText())
            Text(String(Calendar.current.component(.year, from: displayedMonth)))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !isOnCurrentMonth {
                Button("Oggi") { selectedDate = Date() }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.glass)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: displayedMonth)
    }
    
    private var weekdayHeader: some View {
        let weekdays = orderedWeekdayInitials()
        return HStack(spacing: 0) {
            ForEach(weekdays.indices, id: \.self) { i in
                Text(weekdays[i])
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }
    
    /// I mesi uno sotto l'altro, una pagina per mese: si scorre in su e in giù
    /// per cambiare mese, come in Calendario di Apple.
    private var monthPager: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 0) {
                ForEach(Self.monthRange, id: \.self) { index in
                    monthPage(index)
                        .frame(height: Self.gridHeight)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $visibleMonth)
        .frame(height: Self.gridHeight)
        .onChange(of: visibleMonth) { _, index in
            // Il titolo segue la pagina mentre scorre.
            guard let index else { return }
            displayedMonth = Self.monthDate(index)
        }
        .onScrollPhaseChange { _, phase in
            // A pagina ferma si sceglie un giorno del nuovo mese: oggi se è il
            // mese corrente, altrimenti il primo. Durante lo scorrimento no, o la
            // lista sotto cambierebbe a ogni mese attraversato.
            guard phase == .idle, let index = visibleMonth,
                  Self.monthIndex(selectedDate) != index else { return }
            selectedDate = index == Self.monthIndex(Date()) ? Date() : Self.monthDate(index)
        }
    }
    
    private func monthPage(_ index: Int) -> some View {
        let days = calendarDays(for: Self.monthDate(index))
        return VStack(spacing: 0) {
            ForEach(0..<6, id: \.self) { row in
                let week = Array(days[(row * 7)..<(row * 7 + 7)])
                HStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { col in
                        if let date = week[col] {
                            dayCell(date)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                .frame(height: Self.rowHeight)
                .overlay(alignment: .top) {
                    // Una riga sottile sopra ogni settimana che ha giorni del mese.
                    if week.contains(where: { $0 != nil }) {
                        Rectangle()
                            .fill(Color.primary.opacity(0.12))
                            .frame(height: 0.5)
                    }
                }
            }
        }
        .padding(.horizontal)
    }
    
    @ViewBuilder
    private func dayCell(_ date: Date) -> some View {
        let isSelected = Calendar.current.isDate(date, inSameDayAs: selectedDate)
        let isToday    = Calendar.current.isDateInToday(date)
        let comps      = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let markers    = dayMarkers[comps]
        
        VStack(spacing: 2) {
            Text(date, format: .dateTime.day())
                .font(.callout.weight(isToday ? .bold : .regular))
                .frame(width: 32, height: 32)
                .background(Circle().fill(isSelected ? Color.accentColor : Color.clear))
                .foregroundStyle(isSelected ? .white : isToday ? .accentColor : .primary)
            
            // Un pallino per categoria, col suo colore: anche senza aprire il
            // giorno si vede di che tipo sono gli impegni.
            HStack(spacing: 2) {
                ForEach(KBEventCategory.allCases) { cat in
                    if markers?.categories.contains(cat) == true {
                        Circle().fill(Color(hex: cat.color) ?? .accentColor)
                            .frame(width: 5, height: 5)
                    }
                }
                if markers?.hasImported == true {
                    Circle().fill(kbImportedColor)
                        .frame(width: 5, height: 5)
                }
                if markers?.hasReminders == true {
                    // Grigio: il blu è già la categoria «Scuola».
                    Circle().fill(Color.secondary.opacity(0.8))
                        .frame(width: 5, height: 5)
                }
            }
            .frame(height: 5)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { selectedDate = date }
    }
    
    private var dayEventsList: some View {
        Group {
            if eventsOnSelectedDate.isEmpty && remindersOnSelectedDate.isEmpty && deviceEventsOnSelectedDate.isEmpty {
                // Sotto la griglia resta poco, ancora meno col filtro aperto:
                // si prende la versione più ricca che ci sta.
                ViewThatFits(in: .vertical) {
                    emptyDay(.full)
                    emptyDay(.reduced)
                    emptyDay(.minimal)
                    ScrollView { emptyDay(.minimal) }
                }
            } else {
                List {
                    if !eventsOnSelectedDate.isEmpty {
                        Section("Eventi") {
                            ForEach(eventsOnSelectedDate) { occurrence in
                                CalendarEventRow(occurrence: occurrence)
                                    .contentShape(Rectangle())
                                    .onTapGesture { onEditEvent(occurrence.event) }
                                    .listRowBackground(cardBackground)
                            }
                            .onDelete { indexSet in
                                for idx in indexSet { onDeleteEvent(eventsOnSelectedDate[idx].event) }
                            }
                        }
                    }
                    if !remindersOnSelectedDate.isEmpty {
                        Section("Promemoria") {
                            ForEach(remindersOnSelectedDate) { reminder in
                                CalendarReminderRow(
                                    todo: reminder,
                                    onToggleDone: { onToggleReminder(reminder) }
                                )
                                .contentShape(Rectangle())
                                .onTapGesture { onEditReminder(reminder) }
                                .listRowBackground(cardBackground)
                            }
                            .onDelete { indexSet in
                                for idx in indexSet { onDeleteReminder(remindersOnSelectedDate[idx]) }
                            }
                        }
                    }
                    // In fondo e senza «elimina»: sono del telefono, e da qui
                    // non si toccano.
                    let fromPhone = deviceEventsOnSelectedDate.filter { $0.feedId == nil }
                    let fromFeeds = deviceEventsOnSelectedDate.filter { $0.feedId != nil }
                    if !fromPhone.isEmpty {
                        Section("Dal tuo telefono") {
                            ForEach(fromPhone) { event in
                                DeviceCalendarEventRow(event: event)
                                    .contentShape(Rectangle())
                                    .onTapGesture { onOpenDeviceEvent(event) }
                                    .listRowBackground(cardBackground)
                            }
                        }
                    }
                    if !fromFeeds.isEmpty {
                        Section("Calendari iscritti") {
                            ForEach(fromFeeds) { event in
                                DeviceCalendarEventRow(event: event)
                                    .contentShape(Rectangle())
                                    .onTapGesture { onOpenDeviceEvent(event) }
                                    .listRowBackground(cardBackground)
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func emptyDay(_ density: KBEmptyStateView.Density) -> some View {
        KBEmptyStateView(
            systemImage: "calendar",
            title: "Nessun evento",
            message: "Segna appuntamenti, impegni e ricorrenze della famiglia. Ogni evento ha una categoria e un colore, così capisci a colpo d'occhio di chi è la giornata piena.",
            actionTitle: "Nuovo evento",
            actionSystemImage: "plus.circle.fill",
            action: { onAddEvent(selectedDate) },
            density: density
        )
    }
}

// MARK: - DayWeekView

/// Viste Giorno e Settimana: la stessa griglia oraria della web app
/// (`TimeGridView` di Calendario.jsx), con la barra di navigazione sopra.
private struct DayWeekView: View {

    @Binding var selectedDate: Date
    let isWeek:      Bool
    let events:      [KBEventOccurrence]
    let deviceEvents: [DeviceCalendarEvent]
    let reminders:   [KBTodoItem]
    let onEditEvent: (KBCalendarEvent) -> Void
    let onOpenDeviceEvent: (DeviceCalendarEvent) -> Void
    let onEditReminder: (KBTodoItem) -> Void
    let onAddEvent:  (Date) -> Void

    private var days: [Date] {
        isWeek
        ? weekDays(containing: selectedDate)
        : [localizedCalendar().startOfDay(for: selectedDate)]
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
                .padding(.horizontal)
                .padding(.vertical, 6)

            Divider()

            TimeGridView(
                days:          days,
                focusDay:      selectedDate,
                entries:       events.map(CalendarGridEntry.kidbox) + deviceEvents.map(CalendarGridEntry.device),
                reminders:     reminders,
                showsDayHeader: isWeek,
                onSelectEvent: { entry in
                    switch entry {
                    case .kidbox(let occurrence): onEditEvent(occurrence.event)
                    case .device(let event): onOpenDeviceEvent(event)
                    }
                },
                onSelectReminder: onEditReminder,
                onCreateAt:    onAddEvent
            )
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 10) {
            Button { shift(-1) } label: {
                Image(systemName: "chevron.left").foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            VStack(spacing: 1) {
                Text(title).font(.headline)
                if !isWeek {
                    Text(weekdayTitle).font(.caption).foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            Button("Oggi") { selectedDate = Date() }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

            Button { shift(1) } label: {
                Image(systemName: "chevron.right").foregroundStyle(.secondary)
            }
        }
    }

    private func shift(_ delta: Int) {
        let cal = localizedCalendar()
        let step = isWeek ? delta * 7 : delta
        if let next = cal.date(byAdding: .day, value: step, to: selectedDate) {
            selectedDate = next
        }
    }

    private var title: String {
        let locale = appLocale()
        let f = DateFormatter()
        f.locale = locale
        guard isWeek, let first = days.first, let last = days.last else {
            f.dateFormat = "d MMMM yyyy"
            return f.string(from: selectedDate).capitalized(with: locale)
        }
        let cal = localizedCalendar()
        let sameMonth = cal.isDate(first, equalTo: last, toGranularity: .month)
        f.dateFormat = sameMonth ? "d" : "d MMM"
        let start = f.string(from: first)
        f.dateFormat = "d MMMM yyyy"
        let end = f.string(from: last)
        return "\(start) – \(end)".capitalized(with: locale)
    }

    private var weekdayTitle: String {
        let locale = appLocale()
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEEE")
        return f.string(from: selectedDate).capitalized(with: locale)
    }
}

// MARK: - TimeGridView

/// Griglia oraria condivisa da Giorno e Settimana. Gli eventi che si
/// sovrappongono vengono affiancati in colonne, come sulla web app.
///
/// Leggibilità: il Giorno è una colonna sola, larga, con blocchi alti. La
/// Settimana, quando sette colonne verrebbero più strette di
/// `minReadableColumn` (iPhone in verticale), mostra circa tre giorni e mezzo
/// e scorre in orizzontale, con intestazione, «tutto il giorno» e promemoria
/// che seguono la griglia: a 45 punti per colonna ogni titolo finiva tagliato
/// dopo cinque lettere. Su iPad, Mac e iPhone in orizzontale restano sette
/// colonne piene.
private struct TimeGridView: View {

    let days:           [Date]
    /// Il giorno selezionato: la Settimana scorre fino a lui.
    let focusDay:       Date
    let entries:        [CalendarGridEntry]
    let reminders:      [KBTodoItem]
    let showsDayHeader: Bool
    let onSelectEvent:  (CalendarGridEntry) -> Void
    let onSelectReminder: (KBTodoItem) -> Void
    let onCreateAt:     (Date) -> Void

    /// Ora di apertura della griglia: a mezzanotte non c'è niente da vedere.
    private static let initialHour = 7
    private static let columnSpacing: CGFloat = 1
    /// Sotto questa larghezza per colonna la Settimana smette di stringere e scorre.
    private static let minReadableColumn: CGFloat = 96
    /// Quante colonne si vedono quando scorre: la mezza colonna fa capire che c'è altro.
    private static let scrollingVisibleColumns: CGFloat = 3.5

    /// La griglia è l'unica a ricevere il dito; le intestazioni la seguono.
    @State private var gridPosition   = ScrollPosition(edge: .leading)
    @State private var headerPosition = ScrollPosition(edge: .leading)

    private var isCompact: Bool { days.count > 1 }
    private var hourHeight: CGFloat { isCompact ? kbWeekHourHeight : kbDayHourHeight }
    /// Lo spazio a sinistra delle colonne: etichetta dell'ora + margine.
    private var gutterTotal: CGFloat { kbHourGutterWidth + 4 }

    private func columnWidth(in total: CGFloat) -> CGFloat {
        let avail = max(total - gutterTotal - 4, 0)
        guard days.count > 1 else { return avail }
        let fit = (avail - Self.columnSpacing * CGFloat(days.count - 1)) / CGFloat(days.count)
        return fit >= Self.minReadableColumn ? fit : avail / Self.scrollingVisibleColumns
    }

    var body: some View {
        GeometryReader { geo in
            let colW = columnWidth(in: geo.size.width)
            VStack(spacing: 0) {
                if showsDayHeader {
                    dayHeader(colW)
                    Divider()
                }

                allDayRow(colW)
                remindersRow(colW)

                ScrollViewReader { proxy in
                    ScrollView {
                        HStack(alignment: .top, spacing: 0) {
                            hourGutter
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: Self.columnSpacing) {
                                    ForEach(days, id: \.self) { day in
                                        dayColumn(day, width: colW)
                                    }
                                }
                                .scrollTargetLayout()
                            }
                            .scrollPosition($gridPosition)
                            .scrollTargetBehavior(.viewAligned)
                            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x } action: { _, x in
                                headerPosition.scrollTo(x: x)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            proxy.scrollTo(hourAnchor(Self.initialHour), anchor: .top)
                        }
                    }
                }
            }
            .onAppear { scrollToFocusDay(colW) }
            .onChange(of: days) { _, _ in scrollToFocusDay(colW) }
        }
    }

    /// La Settimana che scorre parte dal giorno selezionato (e dal precedente,
    /// per dare contesto); se le colonne stanno tutte in vista non si muove.
    private func scrollToFocusDay(_ colW: CGFloat) {
        guard days.count > 1 else { return }
        let cal = localizedCalendar()
        guard let idx = days.firstIndex(where: { cal.isDate($0, inSameDayAs: focusDay) }) else { return }
        gridPosition.scrollTo(x: CGFloat(max(idx - 1, 0)) * (colW + Self.columnSpacing))
    }

    /// Una riga sopra la griglia che segue lo scorrimento orizzontale di
    /// quest'ultima senza riceverne i gesti.
    private func headerScroll<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(.horizontal, showsIndicators: false) { content() }
            .scrollDisabled(true)
            .scrollPosition($headerPosition)
    }

    private func hourAnchor(_ hour: Int) -> String { "hour-\(hour)" }

    private func dayHeader(_ colW: CGFloat) -> some View {
        HStack(spacing: 0) {
            // Altezza esplicita: un `Color` senza altezza si prende tutto lo
            // spazio verticale offerto e stacca l'intestazione dalla griglia.
            Color.clear.frame(width: gutterTotal, height: 1)
            headerScroll {
                HStack(spacing: Self.columnSpacing) {
                    ForEach(days, id: \.self) { day in
                        let isToday = Calendar.current.isDateInToday(day)
                        VStack(spacing: 2) {
                            Text(shortWeekdayLabel(day))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(day, format: .dateTime.day())
                                .font(.callout.weight(isToday ? .bold : .medium))
                                .foregroundStyle(isToday ? Color.accentColor : .primary)
                        }
                        .frame(width: colW)
                    }
                }
            }
        }
        .padding(.vertical, 6)
        .padding(.trailing, 4)
    }

    /// La riga "tutto il giorno" esiste solo se c'è qualcosa da metterci:
    /// vuota rubava un'altra striscia di spazio sopra la griglia.
    private var hasAllDayEvents: Bool {
        days.contains { !allDayEvents(on: $0).isEmpty }
    }

    @ViewBuilder
    private func allDayRow(_ colW: CGFloat) -> some View {
        if hasAllDayEvents {
            HStack(alignment: .top, spacing: 0) {
                Text("tutto il g.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: kbHourGutterWidth, alignment: .trailing)
                    .padding(.trailing, 4)

                headerScroll {
                    HStack(alignment: .top, spacing: Self.columnSpacing) {
                        ForEach(days, id: \.self) { day in
                            VStack(spacing: 2) {
                                ForEach(allDayEvents(on: day)) { entry in
                                    // Quelli del telefono sono pieni solo a metà:
                                    // si distinguono senza leggere l'etichetta.
                                    Text(entry.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(isCompact ? 2 : 1)
                                        .foregroundStyle(entry.isDevice ? entry.color : .white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(
                                            entry.color.opacity(entry.isDevice ? 0.18 : 1),
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        )
                                        .onTapGesture { onSelectEvent(entry) }
                                }
                            }
                            .frame(width: colW, alignment: .top)
                        }
                    }
                }
            }
            .frame(minHeight: 22)
            .padding(.vertical, 4)
            .padding(.trailing, 4)

            Divider()
        }
    }

    /// I promemoria stanno in una riga propria sopra la griglia, come fa
    /// Calendario di Apple: hanno un istante, non una durata, e disegnarli
    /// come blocchi li farebbe sembrare appuntamenti di un'ora.
    @ViewBuilder
    private func remindersRow(_ colW: CGFloat) -> some View {
        if days.contains(where: { !remindersOn($0).isEmpty }) {
            HStack(alignment: .top, spacing: 0) {
                Image(systemName: "checklist")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: kbHourGutterWidth, alignment: .trailing)
                    .padding(.trailing, 4)

                headerScroll {
                    HStack(alignment: .top, spacing: Self.columnSpacing) {
                        ForEach(days, id: \.self) { day in
                            VStack(spacing: 2) {
                                ForEach(remindersOn(day)) { todo in
                                    HStack(spacing: 4) {
                                        Image(systemName: todo.isDone ? "checkmark.circle.fill" : (todo.isUrgent ? "alarm.fill" : "circle"))
                                            .font(.system(size: 10))
                                        Text(todo.title)
                                            .font(.caption)
                                            .lineLimit(isCompact ? 2 : 1)
                                            .strikethrough(todo.isDone)
                                        Spacer(minLength: 0)
                                    }
                                    .foregroundStyle(todo.isDone ? Color.secondary : Color.accentColor)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        Color.accentColor.opacity(todo.isDone ? 0.08 : 0.16),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture { onSelectReminder(todo) }
                                }
                            }
                            .frame(width: colW, alignment: .top)
                        }
                    }
                }
            }
            .frame(minHeight: 22)
            .padding(.vertical, 4)
            .padding(.trailing, 4)

            Divider()
        }
    }

    private func remindersOn(_ day: Date) -> [KBTodoItem] {
        reminders
            .filter { reminderOccursOnDay($0, day: day) }
            .sorted { ($0.dueAt ?? .distantFuture) < ($1.dueAt ?? .distantFuture) }
    }

    private var hourGutter: some View {
        VStack(spacing: 0) {
            ForEach(0..<24, id: \.self) { hour in
                Text(String(format: "%02d:00", hour))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: kbHourGutterWidth, height: hourHeight, alignment: .topTrailing)
                    .padding(.trailing, 4)
                    .id(hourAnchor(hour))
            }
        }
    }

    @ViewBuilder
    private func dayColumn(_ day: Date, width: CGFloat) -> some View {
        let laid = layoutTimedEvents(timedEvents(on: day), day: day, hourHeight: hourHeight)
        let isToday = isCompact && Calendar.current.isDateInToday(day)

        ZStack(alignment: .topLeading) {
            if isToday {
                // Un velo sulla colonna di oggi: scorrendo la Settimana si
                // ritrova subito.
                Color.accentColor.opacity(0.06)
            }

            VStack(spacing: 0) {
                ForEach(0..<24, id: \.self) { _ in
                    Color.clear
                        .frame(height: hourHeight)
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.18))
                                .frame(height: 0.5)
                        }
                }
            }

            GeometryReader { geo in
                ForEach(laid) { item in
                    let slot = geo.size.width / CGFloat(max(item.columns, 1))
                    eventBlock(item)
                        .frame(width: max(slot - 3, 20), height: item.height)
                        .offset(x: slot * CGFloat(item.column) + 1.5, y: item.top)
                }
            }
        }
        .frame(width: width, height: hourHeight * 24)
        .contentShape(Rectangle())
        // Doppio tocco su uno spazio vuoto: nuovo evento a quell'ora, come il
        // doppio click della web app.
        .onTapGesture(count: 2) { location in
            let hour = min(max(Int(location.y / hourHeight), 0), 23)
            let cal  = localizedCalendar()
            let base = cal.startOfDay(for: day)
            onCreateAt(cal.date(byAdding: .hour, value: hour, to: base) ?? base)
        }
    }

    /// Il blocco di un evento. Testo a contrasto pieno (`.primary`, non il
    /// colore della categoria: il giallo di «Bambini» su fondo giallo non si
    /// leggeva), colore in una barra a sinistra e in un fondo tenue. Il Giorno
    /// ha caratteri più grandi e, se c'è altezza, orario completo e luogo; la
    /// Settimana mette l'ora d'inizio e lascia il resto del posto al titolo.
    @ViewBuilder
    private func eventBlock(_ item: TimedEventLayout) -> some View {
        let entry   = item.event
        let color   = entry.color
        let tall    = item.height >= 44
        let start   = entry.startDate.formatted(date: .omitted, time: .shortened)
        let end     = entry.endDate.formatted(date: .omitted, time: .shortened)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if entry.isDevice {
                    Image(systemName: "iphone")
                        .font(.system(size: isCompact ? 9 : 11))
                }
                Text(entry.title)
                    .font(isCompact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .lineLimit(tall ? (isCompact ? 4 : 3) : 1)
                if !tall && !isCompact {
                    // Blocco basso del Giorno: l'ora sta sulla stessa riga.
                    Spacer(minLength: 6)
                    Text(start)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(.primary)

            if tall {
                Text(isCompact ? start : "\(start) – \(end)")
                    .font(isCompact ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !isCompact, item.height >= 84, let loc = entry.location, !loc.isEmpty {
                    Label(loc, systemImage: "mappin.and.ellipse")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 8)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(entry.isDevice ? 0.14 : 0.28))
        .overlay(alignment: .leading) {
            Rectangle().fill(color.opacity(entry.isDevice ? 0.6 : 1)).frame(width: 4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        // Un filo del colore dello sfondo separa i blocchi affiancati.
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color(.systemBackground), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture { onSelectEvent(entry) }
    }

    private func timedEvents(on day: Date) -> [CalendarGridEntry] {
        entries.filter { !$0.isAllDay && $0.occurs(on: day) }
    }

    private func allDayEvents(on day: Date) -> [CalendarGridEntry] {
        entries.filter { $0.isAllDay && $0.occurs(on: day) }
    }

    private func shortWeekdayLabel(_ date: Date) -> String {
        let locale = appLocale()
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("EEE")
        return f.string(from: date).capitalized(with: locale)
    }
}

// MARK: - Capsule a capo e pallini del Mese

/// Dispone i figli in al massimo `maxRows` righe. Finché ci stanno nella
/// larghezza visibile vanno a capo e basta; oltre, le righe si allargano il
/// minimo che serve e chi lo contiene scorre in orizzontale.
fileprivate struct KBFlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8
    var maxRows: Int
    var visibleWidth: CGFloat

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func wrap(_ sizes: [CGSize], width maxWidth: CGFloat) -> [Row] {
        var result: [Row] = []
        var current = Row()
        for (index, size) in sizes.enumerated() {
            let needed = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if needed > maxWidth, !current.items.isEmpty {
                result.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.items.append((index, size))
        }
        if !current.items.isEmpty { result.append(current) }
        return result
    }

    private func rows(_ subviews: Subviews) -> [Row] {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let atVisible = wrap(sizes, width: visibleWidth)
        if atVisible.count <= maxRows { return atVisible }
        // La larghezza più stretta che sta in `maxRows` righe, cercata per
        // bisezione fra quella visibile e tutto in fila.
        var low = visibleWidth
        var high = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(sizes.count - 1, 0))
        while high - low > 0.5 {
            let mid = (low + high) / 2
            if wrap(sizes, width: mid).count > maxRows { low = mid } else { high = mid }
        }
        return wrap(sizes, width: high)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let laidOut = rows(subviews)
        let height = laidOut.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(laidOut.count - 1, 0))
        return CGSize(width: laidOut.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews) {
            var x = bounds.minX
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: ProposedViewSize(item.size)
                )
                x += item.size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }
}

/// Cosa segna un giorno nella vista Mese: un pallino per ogni categoria che ha
/// eventi quel giorno (col suo colore) e uno neutro per promemoria e calendari
/// del telefono, che una categoria non ce l'hanno.
fileprivate struct KBDayMarkers {
    var categories: Set<KBEventCategory> = []
    /// Eventi dei calendari del telefono o iscritti da link («Importati»).
    var hasImported = false
    /// Promemoria: hanno una scadenza, non una categoria.
    var hasReminders = false
}

/// Il colore di «Importati»: né una categoria né un promemoria.
fileprivate let kbImportedColor = Color(red: 0.37, green: 0.36, blue: 0.90)

// MARK: - Time grid layout

/// Altezza di un'ora nella griglia: gemelle di `HOUR_HEIGHT_DAY` / `HOUR_HEIGHT_WEEK`
/// in calendarUtils.js. Erano 52 per entrambe: troppo poco perché un evento di
/// un'ora contenesse titolo e orario su righe separate.
fileprivate let kbDayHourHeight: CGFloat = 64
fileprivate let kbWeekHourHeight: CGFloat = 60
/// Un evento breve (15 minuti) si disegna comunque alto quanto basta per una riga leggibile.
fileprivate let kbMinBlockHeight: CGFloat = 34
fileprivate let kbHourGutterWidth: CGFloat = 42

/// Un blocco della griglia oraria: un evento KidBox o uno del telefono.
/// La griglia li impagina insieme (si affiancano se si sovrappongono) ma al
/// tocco aprono schede diverse.
fileprivate enum CalendarGridEntry: Identifiable {
    case kidbox(KBEventOccurrence)
    case device(DeviceCalendarEvent)

    var id: String {
        switch self {
        case .kidbox(let e): return "kb-\(e.id)"
        case .device(let e): return "dev-\(e.id)"
        }
    }
    var title: String {
        switch self {
        case .kidbox(let e): return e.event.title
        case .device(let e): return e.title
        }
    }
    var startDate: Date {
        switch self {
        case .kidbox(let e): return e.startDate
        case .device(let e): return e.startDate
        }
    }
    var endDate: Date {
        switch self {
        case .kidbox(let e): return e.endDate
        case .device(let e): return e.endDate
        }
    }
    var isAllDay: Bool {
        switch self {
        case .kidbox(let e): return e.event.isAllDay
        case .device(let e): return e.isAllDay
        }
    }
    var location: String? {
        switch self {
        case .kidbox(let e): return e.event.location
        case .device(let e): return e.location
        }
    }
    var isDevice: Bool {
        if case .device = self { return true }
        return false
    }
    var color: Color {
        switch self {
        case .kidbox(let e): return kbCategoryColor(e.event.category)
        case .device(let e): return e.color
        }
    }
    func occurs(on day: Date) -> Bool {
        switch self {
        case .kidbox(let e): return eventOccursOnDay(e, day: day)
        case .device(let e): return deviceEventOccursOnDay(e, day: day)
        }
    }
}

fileprivate struct TimedEventLayout: Identifiable {
    let event:   CalendarGridEntry
    let top:     CGFloat
    let height:  CGFloat
    let column:  Int
    let columns: Int
    var id: String { event.id }
}

/// Posizione, altezza e colonna di ogni evento a orario dentro un giorno.
/// Porting di `layoutOverlaps` (calendarUtils.js): gli eventi che si
/// sovrappongono si dividono la larghezza invece di coprirsi.
fileprivate func layoutTimedEvents(_ events: [CalendarGridEntry], day: Date, hourHeight: CGFloat) -> [TimedEventLayout] {
    struct Box {
        let event:  CalendarGridEntry
        let top:    CGFloat
        let height: CGFloat
    }

    let dayStart = localizedCalendar().startOfDay(for: day)
    let boxes: [Box] = events.map { event in
        let start = min(event.startDate, event.endDate)
        let end   = max(event.startDate, event.endDate)
        // Un evento su più giorni viene tagliato agli estremi del giorno, così
        // si vede su ognuno di essi.
        let from = min(max(start.timeIntervalSince(dayStart) / 60, 0), 1440)
        let to   = min(max(end.timeIntervalSince(dayStart) / 60, from + 15), 1440)
        return Box(
            event:  event,
            top:    CGFloat(from / 60) * hourHeight,
            height: max(CGFloat((to - from) / 60) * hourHeight, kbMinBlockHeight)
        )
    }
    .sorted { $0.top < $1.top }

    var result: [TimedEventLayout] = []

    func flush(_ group: [Box]) {
        guard !group.isEmpty else { return }
        var columnEnds: [CGFloat] = []
        var assigned:   [(Box, Int)] = []
        for item in group {
            let free = columnEnds.firstIndex { item.top >= $0 }
            let col: Int
            if let free {
                col = free
            } else {
                columnEnds.append(0)
                col = columnEnds.count - 1
            }
            columnEnds[col] = item.top + item.height
            assigned.append((item, col))
        }
        let total = max(columnEnds.count, 1)
        result.append(contentsOf: assigned.map {
            TimedEventLayout(
                event: $0.0.event, top: $0.0.top, height: $0.0.height,
                column: $0.1, columns: total
            )
        })
    }

    var group:    [Box]   = []
    var groupEnd: CGFloat = -1
    for item in boxes {
        if !group.isEmpty, item.top >= groupEnd {
            flush(group)
            group = []
            groupEnd = -1
        }
        group.append(item)
        groupEnd = max(groupEnd, item.top + item.height)
    }
    flush(group)

    return result
}

fileprivate func kbCategoryColor(_ category: KBEventCategory) -> Color {
    Color(hex: category.color) ?? .accentColor
}

/// I sette giorni della settimana che contiene `date`, a partire da lunedì.
fileprivate func weekDays(containing date: Date) -> [Date] {
    let cal   = localizedCalendar()
    let start = cal.startOfDay(for: date)
    let diff  = (cal.component(.weekday, from: start) - cal.firstWeekday + 7) % 7
    let first = cal.date(byAdding: .day, value: -diff, to: start) ?? start
    return (0..<7).compactMap { cal.date(byAdding: .day, value: $0, to: first) }
}

// MARK: - Shared helpers

// Calendario con primo giorno = lunedì e locale di sistema
// I shortWeekdaySymbols usano il locale corrente → italiano se il sistema è in italiano
fileprivate func appLocale() -> Locale {
    kbDeviceLocale()
}

fileprivate func localizedCalendar() -> Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.locale = appLocale()
    cal.firstWeekday = 2   // lunedì
    return cal
}

// Iniziali dei giorni ruotate su firstWeekday: shortWeekdaySymbols parte
// SEMPRE da domenica e senza rotazione le intestazioni risultano sfalsate
// di una colonna rispetto alla griglia (che parte da lunedì).
fileprivate func orderedWeekdayInitials() -> [String] {
    let cal = localizedCalendar()
    let raw = cal.shortWeekdaySymbols
    let shift = cal.firstWeekday - 1
    return (Array(raw[shift...]) + Array(raw[..<shift]))
        .map { String($0.prefix(1)).uppercased(with: appLocale()) }
}

fileprivate func calendarDayComponentsCovered(start: Date, end: Date) -> [DateComponents] {
    let calendar = Calendar.current
    let startDay = calendar.startOfDay(for: min(start, end))
    let endDay = calendar.startOfDay(for: max(start, end))

    var result: [DateComponents] = []
    var cursor = startDay
    while cursor <= endDay {
        result.append(calendar.dateComponents([.year, .month, .day], from: cursor))
        guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
        cursor = next
    }
    return result
}

fileprivate func eventOccursOnDay(_ occurrence: KBEventOccurrence, day: Date) -> Bool {
    intervalOccursOnDay(start: occurrence.startDate, end: occurrence.endDate, day: day)
}

/// La finestra in cui si espandono le ricorrenze: l'anno del giorno guardato,
/// allargato di qualche mese perché sfogliare dicembre mostri già gennaio.
fileprivate func occurrenceWindow(around date: Date) -> DateInterval {
    let cal = Calendar.current
    let year = cal.dateInterval(of: .year, for: date)
        ?? DateInterval(start: date, duration: 86_400 * 365)
    let start = min(year.start, cal.date(byAdding: .month, value: -3, to: date) ?? year.start)
    let end   = max(year.end,   cal.date(byAdding: .month, value: 4, to: date) ?? year.end)
    return DateInterval(start: start, end: end)
}

/// Gli eventi del telefono finiscono esattamente alla mezzanotte seguente
/// quando durano fino a fine giornata: `>=` li farebbe comparire anche il
/// giorno dopo, per cui qui la fine è esclusa (tranne per gli eventi a durata
/// zero, che altrimenti non cadrebbero in nessun giorno).
fileprivate func deviceEventOccursOnDay(_ event: DeviceCalendarEvent, day: Date) -> Bool {
    let calendar = Calendar.current
    let dayStart = calendar.startOfDay(for: day)
    guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return false }
    let start = min(event.startDate, event.endDate)
    let end   = max(event.startDate, event.endDate)
    if start == end { return start >= dayStart && start < dayEnd }
    return start < dayEnd && end > dayStart
}

fileprivate func intervalOccursOnDay(start: Date, end: Date, day: Date) -> Bool {
    let calendar = Calendar.current
    let dayStart = calendar.startOfDay(for: day)
    guard let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return false }

    let eventStart = min(start, end)
    let eventEnd = max(start, end)
    return eventStart < dayEnd && eventEnd >= dayStart
}

/// Un promemoria cade in un giorno solo: ha un istante, non una durata.
fileprivate func reminderOccursOnDay(_ todo: KBTodoItem, day: Date) -> Bool {
    guard let due = todo.dueAt else { return false }
    return Calendar.current.isDate(due, inSameDayAs: day)
}

fileprivate func calendarDays(for month: Date) -> [Date?] {
    let cal   = localizedCalendar()
    let start = cal.date(from: cal.dateComponents([.year, .month], from: month))!
    let range = cal.range(of: .day, in: .month, for: start)!
    let first = cal.component(.weekday, from: start)
    let offset = (first - cal.firstWeekday + 7) % 7
    
    var days: [Date?] = Array(repeating: nil, count: offset)
    for day in range {
        days.append(cal.date(byAdding: .day, value: day - 1, to: start))
    }
    while days.count % 7 != 0 { days.append(nil) }
    // Sempre 6 righe (42 celle) per card uniformi nell'overview annuale.
    while days.count < 42 { days.append(nil) }
    return days
}

// MARK: - CalendarEventRow

private struct CalendarEventRow: View {
    let occurrence: KBEventOccurrence
    private var event: KBCalendarEvent { occurrence.event }
    
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 4)
                .fill(categoryColor(event.category))
                .frame(width: 4)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.body)
                
                HStack(spacing: 6) {
                    if event.isAllDay {
                        Text("Tutto il giorno").foregroundStyle(.secondary)
                    } else {
                        // Gli orari dell'occorrenza, non quelli del primo
                        // evento della serie.
                        Text(occurrence.startDate, style: .time)
                        Text("–")
                        Text(occurrence.endDate, style: .time)
                    }
                    if occurrence.isRecurring {
                        Label(event.recurrence.label, systemImage: "repeat")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                
                if let loc = event.location, !loc.isEmpty {
                    Label(loc, systemImage: "mappin.and.ellipse")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            
            Spacer()
            
            Image(systemName: event.category.systemImage)
                .foregroundStyle(categoryColor(event.category))
        }
        .padding(.vertical, 4)
    }
    
    private func categoryColor(_ cat: KBEventCategory) -> Color {
        Color(hex: cat.color) ?? .accentColor
    }
}

// MARK: - CalendarReminderRow

/// Riga di un promemoria nell'elenco del giorno. Il cerchio a sinistra spunta
/// senza aprire la scheda, come nelle liste To-Do.
private struct CalendarReminderRow: View {
    let todo: KBTodoItem
    let onToggleDone: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggleDone) {
                Image(systemName: todo.isDone ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(todo.isDone ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(todo.title)
                    .font(.body)
                    .strikethrough(todo.isDone)
                    .foregroundStyle(todo.isDone ? .secondary : .primary)

                HStack(spacing: 6) {
                    if let due = todo.dueAt {
                        if todo.hasDueTime {
                            Text(due, style: .time)
                        } else {
                            Text("Tutto il giorno")
                        }
                    }
                    if todo.isUrgent {
                        Label("Urgente", systemImage: "alarm.waves.left.and.right")
                            .foregroundStyle(.orange)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer()

            Image(systemName: "checklist")
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - CalendarNewItemSheet

/// Il selettore `Evento | Promemoria` del pulsante «+», come in Calendario di
/// Apple. Le due schede non condividono nulla se non questa barra: un evento
/// è un `KBCalendarEvent`, un promemoria è un `KBTodoItem` in una lista.
private struct CalendarNewItemSheet: View {
    let familyId: String
    let childId: String
    let date: Date
    var prefillTitle: String = ""

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var kind: CalendarNewItemKind = .event

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $kind) {
                    ForEach(CalendarNewItemKind.allCases) { value in
                        Text(value.label).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                Divider()

                switch kind {
                case .event:
                    CalendarEventFormView(
                        familyId: familyId,
                        initialDate: date,
                        event: nil,
                        prefillTitle: prefillTitle,
                        showsNavigationChrome: false
                    )
                    .environment(\.modelContext, modelContext)
                case .reminder:
                    CalendarReminderFormView(
                        familyId: familyId,
                        childId: childId,
                        initialDate: date,
                        showsNavigationChrome: false
                    )
                    .environment(\.modelContext, modelContext)
                }
            }
            .navigationTitle(kind == .event ? "Nuovo evento" : "Nuovo promemoria")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Annulla") { dismiss() }
                }
            }
        }
    }
}

// MARK: - CalendarEventFormView

struct CalendarEventFormView: View {
    @Environment(\.dismiss)      private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.colorScheme)  private var colorScheme
    
    let familyId:    String
    let initialDate: Date
    var event:       KBCalendarEvent?
    var prefillTitle: String = ""
    /// Falso quando la scheda vive dentro il selettore Evento/Promemoria,
    /// che la barra di navigazione ce l'ha già sua.
    var showsNavigationChrome: Bool = true
    /// «Copia in KidBox» da un evento del telefono: titolo, date, luogo e
    /// note arrivano già scritti, il resto lo sceglie l'utente.
    var prefill: CalendarEventPrefill? = nil

    @Query private var members: [KBFamilyMember]
    
    @State private var title         = ""
    @State private var notes         = ""
    @State private var location      = ""
    @State private var startDate     = Date()
    @State private var endDate       = Date().addingTimeInterval(3600)
    /// Abilita l'allineamento automatico fine→inizio solo DOPO `populateFields()`:
    /// durante il caricamento le due date cambiano insieme, e correggerle in quel
    /// momento falserebbe i valori dell'evento appena aperto.
    @State private var dateAutoAdjustEnabled = false
    @State private var isAllDay      = false
    @State private var category      = KBEventCategory.family
    @State private var recurrence    = KBEventRecurrence.none
    @State private var hasReminder   = false
    @State private var reminderIndex = 1
    @State private var isUrgent      = false
    
    @State private var isVisibilitySheetPresented = false
    @State private var selectedVisibilityScope = KBVisibilityScope.family
    @State private var selectedVisibilityMemberIds: Set<String> = []
    @State private var showVisibilityLockedAlert = false
    /// Guards `populateFields()` so it only runs once (not again when returning from a navigation push).
    @State private var didPopulateFields = false
    @FocusState private var focusedField: FormField?
    
    private var isNewEvent: Bool { event == nil }

    private var handoffDraft: KBHandoffDraft? {
        if let event { return KBHandoffDraft(kind: .event, fields: ["eventId": event.id]) }
        guard didPopulateFields else { return nil }
        return KBHandoffDraft(kind: .event, fields: [
            "title": title, "notes": notes, "location": location,
            "start": KBHandoffDraft.dateString(startDate),
            "end": KBHandoffDraft.dateString(endDate),
            "allDay": isAllDay ? "1" : nil,
            "category": category.rawValue,
        ])
    }
    
    private var currentUid: String? {
        KBUid.current
    }
    
    private var canEditVisibility: Bool {
        guard let uid = currentUid else { return isNewEvent }
        if isNewEvent { return true }
        guard let ev = event else { return false }
        let cid = ev.createdBy.trimmingCharacters(in: .whitespacesAndNewlines)
        return cid.isEmpty || cid == uid
    }
    
    /// Membri selezionabili per visibilità "members" (escluso utente corrente).
    private var visibilitySelectableMembers: [KBFamilyMember] {
        members.filter { $0.userId != currentUid }
    }
    
    init(
        familyId: String,
        initialDate: Date,
        event: KBCalendarEvent? = nil,
        prefillTitle: String = "",
        showsNavigationChrome: Bool = true,
        prefill: CalendarEventPrefill? = nil
    ) {
        self.familyId = familyId
        self.initialDate = initialDate
        self.event = event
        self.prefillTitle = prefillTitle
        self.showsNavigationChrome = showsNavigationChrome
        self.prefill = prefill
        let fid = familyId
        _members = Query(
            filter: #Predicate<KBFamilyMember> { $0.familyId == fid && !$0.isDeleted },
            sort: \KBFamilyMember.displayName
        )
    }
    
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
    private var primaryText:     Color { .primary }
    private var secondaryText:   Color { .secondary }
    private var buttonBg:        Color { colorScheme == .dark ? .white : .black }
    private var buttonFg:        Color { colorScheme == .dark ? .black : .white }
    
    private let reminderOptions: [(label: String, minutes: Int)] = [
        ("Al momento", 0),
        ("15 minuti prima", 15),
        ("30 minuti prima", 30),
        ("1 ora prima", 60),
        ("1 giorno prima", 1440)
    ]
    
    private var canSave: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty }

    private enum FormField: Hashable {
        case title
        case location
        case notes

        var scrollAnchorId: String {
            switch self {
            case .title: return "calendar-event-title"
            case .location: return "calendar-event-location"
            case .notes: return "calendar-event-notes"
            }
        }
    }
    
    var body: some View {
        Group {
            if showsNavigationChrome {
                NavigationStack {
                    formBody
                        .navigationTitle(event == nil ? "Nuovo evento" : "Modifica evento")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Annulla") { dismiss() }
                                    .foregroundStyle(primaryText)
                            }
                        }
                }
            } else {
                formBody
            }
        }
        .alert("Visibilità bloccata", isPresented: $showVisibilityLockedAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Solo chi ha creato l’evento può modificare la visibilità.")
        }
    }

    private var formBody: some View {
            ZStack {
                backgroundColor.ignoresSafeArea()
                
                ScrollViewReader { proxy in
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 20) {
                            
                            formCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    label("Titolo")
                                    TextField("Es. Visita pediatrica", text: $title)
                                        .font(.body)
                                        .focused($focusedField, equals: .title)
                                        .id(FormField.title.scrollAnchorId)
                                }
                                Divider()
                                VStack(alignment: .leading, spacing: 4) {
                                    label("Visibilità")
                                    eventVisibilityChipRow
                                }
                                Divider()
                                VStack(alignment: .leading, spacing: 8) {
                                    label("Categoria")
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(KBEventCategory.allCases) { cat in
                                                categoryChip(cat)
                                            }
                                        }
                                        .padding(.vertical, 2)
                                    }
                                }
                            }
                            
                            formCard {
                                Toggle(isOn: $isAllDay) {
                                    Label("Tutto il giorno", systemImage: "sun.max")
                                        .foregroundStyle(primaryText)
                                }
                                // Verde di sistema: col colore dei pulsanti (bianco in dark mode)
                                // traccia e pallino erano entrambi bianchi, acceso e spento uguali.
                                .tint(.green)
                                
                                Divider()
                                
                                if isAllDay {
                                    datePicker("Data inizio", selection: $startDate, components: .date)
                                    Divider()
                                    datePicker("Data fine", selection: $endDate, components: .date)
                                } else {
                                    datePicker("Inizio", selection: $startDate, components: [.date, .hourAndMinute])
                                    Divider()
                                    datePicker("Fine", selection: $endDate, components: [.date, .hourAndMinute])
                                }
                                
                                Divider()
                                
                                VStack(alignment: .leading, spacing: 8) {
                                    label("Ricorrenza")
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 8) {
                                            ForEach(KBEventRecurrence.allCases) { r in
                                                recurrenceChip(r)
                                            }
                                        }
                                    }
                                }
                            }
                            
                            formCard {
                                Toggle(isOn: $hasReminder) {
                                    Label("Promemoria", systemImage: "bell")
                                        .foregroundStyle(primaryText)
                                }
                                .tint(.green)
                                
                                if hasReminder {
                                    Divider()
                                    Picker("Avviso", selection: $reminderIndex) {
                                        ForEach(reminderOptions.indices, id: \.self) { i in
                                            Text(reminderOptions[i].label).tag(i)
                                        }
                                    }
                                    .pickerStyle(.menu)

                                    Divider()
                                    Toggle(isOn: $isUrgent) {
                                        Label("Urgente", systemImage: "alarm.waves.left.and.right")
                                            .foregroundStyle(primaryText)
                                    }
                                    .tint(.green)
                                    Text(kbUrgentFooterText)
                                        .font(.caption)
                                        .foregroundStyle(secondaryText)
                                }
                            }
                            
                            formCard {
                                VStack(alignment: .leading, spacing: 8) {
                                    label("Luogo")
                                    HStack {
                                        Image(systemName: "mappin.and.ellipse")
                                            .foregroundStyle(secondaryText)
                                        TextField("Indirizzo o luogo", text: $location)
                                            .focused($focusedField, equals: .location)
                                            .id(FormField.location.scrollAnchorId)
                                    }
                                }
                                Divider()
                                VStack(alignment: .leading, spacing: 8) {
                                    label("Note")
                                    TextField("Aggiungi note…", text: $notes, axis: .vertical)
                                        .lineLimit(3...)
                                        .focused($focusedField, equals: .notes)
                                        .id(FormField.notes.scrollAnchorId)
                                }
                            }
                            
                            Button(action: save) {
                                Text(event == nil ? "Aggiungi evento" : "Salva modifiche")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(buttonFg)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 52)
                                    .background(buttonBg.opacity(canSave ? 1 : 0.35), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSave)
                            .padding(.horizontal)
                            
                            Spacer().frame(height: focusedField == nil ? 20 : 280)
                        }
                        .padding(.horizontal)
                        .padding(.top, 16)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: focusedField) { _, field in
                        guard let field else { return }
                        withAnimation(.easeInOut(duration: 0.25)) {
                            proxy.scrollTo(field.scrollAnchorId, anchor: .center)
                        }
                    }
                }
            }
            // Handoff: un evento esistente passa col suo id; uno nuovo coi
            // campi scritti, e dall'altra parte si apre la scheda compilata.
            .handoffDraft(handoffDraft)
            .onAppear {
                guard !didPopulateFields else { return }
                didPopulateFields = true
                populateFields()
                // Sul giro successivo del runloop: `onChange` scatta dopo
                // l'aggiornamento della vista, quindi abilitarlo subito lo
                // farebbe reagire alle assegnazioni di `populateFields`.
                DispatchQueue.main.async { dateAutoAdjustEnabled = true }
            }
            // Un evento non può finire prima di iniziare.
            //
            // Spostando l'INIZIO si trascina la fine mantenendo la durata:
            // cambiando la data di inizio senza toccare la fine si otteneva
            // altrimenti un evento che comincia dopo essere finito. Toccando
            // invece direttamente la FINE la si blocca all'inizio, che è il
            // minimo sensato. Il secondo `onChange` non innesca un ciclo: dopo
            // la correzione la condizione è già soddisfatta.
            .onChange(of: startDate) { oldStart, newStart in
                guard dateAutoAdjustEnabled else { return }
                let duration = max(0, endDate.timeIntervalSince(oldStart))
                endDate = newStart.addingTimeInterval(duration)
            }
            .onChange(of: endDate) { _, newEnd in
                guard dateAutoAdjustEnabled else { return }
                if newEnd < startDate { endDate = startDate }
            }
            // Push the picker within the SAME NavigationStack instead of a nested sheet/fullScreenCover.
            // This avoids the iOS "sheet-in-sheet" problem where a second presentation inside
            // an already-presented sheet silently fails.
            .navigationDestination(isPresented: $isVisibilitySheetPresented) {
                VisibilityPickerSheet(
                    selectedScope: $selectedVisibilityScope,
                    selectedMemberIds: $selectedVisibilityMemberIds,
                    members: visibilitySelectableMembers,
                    currentUid: currentUid,
                    scopeSectionTitle: "Chi può vedere questo evento",
                    embedded: true
                ) { scope, ids in
                    selectedVisibilityScope = scope
                    selectedVisibilityMemberIds = ids
                    // Pop the navigation push without calling dismiss() (which would risk
                    // dismissing the entire CalendarEventFormView sheet on some iOS versions).
                    isVisibilitySheetPresented = false
                }
            }
    }
    
    @ViewBuilder
    private var eventVisibilityChipRow: some View {
        Button {
            if canEditVisibility {
                isVisibilitySheetPresented = true
            } else {
                showVisibilityLockedAlert = true
            }
        } label: {
            HStack {
                eventVisibilityChipLabel
                if canEditVisibility {
                    Spacer(minLength: 8)
                    Text("Cambia")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.horizontal, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
    
    private var eventVisibilityChipLabel: some View {
        Text(KBVisibilityScope.chipLabel(for: selectedVisibilityScope))
            .font(.custom("Nunito", size: 14))
            .foregroundStyle(primaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(cardBackground.opacity(colorScheme == .dark ? 0.55 : 0.85))
            .overlay(
                Capsule()
                    .strokeBorder(primaryText.opacity(0.12), lineWidth: 1)
            )
            .clipShape(Capsule())
    }
    
    @ViewBuilder
    private func formCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            content()
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(cardBackground)
        )
    }
    
    private func label(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(secondaryText)
            .textCase(.uppercase)
            .kerning(0.5)
    }
    
    @ViewBuilder
    private func datePicker(_ title: LocalizedStringKey, selection: Binding<Date>, components: DatePickerComponents) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(primaryText)
            Spacer()
            DatePicker("", selection: selection, displayedComponents: components)
                .labelsHidden()
                .environment(\.locale, appLocale())
        }
    }

    @ViewBuilder
    private func recurrenceChip(_ value: KBEventRecurrence) -> some View {
        let isSelected = recurrence == value
        Button { recurrence = value } label: {
            Text(value.label)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(isSelected ? buttonFg : primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(isSelected ? buttonBg : cardBackground)
                )
                .overlay(
                    Capsule().strokeBorder(primaryText.opacity(isSelected ? 0 : 0.12), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
    
    @ViewBuilder
    private func categoryChip(_ cat: KBEventCategory) -> some View {
        let isSelected = category == cat
        Button { category = cat } label: {
            Label(cat.label, systemImage: cat.systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isSelected ? .white : primaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(isSelected
                              ? (Color(hex: cat.color) ?? .accentColor)
                              : cardBackground)
                        .shadow(color: .black.opacity(isSelected ? 0.15 : 0),
                                radius: 4, y: 2)
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isSelected ? Color.clear : primaryText.opacity(0.12),
                            lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .animation(.spring(duration: 0.2), value: category)
    }
    
    private func populateFields() {
        if let e = event {
            title         = e.title
            notes         = e.notes    ?? ""
            location      = e.location ?? ""
            startDate     = e.startDate
            endDate       = e.endDate
            isAllDay      = e.isAllDay
            category      = e.category
            recurrence    = e.recurrence
            selectedVisibilityScope = KBVisibilityScope.normalized(e.visibilityScope)
            selectedVisibilityMemberIds = Set(e.visibilityMemberIds)
            if let mins = e.reminderMinutes {
                hasReminder   = true
                reminderIndex = reminderOptions.firstIndex(where: { $0.minutes == mins }) ?? 1
            }
            isUrgent = e.isUrgent
        } else if let p = prefill {
            title     = p.title
            notes     = p.notes    ?? ""
            location  = p.location ?? ""
            isAllDay  = p.isAllDay
            startDate = p.startDate
            // EventKit chiude i tutto-il-giorno alle 23:59:59 (o alla
            // mezzanotte dopo): KidBox li vuole sul giorno stesso.
            endDate   = p.isAllDay && p.endDate > p.startDate
                ? p.endDate.addingTimeInterval(-1)
                : p.endDate
            if let c = p.category { category = c }
            selectedVisibilityScope = KBVisibilityScope.family
            selectedVisibilityMemberIds = []
        } else {
            startDate = Calendar.current.startOfDay(for: initialDate)
            endDate   = startDate.addingTimeInterval(3600)
            selectedVisibilityScope = KBVisibilityScope.family
            selectedVisibilityMemberIds = []
        }
        if event == nil && !prefillTitle.isEmpty {
            title = prefillTitle
        }
    }
    
    private func save() {
        let uid  = KBUid.current ?? ""
        let now  = Date()
        let mins = hasReminder ? reminderOptions[reminderIndex].minutes : nil
        // Urgente senza promemoria non vuol dire niente: non c'è niente da
        // far suonare. Si azzera qui invece di lasciarlo scritto sul documento.
        let urgent = hasReminder && isUrgent
        // Rete di sicurezza: i picker già impediscono una fine anteriore
        // all'inizio, ma qui si chiude comunque la porta a un evento salvato
        // con le date invertite.
        let safeEndDate = max(endDate, startDate)
        // L'evento appena creato, per armarne il promemoria: `event` resta
        // nil in creazione.
        var savedNewEvent: KBCalendarEvent? = nil

        if let e = event {
            e.title           = title.trimmingCharacters(in: .whitespaces)
            e.notes           = notes.isEmpty    ? nil : notes
            e.location        = location.isEmpty ? nil : location
            e.startDate       = startDate
            e.endDate         = safeEndDate
            e.isAllDay        = isAllDay
            e.category        = category
            e.recurrence      = recurrence
            e.reminderMinutes = mins
            e.isUrgent        = urgent
            e.visibilityScope = KBVisibilityScope.normalized(selectedVisibilityScope)
            if selectedVisibilityScope == KBVisibilityScope.members {
                e.visibilityMemberIds = Array(selectedVisibilityMemberIds).sorted()
            } else {
                e.visibilityMemberIds = []
            }
            e.updatedAt       = now
            e.updatedBy       = uid
            e.syncState       = .pendingUpsert
            SyncCenter.shared.enqueueCalendarUpsert(
                eventId: e.id, familyId: familyId, modelContext: modelContext)
        } else {
            let isFirstCalendarEvent = ((try? modelContext.fetchCount(FetchDescriptor<KBCalendarEvent>(predicate: #Predicate<KBCalendarEvent> {
                $0.familyId == familyId && $0.isDeleted == false
            }))) ?? 0) == 0
            let newEvent = KBCalendarEvent(
                familyId:        familyId,
                title:           title.trimmingCharacters(in: .whitespaces),
                notes:           notes.isEmpty    ? nil : notes,
                location:        location.isEmpty ? nil : location,
                startDate:       startDate,
                endDate:         safeEndDate,
                isAllDay:        isAllDay,
                category:        category,
                recurrence:      recurrence,
                reminderMinutes: mins,
                isUrgent:        urgent,
                visibilityScope: KBVisibilityScope.normalized(selectedVisibilityScope),
                visibilityMemberIds: selectedVisibilityScope == KBVisibilityScope.members
                    ? Array(selectedVisibilityMemberIds).sorted()
                    : [],
                createdAt:       now,
                updatedAt:       now,
                updatedBy:       uid,
                createdBy:       uid
            )
            newEvent.syncState = .pendingUpsert
            savedNewEvent = newEvent
            modelContext.insert(newEvent)
            SyncCenter.shared.enqueueCalendarUpsert(
                eventId: newEvent.id, familyId: familyId, modelContext: modelContext)
            AppAnalytics.contentCreated(type: "calendar")
            if isFirstCalendarEvent {
                AppAnalytics.featureFirstUse(feature: "calendar")
            }
        }
        
        try? modelContext.save()

        // Fino a oggi `reminderMinutes` veniva salvato e basta: nessuno lo
        // leggeva, su nessun client. Qui l'avviso viene armato davvero; su
        // una serie sono le prossime ripetizioni, non la prima.
        if let saved = event ?? savedNewEvent {
            Task { await CalendarEventReminderService.sync(event: saved) }
        }

        Task { @MainActor in
            SyncCenter.shared.flushGlobal(modelContext: modelContext)
        }
        dismiss()
    }
}

// MARK: - Color hex

extension Color {
    init?(hex: String) {
        var h = hex.trimmingCharacters(in: .alphanumerics.inverted)
        if h.count == 6 { h = "FF" + h }
        guard h.count == 8, let val = UInt64(h, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red:     Double((val >> 16) & 0xFF) / 255,
            green:   Double((val >> 8)  & 0xFF) / 255,
            blue:    Double( val        & 0xFF) / 255,
            opacity: Double((val >> 24) & 0xFF) / 255
        )
    }
}
