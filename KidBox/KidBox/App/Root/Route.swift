//
//  Route.swift
//  KidBox
//
//  Created by vscocca on 04/02/26.
//

import Foundation
import SwiftData

/// Represents a navigation destination in KidBox.
///
/// Routes are resolved by `AppCoordinator` and used by the root `NavigationStack`.
/// This enum defines all high-level screens reachable in the app.
///
/// - Note: Routes are intentionally coarse-grained; feature-specific sub-flows
///   can be handled by dedicated coordinators later.

enum TodoSmartKind: String, Codable, Hashable {
    case today
    case all
    case assignedToMe
    case completed
    case notAssignedToMe
    case notCompleted
}

import Foundation

enum Route: Hashable {
    case home
    case today
    case calendar(familyId: String, highlightEventId: String? = nil)
    case todo
    case settings
    /// Impostazioni → Alexa, raggiungibile anche dall'invito nella lista
    /// della spesa e nei to-do.
    case alexaSettings
    case supportChat

    case profile
    case familySettings
    case inviteCode
    case joinFamily
    case chat
    case shoppingList(familyId: String)
    case familyLocation(familyId: String)
    case geofenceList(familyId: String)
    case todoList(familyId: String, childId: String, listId: String)
    case document
    case documentsHome
    case documentsCategory(familyId: String, categoryId: String, title: String)
    case todoSmart(familyId: String, childId: String, kind: TodoSmartKind)
    case editChild(familyId: String, childId: String)
    
    case setupFamily               // create
    case editFamily(familyId: String, childId: String) // edit
    
    /// MARK: - Pediatria
    case pediatricChildSelector(familyId: String)
    case pediatricHome(familyId: String, childId: String)
    case pediatricMedicalRecord(familyId: String, childId: String)
    case appleHealthApp(familyId: String, childId: String)
    case pediatricVisits(familyId: String, childId: String)
    case pediatricVisitDetail(familyId: String, childId: String, visitId: String)
    case pediatricVaccines(familyId: String, childId: String)
    case pediatricTreatments(familyId: String, childId: String)
    case pediatricTreatmentDetail(familyId: String, childId: String, treatmentId: String)
    case pediatricExams(familyId: String, childId: String)
    case examDetail(familyId: String, childId: String, examId: String)
    case pediatricTimeline(familyId: String, childId: String)
    case pediatricClinicalRecord(familyId: String, childId: String)
    case pediatricMealPlan(familyId: String, childId: String)
    case pediatricFitnessPlan(familyId: String, childId: String)
    case bloodPressure(familyId: String, childId: String, startSession: Bool = false)
    
    // MARK: - Note
    case notesHome(familyId: String)
    case noteDetail(familyId: String, noteId: String, isNewNote: Bool = false)
    
    // MARK: - Foto e video
    case familyPhotos(familyId: String)
    case photoAlbumDetail(familyId: String, albumId: String, albumTitle: String, isTripAlbum: Bool = false)
    
    case askExpert

    /// Le Notizie come schermata: su iPhone e iPad sono una radice della barra
    /// in basso (`AppCoordinator.rootTab`), sul Mac una voce della barra laterale.
    case news(familyId: String)
    /// Le notizie salvate col segnalibro: di chi le salva, non della famiglia.
    case newsSaved

    /// Farmacie di turno (Pro e Max): fonte ufficiale letta dal codice.
    case pharmacies(familyId: String)

    /// Lavoro: buste paga e contratti di un adulto (Pro e Max).
    case workHome(familyId: String)

    // MARK: - Spese
    /// `highlightExpenseId`: spesa arrivata da notifica, che la home apre
    /// appena la sincronizzazione la porta in locale.
    case expensesHome(familyId: String, highlightExpenseId: String?)
    case expenseDetail(familyId: String, expenseId: String)

    // MARK: - Wallet
    case walletHome(familyId: String)
    case walletTicketDetail(familyId: String, ticketId: String)
    case walletDocumentDetail(familyId: String, documentId: String)
    case loyaltyCardDetail(familyId: String, cardId: String)
    case paymentCardDetail(familyId: String, cardId: String)

    // MARK: - Password
    case passwordsHome(familyId: String)
    case passwordsSecurity(familyId: String)
    case passwordDetail(familyId: String, entryId: String)

    // MARK: - Animali
    case petsHome(familyId: String)
    case petDetail(familyId: String, petId: String)
    case petEventDetail(familyId: String, petId: String, eventId: String)

    // MARK: - Casa
    case homeItemsHome(familyId: String)
    case homeItemDetail(familyId: String, itemId: String)
    case housePaymentDetail(familyId: String, paymentId: String)

    // MARK: - Garage
    case vehiclesHome(familyId: String)
    case vehicleDetail(familyId: String, vehicleId: String)
    case vehicleEventsList(familyId: String, vehicleId: String)
    case vehicleEventDetail(familyId: String, vehicleId: String, eventId: String)

    // MARK: - Viaggi
    case travelList(familyId: String)
    case travelAllTrips(familyId: String)
    case travelTripDetail(familyId: String, tripId: String)
    case travelDiscover(familyId: String)
    case travelDestinationDetail(familyId: String, destinationId: String)
}
