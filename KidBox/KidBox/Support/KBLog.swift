//
//  KBLog.swift
//  KidBox
//
//  Created by vscocca on 04/02/26.
//

import Foundation
import OSLog

/// Centralized logging facility for KidBox.
///
/// Uses `os.Logger` with a shared subsystem and category-based loggers.
/// Logs are structured, filterable in Console.app, and privacy-aware.
///
/// - Important: Mai titoli, nomi, testi, importi o email dell'utente nei
///   messaggi, a nessun livello: il file di log sale su Firestore con i crash
///   e scavalcherebbe la cifratura di famiglia. Solo id, conteggi, stati.
enum KBLog {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "it.vittorioscocca.kidbox"

    static let app = KBLoggingLogger(category: "app", subsystem: subsystem)
    static let navigation = KBLoggingLogger(category: "navigation", subsystem: subsystem)
    static let data = KBLoggingLogger(category: "data", subsystem: subsystem)
    static let persistence = KBLoggingLogger(category: "persistence", subsystem: subsystem)
    static let sync = KBLoggingLogger(category: "sync", subsystem: subsystem)
    static let home = KBLoggingLogger(category: "home", subsystem: subsystem)
    static let routine = KBLoggingLogger(category: "routine", subsystem: subsystem)
    static let calendar = KBLoggingLogger(category: "calendar", subsystem: subsystem)
    static let todo = KBLoggingLogger(category: "todo", subsystem: subsystem)
    static let auth = KBLoggingLogger(category: "auth", subsystem: subsystem)
    static let storage = KBLoggingLogger(category: "storage", subsystem: subsystem)
    static let ui = KBLoggingLogger(category: "ui", subsystem: subsystem)
    static let settings = KBLoggingLogger(category: "settings", subsystem: subsystem)
    static let crypto = KBLoggingLogger(category: "crypto", subsystem: subsystem)
    static let security = KBLoggingLogger(category: "security", subsystem: subsystem)
    static let ai = KBLoggingLogger(category: "ai", subsystem: subsystem)
}

/// Logger con categoria nota per OSLog e file di supporto.
struct KBLoggingLogger: Sendable {
    private let osLogger: Logger
    let category: String

    init(category: String, subsystem: String) {
        self.category = category
        self.osLogger = Logger(subsystem: subsystem, category: category)
    }

    /// Il livello debug va nel file solo nelle build Debug (dal 01/12/2026).
    /// Il file finisce nel backup e, a ogni crash, in `crash_reports` su
    /// Firestore: in Release ci restano info, warning, errori e crash.
    /// Nessun livello deve comunque contenere titoli, nomi, testi o importi
    /// dell'utente (MASVS-STORAGE-2): si loggano id e conteggi.
    #if DEBUG
    static let debugToFile = true
    #else
    static let debugToFile = false
    #endif

    nonisolated func kbDebug(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        let filename = file.split(separator: "/").last.map(String.init) ?? file
        osLogger.debug("[\(filename):\(function):\(line)] \(message)")
        if writeToFile && Self.debugToFile {
            KBFileLogger.shared.append(
                level: .debug,
                category: category,
                message: message,
                file: file,
                function: function,
                line: line
            )
        }
    }

    nonisolated func kbInfo(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        let filename = file.split(separator: "/").last.map(String.init) ?? file
        osLogger.info("[\(filename):\(function):\(line)] \(message)")
        if writeToFile {
            KBFileLogger.shared.append(
                level: .info,
                category: category,
                message: message,
                file: file,
                function: function,
                line: line
            )
        }
    }

    nonisolated func kbWarning(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        let filename = file.split(separator: "/").last.map(String.init) ?? file
        osLogger.warning("[\(filename):\(function):\(line)] \(message)")
        if writeToFile {
            KBFileLogger.shared.append(
                level: .warning,
                category: category,
                message: message,
                file: file,
                function: function,
                line: line
            )
        }
    }

    nonisolated func kbError(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        let filename = file.split(separator: "/").last.map(String.init) ?? file
        osLogger.error("[\(filename):\(function):\(line)] \(message)")
        if writeToFile {
            KBFileLogger.shared.append(
                level: .error,
                category: category,
                message: message,
                file: file,
                function: function,
                line: line
            )
        }
    }

    nonisolated func kbCrash(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        let filename = file.split(separator: "/").last.map(String.init) ?? file
        osLogger.fault("[\(filename):\(function):\(line)] \(message)")
        if writeToFile {
            KBFileLogger.shared.append(
                level: .crash,
                category: category,
                message: message,
                file: file,
                function: function,
                line: line
            )
        }
    }
}

// MARK: - Legacy Logger extensions (redirect to app category)

extension Logger {

    nonisolated func kbDebug(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        KBLog.app.kbDebug(message, file: file, function: function, line: line, writeToFile: writeToFile)
    }

    nonisolated func kbInfo(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        KBLog.app.kbInfo(message, file: file, function: function, line: line, writeToFile: writeToFile)
    }

    nonisolated func kbWarning(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        KBLog.app.kbWarning(message, file: file, function: function, line: line, writeToFile: writeToFile)
    }

    nonisolated func kbError(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        KBLog.app.kbError(message, file: file, function: function, line: line, writeToFile: writeToFile)
    }

    nonisolated func kbCrash(
        _ message: String,
        file: String = #fileID,
        function: String = #function,
        line: Int = #line,
        writeToFile: Bool = true
    ) {
        KBLog.app.kbCrash(message, file: file, function: function, line: line, writeToFile: writeToFile)
    }
}

// MARK: - Forme da log (dal 01/12/2026, MASVS-STORAGE-2)

extension URL {
    /// Come scrivere un URL in un log senza portarci contenuti: per un file
    /// solo l'estensione (il nome lo sceglie l'utente: «referto_Marco.pdf»),
    /// per un URL remoto solo schema e host (query e path possono contenere
    /// codici d'invito, link di login o il token di download di Storage).
    var kbLogName: String {
        if isFileURL {
            return pathExtension.isEmpty ? "file" : "file.\(pathExtension)"
        }
        return "\(scheme ?? "?")://\(host ?? "")/…"
    }
}

extension KBLog {
    /// Nome di file scelto dall'utente, ridotto all'estensione.
    static func fileKind(_ name: String) -> String {
        URL(fileURLWithPath: name).kbLogName
    }
}
