//
//  SyncCenter.swift
//  KidBox
//
//  Created by vscocca on 06/02/26.
//

import Foundation
import SwiftData
import OSLog
import Combine
import FirebaseFirestore
import FirebaseAuth

/// Central sync orchestrator.
///
/// Responsibilities:
/// - Manage realtime listeners (inbound) for entities (todos, members, documents, etc.)
/// - Maintain an outbox (`KBSyncOp`) for offline-first outbound operations
/// - Periodically flush pending operations (auto flush)
/// - Apply inbound changes to local SwiftData storage
///
/// Notes:
/// - `@MainActor` because it touches SwiftData `ModelContext` and is used from UI flows.
/// - Avoid logging PII (email, photoURL, tokens).
@MainActor
final class SyncCenter: ObservableObject {
    
    static let shared = SyncCenter()
    private init() {}

    // MARK: - Binding dei listener realtime

    /// Ambito (di norma il `familyId`) a cui è agganciato ciascun listener.
    private var listenerScopes: [String: String] = [:]

    /// `true` se il listener `key` è già agganciato a `scope`: in quel caso
    /// ricrearlo è puro spreco e va saltato.
    ///
    /// Serve perché le view di feature chiamano `start…Realtime` a ogni
    /// `onAppear` mentre `RootHostView` l'ha già chiamato all'avvio. Senza
    /// questo controllo ogni ingresso in una sezione faceva `stop` + `start`, e
    /// un `addSnapshotListener` appena creato rilegge dal server l'INTERA
    /// collection: era il moltiplicatore principale delle letture Firestore.
    ///
    /// Richiede **entrambe** le condizioni, e non è pignoleria:
    /// - `attached`: un listener spento da altri (`stopFamilyBundleRealtime`
    ///   ne ferma cinque in blocco) deve poter essere ricreato anche se lo
    ///   scope registrato coincide ancora;
    /// - stesso `scope`: uno switch di famiglia — o di figlio, per i listener
    ///   che ne dipendono — non deve mai essere saltato.
    func isListenerBound(_ key: String, to scope: String, attached: Bool) -> Bool {
        guard attached, listenerScopes[key] == scope else { return false }
        KBLog.sync.kbDebug("listener '\(key)' già attivo su scope=\(scope) — salto il re-attach")
        return true
    }

    /// Registra l'ambito di un listener appena (ri)creato.
    func bindListener(_ key: String, to scope: String) {
        listenerScopes[key] = scope
    }

    // MARK: - Consumatori dei listener

    /// View vive che stanno usando ciascun listener, per chiave.
    ///
    /// ⚠️ Serve perché **SwiftUI, spingendo una view, chiama `onAppear` del
    /// figlio PRIMA di `onDisappear` del padre.** Misurato su simulatore:
    /// `TodoListView.onAppear` → `TodoHomeView.onDisappear`. Con uno stop
    /// incondizionato nel padre, il listener appena attaccato dal figlio veniva
    /// staccato subito dopo: la schermata di dettaglio restava aperta **senza
    /// realtime**, e le modifiche fatte dagli altri device non arrivavano mai.
    ///
    /// Con il conteggio, spegne la luce l'ultimo che esce.
    private var listenerConsumers: [String: Set<String>] = [:]

    /// Registra un consumatore. Va chiamata PRIMA dello `start…Realtime`.
    func retainListener(_ key: String, consumer: String) {
        listenerConsumers[key, default: []].insert(consumer)
        KBLog.sync.kbDebug("listener '\(key)' retain consumer=\(consumer) attivi=\(listenerConsumers[key]?.count ?? 0)")
    }

    /// Sgancia un consumatore.
    /// - Returns: `true` se non ne resta nessuno, cioè se il listener va fermato.
    func releaseListener(_ key: String, consumer: String) -> Bool {
        listenerConsumers[key]?.remove(consumer)
        let left = listenerConsumers[key]?.count ?? 0
        if left > 0 {
            KBLog.sync.kbDebug("listener '\(key)' release consumer=\(consumer) — restano \(left), MANTENUTO")
            return false
        }
        listenerConsumers[key] = nil
        return true
    }

    /// Dimentica i consumatori di un listener.
    ///
    /// La chiamano gli stop "duri" (logout, cambio famiglia, pull-to-refresh):
    /// senza, resterebbero registrati consumatori fantasma e il prossimo
    /// `release` non spegnerebbe più nulla.
    func clearListenerConsumers(_ key: String) {
        listenerConsumers[key] = nil
    }

    /// Dimentica tutti i binding, così il prossimo `start…Realtime` ricrea per
    /// davvero i listener anche a parità di famiglia.
    ///
    /// Va chiamata SOLO dai percorsi che vogliono un rebind forzato: il bump di
    /// `rootDataRefreshToken` (deep link da push e post-join) e il recupero dopo
    /// `PERMISSION_DENIED`. Quei percorsi azzerano `startedFamilyId` proprio per
    /// far ripartire i listener da zero; senza questa invalidazione il guard qui
    /// sopra li salterebbe e il deep link resterebbe agganciato ai dati vecchi.
    func invalidateListenerBindings() {
        KBLog.sync.kbInfo("invalidateListenerBindings — rebind forzato dei listener realtime")
        listenerScopes.removeAll()
    }

    /// Dimentica il binding dei soli listener indicati, così il prossimo
    /// `start…Realtime` li ricrea davvero anche a parità di famiglia.
    ///
    /// È la versione "di sezione" di `invalidateListenerBindings()`: la usa il
    /// pull-to-refresh, che deve forzare la rilettura solo dei dati della
    /// schermata da cui parte il gesto.
    func unbindListeners(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        for key in keys { listenerScopes.removeValue(forKey: key) }
    }
    
    // MARK: - Realtime (Inbound)
    
    private var todoListener: ListenerRegistration?
    private var todoListListener: ListenerRegistration?
    private var membersListener: ListenerRegistration?
    var groceryListener: ListenerRegistration?
    var shoppingTripListener: ListenerRegistration?
    var notesListener: ListenerRegistration?
    var treatmentListener: ListenerRegistration?
    var doseLogListener:   ListenerRegistration?
    let treatmentRemote = TreatmentRemoteStore()
    var visitListener: ListenerRegistration?
    let visitRemote = VisitRemoteStore()
    
    private let membersRemote = FamilyMemberRemoteStore()
    
    var documentsListener: ListenerRegistration?
    let documentRemote = DocumentRemoteStore()
    private let documentCategoryRemote = DocumentCategoryRemoteStore()
    var pediatricProfileListener: ListenerRegistration?
    let pediatricProfileRemote = PediatricProfileRemoteStore()
    var vaccineListener: ListenerRegistration?
    let vaccineRemote = VaccineRemoteStore()
    var bpEntryListener: ListenerRegistration?
    var bpPlanListener: ListenerRegistration?
    let bpRemote = BloodPressureRemoteStore()
    var medicalExamListener: ListenerRegistration?
    let medicalExamRemote = MedicalExamRemoteStore()
    var calendarListener: ListenerRegistration?
    let calendarRemote = CalendarRemoteStore()
    var expenseListener: ListenerRegistration?
    let expenseRemote = ExpenseRemoteStore()
    var walletListener: ListenerRegistration?
    let walletRemote = WalletRemoteStore()
    var loyaltyCardListener: ListenerRegistration?
    let loyaltyCardRemote = LoyaltyCardRemoteStore()
    /// Foto fronte/retro cifrate delle carte fedeltà su Storage: serve al
    /// cleanup best-effort quando la carta viene eliminata.
    let loyaltyCardPhotoStore = LoyaltyCardPhotoStore()
    var paymentCardListener: ListenerRegistration?
    let paymentCardRemote = PaymentCardRemoteStore()
    // Lavoro: la propria scheda, quelle condivise con me, e un ascolto dei
    // documenti per ogni proprietario visibile (vedi `SyncCenter+Work`).
    var workOwnProfileListener: ListenerRegistration?
    var workSharedProfilesListener: ListenerRegistration?
    var workRecordListeners: [String: ListenerRegistration] = [:]
    let workRemote = WorkRemoteStore()
    /// Foto cifrate delle carte di pagamento: cleanup alla cancellazione.
    let paymentCardPhotoStore = PaymentCardPhotoStore()
    let passwordRemote = PasswordRemoteStore()
    var passwordEntriesListener: ListenerRegistration?
    var passwordGroupsListener: ListenerRegistration?
    let walletPDFStore = WalletPDFStore()

    var petListener: ListenerRegistration?
    var petEventListener: ListenerRegistration?
    var homeItemListener: ListenerRegistration?
    var housePaymentListener: ListenerRegistration?
    var vehicleListener: ListenerRegistration?
    var vehicleEventListener: ListenerRegistration?
    var tripsListener: ListenerRegistration?

    let petRemote = PetRemoteStore()
    let petEventRemote = PetEventRemoteStore()
    let homeItemRemote = HomeItemRemoteStore()
    let housePaymentRemote = HousePaymentRemoteStore()
    let vehicleRemote = VehicleRemoteStore()
    let vehicleEventRemote = VehicleEventRemoteStore()
    let tripRemote = TripRemoteStore()

    // AI chat (per-user, private). Vedi SyncCenter+AIChat.swift
    var aiChatListener: ListenerRegistration?
    let aiChatRemote = AIChatRemoteStore()

    /// When true, outbound flush/apply should avoid re-creating data while wiping.
    private(set) var isWipingLocalData = false
    
    private var accessLostHandled = Set<String>()
    
    private(set) var isFamilyBeingCreated = false

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Family creation grace window
    //
    // Il solo flag booleano non basta: i listener partono su families.first
    // (SwiftData) appena la famiglia è salvata in locale, quindi PRIMA che il
    // documento esista su Firestore. Il PERMISSION_DENIED che ne deriva viene
    // consegnato in modo asincrono e può arrivare DOPO che la scrittura remota
    // è finita (e quindi dopo endFamilyCreation), mostrando il falso banner
    // "sei stato rimosso dalla famiglia" subito dopo la creazione.
    // Per questo la soppressione resta attiva per una finestra di grazia dopo
    // la creazione, e i listener caduti vengono riavviati.
    // ─────────────────────────────────────────────────────────────────────────
    private var creationGraceUntil: [String: Date] = [:]
    private static let creationGraceInterval: TimeInterval = 30

    // ─────────────────────────────────────────────────────────────────────────
    // MARK: - Join guard
    //
    // Sopprime handleFamilyAccessLost durante il join di una famiglia.
    // I listener della vecchia famiglia possono emettere PERMISSION_DENIED
    // nell'intervallo tra coordinator.setActiveFamily() e lo stop/start dei
    // listener, causando una revoca spuria dell'utente.
    // Il pattern è identico a isFamilyBeingCreated usato in FamilyCreationService.
    // ─────────────────────────────────────────────────────────────────────────
    private(set) var isJoiningFamily = false
    
    func beginFamilyCreation(familyId: String? = nil) {
        isFamilyBeingCreated = true
        if let familyId {
            accessLostHandled.remove(familyId)
            creationGraceUntil[familyId] = Date().addingTimeInterval(Self.creationGraceInterval)
        }
    }

    /// Chiude la creazione ma lascia attiva la finestra di grazia: i
    /// PERMISSION_DENIED in ritardo dei listener partiti troppo presto non
    /// devono essere letti come espulsione dell'utente.
    func endFamilyCreation(familyId: String? = nil) {
        isFamilyBeingCreated = false
        if let familyId {
            creationGraceUntil[familyId] = Date().addingTimeInterval(Self.creationGraceInterval)
        }
    }

    /// True se `familyId` è appena stata creata e siamo ancora nella finestra
    /// in cui le regole Firestore possono non vedere ancora il membro.
    private func isWithinCreationGrace(_ familyId: String) -> Bool {
        guard let until = creationGraceUntil[familyId] else { return false }
        guard Date() < until else {
            creationGraceUntil.removeValue(forKey: familyId)
            return false
        }
        return true
    }

    /// Unico punto di verità per capire se una revoca va soppressa perché
    /// spuria (creazione o join in corso / appena conclusi).
    @MainActor
    private func shouldSuppressRevocation(for familyId: String, source: String) -> Bool {
        if isFamilyBeingCreated {
            KBLog.sync.kbDebug("Revocation suppressed: family creation in progress source=\(source) familyId=\(familyId)")
            return true
        }
        if isJoiningFamily {
            KBLog.sync.kbDebug("Revocation suppressed: family join in progress source=\(source) familyId=\(familyId)")
            return true
        }
        if isWithinCreationGrace(familyId) {
            KBLog.sync.kbInfo("Revocation suppressed: within creation grace window source=\(source) familyId=\(familyId)")
            return true
        }
        return false
    }
    
    /// Segnala l'inizio di un join. Resetta anche accessLostHandled così un
    /// eventuale revoke legittimo post-join viene correttamente gestito.
    func beginFamilyJoin() {
        isJoiningFamily = true
        accessLostHandled.removeAll()
        // Stesso motivo per cui si azzera accessLostHandled: dopo un join le
        // sospensioni decise prima non valgono più.
        KBFamilyAccessGuard.shared.clear()
        KBLog.sync.kbDebug("beginFamilyJoin: join guard ON, accessLostHandled reset")
    }
    
    func endFamilyJoin() {
        isJoiningFamily = false
        KBLog.sync.kbDebug("endFamilyJoin: join guard OFF")
    }
    
    static func isPermissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == FirestoreErrorDomain &&
        ns.code == FirestoreErrorCode.permissionDenied.rawValue
    }

    /// Esito della verifica che precede l'espulsione.
    enum RevocationVerdict {
        /// Il documento membro non c'è più (o è soft-deleted): espulsione reale.
        case confirmed
        /// Il documento membro è ancora al suo posto: NON è un'espulsione.
        case notRevoked
        /// Non si è potuto stabilire nulla: nel dubbio non si tocca niente.
        case undetermined
    }

    /// Verifica sul server se l'utente è ancora membro, prima di trattare un
    /// `PERMISSION_DENIED` come espulsione.
    ///
    /// Serve perché i due casi arrivano al client **identici**, ma le
    /// conseguenze sono opposte: l'espulsione porta a cancellare tutti i dati
    /// locali della famiglia, mentre un rifiuto infrastrutturale (attestazione
    /// App Check, credenziali, regole Firestore sbagliate) è transitorio e non
    /// deve toccare nulla.
    ///
    /// L'unica prova che vale è **positiva**: leggere `members/{uid}`. Quel
    /// documento ha una regola sua (`allow get` sul proprio uid) che non passa
    /// dal wildcard delle sottocollezioni, quindi resta leggibile anche quando
    /// il resto della famiglia non lo è — ed è esattamente ciò che è successo
    /// l'8/09/2026, quando un errore nelle rules ha negato ogni query di
    /// collezione e i client hanno letto quel rifiuto come un'espulsione.
    ///
    /// Assenza di prove non è prova: solo `.confirmed` autorizza il wipe.
    static func verifyRevocation(familyId: String) async -> RevocationVerdict {
        guard let uid = Auth.auth().currentUser?.uid else { return .undetermined }

        // Una sola domanda, fatta al server: il mio documento membro c'è ancora?
        //
        // ⚠️ Qui prima c'era un controllo preliminare sul token App Check, che
        // tornava `.undetermined` se il token non si otteneva. Era sbagliato e ha
        // fatto danni su Android, dove il debug token non è in allow list: App
        // Check rispondeva «403 App attestation failed» e un'espulsione VERA non
        // veniva mai riconosciuta — l'utente restava nella famiglia da cui era
        // stato tolto. Quel controllo non aggiungeva niente: se App Check
        // bloccasse davvero tutto, sarebbe la lettura qui sotto a fallire e a
        // ricadere in `.undetermined` da sé. Con l'enforcement spento, invece, un
        // token mancante non nega nulla e la lettura risponde benissimo.
        //
        // `source: .server` è obbligatorio: dalla cache locale il documento
        // risulterebbe presente anche dopo un'espulsione vera.
        do {
            let snap = try await Firestore.firestore()
                .collection("families").document(familyId)
                .collection("members").document(uid)
                .getDocument(source: .server)

            guard snap.exists else {
                KBLog.sync.kbInfo("Espulsione confermata: members/\(uid) non esiste più familyId=\(familyId)")
                return .confirmed
            }
            if snap.data()?["isDeleted"] as? Bool == true {
                KBLog.sync.kbInfo("Espulsione confermata: members/\(uid) è soft-deleted familyId=\(familyId)")
                return .confirmed
            }
            return .notRevoked
        } catch {
            KBLog.sync.kbError("members/\(uid) non leggibile → verifica impossibile: \(error.localizedDescription)")
            return .undetermined
        }
    }
    
    @MainActor
    func handleFamilyAccessLost(familyId: String, source: String, error: Error) {
        // Creazione/join in corso o appena conclusi: il PERMISSION_DENIED è
        // fisiologico (le regole non vedono ancora il membro). Il listener che
        // ha fallito però è morto, quindi va riavviato: senza il restart la
        // famiglia appena creata resterebbe senza sync fino al riavvio dell'app.
        if shouldSuppressRevocation(for: familyId, source: "accessLost:\(source)") {
            Self._familyRealtimeNeedsRestart.send(familyId)
            return
        }
        // Dopo il logout ogni listener rimasto riceve PERMISSION_DENIED per
        // definizione: non è un'espulsione, quindi si fermano i listener senza
        // emettere currentUserRevoked (che mostrerebbe il falso alert
        // "sei uscito dalla famiglia" sopra la schermata di login).
        guard Auth.auth().currentUser != nil else {
            KBLog.sync.kbInfo("handleFamilyAccessLost after sign-out: stopping listeners only source=\(source) familyId=\(familyId)")
            stopAllFamilyScopedRealtime()
            return
        }
        guard !accessLostHandled.contains(familyId) else { return }
        accessLostHandled.insert(familyId)

        KBLog.sync.kbError("Family access lost (PERMISSION_DENIED). familyId=\(familyId) source=\(source) err=\(error.localizedDescription)")

        stopAllFamilyScopedRealtime()

        // Prima di emettere la revoca — che cancella l'iscrizione dell'utente
        // alla famiglia su Firestore — verifica che il rifiuto sia davvero
        // un'espulsione e non un problema di attestazione/credenziali.
        //
        // In entrambi i casi non-confermati i listener restano fermi e
        // ripartono al prossimo foreground: riattaccarli subito, con la causa
        // del rifiuto ancora in piedi, li farebbe fallire di nuovo e rientrare
        // qui in ciclo.
        Task { @MainActor in
            switch await Self.verifyRevocation(familyId: familyId) {
            case .confirmed:
                Self._currentUserRevoked.send(familyId)
            case .notRevoked:
                KBLog.sync.kbError(
                    "NON è un'espulsione: il documento membro è ancora al suo posto. " +
                    "Listener fermi, nessun wipe. familyId=\(familyId) source=\(source)"
                )
                // Sblocca il flag: una revoca autentica successiva dev'essere
                // ancora gestibile.
                self.accessLostHandled.remove(familyId)
            case .undetermined:
                KBLog.sync.kbError(
                    "Espulsione non verificabile (App Check, credenziali o rete). " +
                    "Listener fermi, nessun wipe. familyId=\(familyId) source=\(source)"
                )
                self.accessLostHandled.remove(familyId)
            }
        }
    }

    /// Stops every family-scoped realtime listener. Single source of truth:
    /// any listener left out of this list keeps receiving PERMISSION_DENIED
    /// after a leave/logout/revoke and re-triggers the access-lost flow.
    @MainActor
    func stopAllFamilyScopedRealtime() {
        stopMembersRealtime()
        stopTodoRealtime()
        stopTodoListRealtime()
        stopChildrenRealtime()
        stopFamilyBundleRealtime()   // ferma anche pets/petEvents/homeItems/vehicles/vehicleEvents
        stopDocumentsRealtime()
        stopNotesRealtime()
        stopTreatmentsRealtime()
        stopVisitsRealtime()
        stopPediatricProfileRealtime()
        stopVaccinesRealtime()
        stopBloodPressureRealtime()
        stopMedicalExamsRealtime()
        stopCalendarRealtime()
        stopPhotosRealtime()
        stopExpensesRealtime()
        stopWalletRealtime()
        stopLoyaltyCardsRealtime()
        stopPaymentCardsRealtime()
        stopWorkRealtime()
        stopPasswordsRealtime()
        stopHousePaymentsRealtime()
        stopTripsRealtime()
        BadgeManager.shared.stopListening()
    }
    
    // MARK: - Todo Realtime
    
    /// Starts (or restarts) realtime listener for todos.
    /// Registra un consumatore e aggancia il listener se serve.
    /// - Parameter consumer: id stabile e unico della view che lo usa.
    func startTodoRealtime(
        familyId: String,
        childId: String,
        modelContext: ModelContext,
        remote: TodoRemoteStore,
        consumer: String
    ) {
        retainListener("todo", consumer: consumer)
        startTodoRealtime(familyId: familyId, childId: childId, modelContext: modelContext, remote: remote)
    }

    /// Sgancia un consumatore. Il listener si ferma solo quando non ne resta
    /// nessuno: fermarlo prima è esattamente il bug descritto in `listenerConsumers`.
    func stopTodoRealtime(consumer: String) {
        guard releaseListener("todo", consumer: consumer) else { return }
        stopTodoRealtime()
    }

    func startTodoRealtime(
        familyId: String,
        childId: String,
        modelContext: ModelContext,
        remote: TodoRemoteStore
    ) {
        // Già agganciato a questo scope: ricreare il listener rileggerebbe
        // l'intera collection dal server senza alcun dato nuovo.
        if isListenerBound("todo", to: "\(familyId)|\(childId)", attached: todoListener != nil) { return }
        bindListener("todo", to: "\(familyId)|\(childId)")
        KBLog.sync.kbInfo("startTodoRealtime familyId=\(familyId) childId=\(childId)")
        stopTodoRealtime()
        
        todoListener = remote.listenTodos(
            familyId: familyId,
            childId: childId,
            onChange: { [weak self] changes in
                guard let self else { return }
                self.applyTodoInbound(changes: changes, modelContext: modelContext)
            },
            onError: { [weak self] err in
                guard let self else { return }
                if Self.isPermissionDenied(err) {
                    Task { @MainActor in
                        self.handleFamilyAccessLost(familyId: familyId, source: "todos", error: err)
                    }
                }
            }
        )
    }
    
    /// Ferma il listener a prescindere dai consumatori.
    ///
    /// È il teardown vero (logout, cambio famiglia, cancellazione account):
    /// azzera anche l'insieme, altrimenti resterebbero registrati consumatori
    /// fantasma e il prossimo `stopTodoRealtime(consumer:)` non spegnerebbe più
    /// nulla. Le view devono usare la variante con `consumer:`.
    func stopTodoRealtime() {
        clearListenerConsumers("todo")
        if todoListener != nil {
            KBLog.sync.kbInfo("stopTodoRealtime")
        }
        todoListener?.remove()
        todoListener = nil
    }
    
    // MARK: - TodoList Realtime
    
    /// Avvia il listener realtime per le liste todo di una famiglia/figlio.
    func startTodoListRealtime(
        familyId: String,
        childId: String,
        modelContext: ModelContext,
        remote: TodoRemoteStore
    ) {
        KBLog.sync.kbInfo("startTodoListRealtime familyId=\(familyId) childId=\(childId)")
        stopTodoListRealtime()
        
        todoListListener = remote.listenTodoLists(
            familyId: familyId,
            childId: childId,
            onChange: { [weak self] changes in
                guard let self else { return }
                self.applyTodoListInbound(changes: changes, familyId: familyId, modelContext: modelContext)
            },
            onError: { [weak self] err in
                guard let self else { return }
                if Self.isPermissionDenied(err) {
                    Task { @MainActor in
                        self.handleFamilyAccessLost(familyId: familyId, source: "todoLists", error: err)
                    }
                }
            }
        )
    }
    
    /// Ferma il listener realtime per le liste.
    func stopTodoListRealtime() {
        if todoListListener != nil {
            KBLog.sync.kbInfo("stopTodoListRealtime")
        }
        todoListListener?.remove()
        todoListListener = nil
    }
    
    // MARK: - Local wipe guard
    
    /// Signals that a local wipe is in progress. Sync should not resurrect data.
    func beginLocalWipe() {
        KBLog.sync.kbInfo("beginLocalWipe")
        isWipingLocalData = true
    }
    
    /// Signals that a local wipe has finished.
    func endLocalWipe() {
        KBLog.sync.kbInfo("endLocalWipe")
        isWipingLocalData = false
    }
    
    // MARK: - Members Realtime
    
    /// Starts (or restarts) realtime listener for family members.
    ///
    /// Also attempts a best-effort upsert of the current user's profile fields on Firestore,
    /// usando il nome da KBUserProfile (SwiftData) come fonte di verità.
    func startMembersRealtime(familyId: String, modelContext: ModelContext) {
        // Già agganciato a questo scope: ricreare il listener rileggerebbe
        // l'intera collection dal server senza alcun dato nuovo.
        if isListenerBound("members", to: familyId, attached: membersListener != nil) { return }
        bindListener("members", to: familyId)
        KBLog.sync.kbInfo("startMembersRealtime familyId=\(familyId)")
        stopMembersRealtime()
        
        membersListener = membersRemote.listenMembers(
            familyId: familyId,
            onChange: { [weak self] changes in
                guard let self else { return }
                Task { @MainActor in
                    self.applyMembersInbound(familyId: familyId, changes: changes, modelContext: modelContext)
                }
            },
            onError: { [weak self] err in
                guard let self else { return }
                if Self.isPermissionDenied(err) {
                    Task { @MainActor in
                        self.handleFamilyAccessLost(familyId: familyId, source: "members", error: err)
                    }
                }
            }
        )
    }
    
    /// Stops members realtime listener if active.
    func stopMembersRealtime() {
        if membersListener != nil {
            KBLog.sync.kbInfo("stopMembersRealtime")
        }
        membersListener?.remove()
        membersListener = nil
    }
    
    /// Applies inbound member changes into SwiftData using LWW semantics.
    ///
    /// Behavior (unchanged):
    /// - Loads all local members for `familyId`
    /// - Upserts by id
    /// - Soft-delete remote => hard-delete local
    /// - Firestore remove => delete local row
    /// - If current user is removed, stop listeners (members/todo/documents)
    private func applyMembersInbound(
        familyId: String,
        changes: [FamilyMemberRemoteChange],
        modelContext: ModelContext
    ) {
        KBLog.sync.kbDebug("applyMembersInbound changes=\(changes.count) familyId=\(familyId)")
        
        do {
            let fid = familyId
            
            // 1) Load local members for the family
            let allLocal = try modelContext.fetch(
                FetchDescriptor<KBFamilyMember>(predicate: #Predicate { $0.familyId == fid })
            )
            
            var localById: [String: KBFamilyMember] = [:]
            allLocal.forEach { localById[$0.id] = $0 }
            
            var seenIds = Set<String>()
            
            func bestRemoteName(_ dto: FamilyMemberRemoteDTO) -> String? {
                // se nel tuo DTO non hai `name`, lascia solo displayName/email
                let dn = (dto.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let email = (dto.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                
                if !dn.isEmpty { return dn }
                if !email.isEmpty { return email }
                return nil
            }
            
            for change in changes {
                switch change {
                    
                case .upsert(let dto):
                    seenIds.insert(dto.id)
                    
                    // Soft-delete remote => delete local, notify if current user
                    if dto.isDeleted {
                        if let local = localById[dto.id] {
                            let wasCurrentUser = local.userId == Auth.auth().currentUser?.uid
                            let famId = local.familyId
                            // La riga locale va tenuta se la revoca è spuria:
                            // cancellarla svuoterebbe la famiglia appena creata.
                            if wasCurrentUser,
                               shouldSuppressRevocation(for: famId, source: "members.softDelete") {
                                continue
                            }
                            modelContext.delete(local)
                            if wasCurrentUser {
                                KBLog.sync.kbInfo("Current user soft-deleted from family familyId=\(famId)")
                                stopMembersRealtime()
                                stopTodoRealtime()
                                stopChildrenRealtime()
                                stopFamilyBundleRealtime()
                                documentsListener?.remove()
                                documentsListener = nil
                                Self._currentUserRevoked.send(famId)
                            }
                        }
                        continue
                    }
                    
                    if let local = localById[dto.id] {
                        let remoteStamp = dto.updatedAt ?? Date.distantPast
                        if dto.updatedAt == nil || remoteStamp >= local.updatedAt {
                            local.familyId = dto.familyId
                            local.userId = dto.userId
                            local.role = dto.role
                            
                            // FIX: per il membro corrente il displayName canonico è
                            // KBUserProfile (quello che l'utente ha salvato nel profilo).
                            // Firestore potrebbe avere ancora il valore vecchio (race
                            // condition tra write locale e snapshot in arrivo), quindi
                            // preferiamo sempre il nome locale se disponibile e non vuoto.
                            // Per gli altri membri usiamo normalmente il valore remoto.
                            let isMe = dto.userId == Auth.auth().currentUser?.uid
                            
                            if isMe {
                                // per me: preferisci SEMPRE KBUserProfile se ha un nome buono
                                let uid = dto.userId
                                let profileDesc = FetchDescriptor<KBUserProfile>(predicate: #Predicate { $0.uid == uid })
                                if let profile = try? modelContext.fetch(profileDesc).first {
                                    let dn = (profile.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    let fn = (profile.firstName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    let ln = (profile.lastName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    let composed = "\(fn) \(ln)".trimmingCharacters(in: .whitespacesAndNewlines)
                                    
                                    let localBest = (!dn.isEmpty && dn != "Utente") ? dn : (!composed.isEmpty ? composed : "")
                                    if !localBest.isEmpty {
                                        local.displayName = localBest
                                    } else if let remoteBest = bestRemoteName(dto) {
                                        // fallback remoto solo se utile
                                        if (local.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            local.displayName = remoteBest
                                        }
                                    }
                                } else if let remoteBest = bestRemoteName(dto) {
                                    if (local.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        local.displayName = remoteBest
                                    }
                                }
                            } else {
                                // per gli altri: usa "bestRemote", ma NON peggiorare se già c'è un nome buono
                                if let remoteBest = bestRemoteName(dto) {
                                    let current = (local.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                    if current.isEmpty || current == "Utente" || current != remoteBest{
                                        local.displayName = remoteBest
                                    }
                                }
                            }
                            
                            local.email = dto.email
                            local.photoURL = dto.photoURL
                            local.isDeleted = false
                            local.updatedAt = dto.updatedAt ?? Date()
                            local.updatedBy = dto.updatedBy ?? local.updatedBy
                        }
                    } else {
                        // Rimuovi riga legacy (id = "{familyId}_{uid}") se esiste per lo stesso userId.
                        if let stale = allLocal.first(where: {
                            $0.familyId == fid && $0.userId == dto.userId && $0.id != dto.id
                        }) {
                            modelContext.delete(stale)
                            localById.removeValue(forKey: stale.id)
                        }
                        
                        let now = Date()
                        
                        // FIX: anche alla prima creazione del record locale, usa il nome
                        // da KBUserProfile se si tratta del membro corrente.
                        let isMe = dto.userId == Auth.auth().currentUser?.uid
                        var resolvedDisplayName: String? = nil
                        
                        if isMe {
                            let uid = dto.userId
                            let profileDesc = FetchDescriptor<KBUserProfile>(predicate: #Predicate { $0.uid == uid })
                            if let profile = try? modelContext.fetch(profileDesc).first {
                                let dn = (profile.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let fn = (profile.firstName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let ln = (profile.lastName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                let composed = "\(fn) \(ln)".trimmingCharacters(in: .whitespacesAndNewlines)
                                resolvedDisplayName = (!dn.isEmpty && dn != "Utente") ? dn : (!composed.isEmpty ? composed : nil)
                            }
                        }
                        
                        // fallback remoto sempre
                        resolvedDisplayName = resolvedDisplayName ?? bestRemoteName(dto) ?? "Membro"
                        
                        let m = KBFamilyMember(
                            id: dto.id,
                            familyId: dto.familyId,
                            userId: dto.userId,
                            role: dto.role,
                            displayName: resolvedDisplayName,
                            email: dto.email,
                            photoURL: dto.photoURL,
                            updatedBy: dto.updatedBy ?? "remote",
                            createdAt: now,
                            updatedAt: dto.updatedAt ?? now,
                            isDeleted: false
                        )
                        modelContext.insert(m)
                    }
                    
                case .remove(let id):
                    seenIds.insert(id)
                    
                    if let local = localById[id] {
                        let removedUserId = local.userId
                        let famId = local.familyId
                        let isCurrentUser = removedUserId == Auth.auth().currentUser?.uid
                        // Durante la creazione il primo snapshot può arrivare dalla
                        // cache e il successivo dal server senza il membro ancora
                        // visibile: è un .remove spurio, la riga locale resta.
                        if isCurrentUser,
                           shouldSuppressRevocation(for: famId, source: "members.remove") {
                            continue
                        }
                        modelContext.delete(local)

                        // If I'm removed: stop listeners to avoid resurrecting, then notify UI
                        if isCurrentUser {
                            KBLog.sync.kbInfo("Current user removed from family familyId=\(famId)")

                            stopMembersRealtime()
                            stopTodoRealtime()
                            stopChildrenRealtime()
                            stopFamilyBundleRealtime()
                            
                            if documentsListener != nil {
                                KBLog.sync.kbInfo("Stopping documentsListener due to removal")
                            }
                            documentsListener?.remove()
                            documentsListener = nil
                            
                            // Notify UI to expel the user
                            KBLog.sync.kbInfo("Emitting currentUserRevoked familyId=\(famId)")
                            Self._currentUserRevoked.send(famId)
                        }
                    }
                }
            }
            
            try modelContext.save()
            KBLog.sync.kbDebug("applyMembersInbound saved localMembers=\(allLocal.count) changes=\(changes.count)")
            
        } catch {
            KBLog.sync.kbError("applyMembersInbound failed: \(error.localizedDescription)")
        }
    }
    
    func flushGrocery(modelContext: ModelContext) async {
        guard !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        
        do {
            let now = Date()
            let et = SyncEntityType.grocery.rawValue
            let desc = FetchDescriptor<KBSyncOp>(
                predicate: #Predicate { $0.entityTypeRaw == et && $0.nextRetryAt <= now },
                sortBy: [SortDescriptor(\KBSyncOp.createdAt, order: .forward)]
            )
            let ops = try modelContext.fetch(desc)
            for op in ops {
                do {
                    try await processGrocery(op: op, modelContext: modelContext)
                    modelContext.delete(op)
                    try? modelContext.save()
                } catch {
                    op.attempts += 1
                    op.lastError = error.localizedDescription
                    op.nextRetryAt = Date().addingTimeInterval(backoffSeconds(attempts: op.attempts))
                    try? modelContext.save()
                }
            }
        } catch {
            KBLog.sync.kbError("flushGrocery fetch failed: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Remotes (default)
    
    private let todoRemote = TodoRemoteStore()
    let notesRemote = NotesRemoteStore()
    
    // MARK: - Auto flush
    
    private var flushTask: Task<Void, Never>?
    
    /// Elimina tutte le `KBSyncOp` la cui `familyId` ≠ `retainingFamilyId`.
    ///
    /// Da chiamare all’inizio di un join verso una nuova famiglia, così `flushGlobal` non tenta
    /// scritture (es. `doseLog`) su path Firestore della vecchia famiglia → **Permission Denied**.
    /// Annulla anche un `flushGlobal` in corso prima di ripulire l’outbox.
    func removePendingSyncOperations(retainingFamilyId: String, modelContext: ModelContext) {
        let retained = retainingFamilyId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !retained.isEmpty else {
            KBLog.sync.kbDebug("removePendingSyncOperations: empty retainingFamilyId — skip")
            return
        }
        flushTask?.cancel()
        flushTask = nil
        do {
            let desc = FetchDescriptor<KBSyncOp>()
            let all = try modelContext.fetch(desc)
            var removed = 0
            for op in all where op.familyId != retained {
                modelContext.delete(op)
                removed += 1
            }
            if removed > 0 {
                try modelContext.save()
                KBLog.sync.kbInfo("removePendingSyncOperations removed=\(removed) retainingFamilyId=\(retained)")
            } else {
                KBLog.sync.kbDebug("removePendingSyncOperations: nothing to remove retainingFamilyId=\(retained)")
            }
        } catch {
            KBLog.sync.kbError("removePendingSyncOperations failed: \(error.localizedDescription)")
        }
    }
    
    /// Immediately flushes all pending outbox operations (best-effort).
    ///
    /// Behavior (unchanged):
    /// - Cancels any ongoing flushTask
    /// - Fetches ops eligible for retry (`nextRetryAt <= now`) ordered by `createdAt`
    /// - Processes ops sequentially
    func flushGlobal(modelContext: ModelContext) {
        KBLog.sync.kbInfo("flushGlobal requested")
        flushTask?.cancel()
        
        flushTask = Task { [weak self] in
            guard let self else { return }
            
            do {
                let now = Date()
                let desc = FetchDescriptor<KBSyncOp>(
                    predicate: #Predicate { $0.nextRetryAt <= now },
                    sortBy: [SortDescriptor(\KBSyncOp.createdAt, order: .forward)]
                )
                
                let ops = try modelContext.fetch(desc)
                KBLog.sync.kbInfo("flushGlobal ops=\(ops.count)")
                if !ops.isEmpty {
                    KBLog.sync.kbInfo("flushGlobal outbox snapshot(before)=\(self.outboxEntitySummary(ops))")
                    let duplicates = self.outboxDuplicateEntityIds(ops)
                    if !duplicates.isEmpty {
                        KBLog.sync.kbDebug("flushGlobal duplicate pending ids(before)=\(duplicates)")
                    }
                }
                
                for op in ops {
                    KBLog.sync.kbDebug("Processing op entity=\(op.entityTypeRaw) opType=\(op.opType) id=\(op.entityId)")
                    await self.process(op: op, modelContext: modelContext, remote: self.todoRemote)
                }
                
                let remaining = try modelContext.fetch(desc)
                KBLog.sync.kbInfo("flushGlobal remainingOps=\(remaining.count)")
                if !remaining.isEmpty {
                    KBLog.sync.kbInfo("flushGlobal outbox snapshot(after)=\(self.outboxEntitySummary(remaining))")
                    let duplicates = self.outboxDuplicateEntityIds(remaining)
                    if !duplicates.isEmpty {
                        KBLog.sync.kbDebug("flushGlobal duplicate pending ids(after)=\(duplicates)")
                    }
                }
                
                KBLog.sync.kbInfo("flushGlobal completed")
                
            } catch {
                KBLog.sync.kbError("flushGlobal failed: \(error.localizedDescription)")
            }
        }
    }
    
    /// Starts a periodic auto flush loop (~30s).
    func startAutoFlush(modelContext: ModelContext) {
        KBLog.sync.kbInfo("startAutoFlush")
        flushTask?.cancel()
        
        flushTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                await self.flush(modelContext: modelContext, remote: self.todoRemote)
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
        }
    }
    
    /// Stops the auto flush loop.
    func stopAutoFlush() {
        KBLog.sync.kbInfo("stopAutoFlush")
        flushTask?.cancel()
        flushTask = nil
    }
    
    // MARK: - Outbox
    
    private var isFlushing = false
    
    func enqueueTodoUpsert(todoId: String, familyId: String, modelContext: ModelContext) {
        KBLog.sync.kbDebug("enqueueTodoUpsert familyId=\(familyId) todoId=\(todoId)")
        upsertOp(
            familyId: familyId,
            entityType: SyncEntityType.todo.rawValue,
            entityId: todoId,
            opType: "upsert",
            modelContext: modelContext
        )
    }
    
    func enqueueTodoListUpsert(listId: String, familyId: String, modelContext: ModelContext) {
        // ⚠️ Richiede SyncEntityType.todoList nel tuo enum SyncEntityType:
        //    case todoList = "todoList"
        KBLog.sync.kbDebug("enqueueTodoListUpsert familyId=\(familyId) listId=\(listId)")
        upsertOp(
            familyId: familyId,
            entityType: SyncEntityType.todoList.rawValue,
            entityId: listId,
            opType: "upsert",
            modelContext: modelContext
        )
    }
    
    func enqueueTodoListDelete(listId: String, familyId: String, modelContext: ModelContext) {
        KBLog.sync.kbDebug("enqueueTodoListDelete familyId=\(familyId) listId=\(listId)")
        upsertOp(
            familyId: familyId,
            entityType: SyncEntityType.todoList.rawValue,
            entityId: listId,
            opType: "delete",
            modelContext: modelContext
        )
    }
    
    func enqueueTodoDelete(todoId: String, familyId: String, modelContext: ModelContext) {
        KBLog.sync.kbDebug("enqueueTodoDelete familyId=\(familyId) todoId=\(todoId)")
        upsertOp(
            familyId: familyId,
            entityType: SyncEntityType.todo.rawValue,
            entityId: todoId,
            opType: "delete",
            modelContext: modelContext
        )
    }
    
    /// Upserts (or replaces) a pending sync operation in the outbox.
    ///
    /// Behavior (unchanged):
    /// - If an op for same (familyId, entityType, entityId) exists => update its opType and reset retry state.
    /// - Else insert a new KBSyncOp.
    func upsertOp(
        familyId: String,
        entityType: String,
        entityId: String,
        opType: String,
        modelContext: ModelContext
    ) {
        do {
            let fid = familyId
            let et = entityType
            let eid = entityId
            
            let desc = FetchDescriptor<KBSyncOp>(predicate: #Predicate {
                $0.familyId == fid && $0.entityTypeRaw == et && $0.entityId == eid
            })
            
            if let existing = try modelContext.fetch(desc).first {
                existing.opType = opType
                existing.attempts = 0
                existing.lastError = nil
                existing.nextRetryAt = Date()
                KBLog.sync.kbDebug("Updated existing op entity=\(et) id=\(eid) opType=\(opType)")
            } else {
                let op = KBSyncOp(
                    familyId: familyId,
                    entityTypeRaw: entityType,
                    entityId: entityId,
                    opType: opType
                )
                modelContext.insert(op)
                KBLog.sync.kbDebug("Inserted new op entity=\(et) id=\(eid) opType=\(opType)")
            }
            
            try modelContext.save()
            
        } catch {
            KBLog.sync.kbError("enqueue op failed: \(error.localizedDescription)")
        }
    }
    
    /// Flushes outbox operations (guarded to avoid re-entrancy).
    func flush(modelContext: ModelContext, remote: TodoRemoteStore) async {
        guard !isFlushing else {
            KBLog.sync.kbDebug("flush skipped (already flushing)")
            return
        }
        
        isFlushing = true
        defer { isFlushing = false }
        
        do {
            let now = Date()
            let desc = FetchDescriptor<KBSyncOp>(
                predicate: #Predicate { $0.nextRetryAt <= now },
                sortBy: [SortDescriptor(\KBSyncOp.createdAt, order: .forward)]
            )
            
            let ops = try modelContext.fetch(desc)
            if !ops.isEmpty {
                KBLog.sync.kbDebug("flush ops=\(ops.count)")
            }
            
            for op in ops {
                await process(op: op, modelContext: modelContext, remote: remote)
            }
            
        } catch {
            KBLog.sync.kbError("flush fetch failed: \(error.localizedDescription)")
        }
    }
    
    /// Processes a single outbox operation.
    ///
    /// Behavior (unchanged):
    /// - On success: delete op, save, update lastSyncAt, clear lastSyncError.
    /// - On failure: increment attempts, set lastError, schedule retry with backoff, update lastSyncError.
    private func process(op: KBSyncOp, modelContext: ModelContext, remote: TodoRemoteStore) async {
        do {
            switch op.entityTypeRaw {
            case SyncEntityType.todo.rawValue:
                try await processTodo(op: op, modelContext: modelContext, remote: remote)
                
            case SyncEntityType.todoList.rawValue:
                try await processTodoList(op: op, modelContext: modelContext, remote: remote)
                
            case SyncEntityType.document.rawValue:
                try await processDocument(op: op, modelContext: modelContext, remote: documentRemote)
                
            case SyncEntityType.documentCategory.rawValue:
                try await processDocumentCategory(op: op, modelContext: modelContext, remote: documentCategoryRemote)
                
            case SyncEntityType.event.rawValue:
                throw NSError(domain: "KidBox.Sync", code: -2002,
                              userInfo: [NSLocalizedDescriptionKey: "Event sync not implemented yet"])
                
            case SyncEntityType.note.rawValue:
                try await processNote(op: op, modelContext: modelContext)
                
            case SyncEntityType.familyBundle.rawValue:
                try await self.processFamilyBundle(op: op, modelContext: modelContext)
                
            case SyncEntityType.treatment.rawValue:
                try await processTreatment(op: op, modelContext: modelContext)
                
            case SyncEntityType.doseLog.rawValue:
                try await processDoseLog(op: op, modelContext: modelContext)
                
            case SyncEntityType.visit.rawValue:
                try await processVisit(op: op, modelContext: modelContext)
                
            case SyncEntityType.pediatricProfile.rawValue:
                try await processPediatricProfile(op: op, modelContext: modelContext)
                
            case SyncEntityType.vaccine.rawValue:
                try await processVaccine(op: op, modelContext: modelContext)

            case SyncEntityType.bloodPressureEntry.rawValue:
                try await processBPEntry(op: op, modelContext: modelContext)

            case SyncEntityType.bloodPressurePlan.rawValue:
                try await processBPPlan(op: op, modelContext: modelContext)
                
            case SyncEntityType.medicalExam.rawValue:
                try await processMedicalExam(op: op, modelContext: modelContext)
                
            case SyncEntityType.calendarEvent.rawValue:
                try await processCalendarEvent(op: op, modelContext: modelContext)
                
            case SyncEntityType.expense.rawValue:
                try await processExpense(op: op, modelContext: modelContext)
                
            case SyncEntityType.walletTicket.rawValue:
                try await processWalletTicket(op: op, modelContext: modelContext)

            case SyncEntityType.loyaltyCard.rawValue:
                try await processLoyaltyCard(op: op, modelContext: modelContext)

            case SyncEntityType.paymentCard.rawValue:
                try await processPaymentCard(op: op, modelContext: modelContext)

            case SyncEntityType.workProfile.rawValue:
                try await processWorkProfile(op: op, modelContext: modelContext)

            case SyncEntityType.workRecord.rawValue:
                try await processWorkRecord(op: op, modelContext: modelContext)

            case SyncEntityType.passwordEntry.rawValue:
                try await processPasswordEntry(op: op, modelContext: modelContext)
            case SyncEntityType.passwordGroup.rawValue:
                try await processPasswordGroup(op: op, modelContext: modelContext)

            case SyncEntityType.pet.rawValue:
                try await processPet(op: op, modelContext: modelContext)
            case SyncEntityType.petEvent.rawValue:
                try await processPetEvent(op: op, modelContext: modelContext)
            case SyncEntityType.homeItem.rawValue:
                try await processHomeItem(op: op, modelContext: modelContext)
            case SyncEntityType.housePayment.rawValue:
                try await processHousePayment(op: op, modelContext: modelContext)
            case SyncEntityType.vehicle.rawValue:
                try await processVehicle(op: op, modelContext: modelContext)
            case SyncEntityType.vehicleEvent.rawValue:
                try await processVehicleEvent(op: op, modelContext: modelContext)

                // Anche se lista spesa e spese fatte hanno un flush dedicato,
                // il flush globale deve saperle gestire: senza questi due casi
                // le operazioni restano in coda a fallire con "Unknown
                // entityType" a ogni giro.
            case SyncEntityType.grocery.rawValue:
                try await processGrocery(op: op, modelContext: modelContext)
            case SyncEntityType.shoppingTrip.rawValue:
                try await processShoppingTrip(op: op, modelContext: modelContext)
                
                // MARK: - Photos (SyncCenter+Photos.swift)
            case "photo", "photoAlbum":
                try await processPhotoOp(op: op, modelContext: modelContext)
                
            default:
                throw NSError(domain: "KidBox.Sync", code: -2000,
                              userInfo: [NSLocalizedDescriptionKey: "Unknown entityType: \(op.entityTypeRaw)"])
            }
            
            modelContext.delete(op)
            try modelContext.save()
            try updateFamilyLastSyncAt(
                familyId: op.familyId,
                modelContext: modelContext,
                value: nil,
                error: nil
            )
            
            KBLog.sync.kbDebug("sync op OK entity=\(op.entityTypeRaw) opType=\(op.opType) id=\(op.entityId)")
            
        } catch {
            op.attempts += 1
            op.lastError = error.localizedDescription
            op.nextRetryAt = Date().addingTimeInterval(backoffSeconds(attempts: op.attempts))
            try? modelContext.save()
            
            try? updateFamilyLastSyncAt(
                familyId: op.familyId,
                modelContext: modelContext,
                value: nil,
                error: op.lastError
            )
            
            KBLog.sync.kbError("sync op failed entity=\(op.entityTypeRaw) opType=\(op.opType) id=\(op.entityId) err=\(error.localizedDescription)")
        }
    }
    
    /// Processes a Todo outbox operation.
    ///
    /// Behavior unchanged.
    private func processTodo(op: KBSyncOp, modelContext: ModelContext, remote: TodoRemoteStore) async throws {
        let tid = op.entityId
        let desc = FetchDescriptor<KBTodoItem>(predicate: #Predicate { $0.id == tid })
        let todo = try modelContext.fetch(desc).first
        
        switch op.opType {
        case "upsert":
            guard let todo else { return }
            
            todo.syncState = .pendingUpsert
            todo.lastSyncError = nil
            try modelContext.save()
            
            try await remote.upsert(todo: RemoteTodoWrite(
                id: todo.id,
                familyId: todo.familyId,
                childId: todo.childId,
                title: todo.title,
                listId: todo.listId,
                isDone: todo.isDone,
                notes: todo.notes,
                dueAt: todo.dueAt,
                dueHasTime: todo.hasDueTime,
                doneAt: todo.doneAt,
                doneBy: todo.doneBy,
                assignedTo: todo.assignedTo,
                createdBy: todo.createdBy,
                priority: todo.priorityRaw,
                visibilityScope: KBVisibilityScope.normalized(todo.visibilityScope),
                visibilityMemberIds: todo.visibilityMemberIds ?? []
            ))
            
            todo.syncState = .synced
            todo.lastSyncError = nil
            try modelContext.save()
            
        case "delete":
            try await remote.softDelete(todoId: tid, familyId: op.familyId)
            
            if let todo = try? fetchTodo(id: op.entityId, modelContext: modelContext) {
                KBLog.sync.kbInfo("[todo][outbound] delete OK -> HARD DELETE local id=\(todo.id)")
                modelContext.delete(todo)
                try? modelContext.save()
            }
            
        default:
            throw NSError(domain: "KidBox.Sync", code: -2100,
                          userInfo: [NSLocalizedDescriptionKey: "Unknown opType: \(op.opType)"])
        }
    }
    
    /// Processa un'operazione outbox per una KBTodoList.
    private func processTodoList(op: KBSyncOp, modelContext: ModelContext, remote: TodoRemoteStore) async throws {
        let lid = op.entityId
        let desc = FetchDescriptor<KBTodoList>(predicate: #Predicate { $0.id == lid })
        let list = try modelContext.fetch(desc).first
        
        switch op.opType {
        case "upsert":
            guard let list else { return }
            try await remote.upsertList(list: list)
            
        case "delete":
            try await remote.softDeleteList(listId: lid, familyId: op.familyId)
            
        default:
            throw NSError(domain: "KidBox.Sync", code: -2200,
                          userInfo: [NSLocalizedDescriptionKey: "Unknown opType for todoList: \(op.opType)"])
        }
    }
    
    /// Applica inbound le modifiche alle liste todo da Firestore → SwiftData (LWW).
    private func applyTodoListInbound(
        changes: [TodoListRemoteChange],
        familyId: String,
        modelContext: ModelContext
    ) {
        do {
            for change in changes {
                switch change {
                case .upsert(let dto):
                    let lid = dto.id
                    let desc = FetchDescriptor<KBTodoList>(predicate: #Predicate { $0.id == lid })
                    
                    if let existing = try modelContext.fetch(desc).first {
                        // ✅ Anti-resurrect, come per i todo: se la lista è già
                        // cancellata qui, un upsert remoto "viva" non la
                        // riporta in vita. Senza questo, una cancellazione in
                        // attesa di sync veniva annullata dal primo snapshot
                        // con timestamp più recente del nostro.
                        if existing.isDeleted && !dto.isDeleted {
                            KBLog.sync.kbInfo("applyTodoListInbound: IGNORE upsert (anti-resurrect) id=\(dto.id)")
                            continue
                        }

                        let remoteTs = dto.updatedAt ?? Date.distantPast
                        if remoteTs >= existing.updatedAt {
                            existing.name = dto.name
                            existing.isDeleted = dto.isDeleted
                            existing.updatedAt = remoteTs
                            // Non si azzera con un remoto privo del campo: le liste
                            // vecchie non lo hanno e perderemmo il proprietario.
                            if let creator = dto.createdBy { existing.createdBy = creator }
                            existing.defaultVisibilityScope = dto.defaultVisibilityScope
                            existing.defaultVisibilityMemberIds = dto.defaultVisibilityMemberIds
                        }
                    } else if !dto.isDeleted {
                        // nuova lista arrivata dal remoto: la creiamo localmente
                        let list = KBTodoList(
                            id: dto.id,
                            familyId: dto.familyId,
                            childId: dto.childId,
                            name: dto.name,
                            createdAt: dto.updatedAt ?? Date(),
                            updatedAt: dto.updatedAt ?? Date(),
                            isDeleted: false,
                            createdBy: dto.createdBy,
                            defaultVisibilityScope: dto.defaultVisibilityScope,
                            defaultVisibilityMemberIds: dto.defaultVisibilityMemberIds
                        )
                        modelContext.insert(list)
                        KBLog.sync.kbDebug("applyTodoListInbound: inserita lista remota name=\(dto.name) id=\(dto.id)")
                    }
                    
                case .remove(let id):
                    let lid = id
                    let desc = FetchDescriptor<KBTodoList>(predicate: #Predicate { $0.id == lid })
                    if let existing = try modelContext.fetch(desc).first {
                        modelContext.delete(existing)
                    }
                }
            }
            
            try modelContext.save()
            // Stesso nudge di applyTodoInbound: forza le view con @Query a
            // vedere subito una lista appena inserita dal listener realtime.
            modelContext.processPendingChanges()

        } catch {
            KBLog.sync.kbError("applyTodoListInbound failed: \(error.localizedDescription)")
        }
    }
    
    private func backoffSeconds(attempts: Int) -> TimeInterval {
        min(pow(2.0, Double(max(0, attempts - 1))), 300.0)
    }
    
    private func outboxEntitySummary(_ ops: [KBSyncOp]) -> String {
        let grouped = Dictionary(grouping: ops, by: \.entityTypeRaw)
        return grouped
            .map { key, value in "\(key)=\(value.count)" }
            .sorted()
            .joined(separator: ", ")
    }
    
    private func outboxDuplicateEntityIds(_ ops: [KBSyncOp]) -> String {
        let grouped = Dictionary(grouping: ops, by: { "\($0.entityTypeRaw):\($0.entityId)" })
        let duplicates = grouped
            .filter { $0.value.count > 1 }
            .map { "\($0.key)x\($0.value.count)" }
            .sorted()
        return duplicates.joined(separator: ", ")
    }
    
    private func updateFamilyLastSyncAt(
        familyId: String,
        modelContext: ModelContext,
        value: Date?,
        error: String?
    ) throws {
        let fid = familyId
        let desc = FetchDescriptor<KBFamily>(predicate: #Predicate { $0.id == fid })
        
        if let fam = try modelContext.fetch(desc).first {
            
            if let value {
                if let current = fam.lastSyncAt {
                    if value > current {
                        fam.lastSyncAt = value
                    }
                } else {
                    fam.lastSyncAt = value
                }
            }
            
            fam.lastSyncError = error
            try modelContext.save()
        }
    }
    
    private func fetchFamilyLastSyncAt(familyId: String, modelContext: ModelContext) throws -> Date? {
        let fid = familyId
        let desc = FetchDescriptor<KBFamily>(predicate: #Predicate { $0.id == fid })
        return try modelContext.fetch(desc).first?.lastSyncAt
    }
    
    // MARK: - Pull incremental (updatedAt > lastSyncAt)
    
    /// Pulls todos updated since last sync, applies LWW to local, and updates lastSyncAt.
    func pullTodoIncremental(
        familyId: String,
        childId: String,
        modelContext: ModelContext,
        remote: TodoRemoteStore? = nil
    ) async {
        let remote = remote ?? todoRemote
        KBLog.sync.kbInfo("pullTodoIncremental started familyId=\(familyId) childId=\(childId)")
        
        do {
            let since = try fetchFamilyLastSyncAt(
                familyId: familyId,
                modelContext: modelContext
            ) ?? .distantPast
            
            let dtos = try await remote.fetchTodosUpdatedSince(
                familyId: familyId,
                childId: childId,
                since: since
            )
            
            KBLog.sync.kbDebug("pullTodoIncremental dtos=\(dtos.count) since=\(since)")
            
            var maxRemoteUpdatedAt: Date? = nil
            
            for dto in dtos {
                
                let remoteUpdatedAt = dto.updatedAt ?? .distantPast
                
                if maxRemoteUpdatedAt == nil || remoteUpdatedAt > maxRemoteUpdatedAt! {
                    maxRemoteUpdatedAt = remoteUpdatedAt
                }
                
                // 🛡️ isDeleted=true: hard delete locale se esiste, altrimenti skip
                if dto.isDeleted {
                    if let existing = try fetchTodo(id: dto.id, modelContext: modelContext) {
                        // Un to-do cancellato altrove non deve continuare a
                        // suonare qui: la riga sparisce, l'avviso no.
                        TodoReminderService.cancel(todoId: existing.id)
                        modelContext.delete(existing)
                    }
                    continue
                }
                
                let todo = try fetchOrCreateTodo(
                    id: dto.id,
                    familyId: dto.familyId,
                    childId: dto.childId,
                    listId: dto.listId,
                    modelContext: modelContext
                )
                
                if remoteUpdatedAt >= todo.updatedAt {
                    
                    todo.familyId = dto.familyId
                    todo.childId = dto.childId
                    
                    if let lid = dto.listId {
                        todo.listId = lid
                    }
                    
                    todo.title = dto.title
                    todo.isDone = dto.isDone
                    todo.isDeleted = false

                    // Come sotto: il sync può spegnere un promemoria, mai armarlo.
                    if dto.isDone, todo.reminderEnabled {
                        TodoReminderService.cancel(todoId: todo.id)
                        todo.reminderEnabled = false
                        todo.reminderId = nil
                    }
                    
                    todo.notes = dto.notes
                    todo.dueAt = dto.dueAt
                    todo.dueHasTime = dto.dueHasTime ?? true
                    todo.doneAt = dto.doneAt
                    todo.doneBy = dto.doneBy
                    
                    todo.updatedAt = remoteUpdatedAt
                    todo.updatedBy = dto.updatedBy ?? todo.updatedBy
                    
                    todo.assignedTo = dto.assignedTo
                    todo.assignedExternalName = dto.assignedExternalName
                    todo.createdBy = dto.createdBy ?? todo.createdBy
                    todo.priorityRaw = dto.priority ?? 0
                    todo.visibilityScope = KBVisibilityScope.normalized(dto.visibilityScope)
                    todo.visibilityMemberIds = dto.visibilityMemberIds ?? []
                    
                    todo.syncState = .synced
                    todo.lastSyncError = nil
                }
            }
            
            try modelContext.save()
            
            try updateFamilyLastSyncAt(
                familyId: familyId,
                modelContext: modelContext,
                value: maxRemoteUpdatedAt,
                error: nil
            )
            
            KBLog.sync.kbInfo("pullTodoIncremental completed familyId=\(familyId)")
            
        } catch {
            KBLog.sync.kbError("pullTodoIncremental failed: \(error.localizedDescription)")
            try? updateFamilyLastSyncAt(
                familyId: familyId,
                modelContext: modelContext,
                value: nil,
                error: error.localizedDescription
            )
        }
    }
    
    // MARK: - Apply inbound (Realtime)
    
    /// Applies realtime Todo changes to local SwiftData.
    
    /// Applies realtime Todo changes to local SwiftData.
    private func applyTodoInbound(changes: [TodoRemoteChange], modelContext: ModelContext) {
        guard !changes.isEmpty else { return }
        
        // Batch correlation id (useful when listeners restart and re-emit full snapshots).
        let batch = String(UUID().uuidString.prefix(8))
        
        func dtoSummary(_ dto: TodoRemoteDTO) -> String {
            let ua = dto.updatedAt?.description ?? "nil"
            let ub = dto.updatedBy ?? "nil"
            let lid = dto.listId ?? "nil"
            return "id=\(dto.id) listId=\(lid) childId=\(dto.childId) isDeleted=\(dto.isDeleted) isDone=\(dto.isDone) updatedAt=\(ua) updatedBy=\(ub)"
        }
        
        func todoSummary(_ todo: KBTodoItem) -> String {
            "id=\(todo.id) listId=\(todo.listId ?? "nil") isDeleted=\(todo.isDeleted) isDone=\(todo.isDone) updatedAt=\(todo.updatedAt) syncState=\(String(describing: todo.syncState))"
        }
        
        KBLog.sync.kbInfo("[todo][inbound][\(batch)] START changes=\(changes.count)")
        
        do {
            for change in changes {
                switch change {
                    
                case .upsert(let dto):
                    KBLog.sync.kbDebug("[todo][inbound][\(batch)] CHANGE upsert dto=\(dtoSummary(dto))")
                    
                    // 1) Remote soft-delete sent as an upsert with isDeleted=true
                    if dto.isDeleted {
                        if let existing = try fetchTodo(id: dto.id, modelContext: modelContext) {
                            KBLog.sync.kbInfo("[todo][inbound][\(batch)] remote isDeleted=true -> HARD DELETE local=\(todoSummary(existing))")
                            TodoReminderService.cancel(todoId: existing.id)
                            modelContext.delete(existing)
                            KBLog.sync.kbDebug("[todo][inbound][\(batch)] hard deleted id=\(dto.id)")
                        } else {
                            KBLog.sync.kbDebug("[todo][inbound][\(batch)] remote isDeleted=true but local missing id=\(dto.id)")
                        }
                        continue
                    }
                    
                    // 2) Upsert with anti-resurrect
                    // Fetch existing FIRST (so we can decide to ignore before creating/overwriting).
                    if let existing = try fetchTodo(id: dto.id, modelContext: modelContext) {
                        
                        // ✅ Anti-resurrect: if local is deleted OR pendingDelete, ignore remote "alive" upsert.
                        if existing.isDeleted || existing.syncState == .pendingDelete {
                            KBLog.sync.kbInfo("""
                        [todo][inbound][\(batch)] IGNORE upsert (anti-resurrect) id=\(dto.id)
                        local=\(todoSummary(existing))
                        remote=\(dtoSummary(dto))
                        """)
                            continue
                        }
                        
                        // Compare timestamps safely (nil remote means "unknown/old" -> do not override newer local)
                        let remoteUpdatedAt = dto.updatedAt ?? Date.distantPast
                        let localUpdatedAt  = existing.updatedAt

                        // LWW sul timestamp SOLO se questo device ha ancora scritture da
                        // inviare. Altrimenti lo skew fra l'orologio locale (con cui si
                        // scrive `updatedAt` in locale) e il serverTimestamp di Firestore
                        // blocca gli aggiornamenti remoti: un device con l'orologio avanti
                        // scarta per sempre le modifiche fatte dagli altri, e resta sulla
                        // propria copia fino al re-entry nella schermata. Stesso guard già
                        // presente su Android (TodoRepository.applyTodoInbound).
                        let localHasPendingOutbound =
                            existing.syncState == .pendingUpsert || existing.syncState == .error

                        if !localHasPendingOutbound || remoteUpdatedAt >= localUpdatedAt {
                            KBLog.sync.kbDebug("[todo][inbound][\(batch)] APPLY existing remote>=local remoteUpdatedAt=\(remoteUpdatedAt) localUpdatedAt=\(localUpdatedAt)")
                            
                            existing.familyId = dto.familyId
                            existing.childId = dto.childId
                            existing.listId = dto.listId
                            
                            // PII: do not log title/notes, but we still update them.
                            existing.title = dto.title
                            existing.notes = dto.notes
                            
                            existing.isDone = dto.isDone
                            existing.isDeleted = false

                            // Il sync non **arma** promemoria (restano del
                            // device), ma deve poterli **spegnere**: un to-do
                            // chiuso da un altro membro o dal web continuerebbe
                            // altrimenti a suonare qui — e da quando gli urgenti
                            // sono sveglie a tutto schermo, si sente.
                            if dto.isDone, existing.reminderEnabled {
                                TodoReminderService.cancel(todoId: existing.id)
                                existing.reminderEnabled = false
                                existing.reminderId = nil
                            }

                            existing.dueAt = dto.dueAt
                            existing.dueHasTime = dto.dueHasTime ?? true
                            existing.doneAt = dto.doneAt
                            existing.doneBy = dto.doneBy
                            
                            existing.assignedTo = dto.assignedTo
                            existing.assignedExternalName = dto.assignedExternalName
                            existing.priorityRaw = dto.priority ?? 0
                            existing.visibilityScope = KBVisibilityScope.normalized(dto.visibilityScope)
                            existing.visibilityMemberIds = dto.visibilityMemberIds ?? []
                            
                            // updatedAt/updatedBy safe unwrap
                            existing.updatedAt = remoteUpdatedAt
                            if let ub = dto.updatedBy, !ub.isEmpty {
                                existing.updatedBy = ub
                            }
                            
                            if let cb = dto.createdBy, !cb.isEmpty {
                                existing.createdBy = cb
                            }
                            
                            existing.syncState = .synced
                            existing.lastSyncError = nil
                            
                            KBLog.sync.kbDebug("[todo][inbound][\(batch)] APPLIED -> \(todoSummary(existing))")
                        } else {
                            KBLog.sync.kbDebug("""
                        [todo][inbound][\(batch)] IGNORE existing remote<local
                        remoteUpdatedAt=\(remoteUpdatedAt) localUpdatedAt=\(localUpdatedAt)
                        local=\(todoSummary(existing))
                        remote=\(dtoSummary(dto))
                        """)
                        }
                        
                    } else {
                        // No local existing: create new local todo from dto
                        KBLog.sync.kbDebug("[todo][inbound][\(batch)] CREATE missing local id=\(dto.id) remote=\(dtoSummary(dto))")
                        
                        let created = try fetchOrCreateTodo(
                            id: dto.id,
                            familyId: dto.familyId,
                            childId: dto.childId,
                            listId: dto.listId,
                            modelContext: modelContext
                        )
                        
                        let remoteUpdatedAt = dto.updatedAt ?? Date()
                        
                        created.familyId = dto.familyId
                        created.childId = dto.childId
                        created.listId = dto.listId
                        
                        created.title = dto.title
                        created.notes = dto.notes
                        
                        created.isDone = dto.isDone
                        created.isDeleted = false
                        
                        created.dueAt = dto.dueAt
                        created.dueHasTime = dto.dueHasTime ?? true
                        created.doneAt = dto.doneAt
                        created.doneBy = dto.doneBy
                        
                        created.assignedTo = dto.assignedTo
                        created.assignedExternalName = dto.assignedExternalName
                        created.priorityRaw = dto.priority ?? 0
                        created.visibilityScope = KBVisibilityScope.normalized(dto.visibilityScope)
                        created.visibilityMemberIds = dto.visibilityMemberIds ?? []
                        
                        created.updatedAt = remoteUpdatedAt
                        if let ub = dto.updatedBy, !ub.isEmpty {
                            created.updatedBy = ub
                        }
                        if let cb = dto.createdBy, !cb.isEmpty {
                            created.createdBy = cb
                        }
                        
                        created.syncState = .synced
                        created.lastSyncError = nil
                        
                        KBLog.sync.kbDebug("[todo][inbound][\(batch)] CREATED -> \(todoSummary(created))")
                    }
                    
                case .remove(let id):
                    // NOTE: if Firestore query filters out deleted docs,
                    // a remote soft-delete can arrive as `.remove`.
                    KBLog.sync.kbDebug("[todo][inbound][\(batch)] CHANGE remove id=\(id)")
                    
                    if let existing = try fetchTodo(id: id, modelContext: modelContext) {
                        KBLog.sync.kbInfo("[todo][inbound][\(batch)] remove -> HARD DELETE local=\(todoSummary(existing))")
                        TodoReminderService.cancel(todoId: existing.id)
                        modelContext.delete(existing)
                        KBLog.sync.kbDebug("[todo][inbound][\(batch)] hard deleted id=\(id)")
                    } else {
                        KBLog.sync.kbDebug("[todo][inbound][\(batch)] remove for missing id=\(id)")
                    }
                }
            }
            
            do {
                try modelContext.save()
                // Nudge SwiftData: senza questo, un `@Query` in una view già
                // visibile a volte non si accorge subito di un INSERT arrivato
                // dal listener realtime (gli update su oggetti già tracciati
                // invece propagano sempre all'istante). Costringe il context a
                // processare le modifiche pendenti così le view che osservano
                // @Query si aggiornano senza dover uscire e rientrare.
                modelContext.processPendingChanges()
                KBLog.sync.kbInfo("[todo][inbound][\(batch)] SAVE OK")
            } catch {
                KBLog.sync.kbError("[todo][inbound][\(batch)] SAVE FAIL err=\(String(describing: error))")
            }

        } catch {
            KBLog.sync.kbError("[todo][inbound][\(batch)] APPLY FAIL err=\(String(describing: error))")
        }
    }


    private func fetchTodo(id: String, modelContext: ModelContext) throws -> KBTodoItem? {
        let pid = id
        let desc = FetchDescriptor<KBTodoItem>(predicate: #Predicate { $0.id == pid })
        return try modelContext.fetch(desc).first
    }
    
    private func fetchOrCreateTodo(
        id: String,
        familyId: String,
        childId: String,
        listId: String?,
        modelContext: ModelContext
    ) throws -> KBTodoItem {
        
        if let existing = try fetchTodo(id: id, modelContext: modelContext) {
            return existing
        }
        
        let now = Date()
        
        let todo = KBTodoItem(
            id: id,
            familyId: familyId,
            childId: childId,
            title: "",
            listId: listId,
            notes: nil,
            dueAt: nil,
            isDone: false,
            doneAt: nil,
            doneBy: nil,
            updatedBy: "remote",
            createdAt: now,
            updatedAt: .distantPast,
            isDeleted: false
        )
        
        todo.syncState = .synced
        todo.lastSyncError = nil
        
        modelContext.insert(todo)
        return todo
    }
}

// MARK: - Remote incremental fetch (same file => can access private db)

extension TodoRemoteStore {
    /// Fetches todos updated after a given date (server-side filter on updatedAt).
    ///
    /// Notes:
    /// - Uses `Timestamp(date: since)` comparison.
    /// - Decodes documents into `TodoRemoteDTO`.
    func fetchTodosUpdatedSince(familyId: String, childId: String, since: Date) async throws -> [TodoRemoteDTO] {
        let snap = try await db.collection("families")
            .document(familyId)
            .collection("todos")
            .whereField("updatedAt", isGreaterThanOrEqualTo: Timestamp(date: since))
            .getDocuments()
        return snap.documents.map { doc in
            let data = SectionCrypto.read(doc, .todos)
            let listId = data["listId"] as? String
            
            return TodoRemoteDTO(
                id: doc.documentID,
                familyId: familyId,
                childId: data["childId"] as? String ?? "",
                title: data["title"] as? String ?? "",
                listId: listId,
                isDone: data["isDone"] as? Bool ?? false,
                isDeleted: data["isDeleted"] as? Bool ?? false,
                notes: data["notes"] as? String,
                dueAt: (data["dueAt"] as? Timestamp)?.dateValue(),
                dueHasTime: data["dueHasTime"] as? Bool,
                doneAt: (data["doneAt"] as? Timestamp)?.dateValue(),
                doneBy: data["doneBy"] as? String,
                updatedAt: (data["updatedAt"] as? Timestamp)?.dateValue(),
                updatedBy: data["updatedBy"] as? String,
                assignedTo: data["assignedTo"] as? String,
                createdBy: data["createdBy"] as? String,
                priority: data["priority"] as? Int,
                visibilityScope: data["visibilityScope"] as? String,
                visibilityMemberIds: data["visibilityMemberIds"] as? [String],
                assignedExternalName: data["assignedExternalName"] as? String
            )
        }
    }
}

extension SyncCenter {
    
    /// Internal subject used to notify UI or view models that documents changed for a family.
    private static var _docsChanged = PassthroughSubject<String, Never>()
    
    /// Public publisher for document changes.
    var docsChanged: AnyPublisher<String, Never> {
        Self._docsChanged.eraseToAnyPublisher()
    }
    
    /// Emits a document-changed signal for a family.
    func emitDocsChanged(familyId: String) {
        KBLog.sync.kbDebug("emitDocsChanged familyId=\(familyId)")
        Self._docsChanged.send(familyId)
    }
    
    // MARK: - Member revocation publisher
    
    /// Emitted when the current user is removed or revoked from a family.
    /// Payload is the familyId from which the user was removed.
    private static var _currentUserRevoked = PassthroughSubject<String, Never>()
    
    /// Publisher that fires when the current user is removed/revoked from a family.
    /// Observe this in views to trigger automatic sign-out from the family.
    var currentUserRevoked: AnyPublisher<String, Never> {
        Self._currentUserRevoked.eraseToAnyPublisher()
    }

    /// Emesso quando un PERMISSION_DENIED è stato riconosciuto come fisiologico
    /// (creazione/join appena avvenuti) e i listener family-scoped, morti per
    /// quell'errore, vanno riavviati. Payload: familyId da riagganciare.
    private static var _familyRealtimeNeedsRestart = PassthroughSubject<String, Never>()

    var familyRealtimeNeedsRestart: AnyPublisher<String, Never> {
        Self._familyRealtimeNeedsRestart.eraseToAnyPublisher()
    }
}
