//
//  PDFUnlockService.swift
//  KidBox
//
//  Created by vscocca on 25/05/26.
//

import Foundation
import PDFKit
import SwiftData
import OSLog

/// Removes the password protection from a single PDF document, producing a
/// new password-free copy that can be re-uploaded as a separate document.
///
/// Flow:
/// 1. Download & decrypt the source document to a temp URL via `DocumentLocalCache`
/// 2. Open it as a `PDFDocument` and call `unlock(withPassword:)` if locked
/// 3. If the source is encrypted, move its pages into a new document
/// 4. Return the raw bytes; temp files are cleaned up on the way out
///
/// - Note: PDFKit's `unlock(withPassword:)` only succeeds when the supplied
///   password is the user/owner password. It opens the document for reading
///   but does **not** remove the protection: see `unprotectedData(from:)`.
enum PDFUnlockService {

    enum UnlockError: LocalizedError {
        case invalidPDF
        case wrongPassword
        case saveFailed
        case notProtected

        var errorDescription: String? {
            switch self {
            case .invalidPDF:    return "Impossibile leggere il PDF."
            case .wrongPassword: return "Password errata."
            case .saveFailed:    return "Impossibile salvare il PDF sbloccato."
            case .notProtected:  return "Il PDF non è protetto da password."
            }
        }
    }

    // MARK: - Public

    /// Unlocks the given PDF document using `password` and returns the
    /// password-free `Data` blob.
    ///
    /// - Parameters:
    ///   - doc: PDF document to unlock.
    ///   - password: User-supplied password for the PDF.
    ///   - modelContext: Used by `DocumentLocalCache.downloadToLocal`.
    /// - Returns: Raw, password-free PDF `Data`.
    static func unlock(
        doc: KBDocument,
        password: String,
        modelContext: ModelContext
    ) async throws -> Data {
        KBLog.data.kbInfo("PDFUnlockService unlock started docId=\(doc.id)")

        let tempURL = try await DocumentLocalCache.downloadToLocal(doc: doc, modelContext: modelContext)
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            KBLog.data.kbDebug("PDFUnlockService cleanup tempURL=\(tempURL.lastPathComponent)")
        }

        guard let pdf = PDFDocument(url: tempURL) else {
            KBLog.data.kbError("PDFUnlockService invalid PDF url=\(tempURL.lastPathComponent)")
            throw UnlockError.invalidPDF
        }

        if pdf.isLocked {
            // unlock(withPassword:) returns false on wrong password; do not
            // log the password itself for obvious privacy reasons.
            let unlocked = pdf.unlock(withPassword: password)
            if !unlocked {
                KBLog.data.kbError("PDFUnlockService wrong password docId=\(doc.id)")
                throw UnlockError.wrongPassword
            }
            KBLog.data.kbInfo("PDFUnlockService unlocked docId=\(doc.id)")
        } else {
            // Not locked, but it may still be encrypted with an owner password
            // only (limits on printing or copying): same treatment below.
            KBLog.data.kbDebug("PDFUnlockService source not locked, normalizing copy docId=\(doc.id)")
        }

        guard let data = unprotectedData(from: pdf) else {
            KBLog.data.kbError("PDFUnlockService could not build unprotected copy docId=\(doc.id)")
            throw UnlockError.saveFailed
        }

        KBLog.data.kbInfo("PDFUnlockService unlock completed docId=\(doc.id) bytes=\(data.count)")
        return data
    }

    // MARK: - Private

    /// Serializes an already unlocked `source` without any encryption.
    ///
    /// `dataRepresentation()` on an encrypted document **keeps the encryption**,
    /// even after a successful `unlock(withPassword:)`: the file it produces asks
    /// for the same password again. The pages must be copied into a new
    /// `PDFDocument`, which is born unprotected. Text, annotations, links,
    /// rotation and crop box travel with the pages; the bookmarks (outline) do not.
    ///
    /// Returns `nil` rather than a copy that is still protected or incomplete.
    private static func unprotectedData(from source: PDFDocument) -> Data? {
        guard source.isEncrypted else { return source.dataRepresentation() }

        let copy = PDFDocument()
        for index in 0..<source.pageCount {
            guard let page = source.page(at: index)?.copy() as? PDFPage else { return nil }
            copy.insert(page, at: copy.pageCount)
        }
        copy.documentAttributes = source.documentAttributes

        guard let data = copy.dataRepresentation(),
              let check = PDFDocument(data: data),
              !check.isEncrypted,
              check.pageCount == source.pageCount
        else { return nil }
        return data
    }
}
