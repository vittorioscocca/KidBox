//
//  TodoEditView.swift
//  KidBox
//
//  Created by vscocca on 25/02/26.
//

import SwiftUI
import SwiftData
import FirebaseAuth

struct TodoEditView: View {
    
    // Input
    let familyId: String
    let childId: String
    let listId: String
    let listName: String          // nome da mostrare nel titolo
    let todoIdToEdit: String?   // nil = new, non-nil = edit
    
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var showSentNotice = false
    
    // Members for assignee picker
    @Query private var members: [KBFamilyMember]
    
    // Load todo if editing
    @Query private var editTodos: [KBTodoItem]

    // Liste tra cui spostare il to-do (solo in modifica)
    @Query private var familyLists: [KBTodoList]
    @State private var selectedListId: String = ""
    
    private var currentUID: String? { KBUid.current }
    
    // Form state
    @State private var title = ""
    @State private var notes = ""
    @State private var dueDate: Date? = nil
    @State private var hasDate = false
    /// La scadenza porta un orario, oppure vale «tutto il giorno» (suona alle
    /// 9:00). Prima esisteva come variabile e non era collegata a nulla.
    @State private var hasTime = true
    @State private var isUrgent = false
    
    @State private var assignedTo: String? = nil
    @State private var showAssigneePicker = false
    @State private var errorMessage: String? = nil

    /// «Chiedi a…»: invece di assegnare, si chiede. Il to-do nasce quando
    /// qualcuno risponde «Ci penso io». Vedi `FamilyRequestService`.
    @State private var askDraft: FamilyRequestService.Draft? = nil
    @State private var showAskSheet = false
    @State private var sentRequest: FamilyRequestService.Created? = nil
    @State private var isSending = false

    @State private var isVisibilitySheetPresented = false
    @State private var showVisibilityLockedAlert = false
    @State private var selectedVisibilityScope = KBVisibilityScope.family
    @State private var selectedVisibilityMemberIds: Set<String> = []
    
    @State private var showReminderAlert = false
    @State private var wantsReminder = false   // decisione utente per questo edit
    @State private var reminderPreviewDate: Date = Date()
    private let prefillTitle: String
    
    private let remote = TodoRemoteStore()
    
    private func appLocale() -> Locale {
        if let lang = Locale.preferredLanguages.first, !lang.isEmpty {
            return Locale(identifier: lang)
        }
        return kbDeviceLocale()
    }
    
    init(familyId: String,
         childId: String,
         listId: String,
         listName: String = "Lista",
         todoIdToEdit: String?,
         prefillTitle: String = "")
    {
        self.familyId = familyId
        self.childId = childId
        self.todoIdToEdit = todoIdToEdit
        self.listId = listId
        self.listName = listName
        
        let fid = familyId
        _members = Query(
            filter: #Predicate<KBFamilyMember> { $0.familyId == fid && !$0.isDeleted },
            sort: \.displayName
        )
        
        _familyLists = Query(
            filter: #Predicate<KBTodoList> { $0.familyId == fid && !$0.isDeleted },
            sort: \.name
        )
        _selectedListId = State(initialValue: listId)

        // ✅ Query solo del todo che sto editando (se nil -> empty)
        if let todoIdToEdit {
            _editTodos = Query(filter: #Predicate<KBTodoItem> { $0.id == todoIdToEdit })
        } else {
            _editTodos = Query(filter: #Predicate<KBTodoItem> { _ in false })
        }
        self.prefillTitle = prefillTitle
    }
    
    private var editingTodo: KBTodoItem? { editTodos.first }

    private var isNewTodo: Bool { todoIdToEdit == nil }

    private var canEditVisibility: Bool {
        if isNewTodo { return true }
        guard let uid = currentUID else { return false }
        if let cid = editingTodo?.createdBy?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
            return cid == uid
        }
        return true
    }
    
    /// Le liste dove si può mettere il to-do: quelle create da me (o senza autore,
    /// precedenti al campo) e comunque quella dove si trova adesso.
    private var movableLists: [KBTodoList] {
        let uid = currentUID
        let current = editingTodo?.listId ?? listId
        return familyLists.filter { l in
            if l.id == current || l.id == selectedListId { return true }
            guard let owner = l.createdBy, !owner.isEmpty else { return true }
            return owner == uid
        }
    }

    private var familyMembers: [KBFamilyMember] {
        members.filter { $0.familyId == familyId && !$0.isDeleted }
    }
    
    private var assigneeLabel: String {
        guard let assignedTo else { return String(localized: "Nessuno") }
        // Vuoto, non nil: è un to-do nato da una richiesta e preso da fuori
        // dall'app (o dettato ad Alexa). Prima qui si vedeva un nome vuoto.
        if assignedTo.isEmpty {
            return editingTodo?.assigneeDisplayName(memberName: { _ in nil }) ?? String(localized: "Nessuno")
        }
        if assignedTo == currentUID { return "Me" }
        return resolvedMemberName(uid: assignedTo)
    }
    
    private func resolvedMemberName(uid: String) -> String {
        if uid == currentUID { return "Me" }
        guard let m = familyMembers.first(where: { $0.userId == uid }) else {
            return uid // fallback: mostra uid grezzo invece di "Membro"
        }
        let name = (m.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        // fallback su email se displayName vuoto
        let email = (m.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return email.isEmpty ? "Membro" : email
    }
    
    /// Un to-do «Solo io» non lo vede nessun altro: l'unico assegnatario sensato è chi lo crea.
    private var isPrivateScope: Bool {
        KBVisibilityScope.normalized(selectedVisibilityScope) == KBVisibilityScope.onlyCreator
    }

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
    }

    /// Si può chiedere solo creando un to-do visibile a tutta la famiglia: la
    /// richiesta la vedono tutti i membri, e il to-do che ne nasce pure.
    private var canAsk: Bool {
        isNewTodo && KBVisibilityScope.normalized(selectedVisibilityScope) == KBVisibilityScope.family
    }

    /// «Luca, Maria e qualcuno fuori dall'app».
    private var askSummary: String {
        guard let askDraft else { return "" }
        var parts = askDraft.recipients.map { resolvedMemberName(uid: $0) }
        if askDraft.askOutside {
            let label = askDraft.outsideLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(label.isEmpty ? String(localized: "qualcuno fuori dall'app") : label)
        }
        return parts.joined(separator: ", ")
    }
    
    private var handoffDraft: KBHandoffDraft? {
        if let todoIdToEdit {
            return KBHandoffDraft(kind: .todo, fields: ["todoId": todoIdToEdit])
        }
        var d = TodoQuickDraft()
        d.id = handoffId
        d.title = title
        d.notes = notes
        d.due = hasDate ? dueDate : nil
        d.assignedTo = assignedTo
        d.isUrgent = isUrgent
        return d.isEmpty && d.notes.isEmpty ? nil : d.handoff
    }
    @State private var handoffId = UUID().uuidString

    var body: some View {
        NavigationStack {
            Form {
                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.red)
                    }
                }
                
                Section {
                    Button {
                        if canEditVisibility {
                            isVisibilitySheetPresented = true
                        } else {
                            showVisibilityLockedAlert = true
                        }
                    } label: {
                        HStack {
                            Text(KBVisibilityScope.chipLabel(for: selectedVisibilityScope))
                                .font(.custom("Nunito", size: 14))
                                .foregroundStyle(Color(red: 0.102, green: 0.102, blue: 0.102))
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color(red: 0.949, green: 0.941, blue: 0.922))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowBackground(Color.clear)
                }
                
                Section {
                    TextField("Titolo", text: $title)
                }

                if !isNewTodo, movableLists.count > 1 {
                    Section {
                        Picker(selection: $selectedListId) {
                            ForEach(movableLists, id: \.id) { l in
                                Text(l.name).tag(l.id)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "list.bullet")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .background(Circle().fill(Color.accentColor))
                                Text("Lista")
                            }
                        }
                    }
                }

                Section {
                    TodoNotesEditor(text: $notes)
                } header: {
                    Text("Note")
                } footer: {
                    Text("Usa «Punto elenco» per righe con bullet; le note sono visibili anche nella lista.")
                        .font(.caption)
                }
                
                Section("Scadenza") {
                    Toggle(isOn: $hasDate) { Label("Imposta scadenza", systemImage: "calendar") }
                        .onChange(of: hasDate) { _, isOn in
                            if isOn {
                                if dueDate == nil { dueDate = Date() }
                            } else {
                                dueDate = nil
                                // tolgo anche il promemoria (non ha senso senza scadenza)
                                wantsReminder = false
                            }
                        }
                    
                    if hasDate {
                        DatePicker(
                            "",
                            selection: Binding(
                                get: { dueDate ?? Date() },
                                set: { dueDate = $0 }
                            ),
                            displayedComponents: hasTime ? [.date, .hourAndMinute] : [.date]
                        )
                        .datePickerStyle(.compact)
                        .environment(\.locale, appLocale())

                        Toggle(isOn: $hasTime) { Label("Ora", systemImage: "clock") }
                    }
                    
                    Toggle(isOn: Binding(
                        get: { wantsReminder },
                        set: { newValue in
                            // se non c’è scadenza, non si può attivare
                            guard hasDate, let due = dueDate else {
                                wantsReminder = false
                                return
                            }
                            
                            if newValue == true {
                                // NON attivare subito: mostra alert con data/ora scelta
                                reminderPreviewDate = due
                                showReminderAlert = true
                                wantsReminder = false   // resta off finché non conferma
                            } else {
                                // Spegnimento immediato (qui NON serve alert)
                                wantsReminder = false
                            }
                        }
                    )) {
                        Label("Promemoria", systemImage: "bell")
                    }
                    .disabled(!hasDate || dueDate == nil || askDraft != nil)
                }
                .alert("Creare un promemoria?", isPresented: $showReminderAlert) {
                    Button("Sì") {
                        wantsReminder = true
                    }
                    Button("No", role: .cancel) {
                        wantsReminder = false
                    }
                } message: {
                    Text(
                        "Vuoi ricevere una notifica locale il \(reminderPreviewDate.formatted(.dateTime.day().month().year().hour().minute().locale(appLocale())))?"
                    )
                }
                
                Section {
                    Toggle(isOn: $isUrgent) { Label("Urgente", systemImage: "alarm.waves.left.and.right") }
                } footer: {
                    Text(kbUrgentFooterText).font(.caption)
                }
                
                if !isPrivateScope {
                    if askDraft != nil {
                        Section {
                            Button {
                                showAskSheet = true
                            } label: {
                                HStack {
                                    Image(systemName: "hand.raised.fill")
                                        .foregroundStyle(KBTheme.bubbleTint)
                                    Text(askSummary)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Button("Non chiedere, assegna", role: .destructive) {
                                askDraft = nil
                            }
                        } header: {
                            Text("Chiedi a")
                        } footer: {
                            Text("Il to-do nasce quando qualcuno risponde «Ci penso io»: lo vedrete tutti.")
                        }
                    } else {
                        Section {
                            Button {
                                showAssigneePicker = true
                            } label: {
                                HStack {
                                    Label {
                                        Text(assigneeLabel)
                                    } icon: {
                                        Image(systemName: "person")
                                    }
                                        .foregroundStyle(assignedTo == nil ? .secondary : .primary)
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if canAsk {
                                Button {
                                    showAskSheet = true
                                } label: {
                                    Label("Chiedi a qualcuno…", systemImage: "hand.raised")
                                }
                            }
                        } header: {
                            Text("Assegnato a")
                        } footer: {
                            if canAsk {
                                Text("Non sai chi può farlo? Chiedi: il primo che risponde «Ci penso io» se lo prende. Anche chi non ha l'app.")
                            }
                        }
                    }
                }
            }
            .navigationTitle(todoIdToEdit == nil ? "Nuovo in \(listName)" : "Modifica in \(listName)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await save() }
                    } label: {
                        // Chiedendo parte una richiesta, non un to-do: si vede.
                        if isSending {
                            ProgressView()
                        } else {
                            Image(systemName: askDraft == nil ? "checkmark" : "paperplane.fill")
                        }
                    }
                    .disabled(!canSave)
                }
                
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                }
            }
            .onAppear {
                KBLog.app.kbInfo("TodoEditView familyMembers: \(familyMembers.map { m in "\(m.userId) → \(m.displayName == nil ? "senza nome" : "con nome")" }.joined(separator: ", "))")
                if todoIdToEdit == nil {
                    // Default = visibilità scelta per la lista (modificabile qui).
                    let lid = listId
                    let list = try? modelContext.fetch(FetchDescriptor<KBTodoList>(
                        predicate: #Predicate { $0.id == lid }
                    )).first
                    selectedVisibilityScope = list?.resolvedDefaultScope ?? KBVisibilityScope.family
                    selectedVisibilityMemberIds = Set(list?.resolvedDefaultMemberIds ?? [])
                }
                hydrateIfEditing()
                if todoIdToEdit == nil && !prefillTitle.isEmpty {
                    title = prefillTitle
                }
            }
            // Handoff: un to-do esistente passa col suo id; uno nuovo come
            // bozza, che dall'altra parte si apre nella riga veloce.
            .handoffDraft(handoffDraft)
            .onChange(of: hasDate) { _, isOn in
                if isOn {
                    if dueDate == nil { dueDate = Date() }
                } else {
                    dueDate = nil
                    wantsReminder = false
                }
            }
            .onChange(of: selectedVisibilityScope) { _, _ in
                if isPrivateScope, let uid = currentUID { assignedTo = uid }
                if !canAsk { askDraft = nil }
            }
        }
        .sheet(isPresented: $showAssigneePicker) {
            AssigneePickerView(
                familyId: familyId,
                selected: $assignedTo,
                meUID: currentUID,
                meDisplayName: meMember?.displayName,
                members: otherMembers
            )
        }
        .sheet(isPresented: $showAskSheet) {
            FamilyRequestAskSheet(
                draft: $askDraft,
                members: otherMembers,
                familyId: familyId,
                // Solo con un orario: un to-do «tutto il giorno» non ha un'ora
                // da confrontare con gli impegni degli altri.
                around: hasDate && hasTime ? dueDate : nil
            )
        }
        .sheet(item: $sentRequest, onDismiss: { showSentNotice = true }) { created in
            FamilyRequestSentSheet(created: created)
        }
        // La richiesta non è ancora un to-do (lo diventa al primo «Ci penso io»):
        // senza questo avviso la lista sembrerebbe non aver registrato niente.
        .alert("Richiesta inviata", isPresented: $showSentNotice) {
            Button("OK") { dismiss() }
        } message: {
            Text("Diventa un to-do quando qualcuno risponde «Ci penso io». In Home ne vedi lo stato.")
        }
        .sheet(isPresented: $isVisibilitySheetPresented) {
            VisibilityPickerSheet(
                selectedScope: $selectedVisibilityScope,
                selectedMemberIds: $selectedVisibilityMemberIds,
                members: visibilitySelectableMembers,
                currentUid: currentUID,
                scopeSectionTitle: "Chi può vedere questo to-do"
            ) { scope, ids in
                selectedVisibilityScope = scope
                selectedVisibilityMemberIds = ids
            }
        }
        .alert("Visibilità bloccata", isPresented: $showVisibilityLockedAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Solo chi ha creato il to-do può modificare la visibilità.")
        }
    }
    
    private var meMember: KBFamilyMember? {
        guard let uid = currentUID else { return nil }
        return familyMembers.first(where: { $0.userId == uid })
    }
    
    private var otherMembers: [KBFamilyMember] {
        let uid = currentUID
        return familyMembers
            .filter { $0.userId != uid }
            .sorted { ($0.displayName ?? "") < ($1.displayName ?? "") }
    }

    private var visibilitySelectableMembers: [KBFamilyMember] {
        familyMembers.filter { $0.userId != currentUID }
    }
    
    // MARK: - Hydrate
    
    @MainActor
    private func hydrateIfEditing() {
        // 1⃣ Prova dalla @Query (già in memoria — caso normale)
        if let t = editingTodo {
            populate(from: t)
            return
        }
        // 2⃣ Fallback: fetch sincrono diretto dal modelContext.
        //    Necessario quando la sheet viene presentata prima che la @Query
        //    abbia completato il suo primo fetch (race condition SwiftUI).
        //    Senza questo, la form risulta vuota alla prima apertura.
        guard let tid = todoIdToEdit else { return }
        let desc = FetchDescriptor<KBTodoItem>(
            predicate: #Predicate { $0.id == tid }
        )
        guard let t = try? modelContext.fetch(desc).first else {
            KBLog.todo.kbError("TodoEditView hydrateIfEditing: todo not found in modelContext tid=\(tid)")
            return
        }
        KBLog.todo.kbDebug("TodoEditView hydrateIfEditing: hydrated via sync fetch tid=\(tid)")
        populate(from: t)
    }
    
    /// Popola il form state da un `KBTodoItem` già risolto.
    @MainActor
    private func populate(from t: KBTodoItem) {
        selectedListId = t.listId ?? listId
        title         = t.title
        notes         = t.notes ?? ""
        dueDate       = t.dueAt
        hasDate       = t.dueAt != nil
        hasTime       = t.hasDueTime
        isUrgent      = (t.priorityRaw ?? 0) == 1
        assignedTo    = t.assignedTo
        wantsReminder = (t.dueAt != nil) && t.reminderEnabled
        selectedVisibilityScope = KBVisibilityScope.normalized(t.visibilityScope)
        selectedVisibilityMemberIds = Set(t.visibilityMemberIds ?? [])
    }
    
    // MARK: - Save
    
    @MainActor
    private func save() async {
        errorMessage = nil
        
        let uid = KBUid.current ?? "local"
        let now = Date()
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // helper: cancella reminder se presente
        func cancelReminderIfNeeded(_ todo: KBTodoItem) {
            // Si annulla anche senza `reminderId`: i to-do precedenti al campo
            // lo hanno `nil` pur avendo un avviso in coda, e da oggi c'è pure
            // la sveglia, che vive in AlarmKit e non in quell'identificatore.
            TodoReminderService.cancel(todoId: todo.id)
            todo.reminderEnabled = false
            todo.reminderId = nil
        }
        
        // helper: schedule (sempre 1 per todo)
        func scheduleReminder(_ todo: KBTodoItem, due: Date) async {
            do {
                let rid = try await TodoReminderService.schedule(
                    todoId:   todo.id,
                    listId:   todo.listId ?? listId,  // listId dal form se non ancora salvato
                    familyId: familyId,
                    childId:  childId,
                    title:    todo.title,
                    dueAt:    due,
                    isUrgent: todo.isUrgent
                )
                todo.reminderEnabled = true
                todo.reminderId = rid
            } catch {
                errorMessage = "Promemoria non creato: \(error.localizedDescription)"
            }
        }
        
        // Senza orario il promemoria suona alle 9:00: un avviso a mezzanotte
        // non lo legge nessuno. Stessa regola della scheda del calendario.
        let resolvedDue: Date? = {
            guard hasDate, let d = dueDate else { return nil }
            return hasTime ? d : kbStartOfDayReminderTime(d)
        }()

        // «Chiedi a…»: niente to-do locale. Lo crea il server alla prima
        // risposta «Ci penso io», nella lista di questo editor.
        if let draft = askDraft, editingTodo == nil {
            await sendRequest(draft: draft, title: trimmedTitle, notes: trimmedNotes, dueAt: resolvedDue)
            return
        }

        if let existing = editingTodo {
            // ✅ Update local fields
            existing.title = trimmedTitle
            if !selectedListId.isEmpty, selectedListId != existing.listId { existing.listId = selectedListId }
            existing.notes = trimmedNotes.isEmpty ? nil : trimmedNotes
            existing.dueAt = resolvedDue
            existing.dueHasTime = hasTime
            if existing.createdBy == nil { existing.createdBy = uid }
            existing.priorityRaw = isUrgent ? 1 : 0
            
            existing.updatedBy = uid
            existing.updatedAt = now
            existing.syncState = .pendingUpsert
            existing.lastSyncError = nil
            if canEditVisibility {
                existing.visibilityScope = selectedVisibilityScope
                existing.visibilityMemberIds = selectedVisibilityScope == KBVisibilityScope.members
                    ? Array(selectedVisibilityMemberIds).sorted()
                    : []
            }
            existing.assignedTo = KBVisibilityScope.normalized(existing.visibilityScope) == KBVisibilityScope.onlyCreator
                ? uid
                : assignedTo
            
            // ✅ Reminder logic
            if let due = existing.dueAt {
                if wantsReminder {
                    // reschedule always: safe if due changed, and id is stable
                    cancelReminderIfNeeded(existing)
                    await scheduleReminder(existing, due: due)
                } else {
                    // user doesn't want reminder
                    cancelReminderIfNeeded(existing)
                }
            } else {
                // no due date -> no reminder
                cancelReminderIfNeeded(existing)
            }
            
            do {
                try modelContext.save()
            } catch {
                errorMessage = "SwiftData save failed: \(error.localizedDescription)"
                return
            }
            
            // ✅ ONE enqueue + flush after final local state is stable
            SyncCenter.shared.enqueueTodoUpsert(todoId: existing.id, familyId: familyId, modelContext: modelContext)
            await SyncCenter.shared.flush(modelContext: modelContext, remote: remote)
            
            dismiss()
            return
        }
        
        // ✅ Create new
        let id = UUID().uuidString
        let local = KBTodoItem(
            id: id,
            familyId: familyId,
            childId: childId,
            title: trimmedTitle,
            listId: listId,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
            dueAt: resolvedDue,
            dueHasTime: hasTime,
            isDone: false,
            doneAt: nil,
            doneBy: nil,
            updatedBy: uid,
            createdAt: now,
            updatedAt: now,
            isDeleted: false
        )
        
        local.assignedTo = isPrivateScope ? uid : assignedTo
        local.createdBy = uid
        local.priorityRaw = isUrgent ? 1 : 0
        local.visibilityScope = selectedVisibilityScope
        local.visibilityMemberIds = selectedVisibilityScope == KBVisibilityScope.members
        ? Array(selectedVisibilityMemberIds).sorted()
        : []
        local.syncState = .pendingUpsert
        local.lastSyncError = nil
        
        // ✅ insert first
        modelContext.insert(local)
        
        // ✅ reminder after insert (and if due exists).
        // `priorityRaw` è già assegnato qui sopra: `scheduleReminder` legge
        // `todo.isUrgent` per decidere fra sveglia e notifica, e invertendo
        // l'ordine la prima sveglia non partirebbe mai.
        if wantsReminder, let due = local.dueAt {
            await scheduleReminder(local, due: due)
        }
        
        do {
            try modelContext.save()
        } catch {
            errorMessage = "SwiftData save failed: \(error.localizedDescription)"
            return
        }
        
        SyncCenter.shared.enqueueTodoUpsert(todoId: id, familyId: familyId, modelContext: modelContext)
        await SyncCenter.shared.flush(modelContext: modelContext, remote: remote)
        
        dismiss()
    }
}


// MARK: - Richiesta («Chiedi a…»)

extension TodoEditView {

    @MainActor
    fileprivate func sendRequest(draft: FamilyRequestService.Draft, title: String, notes: String, dueAt: Date?) async {
        isSending = true
        defer { isSending = false }
        do {
            let created = try await FamilyRequestService.create(
                familyId: familyId,
                childId: childId,
                listId: listId,
                title: title,
                notes: notes.isEmpty ? nil : notes,
                isUrgent: isUrgent,
                dueAt: dueAt,
                dueHasTime: hasTime,
                draft: draft,
                familyName: familyNameForInvite(),
                inviterName: inviterNameForInvite()
            )
            if created.shareLink != nil {
                // Il foglio del link; alla sua chiusura si chiude anche l'editor.
                sentRequest = created
            } else {
                showSentNotice = true
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Nome della famiglia sull'invito, come in `InviteCodeViewModel`.
    fileprivate func familyNameForInvite() -> String {
        let fid = familyId
        let desc = FetchDescriptor<KBFamily>(predicate: #Predicate { $0.id == fid })
        return (try? modelContext.fetch(desc).first?.name) ?? ""
    }

    /// Nome di chi invita: il profilo locale, poi Firebase Auth.
    fileprivate func inviterNameForInvite() -> String {
        if let uid = currentUID {
            let desc = FetchDescriptor<KBUserProfile>(predicate: #Predicate { $0.uid == uid })
            if let profile = try? modelContext.fetch(desc).first {
                let name = (profile.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty, name != "Utente" { return name }
            }
        }
        return (Auth.auth().currentUser?.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Assignee Picker

struct AssigneePickerView: View {
    
    let familyId: String
    @Binding var selected: String?
    
    let meUID: String?
    let meDisplayName: String?
    let members: [KBFamilyMember]
    
    @Environment(\.dismiss) private var dismiss
    
    var body: some View {
        NavigationStack {
            List {
                Button {
                    selected = nil
                    dismiss()
                } label: {
                    HStack {
                        Text("Nessuno")
                        Spacer()
                        if selected == nil { Image(systemName: "checkmark") }
                    }
                }
                
                if let meUID {
                    Button {
                        selected = meUID
                        dismiss()
                    } label: {
                        HStack {
                            Text("Me")
                            Text(meDisplayName.map { "(\($0))" } ?? "")
                                .foregroundStyle(.secondary)
                            Spacer()
                            if selected == meUID { Image(systemName: "checkmark") }
                        }
                    }
                }
                
                ForEach(members) { member in
                    Button {
                        selected = member.userId
                        dismiss()
                    } label: {
                        HStack {
                            Text(member.displayName ?? "Membro")
                            Spacer()
                            if selected == member.userId {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            .navigationTitle("Assegna a")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Chiudi") { dismiss() }
                }
            }
        }
    }
}
