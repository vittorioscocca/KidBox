//
//  NoteHtmlFastParser.swift
//  KidBox
//
//  Lettura veloce dell'HTML delle note.
//
//  Il parser HTML di `NSAttributedString` passa da WebKit: deve girare sul
//  main thread, la prima volta dopo l'avvio costa oltre un secondo (WebKit si
//  avvia) e poi decine di millisecondi a ogni apertura di una nota lunga —
//  proprio durante l'animazione di ingresso, che quindi scattava.
//
//  Le note però usano un HTML piccolo e prevedibile (quello del sanitizer iOS,
//  di `HtmlCompat` su Android e del contentEditable della web app): paragrafi,
//  `<br>`, grassetto, corsivo, sottolineato, barrato, titoli. Qui lo leggiamo
//  direttamente, in pochi millisecondi, riproducendo le regole di WebKit
//  (spazi che collassano, `<br>` dentro un blocco = U+2028 e l'ultimo `<br>`
//  di un blocco assorbito, spaziatura di 1em sotto i `<p>`), così il testo che
//  ne esce è lo stesso carattere per carattere.
//
//  Appena compare qualcosa fuori da questo insieme (elenchi HTML, tabelle,
//  link, classi, stili sconosciuti, commenti, entità rare) restituisce `nil`
//  e `fromHTML` usa WebKit come prima: mai un risultato «quasi giusto».
//

#if canImport(UIKit)
import UIKit
typealias NoteFastParserFont = UIFont
#else
import AppKit
typealias NoteFastParserFont = NSFont
#endif

enum NoteHtmlFastParser {

    /// - Parameters:
    ///   - base: dimensione del corpo (px del CSS = punti).
    ///   - sizes: dimensioni di h1/h2/h3.
    static func parse(_ html: String,
                      base: CGFloat,
                      sizes: (h1: CGFloat, h2: CGFloat, h3: CGFloat)) -> NSAttributedString? {
        var p = Parser(source: Array(html.utf16), base: base, sizes: sizes)
        return p.run()
    }

    // MARK: - Parser

    private struct Inline {
        var bold: Bool? = nil
        var italic: Bool? = nil
        var underline: Bool? = nil
        var strike: Bool? = nil
    }

    private enum Block { case p, div, h1, h2, h3, h4 }

    private struct Parser {
        let source: [UInt16]
        let base: CGFloat
        let sizes: (h1: CGFloat, h2: CGFloat, h3: CGFloat)

        var i = 0
        let out = NSMutableAttributedString()
        var buffer: [UInt16] = []
        var bufferAttrs: [NSAttributedString.Key: Any]? = nil
        var bufferVersion = -1

        /// Gli attributi cambiano solo quando si apre o chiude un tag: si
        /// ricalcolano allora, non a ogni carattere.
        var attrsVersion = 0
        var cachedAttrs: [NSAttributedString.Key: Any] = [:]
        var cachedVersion = -1

        /// Una voce per ogni tag inline aperto (nome + effetto).
        var inlineStack: [(name: String, style: Inline)] = []
        /// `zeroMargin`: `<p style="margin-top:0; margin-bottom:0;">` di Android.
        /// `start`: caratteri già scritti all'apertura; `hasChild`: contiene
        /// altri blocchi. Un blocco vuoto senza figli dà comunque una riga vuota.
        var blockStack: [(kind: Block, zeroMargin: Bool, start: Int, hasChild: Bool)] = []
        var emitted = 0

        var atLineStart = true
        var lineHasContent = false
        var pendingSpace: Int? = nil   // versione degli attributi dello spazio
        var pendingBreaks = 0

        var fontCache: [Int: NoteFastParserFont] = [:]
        var psCache: [CGFloat: NSParagraphStyle] = [:]

        init(source: [UInt16], base: CGFloat, sizes: (h1: CGFloat, h2: CGFloat, h3: CGFloat)) {
            self.source = source
            self.base = base
            self.sizes = sizes
        }

        mutating func run() -> NSAttributedString? {
            while i < source.count {
                let c = source[i]
                if c == 0x3C /* < */ {
                    guard handleTag() else { return nil }
                } else if c == 0x26 /* & */ {
                    guard let units = readEntity() else { return nil }
                    for u in units { emitChar(u) }
                } else if isSpace(c) {
                    i += 1
                    if !atLineStart, pendingSpace == nil {
                        pendingSpace = attrsVersion
                        _ = attrsFor(attrsVersion)   // fissa gli attributi dello spazio
                    }
                } else {
                    i += 1
                    emitChar(c)
                }
            }
            while !blockStack.isEmpty { closeBlock() }
            flushBuffer()
            return out
        }

        // MARK: Tags

        mutating func handleTag() -> Bool {
            // Commenti, doctype, CDATA: fuori dall'insieme previsto.
            if i + 1 < source.count, source[i + 1] == 0x21 /* ! */ { return false }
            guard let end = source[i...].firstIndex(of: 0x3E /* > */) else { return false }
            var inner = String(utf16CodeUnits: Array(source[(i + 1)..<end]), count: end - i - 1)
            i = end + 1

            var closing = false
            if inner.hasPrefix("/") { closing = true; inner.removeFirst() }
            if inner.hasSuffix("/") { inner.removeLast() }
            inner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            let nameEnd = inner.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }) ?? inner.endIndex
            let name = inner[..<nameEnd].lowercased()
            let attrText = String(inner[nameEnd...])

            switch name {
            case "br":
                guard closing || parseAttributes(attrText) != nil else { return false }
                if closing { return true }
                lineBreak()
                return true
            case "p", "div", "h1", "h2", "h3", "h4":
                let block: Block = ["p": .p, "div": .div, "h1": .h1, "h2": .h2, "h3": .h3, "h4": .h4][name]!
                if closing {
                    guard blockStack.last?.kind == block else { return false }
                    closeBlock()
                } else {
                    guard let attrs = parseAttributes(attrText) else { return false }
                    var zeroMargin = false
                    for (key, value) in attrs {
                        switch key {
                        case "dir": break
                        case "style":
                            guard let z = zeroMargins(value) else { return false }
                            zeroMargin = z
                        default: return false
                        }
                    }
                    openBlock(block, zeroMargin: zeroMargin)
                }
                return true
            case "b", "strong", "i", "em", "u", "s", "strike", "del", "span":
                if closing {
                    guard let idx = inlineStack.lastIndex(where: { $0.name == name }) else { return false }
                    inlineStack.remove(at: idx)
                    attrsVersion += 1
                    return true
                }
                var style = Inline()
                switch name {
                case "b", "strong":         style.bold = true
                case "i", "em":             style.italic = true
                case "u":                   style.underline = true
                case "s", "strike", "del":  style.strike = true
                default: break
                }
                guard let attrs = parseAttributes(attrText) else { return false }
                for key in attrs.keys {
                    switch key {
                    case "dir": break
                    case "style":
                        guard applyCSS(attrs[key] ?? "", to: &style) else { return false }
                    default: return false
                    }
                }
                inlineStack.append((name, style))
                attrsVersion += 1
                return true
            default:
                return false
            }
        }

        /// Attributi del tag come dizionario; `nil` se la sintassi non è quella attesa.
        func parseAttributes(_ text: String) -> [String: String]? {
            var result: [String: String] = [:]
            var s = Substring(text)
            func skipSpaces() { while let f = s.first, f == " " || f == "\t" || f == "\n" || f == "\r" { s.removeFirst() } }
            skipSpaces()
            while !s.isEmpty {
                guard let eq = s.firstIndex(of: "=") else { return nil }
                let key = s[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                s = s[s.index(after: eq)...]
                skipSpaces()
                guard let q = s.first, q == "\"" || q == "'" else { return nil }
                s.removeFirst()
                guard let close = s.firstIndex(of: q) else { return nil }
                let value = String(s[..<close])
                s = s[s.index(after: close)...]
                guard !key.isEmpty, !value.contains("&") else { return nil }
                result[key] = value
                skipSpaces()
            }
            return result
        }

        /// Stile di un blocco: solo margini a zero (Android). `true` se
        /// entrambi i margini sono azzerati, `nil` se c'è altro.
        func zeroMargins(_ css: String) -> Bool? {
            var top = false, bottom = false
            for decl in css.split(separator: ";") {
                let parts = decl.split(separator: ":", maxSplits: 1)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                if parts.count == 1, parts[0].isEmpty { continue }
                guard parts.count == 2, ["0", "0px", "0em", "0pt"].contains(parts[1]) else { return nil }
                switch parts[0] {
                case "margin-top": top = true
                case "margin-bottom": bottom = true
                default: return nil
                }
            }
            return top && bottom ? true : (top || bottom ? nil : false)
        }

        func applyCSS(_ css: String, to style: inout Inline) -> Bool {
            for decl in css.split(separator: ";") {
                let parts = decl.split(separator: ":", maxSplits: 1)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                if parts.count == 1, parts[0].isEmpty { continue }
                guard parts.count == 2 else { return false }
                let value = parts[1]
                switch parts[0] {
                case "font-weight":
                    if value == "bold" || value == "bolder" || (Int(value) ?? 0) >= 600 { style.bold = true }
                    else if value == "normal" || value == "lighter" || (Int(value).map { $0 < 600 } ?? false) { style.bold = false }
                    else { return false }
                case "font-style":
                    if value == "italic" || value == "oblique" { style.italic = true }
                    else if value == "normal" { style.italic = false }
                    else { return false }
                case "text-decoration", "text-decoration-line":
                    let words = value.split(separator: " ")
                    guard !words.isEmpty, words.allSatisfy({ $0 == "underline" || $0 == "line-through" || $0 == "none" }) else { return false }
                    if words.contains("none") { style.underline = false; style.strike = false }
                    if words.contains("underline") { style.underline = true }
                    if words.contains("line-through") { style.strike = true }
                default:
                    return false
                }
            }
            return true
        }

        // MARK: Entities

        mutating func readEntity() -> [UInt16]? {
            let start = i
            guard let semi = source[start..<min(source.count, start + 12)].firstIndex(of: 0x3B /* ; */) else { return nil }
            let body = String(utf16CodeUnits: Array(source[(start + 1)..<semi]), count: semi - start - 1)
            i = semi + 1
            switch body {
            case "amp":  return [0x26]
            case "lt":   return [0x3C]
            case "gt":   return [0x3E]
            case "quot": return [0x22]
            case "apos": return [0x27]
            case "nbsp": return [0xA0]
            default: break
            }
            guard body.hasPrefix("#") else { return nil }
            let digits = body.dropFirst()
            let value: UInt32?
            if digits.first == "x" || digits.first == "X" { value = UInt32(digits.dropFirst(), radix: 16) }
            else { value = UInt32(digits, radix: 10) }
            // Android scrive così accenti ed emoji (`&#128522;`): code point
            // interi, anche fuori dal piano di base.
            guard let v = value, v > 0, let scalar = Unicode.Scalar(v) else { return nil }
            return Array(String(Character(scalar)).utf16)
        }

        // MARK: Output

        func isSpace(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0C }

        mutating func emitChar(_ c: UInt16) {
            if pendingBreaks > 0 {
                for _ in 0..<pendingBreaks { append(0x2028, attrsVersion) }
                pendingBreaks = 0
                pendingSpace = nil
            }
            if let version = pendingSpace {
                append(0x20, version)
                pendingSpace = nil
            }
            append(c, attrsVersion)
            atLineStart = false
            lineHasContent = true
        }

        mutating func lineBreak() {
            // Lo spazio prima di un <br> resta (quello prima della fine di un
            // blocco invece no).
            if let version = pendingSpace { append(0x20, version) }
            pendingSpace = nil
            if blockStack.isEmpty {
                // Fuori da un blocco WebKit va a capo subito, con un paragrafo nuovo.
                append(0x0A, attrsVersion)
                lineHasContent = false
            } else {
                pendingBreaks += 1
            }
            atLineStart = true
        }

        mutating func endLine() {
            pendingSpace = nil
            if lineHasContent || pendingBreaks > 0 {
                // L'ultimo <br> di un blocco non produce una riga in più.
                if pendingBreaks > 1 {
                    for _ in 0..<(pendingBreaks - 1) { append(0x2028, attrsVersion) }
                }
                append(0x0A, attrsVersion)
            }
            pendingBreaks = 0
            lineHasContent = false
            atLineStart = true
        }

        mutating func openBlock(_ b: Block, zeroMargin: Bool) {
            endLine()
            if !blockStack.isEmpty { blockStack[blockStack.count - 1].hasChild = true }
            blockStack.append((b, zeroMargin, emitted, false))
            attrsVersion += 1
        }

        mutating func closeBlock() {
            if let top = blockStack.last, !top.hasChild, emitted == top.start,
               !lineHasContent, pendingBreaks == 0 {
                append(0x0A, attrsVersion)   // <p></p>, <p> </p>: riga vuota
            }
            endLine()
            _ = blockStack.popLast()
            attrsVersion += 1
        }

        mutating func currentAttrs() -> [NSAttributedString.Key: Any] {
            var bold = false, italic = false, underline = false, strike = false
            var size = base
            var spacing: CGFloat = 0
            switch blockStack.last?.kind {
            case .p?:  spacing = blockStack.last?.zeroMargin == true ? 0 : base
            case .h1?: size = sizes.h1; bold = true
            case .h2?: size = sizes.h2; bold = true
            case .h3?: size = sizes.h3; bold = true
            case .h4?: bold = true; spacing = blockStack.last?.zeroMargin == true ? 0 : base * 1.33
            case .div?, nil: break
            }
            for entry in inlineStack {
                if let v = entry.style.bold { bold = v }
                if let v = entry.style.italic { italic = v }
                if let v = entry.style.underline { underline = v }
                if let v = entry.style.strike { strike = v }
            }
            var attrs: [NSAttributedString.Key: Any] = [
                .font: font(size: size, bold: bold, italic: italic),
                .paragraphStyle: paragraphStyle(spacing: spacing),
            ]
            if underline { attrs[.underlineStyle] = 1 }
            if strike { attrs[.strikethroughStyle] = 1 }
            return attrs
        }

        mutating func font(size: CGFloat, bold: Bool, italic: Bool) -> NoteFastParserFont {
            let key = Int(size * 10) * 4 + (bold ? 2 : 0) + (italic ? 1 : 0)
            if let f = fontCache[key] { return f }
            #if canImport(UIKit)
            var f = bold ? UIFont.boldSystemFont(ofSize: size) : UIFont.systemFont(ofSize: size)
            if italic {
                var traits = f.fontDescriptor.symbolicTraits
                traits.insert(.traitItalic)
                if let d = f.fontDescriptor.withSymbolicTraits(traits) { f = UIFont(descriptor: d, size: size) }
            }
            #else
            var f = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
            if italic {
                let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.italic))
                f = NSFont(descriptor: d, size: size) ?? f
            }
            #endif
            fontCache[key] = f
            return f
        }

        mutating func paragraphStyle(spacing: CGFloat) -> NSParagraphStyle {
            if let ps = psCache[spacing] { return ps }
            let ps = NSMutableParagraphStyle()
            ps.paragraphSpacing = spacing
            psCache[spacing] = ps
            return ps
        }

        /// Accumula i caratteri con gli stessi attributi e li scrive a blocchi.
        /// `version` è quella degli attributi in vigore quando il carattere è
        /// nato (uno spazio rimandato porta quella del suo tag).
        mutating func append(_ c: UInt16, _ version: Int) {
            if version != bufferVersion {
                let attrs = attrsFor(version)
                if let current = bufferAttrs, !(current as NSDictionary).isEqual(to: attrs) {
                    flushBuffer()
                }
                if bufferAttrs == nil { bufferAttrs = attrs }
                bufferVersion = version
            }
            buffer.append(c)
            emitted += 1
        }

        /// Uno spazio rimandato può avere una versione già superata: si
        /// conservano gli attributi delle versioni recenti.
        var attrsByVersion: [Int: [NSAttributedString.Key: Any]] = [:]

        mutating func attrsFor(_ version: Int) -> [NSAttributedString.Key: Any] {
            if version == cachedVersion { return cachedAttrs }
            if let a = attrsByVersion[version] { return a }
            let a = currentAttrs()
            cachedAttrs = a
            cachedVersion = version
            attrsByVersion[version] = a
            return a
        }

        mutating func flushBuffer() {
            guard let attrs = bufferAttrs, !buffer.isEmpty else {
                buffer.removeAll(); bufferAttrs = nil; bufferVersion = -1; return
            }
            out.append(NSAttributedString(string: String(utf16CodeUnits: buffer, count: buffer.count),
                                          attributes: attrs))
            buffer.removeAll(keepingCapacity: true)
            bufferAttrs = nil
            bufferVersion = -1
        }
    }
}
