//
//  BloodPressureReportPDF.swift
//  KidBox
//
//  Il rapporto sulla pressione in PDF (A4), da portare al medico: testata con
//  periodo e persona, riepilogo (media, fasce, battito, estremi) e poi tutte
//  le misurazioni con giorno e ora, una per riga.
//

import UIKit

enum BloodPressureReportPDF {

    static func render(_ data: BPReportData, locale: Locale, generatedAt: Date = Date()) -> Data {
        // «Pagina 2 di 5»: il totale si conosce solo dopo aver impaginato, quindi
        // il primo giro conta le pagine e il secondo scrive il documento vero.
        var total = 0
        _ = draw(data, locale: locale, generatedAt: generatedAt, totalPages: 0) { total = $0 }
        return draw(data, locale: locale, generatedAt: generatedAt, totalPages: total) { _ in }
    }

    // MARK: Misure e colori

    private static let page = CGSize(width: 595, height: 842)
    private static let margin: CGFloat = 36
    private static let headerHeight: CGFloat = 72
    private static let footerHeight: CGFloat = 32
    /// Sotto questa quota non si scrive: c'è il piè di pagina.
    private static var bottom: CGFloat { page.height - footerHeight - 14 }
    private static var contentWidth: CGFloat { page.width - margin * 2 }
    /// Rientro del contenuto rispetto alla barra rossa della sezione.
    private static let indent: CGFloat = 16

    private static let band = rgb(0xF2, 0xEF, 0xEA)
    private static let ink = rgb(0x14, 0x14, 0x14)
    private static let soft = rgb(0x55, 0x55, 0x55)
    private static let line = rgb(0xDD, 0xDD, 0xDD)
    private static let heart = rgb(0xC6, 0x28, 0x28)
    private static let heartText = rgb(0x8E, 0x1B, 0x1B)
    private static let heartFill = rgb(0xFB, 0xD5, 0xCF)
    private static let donutTrack = rgb(0xA8, 0xA8, 0xA8)
    private static let donutValue = rgb(0x4A, 0x62, 0xC4)

    private static func rgb(_ r: Int, _ g: Int, _ b: Int) -> UIColor {
        UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }

    /// Gli stessi colori delle fasce del grafico nell'app.
    private static func color(_ category: BPCategory) -> UIColor {
        switch category {
        case .low:      return rgb(77, 140, 230)
        case .normal:   return rgb(61, 133, 71)
        case .elevated: return rgb(245, 148, 41)
        case .high:     return rgb(219, 69, 64)
        }
    }

    private static func title(_ category: BPCategory) -> String {
        switch category {
        case .low:      return NSLocalizedString("Bassa", comment: "")
        case .normal:   return NSLocalizedString("Nella norma", comment: "")
        case .elevated: return NSLocalizedString("Elevata", comment: "")
        case .high:     return NSLocalizedString("Alta", comment: "")
        }
    }

    // MARK: Colonne dell'elenco

    private struct Columns {
        let date: CGFloat, time: CGFloat, pressure: CGFloat, pulse: CGFloat, category: CGFloat
    }

    private static let columns = Columns(
        date: margin + indent,
        time: margin + indent + 150,
        pressure: margin + indent + 225,
        pulse: margin + indent + 330,
        category: margin + indent + 405
    )

    // MARK: Documento

    private static func draw(
        _ data: BPReportData,
        locale: Locale,
        generatedAt: Date,
        totalPages: Int,
        didCount: (Int) -> Void
    ) -> Data {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [
            kCGPDFContextTitle as String: NSLocalizedString("Rapporto sulla pressione", comment: ""),
            kCGPDFContextCreator as String: "KidBox",
        ]
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: page), format: format)

        let dayStyle = Date.FormatStyle.dateTime.day().month(.abbreviated).year().locale(locale)
        let rowDayStyle = Date.FormatStyle.dateTime.weekday(.abbreviated).day().month(.abbreviated).year().locale(locale)
        let timeStyle = Date.FormatStyle.dateTime.hour().minute().locale(locale)
        let period = "\(data.from.formatted(dayStyle)) – \(data.to.formatted(dayStyle))"

        return renderer.pdfData { context in
            var y: CGFloat = 0
            var pageNumber = 0

            func startPage() {
                context.beginPage()
                pageNumber += 1
                drawHeader(data, period: period)
                drawFooter(data, generated: generatedAt.formatted(dayStyle),
                           page: pageNumber, total: totalPages)
                y = headerHeight + 28
            }

            /// Va a pagina nuova se il blocco non ci sta intero.
            @discardableResult
            func ensure(_ height: CGFloat) -> Bool {
                guard y + height > bottom else { return false }
                startPage()
                return true
            }

            /// La barra verticale che raccoglie un blocco di righe.
            func bar(from top: CGFloat, to end: CGFloat) {
                fill(CGRect(x: margin, y: top, width: 2, height: max(0, end - top)), heart)
            }

            startPage()

            text(NSLocalizedString("Rapporto sulla pressione", comment: ""),
                 x: margin, y: y, width: contentWidth, font: .systemFont(ofSize: 26, weight: .regular))
            y += 42

            // MARK: Sezione «Cuore»

            heartBadge(center: CGPoint(x: margin + 11, y: y + 11))
            text(NSLocalizedString("Cuore", comment: ""),
                 x: margin + 30, y: y + 2, width: 300, font: .systemFont(ofSize: 15), color: heartText)
            y += 36

            var blockTop = y
            text(NSLocalizedString("Pressione sanguigna", comment: ""),
                 x: margin + indent, y: y, width: 300, font: .systemFont(ofSize: 13))
            y += 28

            let second = margin + indent + 190
            let third = margin + indent + 305
            let countX = page.width - margin - 120

            func summaryRow(
                _ label: String,
                value: String, caption: String,
                secondColumn: (() -> Void)? = nil,
                count: Int?
            ) {
                let height: CGFloat = 34
                text(label, x: margin + indent, y: y + 8, width: 180, font: .systemFont(ofSize: 10))
                text(value, x: second, y: y + 3, width: 110, font: .systemFont(ofSize: 11))
                text(caption, x: second, y: y + 18, width: 110, font: .systemFont(ofSize: 8), color: soft)
                secondColumn?()
                if let count {
                    text(String(format: NSLocalizedString("Misurazioni: %lld", comment: ""), count),
                         x: countX, y: y + 10, width: 120, font: .systemFont(ofSize: 8.5),
                         color: soft, alignment: .right)
                }
                y += height
                separator(y: y - 3, from: margin + indent)
            }

            func thirdColumn(_ value: String, _ caption: String, x: CGFloat = third, width: CGFloat = 130) {
                text(value, x: x, y: y + 3, width: width, font: .systemFont(ofSize: 11))
                text(caption, x: x, y: y + 18, width: width, font: .systemFont(ofSize: 8), color: soft)
            }

            let averageLabel = NSLocalizedString("Valore medio", comment: "")

            summaryRow(
                NSLocalizedString("Tutte le misurazioni", comment: ""),
                value: data.average.map { "\($0.systolic)/\($0.diastolic) mmHg" } ?? "–",
                caption: averageLabel,
                count: data.rows.count
            )

            if data.showsCategories {
                for share in data.shares {
                    text(title(share.category), x: margin + indent, y: y + 8, width: 180,
                         font: .systemFont(ofSize: 10))
                    donut(center: CGPoint(x: second + 7, y: y + 10), fraction: CGFloat(share.percent) / 100)
                    text("\(share.percent) %", x: second + 18, y: y + 4, width: 80, font: .systemFont(ofSize: 11))
                    text(NSLocalizedString("delle misurazioni", comment: ""),
                         x: second, y: y + 18, width: 110, font: .systemFont(ofSize: 8), color: soft)
                    fill(oval: CGRect(x: third, y: y + 6, width: 8, height: 8), color(share.category))
                    text(share.average.map { "\($0.systolic)/\($0.diastolic) mmHg" } ?? "–",
                         x: third + 13, y: y + 4, width: 110, font: .systemFont(ofSize: 11))
                    text(averageLabel, x: third, y: y + 18, width: 110, font: .systemFont(ofSize: 8), color: soft)
                    text(String(format: NSLocalizedString("Misurazioni: %lld", comment: ""), share.count),
                         x: countX, y: y + 10, width: 120, font: .systemFont(ofSize: 8.5),
                         color: soft, alignment: .right)
                    y += 34
                    separator(y: y - 3, from: margin + indent)
                }
            }

            if let pulse = data.averagePulse, let low = data.pulses.min(), let high = data.pulses.max() {
                let top = y
                text(NSLocalizedString("Battito durante le misurazioni", comment: ""),
                     x: margin + indent, y: top + 8, width: 185, font: .systemFont(ofSize: 10))
                text("\(pulse) bpm", x: second, y: top + 3, width: 110, font: .systemFont(ofSize: 11))
                text(averageLabel, x: second, y: top + 18, width: 110, font: .systemFont(ofSize: 8), color: soft)
                thirdColumn("\(low)–\(high) bpm", NSLocalizedString("Intervallo", comment: ""))
                text(String(format: NSLocalizedString("Misurazioni: %lld", comment: ""), data.pulses.count),
                     x: countX, y: top + 10, width: 120, font: .systemFont(ofSize: 8.5),
                     color: soft, alignment: .right)
                y += 34
                separator(y: y - 3, from: margin + indent)
            }

            let extremes: [(String, BPReportData.Row?)] = [
                (NSLocalizedString("Max sistole", comment: ""), data.highestSystolic),
                (NSLocalizedString("Max diastole", comment: ""), data.highestDiastolic),
                (NSLocalizedString("Min sistole", comment: ""), data.lowestSystolic),
            ]
            for (label, row) in extremes {
                guard let row else { continue }
                summaryRow(
                    label,
                    value: "\(row.systolic)/\(row.diastolic) mmHg",
                    caption: "\(row.date.formatted(dayStyle)), \(row.date.formatted(timeStyle))",
                    count: nil
                )
            }
            bar(from: blockTop, to: y - 3)

            if data.showsCategories {
                y += 6
                let legend = NSLocalizedString("Fasce indicative per adulti, in mmHg. Alta: sistolica da 160 o diastolica da 100. Elevata: sistolica da 130 o diastolica da 85. Bassa: sistolica sotto 90 o diastolica sotto 60. Nella norma: tutte le altre.", comment: "")
                y += wrapped(legend, x: margin + indent, y: y, width: contentWidth - indent,
                             font: .systemFont(ofSize: 8), color: soft) + 4
            }

            // MARK: Tutte le misurazioni

            func tableHeader() {
                let font = UIFont.systemFont(ofSize: 8, weight: .semibold)
                text(NSLocalizedString("Data", comment: ""), x: columns.date, y: y, width: 140, font: font, color: soft)
                text(NSLocalizedString("Ora", comment: ""), x: columns.time, y: y, width: 70, font: font, color: soft)
                text(NSLocalizedString("Pressione (mmHg)", comment: ""), x: columns.pressure, y: y, width: 100, font: font, color: soft)
                text(NSLocalizedString("Battito (bpm)", comment: ""), x: columns.pulse, y: y, width: 72, font: font, color: soft)
                if data.showsCategories {
                    text(NSLocalizedString("Fascia", comment: ""), x: columns.category, y: y, width: 100, font: font, color: soft)
                }
                y += 15
                separator(y: y - 2, from: margin + indent, color: soft)
            }

            y += 18
            // Titolo, intestazione e almeno due righe devono stare insieme.
            ensure(110)
            blockTop = y
            text(NSLocalizedString("Elenco delle misurazioni", comment: ""),
                 x: margin + indent, y: y, width: 300, font: .systemFont(ofSize: 13))
            y += 26
            tableHeader()

            for row in data.rows {
                // Sotto la riga: le singole letture (se più d'una) e la nota.
                var details: [String] = []
                if row.readings.count > 1 {
                    let list = row.readings.map { reading -> String in
                        var value = "\(reading.systolic)/\(reading.diastolic)"
                        if let pulse = reading.pulse { value += " (\(pulse) bpm)" }
                        return value
                    }.joined(separator: "  ·  ")
                    details.append(String(format: NSLocalizedString("Media di %1$lld letture: %2$@", comment: ""),
                                          row.readings.count, list))
                }
                if let notes = row.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
                    let oneLine = notes.components(separatedBy: .newlines).joined(separator: " ")
                    // Una nota lunghissima non deve sfondare la pagina.
                    let short = oneLine.count > 600 ? String(oneLine.prefix(600)) + "…" : oneLine
                    details.append(String(format: NSLocalizedString("Nota: %@", comment: ""), short))
                }

                let detailFont = UIFont.systemFont(ofSize: 8)
                let detailWidth = contentWidth - indent
                let detailHeights = details.map { measure($0, width: detailWidth, font: detailFont) }
                let height = 19 + detailHeights.reduce(0) { $0 + $1 + 1 } + (details.isEmpty ? 0 : 3)

                if y + height > bottom {
                    bar(from: blockTop, to: y)
                    startPage()
                    blockTop = y
                    tableHeader()
                }

                let top = y + 3
                text(row.date.formatted(rowDayStyle), x: columns.date, y: top, width: 148, font: .systemFont(ofSize: 9.5))
                text(row.date.formatted(timeStyle), x: columns.time, y: top, width: 72, font: .systemFont(ofSize: 9.5))
                text("\(row.systolic)/\(row.diastolic)", x: columns.pressure, y: top, width: 100,
                     font: .systemFont(ofSize: 10, weight: .semibold))
                text(row.pulse.map(String.init) ?? "–", x: columns.pulse, y: top, width: 60, font: .systemFont(ofSize: 9.5))
                if data.showsCategories {
                    fill(oval: CGRect(x: columns.category, y: top + 2, width: 7, height: 7), color(row.category))
                    text(title(row.category), x: columns.category + 12, y: top, width: 90, font: .systemFont(ofSize: 9.5))
                }
                var detailY = y + 17
                for (detail, h) in zip(details, detailHeights) {
                    wrapped(detail, x: columns.date, y: detailY, width: detailWidth, font: detailFont, color: soft)
                    detailY += h + 1
                }
                y += height
                separator(y: y - 1, from: margin + indent)
            }
            bar(from: blockTop, to: y)

            y += 12
            let disclaimer = NSLocalizedString("I valori servono a tenere traccia, non sono una diagnosi. Per qualunque dubbio parla con il medico.", comment: "")
            ensure(measure(disclaimer, width: contentWidth, font: .systemFont(ofSize: 8.5)) + 4)
            wrapped(disclaimer, x: margin, y: y, width: contentWidth, font: .systemFont(ofSize: 8.5), color: soft)

            didCount(pageNumber)
        }
    }

    // MARK: Testata e piè di pagina

    private static func drawHeader(_ data: BPReportData, period: String) {
        fill(CGRect(x: 0, y: 0, width: page.width, height: headerHeight), band)
        text(String(format: NSLocalizedString("Panoramica · %@", comment: ""), period),
             x: margin, y: 12, width: 400, font: .systemFont(ofSize: 9), color: soft)
        text(data.subjectName, x: margin, y: 26, width: 420, font: .systemFont(ofSize: 17))
        if let age = data.age {
            text(String(format: NSLocalizedString("%lld anni", comment: ""), age),
                 x: margin, y: 50, width: 200, font: .systemFont(ofSize: 9), color: soft)
        }
        text("KidBox", x: page.width - margin - 120, y: 12, width: 120,
             font: .systemFont(ofSize: 12, weight: .bold), alignment: .right)
    }

    private static func drawFooter(_ data: BPReportData, generated: String, page number: Int, total: Int) {
        let top = page.height - footerHeight
        fill(CGRect(x: 0, y: top, width: page.width, height: footerHeight), band)
        let font = UIFont.systemFont(ofSize: 8)
        text(String(format: NSLocalizedString("Generato con KidBox il %@", comment: ""), generated),
             x: margin, y: top + 11, width: 240, font: font)
        let pageLabel = String(format: NSLocalizedString("Pagina %1$lld di %2$lld", comment: ""), number, max(total, number))
        text("\(data.subjectName)  •  \(pageLabel)", x: page.width - margin - 270, y: top + 11,
             width: 270, font: font, alignment: .right)
    }

    // MARK: Primitive di disegno

    /// Una riga sola; se non ci sta viene troncata con i puntini.
    private static func text(
        _ string: String, x: CGFloat, y: CGFloat, width: CGFloat,
        font: UIFont, color: UIColor = ink, alignment: NSTextAlignment = .left
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        (string as NSString).draw(
            in: CGRect(x: x, y: y, width: width, height: ceil(font.lineHeight) + 1),
            withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]
        )
    }

    private static func measure(_ string: String, width: CGFloat, font: UIFont) -> CGFloat {
        ceil((string as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin], attributes: [.font: font], context: nil
        ).height)
    }

    /// Testo a capo automatico. Restituisce l'altezza occupata.
    @discardableResult
    private static func wrapped(
        _ string: String, x: CGFloat, y: CGFloat, width: CGFloat, font: UIFont, color: UIColor
    ) -> CGFloat {
        let height = measure(string, width: width, font: font)
        (string as NSString).draw(
            with: CGRect(x: x, y: y, width: width, height: height),
            options: [.usesLineFragmentOrigin],
            attributes: [.font: font, .foregroundColor: color], context: nil
        )
        return height
    }

    private static func fill(_ rect: CGRect, _ color: UIColor) {
        color.setFill()
        UIBezierPath(rect: rect).fill()
    }

    private static func fill(oval rect: CGRect, _ color: UIColor) {
        color.setFill()
        UIBezierPath(ovalIn: rect).fill()
    }

    private static func separator(y: CGFloat, from x: CGFloat, color: UIColor = line) {
        fill(CGRect(x: x, y: y, width: page.width - margin - x, height: 0.6), color)
    }

    private static func donut(center: CGPoint, fraction: CGFloat) {
        let radius: CGFloat = 5
        let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: 0,
                                 endAngle: 2 * .pi, clockwise: true)
        track.lineWidth = 3.2
        donutTrack.setStroke()
        track.stroke()
        guard fraction > 0 else { return }
        let value = UIBezierPath(arcCenter: center, radius: radius, startAngle: -.pi / 2,
                                 endAngle: -.pi / 2 + 2 * .pi * min(fraction, 1), clockwise: true)
        value.lineWidth = 3.2
        donutValue.setStroke()
        value.stroke()
    }

    private static func heartBadge(center: CGPoint) {
        fill(oval: CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22), heartFill)
        let path = UIBezierPath()
        let c = center
        path.move(to: CGPoint(x: c.x, y: c.y + 5.5))
        path.addCurve(to: CGPoint(x: c.x - 6.5, y: c.y - 1.5),
                      controlPoint1: CGPoint(x: c.x - 3, y: c.y + 3.5),
                      controlPoint2: CGPoint(x: c.x - 6.5, y: c.y + 1.5))
        path.addCurve(to: CGPoint(x: c.x, y: c.y - 2.8),
                      controlPoint1: CGPoint(x: c.x - 6.5, y: c.y - 6),
                      controlPoint2: CGPoint(x: c.x - 1.2, y: c.y - 6.5))
        path.addCurve(to: CGPoint(x: c.x + 6.5, y: c.y - 1.5),
                      controlPoint1: CGPoint(x: c.x + 1.2, y: c.y - 6.5),
                      controlPoint2: CGPoint(x: c.x + 6.5, y: c.y - 6))
        path.addCurve(to: CGPoint(x: c.x, y: c.y + 5.5),
                      controlPoint1: CGPoint(x: c.x + 6.5, y: c.y + 1.5),
                      controlPoint2: CGPoint(x: c.x + 3, y: c.y + 3.5))
        heart.setFill()
        path.fill()
    }
}
