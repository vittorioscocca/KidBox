//
//  NotificationManager.swift
//  KidBox
//
//  Created by vscocca on 10/02/26.
//

//
//  Centralized push notification manager.
//
//  Responsibilities:
//  - Manage notification authorization state
//  - Persist FCM tokens
//  - Handle APNs token bridging
//  - Read/write user notification preferences
//  - Handle deep link routing from push payload
//
//  NOTE:
//  - Runs on MainActor
//  - Avoid logging PII
//

import Foundation
import UserNotifications
import UIKit
import FirebaseAuth
import FirebaseFirestore
import FirebaseMessaging
import Combine


@MainActor
final class NotificationManager: NSObject, ObservableObject {
    
    // MARK: - Singleton
    
    static let shared = NotificationManager()
    
    // MARK: - Published State
    
    /// Current system notification authorization status.
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined
    
    /// Pending deep link triggered by push tap.
    @Published var pendingDeepLink: DeepLink? = nil

    /// Testo briefing da mostrare come primo messaggio in PlanningAIChatView (tap notifica daily/weekly).
    private(set) var pendingPlanningInitialMessage: String?

    // MARK: - Private
    
    private let db = Firestore.firestore()
    private var authStateHandle: AuthStateDidChangeListenerHandle?
    private var observedUid: String?

    override init() {
        super.init()
        observedUid = Auth.auth().currentUser?.uid
        startAuthStateObserver()
    }

    deinit {
        if let handle = authStateHandle {
            Auth.auth().removeStateDidChangeListener(handle)
        }
    }
    
    // MARK: - Deep Link
    
    /// Supported deep links triggered from push notifications.
    enum DeepLink: Equatable {
        case document(familyId: String, docId: String)
        case chat(familyId: String, messageId: String?)
        case familyLocation(familyId: String)
        case todo(familyId: String, childId: String, listId: String, todoId: String)
        /// Richiesta di famiglia («Chi prende Marco?»): nuova o con l'esito.
        case familyRequest(familyId: String, requestId: String)
        case groceryItem(familyId: String, itemId: String)
        case note(familyId: String, noteId: String)
        case calendarEvent(familyId: String, eventId: String)
        case pediatricVisit(familyId: String, childId: String, visitId: String)
        case treatmentReminder(familyId: String, childId: String, treatmentId: String)
        /// Notifica locale promemoria seduta del Piano Fitness.
        case fitnessSession(familyId: String?, childId: String)
        case examReminder(familyId: String, childId: String, examId: String)
        case expense(familyId: String, expenseId: String)
        case walletTicket(familyId: String, ticketId: String)
        /// Nuova carta fedeltà aggiunta da un altro membro.
        case loyaltyCard(familyId: String, cardId: String)
        /// Notifica locale promemoria scadenza veicolo (bollo/assicurazione/revisione/tagliando).
        case vehicle(familyId: String, vehicleId: String)
        /// Notifica locale promemoria scadenza pagamento casa.
        case housePayment(familyId: String, paymentId: String)
        /// Notifica locale promemoria scadenza documento Wallet (Tessera Sanitaria, CI, ecc.).
        case walletDocument(familyId: String, documentId: String)
        /// Notifica locale promemoria richiamo vaccino.
        case vaccine(familyId: String, childId: String, vaccineId: String)
        /// Notifica locale promemoria misurazione della pressione — apre la misurazione guidata.
        case bloodPressure(familyId: String, childId: String)
        /// Notifica locale promemoria scadenza abbonamento — apre il Profilo (sezione Abbonamento).
        case subscriptionExpiring(familyId: String?)
        /// Apre PlanningAIChatView — usato da sintesi settimanale / briefing / health pattern AI.
        /// `familyId` è la famiglia per cui il contenuto è stato generato: serve a switchare
        /// alla famiglia giusta prima di aprire la chat (la chat usa la famiglia attiva).
        case askExpert(familyId: String?)
        /// Notifica locale promemoria scadenza password (T-30 / T-7 / T-1).
        case passwordExpiry(familyId: String, entryId: String)
        /// Notifica locale aggregata dopo scan sicurezza password.
        case passwordSecurity(familyId: String)
        /// Suggerimento generato in locale da `NudgeEngine`. Come il broadcast
        /// porta il proprio testo con sé, ma in più ha una destinazione: il
        /// pulsante primario deve poter aprire la sezione di cui parla.
        case nudge(campaignId: String, title: String, body: String, destination: NudgeDestination?)
        /// Annuncio inviato a mano dalla console admin (`sendBroadcast`).
        /// Non ha una destinazione dentro l'app né una famiglia di riferimento:
        /// il contenuto *è* il messaggio, e viaggia dentro il link stesso.
        case broadcast(id: String, title: String, body: String)
        /// Notifica di un tipo senza destinazione nota: si passa solo alla sua famiglia.
        case family(familyId: String)
    }

    // MARK: - Auth / FCM token ownership

    /// Keeps FCM token ownership aligned with the currently authenticated user.
    /// Without this, after account switch the same iOS device token can remain
    /// stored under the previous user and still receive pushes for old families.
    private func startAuthStateObserver() {
        authStateHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            guard let self else { return }
            let newUid = user?.uid
            Task { @MainActor in
                await self.handleAuthUserChange(newUid: newUid)
            }
        }
    }

    private func handleAuthUserChange(newUid: String?) async {
        let oldUid = observedUid
        guard oldUid != newUid else { return }
        observedUid = newUid

        KBLog.auth.kbInfo("NotificationManager auth change oldUid=\(oldUid ?? "nil") newUid=\(newUid ?? "nil")")

        let currentToken = Messaging.messaging().fcmToken
        if let oldUid, let token = currentToken, !token.isEmpty {
            do {
                try await removeFCMToken(token, forUid: oldUid)
                KBLog.auth.kbInfo("Removed current FCM token from previous user")
            } catch {
                KBLog.auth.kbError("Failed removing old user FCM token: \(error.localizedDescription)")
            }
        }

        // Force token rotation on account switch/logout so old-account delivery stops.
        do {
            try await deleteCurrentFCMToken()
            KBLog.auth.kbInfo("FCM token deleted for account switch")
        } catch {
            KBLog.auth.kbError("FCM token deletion failed on account switch: \(error.localizedDescription)")
        }

        guard newUid != nil else { return }

        do {
            let freshToken = try await requestFCMToken()
            try await persistFCMToken(freshToken)
            KBLog.auth.kbInfo("Fresh FCM token persisted for new user")
        } catch {
            KBLog.auth.kbError("Failed to persist fresh FCM token for new user: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Deep Link Handling
    
    /// Parses FCM payload (o userInfo di notifica locale) e imposta il pending deep link.
    func handleNotificationUserInfo(_ userInfo: [AnyHashable: Any]) {
        KBLog.auth.kbDebug("Handling push userInfo")
        
        let type = userInfo["type"] as? String
        
        if type == "new_document" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let docId = userInfo["docId"] as? String
            else {
                KBLog.auth.kbError("Invalid new_document payload")
                return
            }
            pendingDeepLink = .document(familyId: familyId, docId: docId)
            KBLog.auth.kbInfo("DeepLink set for document")
            
        } else if type == "new_chat_message" || type == "chat_mention" {
            guard let familyId = userInfo["familyId"] as? String else { return }
            let messageId = userInfo["messageId"] as? String
            pendingDeepLink = .chat(familyId: familyId, messageId: messageId)
            
        } else if type == "location_sharing_started" || type == "location_sharing_stopped"
                    || type == "geofenceEvent" {
            // Anche gli avvisi di zona (arrivo/uscita) aprono la mappa della loro
            // famiglia: prima `geofenceEvent` non era gestito e il tap apriva
            // l'app sulla famiglia attiva, anche se l'avviso era di un'altra.
            guard let familyId = userInfo["familyId"] as? String else {
                KBLog.auth.kbError("Invalid location payload (missing familyId)")
                return
            }
            pendingDeepLink = .familyLocation(familyId: familyId)
            KBLog.auth.kbInfo("DeepLink set for familyLocation familyId=\(familyId)")
            
        } else if type == "todo_reminder" || type == "todo_assigned" || type == "todo_reassigned" || type == "todo_due_changed" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let childId  = userInfo["childId"]  as? String,
                let listId   = userInfo["listId"]   as? String,
                let todoId   = userInfo["todoId"]   as? String
            else {
                KBLog.auth.kbError("Invalid todo payload (missing ids)")
                return
            }
            pendingDeepLink = .todo(familyId: familyId, childId: childId, listId: listId, todoId: todoId)
            KBLog.auth.kbInfo("DeepLink set for todo familyId=\(familyId) listId=\(listId) todoId=\(todoId)")
            
        } else if type == FamilyRequestNotificationCategory.typeNew
                    || type == FamilyRequestNotificationCategory.typeResolved {
            guard
                let familyId  = userInfo["familyId"]  as? String,
                let requestId = userInfo["requestId"] as? String
            else {
                KBLog.auth.kbError("Invalid family request payload")
                return
            }
            pendingDeepLink = .familyRequest(familyId: familyId, requestId: requestId)
            KBLog.auth.kbInfo("DeepLink set for familyRequest familyId=\(familyId) requestId=\(requestId)")

        } else if type == "new_grocery_item" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let itemId   = userInfo["itemId"]   as? String
            else {
                KBLog.auth.kbError("Invalid new_grocery_item payload")
                return
            }
            pendingDeepLink = .groceryItem(familyId: familyId, itemId: itemId)
            KBLog.auth.kbInfo("DeepLink set for groceryItem familyId=\(familyId) itemId=\(itemId)")
            
        } else if type == "new_note" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let noteId   = userInfo["noteId"]   as? String
            else {
                KBLog.auth.kbError("Invalid new_note payload")
                return
            }
            pendingDeepLink = .note(familyId: familyId, noteId: noteId)
            KBLog.auth.kbInfo("DeepLink set for note familyId=\(familyId) noteId=\(noteId)")
            
        } else if type == "new_calendar_event" || type == "calendar_event_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let eventId  = userInfo["eventId"]  as? String
            else {
                KBLog.auth.kbError("Invalid calendar event payload type=\(type ?? "nil")")
                return
            }
            pendingDeepLink = .calendarEvent(familyId: familyId, eventId: eventId)
            KBLog.auth.kbInfo("DeepLink set for calendarEvent familyId=\(familyId) eventId=\(eventId)")
            
        } else if type == "visit_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let childId  = userInfo["childId"]  as? String,
                let visitId  = userInfo["visitId"]  as? String
            else {
                KBLog.auth.kbError("Invalid visit_reminder payload")
                return
            }
            pendingDeepLink = .pediatricVisit(familyId: familyId, childId: childId, visitId: visitId)
            KBLog.auth.kbInfo("DeepLink set for pediatricVisit visitId=\(visitId)")
            
        } else if type == "insight_todo_unassigned_due_soon" {
            // Insight del motore proattivo: apre il to-do che nessuno ha preso.
            guard
                let familyId = userInfo["familyId"] as? String,
                let childId  = userInfo["childId"]  as? String,
                let listId   = userInfo["listId"]   as? String,
                let todoId   = userInfo["todoId"]   as? String
            else {
                KBLog.auth.kbError("Invalid insight todo payload")
                return
            }
            pendingDeepLink = .todo(familyId: familyId, childId: childId, listId: listId, todoId: todoId)
            KBLog.auth.kbInfo("DeepLink set for insight todo todoId=\(todoId)")

        } else if type == "insight_treatment_dose_missing" {
            // Insight del motore proattivo: apre la cura con la dose da registrare.
            guard
                let familyId    = userInfo["familyId"]    as? String,
                let childId     = userInfo["childId"]     as? String,
                let treatmentId = userInfo["treatmentId"] as? String
            else {
                KBLog.auth.kbError("Invalid insight treatment payload")
                return
            }
            pendingDeepLink = .treatmentReminder(familyId: familyId, childId: childId, treatmentId: treatmentId)
            KBLog.auth.kbInfo("DeepLink set for insight treatment treatmentId=\(treatmentId)")

        } else if type == "treatment_reminder" {
            guard
                let familyId    = userInfo["familyId"]    as? String,
                let childId     = userInfo["childId"]     as? String,
                let treatmentId = userInfo["treatmentId"] as? String
            else {
                KBLog.auth.kbError("Invalid treatment_reminder payload")
                return
            }
            pendingDeepLink = .treatmentReminder(familyId: familyId, childId: childId, treatmentId: treatmentId)
            KBLog.auth.kbInfo("DeepLink set for treatmentReminder treatmentId=\(treatmentId)")
            
        } else if type == "fitness_session_reminder" {
            guard let childId = userInfo["childId"] as? String else {
                KBLog.auth.kbError("Invalid fitness_session_reminder payload")
                return
            }
            pendingDeepLink = .fitnessSession(
                familyId: userInfo["familyId"] as? String,
                childId: childId
            )
            KBLog.auth.kbInfo("DeepLink set for fitnessSession childId=\(childId)")

        } else if type == "exam_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let childId  = userInfo["childId"]  as? String,
                let examId   = userInfo["examId"]   as? String
            else {
                KBLog.auth.kbError("Invalid exam_reminder payload")
                return
            }
            pendingDeepLink = .examReminder(familyId: familyId, childId: childId, examId: examId)
            KBLog.auth.kbInfo("DeepLink set for examReminder examId=\(examId)")
            
        } else if type == "vehicle_deadline_reminder" {
            guard
                let familyId  = userInfo["familyId"]  as? String,
                let vehicleId = userInfo["vehicleId"] as? String
            else {
                KBLog.auth.kbError("Invalid vehicle_deadline_reminder payload")
                return
            }
            pendingDeepLink = .vehicle(familyId: familyId, vehicleId: vehicleId)
            KBLog.auth.kbInfo("DeepLink set for vehicle vehicleId=\(vehicleId)")

        } else if type == "house_payment_reminder" || type == "insight_house_payment_due" {
            guard
                let familyId  = userInfo["familyId"]  as? String,
                let paymentId = userInfo["paymentId"] as? String
            else {
                KBLog.auth.kbError("Invalid house_payment_reminder payload")
                return
            }
            pendingDeepLink = .housePayment(familyId: familyId, paymentId: paymentId)
            KBLog.auth.kbInfo("DeepLink set for housePayment paymentId=\(paymentId)")

        } else if type == "wallet_document_reminder" {
            guard
                let familyId   = userInfo["familyId"]   as? String,
                let documentId = userInfo["documentId"] as? String
            else {
                KBLog.auth.kbError("Invalid wallet_document_reminder payload")
                return
            }
            pendingDeepLink = .walletDocument(familyId: familyId, documentId: documentId)
            KBLog.auth.kbInfo("DeepLink set for walletDocument documentId=\(documentId)")

        } else if type == "vaccine_reminder" {
            guard
                let familyId  = userInfo["familyId"]  as? String,
                let childId   = userInfo["childId"]   as? String,
                let vaccineId = userInfo["vaccineId"] as? String
            else {
                KBLog.auth.kbError("Invalid vaccine_reminder payload")
                return
            }
            pendingDeepLink = .vaccine(familyId: familyId, childId: childId, vaccineId: vaccineId)
            KBLog.auth.kbInfo("DeepLink set for vaccine vaccineId=\(vaccineId)")

        } else if type == "bp_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let childId  = userInfo["childId"]  as? String
            else {
                KBLog.auth.kbError("Invalid bp_reminder payload")
                return
            }
            pendingDeepLink = .bloodPressure(familyId: familyId, childId: childId)
            KBLog.auth.kbInfo("DeepLink set for bloodPressure childId=\(childId)")

        } else if type == "subscription_expiring" {
            let familyId = userInfo["familyId"] as? String
            pendingDeepLink = .subscriptionExpiring(familyId: (familyId?.isEmpty == false) ? familyId : nil)
            KBLog.auth.kbInfo("DeepLink set for subscriptionExpiring")

        } else if type == "new_expense" {
            guard
                let familyId  = userInfo["familyId"]  as? String,
                let expenseId = userInfo["expenseId"] as? String
            else {
                KBLog.auth.kbError("Invalid new_expense payload")
                return
            }
            pendingDeepLink = .expense(familyId: familyId, expenseId: expenseId)
            KBLog.auth.kbInfo("DeepLink set for expense familyId=\(familyId) expenseId=\(expenseId)")
            
        } else if type == "weekly_summary" {
            pendingPlanningInitialMessage = (userInfo["fullText"] as? String)
                ?? WeeklySummaryService.shared.lastSummaryText
            pendingDeepLink = .askExpert(familyId: userInfo["familyId"] as? String)
            KBLog.auth.kbInfo("DeepLink set for weeklySummary → askExpert familyId=\(userInfo["familyId"] as? String ?? "nil")")

        } else if type == "daily_briefing" {
            pendingPlanningInitialMessage = (userInfo["fullText"] as? String)
                ?? DailyBriefingService.shared.lastBriefingText
            pendingDeepLink = .askExpert(familyId: userInfo["familyId"] as? String)
            KBLog.auth.kbInfo("DeepLink set for dailyBriefing → askExpert familyId=\(userInfo["familyId"] as? String ?? "nil")")
            AppAnalytics.aiBriefingReceived()

        } else if type == "health_pattern" {
            pendingPlanningInitialMessage = (userInfo["fullText"] as? String)
                ?? HealthPatternAnalyzerService.shared.lastInsightText
            pendingDeepLink = .askExpert(familyId: userInfo["familyId"] as? String)
            KBLog.auth.kbInfo("DeepLink set for healthPattern → askExpert familyId=\(userInfo["familyId"] as? String ?? "nil")")

        } else if type == "new_wallet_ticket" || type == "wallet_ticket_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let ticketId = userInfo["ticketId"] as? String
            else {
                KBLog.auth.kbError("Invalid wallet ticket payload (missing ids)")
                return
            }
            pendingDeepLink = .walletTicket(familyId: familyId, ticketId: ticketId)
            KBLog.auth.kbInfo("DeepLink set for walletTicket familyId=\(familyId) ticketId=\(ticketId)")

        } else if type == "new_loyalty_card" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let cardId   = userInfo["cardId"]   as? String
            else {
                KBLog.auth.kbError("Invalid new_loyalty_card payload")
                return
            }
            pendingDeepLink = .loyaltyCard(familyId: familyId, cardId: cardId)
            KBLog.auth.kbInfo("DeepLink set for loyaltyCard familyId=\(familyId) cardId=\(cardId)")

        } else if type == "password_expiry_reminder" {
            guard
                let familyId = userInfo["familyId"] as? String,
                let entryId = userInfo["entryId"] as? String
            else {
                KBLog.auth.kbError("Invalid password_expiry_reminder payload")
                return
            }
            pendingDeepLink = .passwordExpiry(familyId: familyId, entryId: entryId)
            KBLog.auth.kbInfo("DeepLink set for passwordExpiry entryId=\(entryId)")
        } else if type == "password_security_summary" {
            guard let familyId = userInfo["familyId"] as? String else {
                KBLog.auth.kbError("Invalid password_security_summary payload")
                return
            }
            pendingDeepLink = .passwordSecurity(familyId: familyId)
            KBLog.auth.kbInfo("DeepLink set for passwordSecurity familyId=\(familyId)")

        } else if type == "pro_trial" {
            // Promemoria e fine della prova Pro (functions/proTrial.js): si apre
            // la sezione Abbonamento, come per la scadenza di un abbonamento.
            pendingDeepLink = .subscriptionExpiring(familyId: userInfo["familyId"] as? String)
            KBLog.auth.kbInfo("DeepLink set for pro_trial stage=\(userInfo["stage"] as? String ?? "?")")

        } else if type == "broadcast" {
            // `title` / `body` arrivano dal payload `data`, non da `aps.alert`:
            // il server li duplica lì apposta, perché la copia in `aps` iOS la
            // può troncare e ne cambia la forma (String o dizionario) a seconda
            // che ci sia o meno la localizzazione.
            let title = (userInfo["title"] as? String) ?? ""
            let body  = (userInfo["body"]  as? String) ?? ""
            guard !body.isEmpty else {
                KBLog.auth.kbError("Invalid broadcast payload (body vuoto)")
                return
            }
            let id = (userInfo["broadcastId"] as? String) ?? UUID().uuidString
            pendingDeepLink = .broadcast(id: id, title: title, body: body)
            KBLog.auth.kbInfo("DeepLink set for broadcast id=\(id)")

        } else if type == "nudge" {
            let title = (userInfo["title"] as? String) ?? ""
            let body = (userInfo["body"] as? String) ?? ""
            let campaignId = (userInfo["campaignId"] as? String) ?? ""
            guard !body.isEmpty, !campaignId.isEmpty else {
                KBLog.auth.kbError("Invalid nudge payload")
                return
            }
            // Destinazione sconosciuta (catalogo remoto più recente dell'app):
            // il messaggio si apre lo stesso, senza pulsante di azione. Meglio
            // informativo che assente.
            let destination = (userInfo["destination"] as? String)
                .flatMap { NudgeDestination(rawValue: $0) }
            pendingDeepLink = .nudge(
                campaignId: campaignId, title: title, body: body, destination: destination)
            KBLog.auth.kbInfo("DeepLink set for nudge campaignId=\(campaignId)")

        } else if let familyId = userInfo["familyId"] as? String, !familyId.isEmpty {
            // Tipo che questa versione non conosce (aggiunto dopo sul server) ma
            // che dice di quale famiglia parla: almeno si apre quella famiglia,
            // invece di restare su quella attiva.
            pendingDeepLink = .family(familyId: familyId)
            KBLog.auth.kbInfo("DeepLink fallback: family switch only type=\(type ?? "nil") familyId=\(familyId)")
        }
    }
    
    func fetchNotifyOnTodoAssignedPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnTodoAssigned"] as? Bool {
                return v
            }
            return true
        } catch {
            return true
        }
    }
    
    func setNotifyOnTodoAssigned(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnTodoAssigned": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }
    
    // MARK: - Shopping notification preference
    
    func fetchNotifyOnNewGroceryItemPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewGroceryItem"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }
    
    func setNotifyOnNewGroceryItem(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewGroceryItem": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }
    
    // MARK: - Notes notification preference
    
    func fetchNotifyOnNewNotePreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewNote"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }
    
    func setNotifyOnNewNote(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewNote": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }
    
    
    // MARK: - Expense notification preference
    
    func fetchNotifyOnNewExpensePreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewExpense"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }
    
    func setNotifyOnNewExpense(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewExpense": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }
    
    func fetchNotifyOnNewCalendarEventPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewCalendarEvent"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }
    
    func setNotifyOnNewCalendarEvent(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewCalendarEvent": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }

    // MARK: - Wallet notification preferences

    /// "Nuovo biglietto Wallet aggiunto": push triggerata dalla CF
    /// `notifyNewWalletTicket`. Default ON.
    func fetchNotifyOnNewWalletTicketPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewWalletTicket"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }

    func setNotifyOnNewWalletTicket(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }

        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewWalletTicket": enabled]
        ], merge: true)

        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }

    /// Promemoria Wallet (T-24h, T-2h, ecc.) — sia push (CF schedulata
    /// `notifyUpcomingWalletTickets`) sia notifiche locali schedulate da
    /// `WalletReminderService`. Default ON.
    func fetchNotifyOnWalletReminderPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnWalletReminder"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }

    func setNotifyOnWalletReminder(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }

        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnWalletReminder": enabled]
        ], merge: true)

        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }

    /// Preferenza "Notifiche documenti", separata da quella del Wallet.
    ///
    /// Le due erano lo stesso interruttore, e chi spegneva i biglietti si
    /// ritrovava muti anche i documenti. Se il campo non c'è, il server ricade
    /// su `notifyOnWallet`, così una scelta già espressa non viene tradita:
    /// qui invece il default è ON, perché questa schermata scrive sempre il
    /// campo nuovo appena la si tocca.
    func fetchNotifyOnNewDocumentPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            guard let prefs = snap.get("notificationPrefs") as? [String: Any] else { return true }
            if let v = prefs["notifyOnNewDocument"] as? Bool { return v }
            // Stessa ricaduta del server, altrimenti il toggle mostrerebbe
            // "acceso" a chi ha i documenti ancora silenziati da `notifyOnWallet`.
            if let legacy = prefs["notifyOnWallet"] as? Bool { return legacy }
            return true
        } catch {
            return true
        }
    }

    func setNotifyOnNewDocument(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }

        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewDocument": enabled]
        ], merge: true)

        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }

    /// Preferenza "Notifiche Wallet": biglietti e carte fedeltà. I documenti
    /// hanno il loro toggle (`notifyOnNewDocument`) e non passano più di qui.
    /// Default ON.
    func fetchNotifyOnWalletPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnWallet"] as? Bool {
                return v
            }
            return true   // default ON
        } catch {
            return true
        }
    }

    func setNotifyOnWallet(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }

        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnWallet": enabled]
        ], merge: true)

        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }

    // MARK: - Interruttore di questo dispositivo

    /// Chiave locale della scelta, **per uid**.
    ///
    /// Per uid e non per dispositivo e basta: se su questo telefono si logga un
    /// altro membro della famiglia, deve partire dalle proprie notifiche,
    /// accese, non ereditare lo spegnimento di chi c'era prima.
    private static func pushEnabledKey(_ uid: String) -> String {
        "kb_pushEnabled_\(uid)"
    }

    /// `true` se questo dispositivo riceve notifiche per l'utente loggato.
    ///
    /// La scelta è della coppia account+dispositivo: lo stesso utente può
    /// volerle spente sul tablet e accese sul telefono. Per il server la fonte
    /// di verità è `fcmTokens/{token}.enabled`; qui in locale se ne tiene una
    /// copia perché il token ruota (reinstallazione, ripristino, cambio
    /// account) e con lui sparirebbe la scelta, riaccendendo le notifiche da
    /// sole e in silenzio. Mai scritta = accese, come ogni altra preferenza.
    func isPushEnabledOnThisDevice() -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        // `bool(forKey:)` non distingue "mai scritta" da "false".
        return UserDefaults.standard.object(forKey: Self.pushEnabledKey(uid)) as? Bool ?? true
    }

    /// L'ordine delle due scritture non è indifferente: un fallimento non deve
    /// lasciare la copia locale che dice una cosa e il documento del token
    /// un'altra, perché è la copia locale a riscriverlo a ogni avvio — e
    /// vincerebbe lei, in silenzio.
    func setPushEnabledOnThisDevice(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let key = Self.pushEnabledKey(uid)
        let previous = isPushEnabledOnThisDevice()

        if enabled {
            // Accendendo il locale va PRIMA: è `persistFCMToken`, in fondo al
            // giro di `enable...`, a rileggerlo per scrivere il campo.
            UserDefaults.standard.set(true, forKey: key)
            do {
                // Giro completo: permesso di sistema e token di QUESTO
                // dispositivo, che potrebbe non averne mai registrato uno — o
                // averlo perso.
                try await enablePushNotificationsForCurrentUser()
            } catch {
                UserDefaults.standard.set(previous, forKey: key)
                throw error
            }
            return
        }

        // Spegnendo, il token NON si cancella: dice dove consegnare, non se.
        // Basta marcarlo, e a tacere pensa il server. Il locale va DOPO, così
        // se la scrittura fallisce resta acceso com'era e il toggle può dire
        // la verità.
        if let token = Messaging.messaging().fcmToken, !token.isEmpty {
            try await db.collection("users").document(uid)
                .collection("fcmTokens").document(token)
                .setData(["enabled": false], merge: true)
        }
        UserDefaults.standard.set(false, forKey: key)
        KBLog.auth.kbInfo("Push disabilitate su questo dispositivo")
    }

    // MARK: - Existing preferences (unchanged)
    
    /// Clears current deep link after navigation is handled.
    func consumeDeepLink() {
        KBLog.auth.kbDebug("Consuming deep link")
        pendingDeepLink = nil
    }

    /// Restituisce e azzera il briefing da iniettare in PlanningAIChatView.
    func takePendingPlanningInitialMessage() -> String? {
        defer { pendingPlanningInitialMessage = nil }
        let trimmed = pendingPlanningInitialMessage?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
    
    /// Imposta direttamente un deep link (es. da notifiche locali).
    /// Usato dall'AppDelegate dopo aver letto lo userInfo della notifica locale.
    func setDeepLink(_ link: DeepLink) {
        pendingDeepLink = link
    }
    
    // MARK: - Authorization
    
    func refreshAuthorizationStatus() async {
        KBLog.auth.kbDebug("Refreshing authorization status")
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }
    
    // MARK: - Preferences (existing)
    
    func fetchNotifyOnNewMessagesPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return true }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnNewMessages"] as? Bool {
                return v
            }
            return true
        } catch {
            return true
        }
    }
    
    func setNotifyOnNewMessages(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnNewMessages": enabled]
        ], merge: true)
    }
    
    func fetchNotifyOnLocationSharingPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return false }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["notifyOnLocationSharing"] as? Bool {
                return v
            }
            // Assente = attiva: stessa regola del server.
            return true
        } catch {
            return false
        }
    }
    
    func setNotifyOnLocationSharing(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["notifyOnLocationSharing": enabled]
        ], merge: true)
        
        if enabled {
            try await enablePushNotificationsForCurrentUser()
        }
    }
    
    // MARK: - APNs
    
    func handleAPNSToken(_ deviceToken: Data) async {
        KBLog.auth.kbDebug("Handling APNs token")
        
        Messaging.messaging().apnsToken = deviceToken
        
        if let fcm = Messaging.messaging().fcmToken, !fcm.isEmpty {
            do {
                try await persistFCMToken(fcm)
                KBLog.auth.kbInfo("FCM token persisted after APNs registration")
            } catch {
                KBLog.auth.kbError("Persist FCM after APNs failed: \(error.localizedDescription)")
            }
        }
    }
    
    // MARK: - Enable

    // Non c'è un `disable` gemello, ed è voluto: quando servirà, l'interruttore
    // generale è dell'ACCOUNT come le `notificationPrefs`, quindi non ha niente
    // a che vedere con i token e non va costruito qui.
    //
    // Quello che c'era cancellava TUTTI i documenti in `users/{uid}/fcmTokens`.
    // Non era solo brutale — zittiva anche l'Android dello stesso account —
    // oggi non funzionerebbe proprio: entrambi i client ripersistono il token a
    // ogni avvio (qui via `didReceiveRegistrationToken`, su Android in
    // `startFcmTokenOwnershipObserver`), quindi lo spegnimento durerebbe fino
    // al primo lancio dell'app. Cancellare i token è il modo sbagliato di
    // spegnere le notifiche: i token dicono DOVE consegnare, non SE consegnare.
    //
    // La forma giusta è un campo su `users/{uid}` — gemello delle
    // `notificationPrefs`, stessa regola "assente = attivo" — e un gate
    // server-side in `getTokensForUsers` (functions/index.js), che è l'unico
    // punto da cui passano tutti gli invii: lì un utente spento restituisce
    // zero token e tace su ogni dispositivo, presente e futuro, senza che
    // nessun client debba fare nulla. Un flag locale non basterebbe: non
    // varrebbe per gli altri device e non fermerebbe la consegna, solo la
    // visualizzazione.
    //
    // Resta da decidere, quando si farà, se il generale silenzia anche i
    // broadcast della console (`getTokensForUsers` con `prefField` nullo).

    func enablePushNotificationsForCurrentUser() async throws {
        KBLog.auth.kbDebug("Enabling push notifications")
        
        let center = UNUserNotificationCenter.current()
        let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
        
        await refreshAuthorizationStatus()
        
        guard granted else {
            KBLog.auth.kbError("Notification permission denied")
            throw NSError(domain: "KidBox", code: 1)
        }
        
        UIApplication.shared.registerForRemoteNotifications()
        KBLog.auth.kbInfo("registerForRemoteNotifications called")
        
        try await persistFCMTokenIfAvailable()
    }
    
    // MARK: - Token Persistence
    
    func persistFCMToken(_ token: String) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        let ref = db.collection("users").document(uid)
            .collection("fcmTokens").document(token)
        
        // `enabled` si riscrive a OGNI registrazione, dalla copia locale: il
        // token ruota, e senza questo la scelta di tenere spento il dispositivo
        // sparirebbe con lui, riaccendendo le notifiche in silenzio.
        try await ref.setData([
            "token": token,
            "platform": "ios",
            "enabled": isPushEnabledOnThisDevice(),
            "updatedAt": FieldValue.serverTimestamp()
        ], merge: true)
        
        KBLog.auth.kbDebug("FCM token stored")
        
        // Il token arriva a ogni avvio: è il momento buono per riallineare
        // anche la lingua, così il campo esiste pure per chi non ha mai aperto
        // il selettore o ha cambiato la lingua di sistema fuori dall'app.
        await syncNotificationLanguage()
    }
    
    /// Allinea `users/{uid}.notificationLanguage` alla lingua scelta in app.
    ///
    /// Le push arrivano già renderizzate — è il sistema a mostrarle quando l'app
    /// è killed, senza eseguire codice nostro — quindi a tradurle deve essere il
    /// server, che la lingua del device non può vederla. Questo campo è l'unico
    /// modo che ha per saperla.
    func syncNotificationLanguage() async {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let code = LanguageManager.shared.currentLanguageCode
        do {
            try await db.collection("users").document(uid).setData([
                "notificationLanguage": code
            ], merge: true)
            KBLog.auth.kbDebug("Notification language synced: \(code)")
        } catch {
            // Non è un errore bloccante: senza il campo il server ricade
            // sull'italiano, che è il comportamento storico.
            KBLog.auth.kbError("Sync notification language failed: \(error.localizedDescription)")
        }
    }
    
    func handleFCMToken(_ token: String) async {
        do {
            try await persistFCMToken(token)
        } catch {
            KBLog.auth.kbError("Persist FCM token failed: \(error.localizedDescription)")
        }
    }
    
    private func persistFCMTokenIfAvailable() async throws {
        if let token = Messaging.messaging().fcmToken, !token.isEmpty {
            try await persistFCMToken(token)
        }
    }

    private func removeFCMToken(_ token: String, forUid uid: String) async throws {
        let ref = db.collection("users").document(uid)
            .collection("fcmTokens").document(token)
        try await ref.delete()
    }

    private func requestFCMToken() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            Messaging.messaging().token { token, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let token, !token.isEmpty else {
                    continuation.resume(throwing: NSError(domain: "KidBox", code: 2))
                    return
                }
                continuation.resume(returning: token)
            }
        }
    }

    private func deleteCurrentFCMToken() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Messaging.messaging().deleteToken { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }
}

// MARK: - NotificationManager+AI.swift
//  KidBox
//
//  Estensione di NotificationManager per la preferenza AI.
//  Stesso pattern di notifyOnNewDocs / notifyOnNewNote.
//
//  Firestore path: users/{uid}
//  Campo:          notificationPrefs.aiEnabled  (Bool, default false)
//

extension NotificationManager {
    
    // MARK: - Fetch
    
    func fetchAIEnabledPreference() async -> Bool {
        guard let uid = Auth.auth().currentUser?.uid else { return false }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let prefs = snap.get("notificationPrefs") as? [String: Any],
               let v = prefs["aiEnabled"] as? Bool {
                return v
            }
            return false // default OFF — l'utente deve attivare esplicitamente
        } catch {
            return false
        }
    }
    
    // MARK: - Set
    
    func setAIEnabled(_ enabled: Bool) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        
        try await db.collection("users").document(uid).setData([
            "notificationPrefs": ["aiEnabled": enabled]
        ], merge: true)
        
        KBLog.settings.kbInfo("AI enabled preference saved to Firestore: \(enabled)")
    }

    // MARK: - Health context send preference (chat Salute)

    func fetchHealthContextSendPreference() async -> HealthContextSendPreference {
        guard let uid = Auth.auth().currentUser?.uid else { return .askEachTime }
        do {
            let snap = try await db.collection("users").document(uid).getDocument()
            if let aiPrefs = snap.get("aiPrefs") as? [String: Any],
               let raw = aiPrefs["healthContextSendPreference"] as? String {
                return HealthContextSendPreference.fromFirestoreValue(raw)
            }
            return .askEachTime
        } catch {
            KBLog.settings.kbError("fetchHealthContextSendPreference failed: \(error.localizedDescription)")
            return .askEachTime
        }
    }

    func setHealthContextSendPreference(_ preference: HealthContextSendPreference) async throws {
        guard let uid = Auth.auth().currentUser?.uid else { return }

        try await db.collection("users").document(uid).setData([
            "aiPrefs": [
                "healthContextSendPreference": preference.firestoreValue,
                "healthContextSendPreferenceUpdatedAt": FieldValue.serverTimestamp(),
            ],
        ], merge: true)

        KBLog.settings.kbInfo("healthContextSendPreference saved: \(preference.firestoreValue)")
    }
}

//
//  NotificationManager+WeeklySummary.swift
//  KidBox
//
//  Estensione di NotificationManager per la sintesi settimanale AI.
//  Aggiunge il case `.askExpert` all'enum DeepLink e gestisce il
//  payload `type == "weekly_summary"` in handleNotificationUserInfo.
//
//  INTEGRAZIONE RICHIESTA in NotificationManager.swift:
//  1. Aggiungere `.askExpert` all'enum DeepLink:
//       case askExpert
//  2. Aggiungere il branch `weekly_summary` in handleNotificationUserInfo:
//       } else if type == "weekly_summary" {
//           pendingDeepLink = .askExpert
//           KBLog.auth.kbInfo("DeepLink set for weeklySummary → askExpert")
//       }
//  3. Aggiungere il case in AppCoordinator.handleDeepLink:
//       case .askExpert:
//           navigate(to: .askExpert)
//
//  Il file esistente non viene toccato — queste istruzioni documentano
//  le modifiche manuali da fare.
//

// MARK: - Weekly summary notification preference

extension NotificationManager {
    
    private enum WeeklySummaryPrefKey {
        static let enabled = "kb_weeklySummaryEnabled"
    }
    
    /// Preferenza locale (UserDefaults) per abilitare la sintesi settimanale.
    var weeklySummaryEnabled: Bool {
        get { UserDefaults.standard.object(forKey: WeeklySummaryPrefKey.enabled) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: WeeklySummaryPrefKey.enabled)
            if !newValue {
                // Rimuove la notifica schedulata se l'utente disabilita
                UNUserNotificationCenter.current()
                    .removePendingNotificationRequests(withIdentifiers: ["kb-weekly-summary"])
                KBLog.ai.kbInfo("NotificationManager: weekly summary disabled, notification removed")
            }
        }
    }
}

// MARK: - Password expiry (local reminders T-30 / T-7 / T-1)

extension NotificationManager {

    private static func passwordExpiryIdPrefix(entryId: String) -> String {
        "kb.password.expiry.\(entryId)."
    }

    /// Rimuove tutte le richieste locali KidBox per una voce password (logout / delete / sync).
    func cancelPasswordExpiryNotifications(forEntryId entryId: String) async {
        let center = UNUserNotificationCenter.current()
        let prefix = Self.passwordExpiryIdPrefix(entryId: entryId)
        let pending = await center.pendingNotificationRequests()
        let ids = pending.map(\.identifier).filter { $0.hasPrefix(prefix) }
        guard !ids.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
        KBLog.auth.kbDebug("[PasswordExpiry] cancelled pending count=\(ids.count) entryId=\(entryId)")
    }

    /// Cancella i precedenti e ripianifica fino a tre notifiche locali: **30 / 7 / 1 giorni prima** della scadenza, alle **09:00** (stesso schema di `HousePaymentReminderService` / vaccini).
    func syncPasswordExpiryNotifications(for entry: PasswordEntry) async {
        await cancelPasswordExpiryNotifications(forEntryId: entry.id)

        guard entry.deletedAt == nil,
              let expiry = entry.expiresAt
        else { return }

        let cal = Calendar.current
        if cal.startOfDay(for: expiry) < cal.startOfDay(for: Date()) { return }

        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            KBLog.auth.kbDebug("[PasswordExpiry] not authorized — skip entry=\(entry.id)")
            return
        }

        let titlePlain = (try? entry.decryptTitle())?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Password"
        let displayTitle = titlePlain.isEmpty ? "Password" : titlePlain

        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.locale = kbDeviceLocale()
        let expiryStr = formatter.string(from: expiry)

        for days in [30, 7, 1] {
            guard let fireDate = Self.fireDateNineAM(daysBeforeExpiry: days, expiry: expiry) else { continue }
            guard fireDate > Date().addingTimeInterval(5) else { continue }

            let content = UNMutableNotificationContent()
            content.sound = .default
            content.threadIdentifier = "kidbox.passwords"
            content.userInfo = [
                "type": "password_expiry_reminder",
                "familyId": entry.familyId,
                "entryId": entry.id,
                "daysBefore": days,
            ]
            let bodyKey: String
            switch days {
            case 1: bodyKey = "«%@» scade domani (%@)."
            case 7: bodyKey = "«%@» scade il %@. Mancano 7 giorni."
            default: bodyKey = "«%@» scade il %@. Mancano 30 giorni."
            }
            KBNotificationLocalization.setText(
                on: content,
                titleKey: "Password in scadenza",
                bodyKey: bodyKey,
                bodyArgs: [.text(displayTitle), .text(expiryStr)]
            )

            var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            comps.second = 0
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let identifier = "\(Self.passwordExpiryIdPrefix(entryId: entry.id))d\(days)"
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
            if await KBLocalNotificationBudget.shared.add(request, priority: .deadline) {
                KBLog.auth.kbInfo("[PasswordExpiry] scheduled id=\(identifier) fire=\(fireDate)")
            }
        }
    }

    private static func fireDateNineAM(daysBeforeExpiry: Int, expiry: Date) -> Date? {
        let cal = Calendar.current
        let expiryStart = cal.startOfDay(for: expiry)
        guard let targetDay = cal.date(byAdding: .day, value: -daysBeforeExpiry, to: expiryStart) else { return nil }
        var c = cal.dateComponents([.year, .month, .day], from: targetDay)
        c.hour = 9
        c.minute = 0
        c.second = 0
        return cal.date(from: c)
    }

    /// Notifica locale unica (raggruppata) quando uno scan rileva nuove password compromesse.
    func schedulePasswordSecuritySummaryNotification(familyId: String, newlyCompromised: Int) async {
        guard newlyCompromised > 0 else { return }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { return }

        let id = "kb.password.security.summary.\(familyId)"
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.threadIdentifier = "kidbox.passwords.security"
        content.userInfo = [
            "type": "password_security_summary",
            "familyId": familyId,
            "newlyCompromised": newlyCompromised
        ]
        KBNotificationLocalization.setText(
            on: content,
            titleKey: "Sicurezza password",
            bodyKey: newlyCompromised == 1
                ? "Abbiamo trovato 1 nuova password compromessa."
                : "Abbiamo trovato %@ nuove password compromesse.",
            bodyArgs: newlyCompromised == 1 ? [] : [.text("\(newlyCompromised)")]
        )

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        center.removePendingNotificationRequests(withIdentifiers: [id])
        if await KBLocalNotificationBudget.shared.add(request, priority: .informational) {
            KBLog.auth.kbInfo("[PasswordSecurity] summary notification scheduled newly=\(newlyCompromised)")
        }
    }
}

