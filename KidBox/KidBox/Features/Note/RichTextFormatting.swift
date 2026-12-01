//
//  RichTextFormatting.swift
//  KidBox
//

import UIKit
import Combine

// MARK: - Store (bridge RichTextView ↔ toolbar esterna, es. Mac Catalyst)

/// Condiviso tra RichTextView e la toolbar Mac: espone la UITextView e lo stato
/// di formattazione in modo osservabile da SwiftUI.
final class NoteRichTextStore: ObservableObject {
    weak var textView: UITextView?
    let toolbarModel = RichTextToolbarModel()

    /// Installata da `RichTextView.Coordinator`: forza la serializzazione HTML
    /// pendente (che è debounced) e restituisce l'HTML aggiornato, se cambiato.
    /// Va chiamata prima di salvare, altrimenti gli ultimi caratteri digitati
    /// potrebbero non essere ancora nel binding.
    var flushPendingHTML: (() -> String?)?

    /// Vero mentre il corpo della nota ha il focus (tastiera o pannello
    /// Formato a schermo): il ✓ in alto resta visibile come «Fine» in Note.
    @Published var isEditingBody = false

    func execute(_ cmd: RichTextCommand) {
        guard let tv = textView else { return }
        RichTextFormatter.toggle(cmd, in: tv)
        tv.delegate?.textViewDidChange?(tv)
        NoteRichTextStore.refresh(toolbarModel, from: tv)
    }

    func refreshModel() {
        guard let tv = textView else { return }
        NoteRichTextStore.refresh(toolbarModel, from: tv)
    }

    /// Logica di refresh condivisa (usata anche da RichTextAccessoryView).
    static func refresh(_ model: RichTextToolbarModel, from tv: UITextView) {
        let attr = tv.attributedText ?? NSAttributedString()
        let sel  = tv.selectedRange

        func hasTrait(_ trait: UIFontDescriptor.SymbolicTraits, in range: NSRange) -> Bool {
            guard attr.length > 0 else { return false }
            var has = true
            attr.enumerateAttribute(.font, in: range) { val, _, stop in
                let f = (val as? UIFont) ?? UIFont.preferredFont(forTextStyle: .body)
                if !f.fontDescriptor.symbolicTraits.contains(trait) { has = false; stop.pointee = true }
            }
            return has
        }
        func hasAttr(_ key: NSAttributedString.Key, in range: NSRange) -> Bool {
            guard attr.length > 0 else { return false }
            var has = true
            attr.enumerateAttribute(key, in: range) { val, _, stop in
                if ((val as? Int) ?? 0) == 0 { has = false; stop.pointee = true }
            }
            return has
        }
        func blockStyle(caret: Int) -> NoteBlockStyle {
            // Riga vuota o fine testo: conta lo stile con cui si sta scrivendo.
            let typingFont = tv.typingAttributes[.font] as? UIFont
            guard attr.length > 0 else {
                return NoteBlockStyle.classify(pointSize: typingFont?.pointSize ?? NoteBlockStyle.baseSize)
            }
            let ns = attr.string as NSString
            let idx = max(0, min(caret, attr.length - 1))
            let para = ns.paragraphRange(for: NSRange(location: idx, length: 0))
            if caret >= attr.length || para.length == 0 || ns.substring(with: NSRange(location: idx, length: 1)) == "\n",
               let typingFont, sel.length == 0 {
                return NoteBlockStyle.classify(pointSize: typingFont.pointSize)
            }
            // Salta il cerchio della checklist, che ha un font suo.
            var probe = para.location
            let first = ns.substring(with: NSRange(location: probe, length: 1))
            if (first == "○" || first == "◉"), para.length > 2 { probe += 2 }
            let f = attr.attribute(.font, at: min(probe, attr.length - 1), effectiveRange: nil) as? UIFont
            return NoteBlockStyle.classify(pointSize: f?.pointSize ?? NoteBlockStyle.baseSize)
        }
        func listState(caret: Int) -> RichTextToolbarModel.ActiveList {
            guard attr.length > 0 else { return .none }
            let idx  = max(0, min(caret, attr.length - 1))
            let ns   = attr.string as NSString
            let para = ns.paragraphRange(for: NSRange(location: idx, length: 0))
            guard para.length > 0 else { return .none }
            let snip = ns.substring(with: NSRange(location: para.location, length: min(10, para.length)))
            if snip.hasPrefix("○") || snip.hasPrefix("◉")                     { return .checklist }
            if snip.hasPrefix("•")                                              { return .bullet }
            if snip.range(of: #"^\d+\. "#, options: .regularExpression) != nil { return .number }
            return .none
        }

        if sel.length > 0, attr.length > 0 {
            let loc = max(0, min(sel.location, attr.length - 1))
            // Lo stato della toolbar viene ricalcolato a ogni cambio di selezione:
            // su un "seleziona tutto" in una nota lunga scansionare l'intero
            // documento (×4 attributi, a ogni spostamento delle maniglie) rendeva
            // la selezione a scatti. Un campione iniziale è sufficiente.
            let maxScan = 2_000
            let len = max(0, min(min(sel.length, maxScan), attr.length - loc))
            let range = NSRange(location: loc, length: len)
            model.update(bold: hasTrait(.traitBold, in: range),
                         italic: hasTrait(.traitItalic, in: range),
                         underline: hasAttr(.underlineStyle, in: range),
                         strikethrough: hasAttr(.strikethroughStyle, in: range),
                         list: listState(caret: loc),
                         block: blockStyle(caret: loc))
        } else {
            let font   = (tv.typingAttributes[.font] as? UIFont) ?? UIFont.preferredFont(forTextStyle: .body)
            let traits = font.fontDescriptor.symbolicTraits
            model.update(bold: traits.contains(.traitBold),
                         italic: traits.contains(.traitItalic),
                         underline: ((tv.typingAttributes[.underlineStyle] as? Int) ?? 0) != 0,
                         strikethrough: ((tv.typingAttributes[.strikethroughStyle] as? Int) ?? 0) != 0,
                         list: listState(caret: max(0, min(sel.location, max(0, attr.length - 1)))),
                         block: blockStyle(caret: sel.location))
        }
    }
}

// MARK: - Commands

enum RichTextCommand {
    case bold, italic, underline, strikethrough
    case title          // Titolo
    case heading        // Intestazione
    case subheading     // Sottotitolo
    case body
    case bullet         // • lista puntata
    case number         // 1. lista numerata
    case checklist      // ○ checklist
    case quote
    case indentMore, indentLess
}

// MARK: - Stili di paragrafo (come Note di Apple)

/// Titolo / Intestazione / Sottotitolo / Corpo. Le dimensioni sono relative al
/// corpo (Dynamic Type) e sono le stesse che `fromHTML` dà a `<h1>/<h2>/<h3>`:
/// `toHTML` riconosce i paragrafi da queste soglie e li scrive come `<hN>`,
/// così lo stile sopravvive al salvataggio (prima diventava un semplice `<b>`,
/// perché la dimensione stava solo nel `<style>` che il sanitizer toglie).
enum NoteBlockStyle: Equatable {
    case title, heading, subheading, body

    static var baseSize: CGFloat { UIFont.preferredFont(forTextStyle: .body).pointSize }

    func pointSize(base: CGFloat = NoteBlockStyle.baseSize) -> CGFloat {
        switch self {
        case .title:      return (base * 1.65).rounded()
        case .heading:    return (base * 1.3).rounded()
        case .subheading: return (base * 1.12).rounded()
        case .body:       return base
        }
    }

    func font(italic: Bool = false, base: CGFloat = NoteBlockStyle.baseSize) -> UIFont {
        let size = pointSize(base: base)
        var font: UIFont = self == .body
            ? UIFont.systemFont(ofSize: size)
            : UIFont.systemFont(ofSize: size, weight: .bold)
        if italic {
            var traits = font.fontDescriptor.symbolicTraits
            traits.insert(.traitItalic)
            if let d = font.fontDescriptor.withSymbolicTraits(traits) { font = UIFont(descriptor: d, size: size) }
        }
        return font
    }

    /// Classifica dalla sola dimensione (le soglie stanno a metà fra i livelli).
    static func classify(pointSize: CGFloat, base: CGFloat = NoteBlockStyle.baseSize) -> NoteBlockStyle {
        let r = pointSize / max(1, base)
        if r >= 1.5  { return .title }
        if r >= 1.21 { return .heading }
        if r >= 1.06 { return .subheading }
        return .body
    }
}

// MARK: - Shared constants

/// Font size dei glifi checklist ○/◉. 26pt per avere cerchi ben visibili
/// (~1.5× il corpo 17pt di default) senza dilatare troppo la line height.
let CHECKLIST_CIRCLE_FONT_SIZE: CGFloat = 26

/// Indent testo della checklist: il cerchio parte dal margine sinistro, il testo
/// (e le righe wrapped) partono da `CHECKLIST_TEXT_INDENT`. Deve essere ≥ larghezza
/// del glifo "○ " a `CHECKLIST_CIRCLE_FONT_SIZE`, altrimenti il testo si sovrappone.
let CHECKLIST_TEXT_INDENT: CGFloat = 34

/// Applica al `NSMutableParagraphStyle` la geometria compatta per una riga
/// checklist: indent del testo wrapped, interlinea 1.0 (così il cerchio grande
/// non dilata la riga) e spacing minimo tra voci consecutive.
func applyChecklistParagraphStyle(_ ps: NSMutableParagraphStyle) {
    let indent = CHECKLIST_TEXT_INDENT
    ps.firstLineHeadIndent = 0
    ps.headIndent          = indent
    ps.tabStops            = [NSTextTab(textAlignment: .left, location: indent)]
    ps.defaultTabInterval  = indent
    // Interlinea compatta: il cerchio ○ è 26pt, se lasciamo
    // `lineHeightMultiple=1.35` (default del body) la riga checklist risulta
    // 26×1.35 ≈ 35pt e le voci della lista appaiono distanti.
    ps.lineHeightMultiple  = 1.0
    ps.paragraphSpacing    = 2
    ps.paragraphSpacingBefore = 0
}

// MARK: - Formatter

final class RichTextFormatter {
    
    static func toggle(_ cmd: RichTextCommand, in tv: UITextView) {
        switch cmd {
        case .bold:          toggleFontTrait(.traitBold,   in: tv)
        case .italic:        toggleFontTrait(.traitItalic, in: tv)
        case .underline:     toggleUnderline(in: tv)
        case .strikethrough: toggleStrikethrough(in: tv)
        case .title:         applyBlockStyle(.title, in: tv)
        case .heading:       applyBlockStyle(.heading, in: tv)
        case .subheading:    applyBlockStyle(.subheading, in: tv)
        case .body:          applyBlockStyle(.body, in: tv)
        case .bullet:        toggleExclusiveList(.bullet, in: tv)
        case .number:        toggleExclusiveList(.number, in: tv)
        case .checklist:     toggleExclusiveList(.checklist, in: tv)
        case .quote:         toggleQuote(in: tv)
        case .indentMore:    changeIndent(delta: +20, in: tv)
        case .indentLess:    changeIndent(delta: -20, in: tv)
        }
    }
    
    // MARK: - Bold / Italic
    
    private static func toggleFontTrait(_ trait: UIFontDescriptor.SymbolicTraits, in tv: UITextView) {
        let range = tv.selectedRange
        let base  = UIFont.preferredFont(forTextStyle: .body)
        if range.length == 0 {
            var attrs = tv.typingAttributes
            let font  = (attrs[.font] as? UIFont) ?? base
            attrs[.font] = toggledTrait(trait, in: font)
            tv.typingAttributes = attrs
            return
        }
        let text = mutableCopy(tv)
        text.enumerateAttribute(.font, in: range) { val, sub, _ in
            let font = (val as? UIFont) ?? base
            text.addAttribute(.font, value: toggledTrait(trait, in: font), range: sub)
        }
        apply(text, to: tv, selection: range)
    }
    
    private static func toggledTrait(_ trait: UIFontDescriptor.SymbolicTraits, in font: UIFont) -> UIFont {
        var traits = font.fontDescriptor.symbolicTraits
        if traits.contains(trait) { traits.remove(trait) } else { traits.insert(trait) }
        guard let desc = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: desc, size: font.pointSize)
    }
    
    // MARK: - Underline / Strikethrough
    
    private static func toggleUnderline(in tv: UITextView) {
        let range = tv.selectedRange
        if range.length == 0 {
            var attrs = tv.typingAttributes
            let cur = (attrs[.underlineStyle] as? Int) ?? 0
            attrs[.underlineStyle] = cur == 0 ? NSUnderlineStyle.single.rawValue : 0
            tv.typingAttributes = attrs
            return
        }
        let text = mutableCopy(tv)
        let allOn = rangeIsFullyStyled(text, range: range, key: .underlineStyle)
        text.addAttribute(.underlineStyle, value: allOn ? 0 : NSUnderlineStyle.single.rawValue, range: range)
        apply(text, to: tv, selection: range)
    }
    
    private static func toggleStrikethrough(in tv: UITextView) {
        let range = tv.selectedRange
        if range.length == 0 {
            var attrs = tv.typingAttributes
            let cur = (attrs[.strikethroughStyle] as? Int) ?? 0
            attrs[.strikethroughStyle] = cur == 0 ? NSUnderlineStyle.single.rawValue : 0
            tv.typingAttributes = attrs
            return
        }
        let text = mutableCopy(tv)
        let allOn = rangeIsFullyStyled(text, range: range, key: .strikethroughStyle)
        text.addAttribute(.strikethroughStyle, value: allOn ? 0 : NSUnderlineStyle.single.rawValue, range: range)
        apply(text, to: tv, selection: range)
    }
    
    private static func rangeIsFullyStyled(_ text: NSAttributedString, range: NSRange,
                                           key: NSAttributedString.Key) -> Bool {
        var all = true
        text.enumerateAttribute(key, in: range) { val, _, stop in
            if ((val as? Int) ?? 0) == 0 { all = false; stop.pointee = true }
        }
        return all
    }
    
    // MARK: - Headers / Body
    
    /// Come in Note: lo stile vale per i **paragrafi interi** toccati dalla
    /// selezione o, senza selezione, per quello del cursore — non solo per il
    /// testo che si scriverà dopo (prima, senza selezione, non cambiava nulla
    /// di visibile). Corsivo, sottolineato e barrato restano; il grassetto lo
    /// decide lo stile. Il cerchio della checklist tiene la sua dimensione.
    private static func applyBlockStyle(_ style: NoteBlockStyle, in tv: UITextView) {
        let range = tv.selectedRange
        let text  = mutableCopy(tv)
        let ns    = text.string as NSString
        var touched = false
        forEachParagraph(in: text, selection: range) { pr in
            touched = true
            text.enumerateAttribute(.font, in: pr) { val, sub, _ in
                if sub.location == pr.location, sub.length >= 1 {
                    let first = ns.substring(with: NSRange(location: pr.location, length: 1))
                    if first == "○" || first == "◉" {
                        if sub.length > 1 {
                            let rest = NSRange(location: sub.location + 1, length: sub.length - 1)
                            let italic = ((val as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitItalic)) ?? false
                            text.addAttribute(.font, value: style.font(italic: italic), range: rest)
                        }
                        return
                    }
                }
                let italic = ((val as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitItalic)) ?? false
                text.addAttribute(.font, value: style.font(italic: italic), range: sub)
            }
        }
        var typing = tv.typingAttributes
        let typingItalic = ((typing[.font] as? UIFont)?.fontDescriptor.symbolicTraits.contains(.traitItalic)) ?? false
        typing[.font] = style.font(italic: typingItalic)
        guard touched, text.length > 0 else {
            tv.typingAttributes = typing
            return
        }
        apply(text, to: tv, selection: range)
        tv.typingAttributes = typing
    }
    
    // MARK: - Quote / Indent
    
    private static func toggleQuote(in tv: UITextView) {
        let range = tv.selectedRange
        let text  = mutableCopy(tv)
        forEachParagraph(in: text, selection: range) { pr in
            let ps = paragraphStyle(in: text, at: pr.location)
            let on = ps.firstLineHeadIndent >= 16
            ps.firstLineHeadIndent    = on ? 0 : 16
            ps.headIndent             = on ? 0 : 16
            ps.paragraphSpacingBefore = on ? 0 : 2
            text.addAttribute(.paragraphStyle, value: ps, range: pr)
        }
        apply(text, to: tv, selection: range)
    }
    
    private static func changeIndent(delta: CGFloat, in tv: UITextView) {
        let range = tv.selectedRange
        let text  = mutableCopy(tv)
        forEachParagraph(in: text, selection: range) { pr in
            let ps = paragraphStyle(in: text, at: pr.location)
            ps.firstLineHeadIndent = max(0, ps.firstLineHeadIndent + delta)
            ps.headIndent          = max(0, ps.headIndent + delta)
            text.addAttribute(.paragraphStyle, value: ps, range: pr)
        }
        apply(text, to: tv, selection: range)
    }
    
    // MARK: - List indent
    
    static func indentList(in tv: UITextView)  { changeListLevel(delta: +1, in: tv) }
    static func outdentList(in tv: UITextView) { changeListLevel(delta: -1, in: tv) }
    
    private static func changeListLevel(delta: Int, in tv: UITextView) {
        let sel = tv.selectedRange
        let ns  = tv.attributedText.string as NSString
        let eff = sel.length > 0 ? sel : ns.paragraphRange(for: NSRange(location: sel.location, length: 0))
        let text = mutableCopy(tv)
        forEachParagraph(in: text, selection: eff) { pr in
            let ps = paragraphStyle(in: text, at: pr.location)
            let step: CGFloat = 20
            ps.firstLineHeadIndent = max(0, ps.firstLineHeadIndent + (delta > 0 ? step : -step))
            ps.headIndent          = max(0, ps.headIndent          + (delta > 0 ? step : -step))
            text.addAttribute(.paragraphStyle, value: ps, range: pr)
        }
        let offset = tv.contentOffset
        RichTextFormatter.commit(text, to: tv)
        tv.selectedRange = sel
        restoreScroll(offset, in: tv)
    }
    
    // MARK: - Exclusive list toggle
    //
    //  Quando si attiva un tipo di lista, i prefissi degli altri due vengono rimossi prima.
    //  Se la riga ha già quel tipo, lo rimuove (toggle off).
    
    private enum ListKind { case bullet, number, checklist }
    
    private static func toggleExclusiveList(_ kind: ListKind, in tv: UITextView) {
        let full = tv.attributedText ?? NSAttributedString()

        // ✅ Fast-path: nota completamente vuota (o placeholder già pulito).
        //    Inserisci subito il marker al caret — come fa Android — così
        //    l'utente vede la lista attivata anche prima di scrivere qualcosa.
        if full.length == 0 {
            insertListMarkerIntoEmptyEditor(tv, kind: kind)
            return
        }

        let ms   = NSMutableAttributedString(attributedString: full)
        let sel  = tv.selectedRange
        let ns   = ms.string as NSString
        let fullLen = ns.length

        // ✅ Se il cursore è su una "riga fantasma" in fondo (es. dopo l'ultimo
        //    `\n`), `paragraphRange` riporterebbe il paragrafo precedente e la
        //    checklist finirebbe lì. Usiamo invece il fast-path che inserisce
        //    il marker al caret, creando una nuova riga lista.
        if sel.length == 0, sel.location == fullLen, fullLen > 0,
           ns.character(at: fullLen - 1) == unichar(("\n" as Character).asciiValue ?? 10) {
            insertListMarkerIntoEmptyEditor(tv, kind: kind)
            return
        }
        
        // Effective range = selection or current paragraph
        let effective: NSRange = {
            if sel.length > 0 {
                let loc = max(0, min(sel.location, fullLen))
                let len = max(0, min(sel.length, fullLen - loc))
                return NSRange(location: loc, length: len)
            } else {
                let loc = max(0, min(sel.location, max(0, fullLen - 1)))
                return ns.paragraphRange(for: NSRange(location: loc, length: 0))
            }
        }()
        
        // Collect paragraph ranges once
        let paragraphs = collectParagraphs(ns: ns, effective: effective, fullLen: fullLen)

        // ✅ Se l'utente è su una riga vuota alla fine del documento (tipico: ha premuto
        //    Return e poi checklist), `paragraphs` può essere vuoto perché il paragrafo
        //    ha length 0. Inseriamo comunque il marker al caret.
        guard !paragraphs.isEmpty else {
            insertListMarkerIntoEmptyEditor(tv, kind: kind)
            return
        }
        
        // Detect current list kind of first paragraph
        let firstLine = ns.substring(with: paragraphs[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        let currentKind = detectKind(firstLine)
        
        // If same kind → remove (toggle off). Else → switch to new kind.
        let shouldRemove = (currentKind == kind)
        
        // We mutate in reverse to keep earlier indices stable
        for (i, prOriginal) in paragraphs.reversed().enumerated() {
            let curNS  = ms.string as NSString
            let curLen = curNS.length
            guard curLen >= 0 else { break }
            
            let prLoc = max(0, min(prOriginal.location, max(0, curLen)))
            let prEnd = min(prLoc + prOriginal.length, curLen)
            let prLen = max(0, prEnd - prLoc)
            let pr = NSRange(location: prLoc, length: prLen)
            
            var lineStr = prLen > 0 ? curNS.substring(with: pr) : ""
            let hasNL   = lineStr.hasSuffix("\n")
            if hasNL { lineStr.removeLast() }
            let lineLen = max(0, pr.length - (hasNL ? 1 : 0))
            // ℹ️ Non saltare le righe vuote (lineLen == 0): l'utente vuole
            //     "creare" una checklist anche su una riga vuota — come Android.
            //     Ci limitiamo a non estrarre una sottostringa inesistente.
            let lineRange = NSRange(location: pr.location, length: lineLen)
            let str       = lineLen > 0 ? curNS.substring(with: lineRange) : ""
            
            let styleIdx  = min(max(0, pr.location), ms.length - 1)
            let ps        = mutablePS(ms, at: styleIdx)
            ps.textLists  = []  // sempre: non usiamo NSTextList
            
            // 1) Rimuovi qualunque prefisso esistente (bullet, number, checklist)
            let (stripped, removedLen) = stripListPrefix(str)
            
            if removedLen > 0, lineRange.location + removedLen <= ms.length {
                ms.replaceCharacters(in: NSRange(location: lineRange.location, length: removedLen), with: "")
            }
            
            // 2) Se era checklist, togli anche strikethrough e colori
            let currentLineEnd = min(lineRange.location + lineRange.length, ms.length)
            let currentLineLen = max(0, currentLineEnd - lineRange.location)
            if currentLineLen > 0 {
                let safeRange = NSRange(location: lineRange.location, length: currentLineLen)
                ms.removeAttribute(.strikethroughStyle, range: safeRange)
                ms.addAttribute(.foregroundColor, value: UIColor.richTextPrimary, range: safeRange)
            }
            
            if shouldRemove {
                // Solo rimuovere: azzera indent
                ps.firstLineHeadIndent = 0; ps.headIndent = 0; ps.tabStops = []; ps.defaultTabInterval = 0
            } else {
                // 3) Inserisci nuovo prefisso
                let (newPrefix, prefixAttr) = buildPrefix(kind: kind,
                                                          number: paragraphs.count - i,
                                                          ms: ms,
                                                          at: lineRange.location)
                if let attr = prefixAttr {
                    ms.insert(attr, at: lineRange.location)
                } else if !newPrefix.isEmpty {
                    ms.replaceCharacters(in: NSRange(location: lineRange.location, length: 0), with: newPrefix)
                }
                
                // 4) Paragraph style per il tipo
                switch kind {
                case .bullet:
                    let indent: CGFloat = 22
                    ps.firstLineHeadIndent = indent; ps.headIndent = indent
                    ps.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                    ps.defaultTabInterval = indent
                    
                case .number:
                    let indent: CGFloat = 30
                    ps.firstLineHeadIndent = indent; ps.headIndent = indent
                    ps.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                    ps.defaultTabInterval = indent
                    
                case .checklist:
                    applyChecklistParagraphStyle(ps)
                }
            }
            
            _ = stripped  // suppress warning
            
            // Applica paragraphStyle
            let newLen  = ms.length
            let pEnd    = min(pr.location + pr.length + (shouldRemove ? 0 : prefixLength(kind: kind, number: paragraphs.count - i)), newLen)
            let safePr  = NSRange(location: pr.location, length: max(0, min(pEnd - pr.location, newLen - pr.location)))
            if safePr.length > 0 { ms.addAttribute(.paragraphStyle, value: ps, range: safePr) }
        }
        
        let offset = tv.contentOffset
        RichTextFormatter.commit(ms, to: tv)
        // Come in Note: il cursore resta sul testo (non finisce davanti al
        // marcatore appena aggiunto) e una selezione resta selezionata.
        let delta = ms.length - fullLen
        let firstLoc = paragraphs[0].location
        if sel.length > 0 {
            let loc = max(0, min(firstLoc, ms.length))
            let end = max(loc, min(sel.location + sel.length + delta, ms.length))
            tv.selectedRange = NSRange(location: loc, length: end - loc)
        } else {
            let shifted = sel.location + (paragraphs.count == 1 ? delta : 0)
            let lineStart = firstLoc + (shouldRemove ? 0 : prefixLength(kind: kind, number: 1))
            let loc = max(min(shifted, ms.length), min(lineStart, ms.length), 0)
            tv.selectedRange = NSRange(location: loc, length: 0)
        }
        restoreScroll(offset, in: tv)
    }
    
    // MARK: - Empty-editor fast path
    //
    // Quando il documento è vuoto (o il paragrafo corrente ha length 0, come
    // succede dopo un Return a fine nota), il flusso normale di
    // `toggleExclusiveList` non ha nulla su cui operare: `collectParagraphs`
    // restituisce `[]` e veniva fuori un no-op. Qui inseriamo direttamente il
    // marker al caret con il paragraphStyle corretto e i typingAttributes
    // giusti per il testo che l'utente digiterà subito dopo.

    private static func insertListMarkerIntoEmptyEditor(_ tv: UITextView, kind: ListKind) {
        let ms  = NSMutableAttributedString(attributedString: tv.attributedText ?? NSAttributedString())
        let sel = tv.selectedRange
        let caret = max(0, min(sel.location, ms.length))

        let ps = NSMutableParagraphStyle()
        switch kind {
        case .bullet:
            let indent: CGFloat = 22
            ps.firstLineHeadIndent = indent
            ps.headIndent          = indent
            ps.tabStops            = [NSTextTab(textAlignment: .left, location: indent)]
            ps.defaultTabInterval  = indent
        case .number:
            let indent: CGFloat = 30
            ps.firstLineHeadIndent = indent
            ps.headIndent          = indent
            ps.tabStops            = [NSTextTab(textAlignment: .left, location: indent)]
            ps.defaultTabInterval  = indent
        case .checklist:
            applyChecklistParagraphStyle(ps)
        }

        let (plain, attributed) = buildPrefix(kind: kind, number: 1, ms: ms, at: caret)

        let insertion: NSAttributedString
        switch kind {
        case .checklist:
            // Il cerchio è il prefisso "○ " come NSAttributedString (font 24pt
            // sul glifo). Il paragraphStyle va applicato sull'intera riga.
            let composed = NSMutableAttributedString()
            if let attr = attributed { composed.append(attr) }
            let lineRange = NSRange(location: 0, length: composed.length)
            if lineRange.length > 0 {
                composed.addAttribute(.paragraphStyle, value: ps, range: lineRange)
            }
            insertion = composed
        case .bullet, .number:
            let baseFont = (tv.typingAttributes[.font] as? UIFont)
                ?? UIFont.preferredFont(forTextStyle: .body)
            insertion = NSAttributedString(string: plain, attributes: [
                .font:            baseFont,
                .foregroundColor: UIColor.richTextPrimary,
                .paragraphStyle:  ps
            ])
        }

        ms.insert(insertion, at: caret)
        let offset = tv.contentOffset
        RichTextFormatter.commit(ms, to: tv)
        tv.selectedRange = NSRange(location: caret + insertion.length, length: 0)
        restoreScroll(offset, in: tv)

        // Typing attributes per il testo che l'utente scriverà adesso:
        //  - font "normale" (non il 24pt del cerchio checklist)
        //  - paragraphStyle corretto per mantenere l'indent wrapped
        //  - colore testo primario
        let bodyFont = (tv.typingAttributes[.font] as? UIFont)
            ?? UIFont.preferredFont(forTextStyle: .body)
        tv.typingAttributes = [
            .font:            bodyFont,
            .foregroundColor: UIColor.richTextPrimary,
            .paragraphStyle:  ps
        ]

        // Forza il delegate a pubblicare lo stato aggiornato (così la toolbar
        // si aggiorna e il binding SwiftUI `html` vede il nuovo contenuto).
        tv.delegate?.textViewDidChange?(tv)
    }

    // MARK: - Checklist tap: ○ → ◉ (tappando il cerchio)
    
    @discardableResult
    static func handleChecklistTap(at point: CGPoint, in tv: UITextView) -> Bool {
        // ⚠️⚠️ NON leggere `tv.layoutManager` qui (né altrove su questa text view).
        //     Su iOS 16+ UITextView usa TextKit 2, ma il solo *accesso* alla
        //     proprietà legacy `layoutManager` la fa ricadere in modo permanente
        //     in "TextKit 1 compatibility mode": UIKit ributta via il layout e lo
        //     rifà con il motore vecchio. Siccome questo metodo è agganciato a un
        //     tap gesture su tutta la text view, bastava toccare un punto
        //     qualsiasi della nota per far collassare `contentSize` (misurato:
        //     6773 → 2216 pt) e con essa la corsa dello scroll, in modo definitivo.
        //     Le API UITextInput qui sotto fanno la stessa cosa senza legarsi
        //     a un motore di layout.
        let ins = tv.textContainerInset
        // Salviamo il cursore attuale per ripristinarlo: `setAttributedString`
        // resetta sempre la selezione (tipicamente a 0), e l'utente vede il
        // caret "saltare" accanto al cerchio appena tappato.
        let previousSelection = tv.selectedRange

        // ✅ Pre-filtro veloce: il cerchio non può stare oltre 40pt dal margine sinistro
        guard point.x - ins.left < 40 else { return false }

        // Indice del carattere toccato (coordinate della text view).
        guard let tapPosition = tv.closestPosition(to: point) else { return false }
        let charIdx = tv.offset(from: tv.beginningOfDocument, to: tapPosition)
        let full = tv.attributedText ?? NSAttributedString()
        guard full.length > 0, charIdx < full.length else { return false }

        let ns   = full.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: charIdx, length: 0))
        var line = ns.substring(with: para)
        if line.hasSuffix("\n") { line.removeLast() }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        
        // Solo righe checklist
        guard trimmed.hasPrefix("○ ") || trimmed.hasPrefix("◉ ") else { return false }
        
        // ✅ Verifica precisa: calcola il bounding rect del glifo del cerchio
        //    e accetta il tap solo se il punto è dentro quella zona (+ 6pt padding).
        let circleIdx = para.location
        guard circleIdx < full.length else { return false }
        guard let circleStart = tv.position(from: tv.beginningOfDocument, offset: circleIdx),
              let circleEnd   = tv.position(from: circleStart, offset: 1),
              let circleRange = tv.textRange(from: circleStart, to: circleEnd)
        else { return false }
        // `firstRect(for:)` è già in coordinate della text view, come `point`.
        let hitRect = tv.firstRect(for: circleRange).insetBy(dx: -8, dy: -6)
        guard hitRect.contains(point) else { return false }
        
        let ms    = NSMutableAttributedString(attributedString: full)
        let start = para.location
        guard start < ms.length else { return false }
        
        let firstChar = (ms.string as NSString).substring(with: NSRange(location: start, length: 1))
        let willCheck = (firstChar == "○")
        let newCircle = willCheck ? "◉" : "○"
        
        // Sostituisci il cerchio mantenendo il font grande
        ms.replaceCharacters(in: NSRange(location: start, length: 1), with: newCircle)
        ms.addAttributes([
            .font: UIFont.systemFont(ofSize: CHECKLIST_CIRCLE_FONT_SIZE),
            .foregroundColor: willCheck ? UIColor.systemGreen : UIColor.secondaryLabel
        ], range: NSRange(location: start, length: 1))
        
        // Stile testo del resto della riga (escluso newline)
        let hasNL     = ns.substring(with: para).hasSuffix("\n")
        let lineRange = NSRange(location: para.location,
                                length: max(0, para.length - (hasNL ? 1 : 0)))
        
        if lineRange.length > 0, lineRange.location + lineRange.length <= ms.length {
            // Il cerchio occupa posizione `start`, il testo parte da start+2
            let textStart = min(start + 2, lineRange.location + lineRange.length)
            let textRange = NSRange(location: textStart,
                                    length: max(0, lineRange.location + lineRange.length - textStart))
            
            if willCheck {
                // ✅ Spunta: solo il cerchio diventa verde, il testo resta invariato
                ms.addAttribute(.foregroundColor, value: UIColor.systemGreen,
                                range: NSRange(location: start, length: 1))
            } else {
                // Deseleziona: cerchio torna grigio, testo normale (rimuovi eventuale barrato residuo)
                if textRange.length > 0 {
                    ms.removeAttribute(.strikethroughStyle, range: textRange)
                    ms.addAttribute(.foregroundColor, value: UIColor.richTextPrimary, range: textRange)
                }
                ms.addAttribute(.foregroundColor, value: UIColor.secondaryLabel,
                                range: NSRange(location: start, length: 1))
            }
        }
        
        let offset = tv.contentOffset
        RichTextFormatter.commit(ms, to: tv)
        // Ripristina il cursore dove era prima del tap: il tap sul cerchio
        // non deve muovere la selezione né far "lampeggiare" il caret
        // accanto al glifo appena cambiato.
        let clampedLoc = max(0, min(previousSelection.location, ms.length))
        let clampedLen = max(0, min(previousSelection.length, ms.length - clampedLoc))
        tv.selectedRange = NSRange(location: clampedLoc, length: clampedLen)
        // …e nemmeno lo scroll: spuntare una voce a metà lista non deve
        // riportare la nota in cima.
        restoreScroll(offset, in: tv)
        return true
    }
    
    // MARK: - Shared paragraph helpers
    
    static func forEachParagraph(in text: NSAttributedString, selection: NSRange, _ block: (NSRange) -> Void) {
        let ns  = text.string as NSString
        let len = ns.length
        guard len > 0 else { return }
        let loc = max(0, min(selection.location, len))
        let lth = max(0, min(selection.length, len - loc))
        let exp = ns.paragraphRange(for: NSRange(location: loc, length: lth))
        var idx = exp.location
        while idx <= exp.location + exp.length {
            let pr = ns.paragraphRange(for: NSRange(location: idx, length: 0))
            if pr.length == 0 { break }
            block(pr)
            let next = pr.location + pr.length
            if next <= idx { break }
            idx = next
            if idx >= exp.location + exp.length { break }
        }
    }
    
    private static func paragraphStyle(in text: NSAttributedString, at location: Int) -> NSMutableParagraphStyle {
        guard let ps = text.attribute(.paragraphStyle, at: max(0, location),
                                      effectiveRange: nil) as? NSParagraphStyle
        else { return NSMutableParagraphStyle() }
        return (ps.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
    }
    
    private static func mutableCopy(_ tv: UITextView) -> NSMutableAttributedString {
        NSMutableAttributedString(attributedString: tv.attributedText)
    }
    
    private static func apply(_ text: NSMutableAttributedString, to tv: UITextView, selection: NSRange) {
        // `setAttributedString` rimpiazza tutto il contenuto e azzera il
        // contentOffset: senza questo, applicare un grassetto a metà di una nota
        // lunga riportava l'utente in cima.
        let offset = tv.contentOffset
        RichTextFormatter.commit(text, to: tv)
        tv.selectedRange = selection
        restoreScroll(offset, in: tv)
    }

    // MARK: - Modifica in place (fluidità + Annulla)

    /// Porta la text view al contenuto `new` toccando **solo il tratto che
    /// cambia** (stesso prefisso e stesso suffisso, caratteri e attributi,
    /// restano dove sono). Prima ogni comando faceva `setAttributedString` del
    /// documento intero: ri-impaginazione completa a ogni Invio in una lista o
    /// a ogni grassetto, scroll da rimettere a mano e la pila di «Annulla»
    /// rotta. Ora la modifica si registra anche nell'undo manager: scuotere o
    /// ⌘Z annulla la formattazione come in Note (e ⇧⌘Z la ripristina).
    static func commit(_ new: NSAttributedString, to tv: UITextView, undoable: Bool = true) {
        let storage = tv.textStorage
        let oldLen = storage.length, newLen = new.length
        let oldS = storage.string as NSString, newS = new.string as NSString
        let minLen = min(oldLen, newLen)

        var p = 0
        while p < minLen, oldS.character(at: p) == newS.character(at: p) { p += 1 }

        // Restringe prefisso e suffisso dove cambiano solo gli attributi.
        var i = 0
        while i < p {
            var ra = NSRange(), rb = NSRange()
            let da = storage.attributes(at: i, effectiveRange: &ra) as NSDictionary
            let db = new.attributes(at: i, effectiveRange: &rb)
            if !da.isEqual(to: db) { break }
            i = max(i + 1, min(NSMaxRange(ra), NSMaxRange(rb)))
        }
        p = min(p, i)
        var sfx = 0
        while sfx < minLen - p,
              oldS.character(at: oldLen - 1 - sfx) == newS.character(at: newLen - 1 - sfx) { sfx += 1 }
        var j = 0
        while j < sfx {
            let ia = oldLen - 1 - j, ib = newLen - 1 - j
            var ra = NSRange(), rb = NSRange()
            let da = storage.attributes(at: ia, effectiveRange: &ra) as NSDictionary
            let db = new.attributes(at: ib, effectiveRange: &rb)
            if !da.isEqual(to: db) { break }
            j += max(1, min(ia - ra.location, ib - rb.location) + 1)
        }
        sfx = min(sfx, j)
        sfx = min(sfx, minLen - p)

        let oldRange = NSRange(location: p, length: oldLen - sfx - p)
        let newRange = NSRange(location: p, length: newLen - sfx - p)
        guard oldRange.length > 0 || newRange.length > 0 else { return }

        let replaced  = storage.attributedSubstring(from: oldRange)
        let selection = tv.selectedRange
        storage.beginEditing()
        storage.replaceCharacters(in: oldRange, with: new.attributedSubstring(from: newRange))
        storage.endEditing()

        guard undoable, let um = tv.undoManager else { return }
        um.registerUndo(withTarget: tv) { tv in
            let cur = NSMutableAttributedString(attributedString: tv.textStorage)
            guard NSMaxRange(newRange) <= cur.length else { return }
            cur.replaceCharacters(in: newRange, with: replaced)
            commit(cur, to: tv)            // registra a sua volta il «Ripristina»
            let loc = min(selection.location, cur.length)
            tv.selectedRange = NSRange(location: loc, length: min(selection.length, cur.length - loc))
            tv.delegate?.textViewDidChange?(tv)
            tv.scrollRangeToVisible(tv.selectedRange)
        }
    }

    /// Rimette lo scroll dov'era, clampato ai limiti attuali del contenuto.
    static func restoreScroll(_ offset: CGPoint, in tv: UITextView) {
        tv.layoutIfNeeded()
        let minY = -tv.adjustedContentInset.top
        let maxY = max(minY, tv.contentSize.height
                       + tv.adjustedContentInset.bottom
                       - tv.bounds.height)
        let y = min(max(offset.y, minY), maxY)
        guard abs(y - tv.contentOffset.y) > 0.5 else { return }
        tv.setContentOffset(CGPoint(x: offset.x, y: y), animated: false)
    }
    
    // MARK: - List utility
    
    private static func collectParagraphs(ns: NSString, effective: NSRange, fullLen: Int) -> [NSRange] {
        let expanded = ns.paragraphRange(for: effective)
        var result: [NSRange] = []
        var idx = expanded.location
        while idx < expanded.location + expanded.length, idx < fullLen {
            let pr = ns.paragraphRange(for: NSRange(location: idx, length: 0))
            if pr.length == 0 { break }
            result.append(pr)
            let next = pr.location + pr.length
            if next <= idx { break }
            idx = next
        }
        return result
    }
    
    private static func mutablePS(_ ms: NSMutableAttributedString, at idx: Int) -> NSMutableParagraphStyle {
        guard ms.length > 0 else { return NSMutableParagraphStyle() }
        let safe = min(max(0, idx), ms.length - 1)
        return (ms.attribute(.paragraphStyle, at: safe, effectiveRange: nil) as? NSParagraphStyle)?
            .mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
    }
    
    /// Rileva il tipo di lista dalla stringa della riga
    private static func detectKind(_ line: String) -> ListKind? {
        if line.hasPrefix("○ ") || line.hasPrefix("◉ ") { return .checklist }
        if line.hasPrefix("• ")                           { return .bullet }
        if line.range(of: #"^\d+\. "#, options: .regularExpression) != nil { return .number }
        return nil
    }
    
    /// Rimuove qualsiasi prefisso lista e restituisce (stringa pulita, caratteri rimossi)
    private static func stripListPrefix(_ str: String) -> (stripped: String, removedLen: Int) {
        if str.hasPrefix("○ ") || str.hasPrefix("◉ ") {
            return (String(str.dropFirst(2)), 2)
        }
        if str.hasPrefix("• ") {
            return (String(str.dropFirst(2)), 2)
        }
        if let r = str.range(of: #"^\d+\. "#, options: .regularExpression) {
            let count = str.distance(from: str.startIndex, to: r.upperBound)
            return (String(str[r.upperBound...]), count)
        }
        return (str, 0)
    }
    
    /// Restituisce il prefisso da inserire (come NSAttributedString per checklist, String per gli altri)
    private static func buildPrefix(kind: ListKind, number: Int, ms: NSMutableAttributedString, at loc: Int)
    -> (plain: String, attributed: NSAttributedString?) {
        switch kind {
        case .bullet:
            return ("• ", nil)
        case .number:
            return ("\(number). ", nil)
        case .checklist:
            let attr = NSAttributedString(string: "○ ", attributes: [
                .font: UIFont.systemFont(ofSize: CHECKLIST_CIRCLE_FONT_SIZE),
                .foregroundColor: UIColor.secondaryLabel
            ])
            return ("", attr)
        }
    }
    
    /// Lunghezza del prefisso inserito (per calcolo range paragraphStyle)
    private static func prefixLength(kind: ListKind, number: Int) -> Int {
        switch kind {
        case .bullet:    return 2          // "• "
        case .number:    return "\(number). ".count
        case .checklist: return 2          // "○ "
        }
    }
}
