/**
 * Il rapporto sulla pressione in PDF (A4), da portare al medico: porting di
 * `BloodPressureReportPDF`. Testata con periodo e persona, riepilogo (media,
 * fasce, battito, estremi) e poi tutte le misurazioni con giorno e ora.
 *
 * Le coordinate qui sono dall'alto a sinistra, come su iOS: la conversione a
 * quelle di pdf-lib (dal basso) sta nelle primitive.
 */
import { CATEGORY_COLORS, reportData } from "./bloodPressureStats.js";

const PAGE = { width: 595, height: 842 };
const MARGIN = 36;
const HEADER = 72;
const FOOTER = 32;
/** Sotto questa quota non si scrive: c'è il piè di pagina. */
const BOTTOM = PAGE.height - FOOTER - 14;
const CONTENT = PAGE.width - MARGIN * 2;
const INDENT = 16;
const COLUMNS = {
  date: MARGIN + INDENT,
  time: MARGIN + INDENT + 150,
  pressure: MARGIN + INDENT + 225,
  pulse: MARGIN + INDENT + 330,
  category: MARGIN + INDENT + 405,
};

const COLORS = {
  band: "#f2efea",
  ink: "#141414",
  soft: "#555555",
  line: "#dddddd",
  heart: "#c62828",
  heartText: "#8e1b1b",
  heartFill: "#fbd5cf",
  donutTrack: "#a8a8a8",
  donutValue: "#4a62c4",
};

/**
 * Il font standard del PDF copre solo l'alfabeto occidentale. Le lingue del
 * browser usano spazi speciali nelle date e nelle note possono esserci emoji:
 * senza ripulirle `drawText` lancia e il PDF non nasce.
 */
function sanitizer(font) {
  const supported = new Set(font.getCharacterSet());
  const swaps = {
    "\u202f": "\u00a0", "\u2009": " ", "\u2011": "-", "\u2212": "-", "\u2192": "->",
    "\u2032": "'", "\u2033": '"',
  };
  return (text) =>
    Array.from(String(text ?? "").normalize("NFC").replace(/\s*[\r\n\t]+\s*/g, " "))
      .map((char) => {
        if (supported.has(char.codePointAt(0))) return char;
        if (swaps[char]) return swaps[char];
        return /\p{Extended_Pictographic}|\p{Emoji_Modifier}|\u200d|\ufe0f/u.test(char) ? "" : "?";
      })
      .join("");
}

/**
 * @param {object} args
 * @param {{subjectName: string, age: number|null, from: number, to: number,
 *          showsCategories: boolean, rows: Array}} args.input
 *        `rows` dalla più recente: `{date, systolic, diastolic, pulse, readings, notes}`
 * @param {object} args.w           testi `t.health.bp`
 * @param {string} args.tag         locale per date e ore (`it-IT`, …)
 * @returns {Promise<Uint8Array>}
 */
export async function createBloodPressureReport({ input, w, tag, generatedAt = Date.now() }) {
  const { PDFDocument, StandardFonts, rgb } = await import("pdf-lib");
  const t = w.pdf;
  const pdf = await PDFDocument.create();
  pdf.setTitle(t.title);
  pdf.setCreator("KidBox");
  const regular = await pdf.embedFont(StandardFonts.Helvetica);
  const bold = await pdf.embedFont(StandardFonts.HelveticaBold);
  const clean = sanitizer(regular);
  const data = reportData(input.rows);

  const color = (hex) =>
    rgb(...[1, 3, 5].map((i) => parseInt(hex.slice(i, i + 2), 16) / 255));

  const day = new Intl.DateTimeFormat(tag, { day: "numeric", month: "short", year: "numeric" });
  const rowDay = new Intl.DateTimeFormat(tag, { weekday: "short", day: "numeric", month: "short", year: "numeric" });
  const time = new Intl.DateTimeFormat(tag, { hour: "2-digit", minute: "2-digit" });
  const period = `${day.format(input.from)} – ${day.format(input.to)}`;

  let page = null;
  let y = 0;

  /* ── Primitive ─────────────────────────────────────────────────────────── */

  const fit = (string, width, font, size) => {
    let out = clean(string);
    if (font.widthOfTextAtSize(out, size) <= width) return out;
    while (out.length > 1 && font.widthOfTextAtSize(`${out}…`, size) > width) out = out.slice(0, -1);
    return `${out}…`;
  };

  /** Una riga sola; se non ci sta viene troncata con i puntini. */
  const text = (string, x, top, width, { size = 10, font = regular, hex = COLORS.ink, right = false, on = page } = {}) => {
    const line = fit(string, width, font, size);
    const offset = right ? width - font.widthOfTextAtSize(line, size) : 0;
    on.drawText(line, { x: x + offset, y: PAGE.height - top - size * 0.93, size, font, color: color(hex) });
  };

  const wrap = (string, width, size) => {
    const lines = [];
    let current = "";
    for (const word of clean(string).split(" ")) {
      const next = current ? `${current} ${word}` : word;
      if (regular.widthOfTextAtSize(next, size) <= width) {
        current = next;
        continue;
      }
      if (current) lines.push(current);
      current = word;
      // Una parola più lunga della riga si spezza.
      while (regular.widthOfTextAtSize(current, size) > width) {
        let cut = current.length - 1;
        while (cut > 1 && regular.widthOfTextAtSize(current.slice(0, cut), size) > width) cut -= 1;
        lines.push(current.slice(0, cut));
        current = current.slice(cut);
      }
    }
    if (current) lines.push(current);
    return lines;
  };

  const lineHeight = (size) => size * 1.2;
  const wrappedHeight = (string, width, size) => wrap(string, width, size).length * lineHeight(size);

  /** Testo a capo automatico. Restituisce l'altezza occupata. */
  const wrapped = (string, x, top, width, { size = 8, hex = COLORS.soft } = {}) => {
    const lines = wrap(string, width, size);
    lines.forEach((line, i) => {
      page.drawText(line, {
        x, y: PAGE.height - top - i * lineHeight(size) - size * 0.93, size, font: regular, color: color(hex),
      });
    });
    return lines.length * lineHeight(size);
  };

  const rect = (x, top, width, height, hex, on = page) =>
    on.drawRectangle({ x, y: PAGE.height - top - height, width, height, color: color(hex) });

  const dot = (cx, cy, radius, hex) =>
    page.drawCircle({ x: cx, y: PAGE.height - cy, size: radius, color: color(hex) });

  const separator = (top, x, hex = COLORS.line) => rect(x, top, PAGE.width - MARGIN - x, 0.6, hex);

  /** Un tracciato SVG in coordinate dall'alto: l'origine è l'angolo in alto a sinistra. */
  const path = (d, options) => page.drawSvgPath(d, { x: 0, y: PAGE.height, ...options });

  const donut = (cx, cy, fraction) => {
    page.drawCircle({ x: cx, y: PAGE.height - cy, size: 5, borderColor: color(COLORS.donutTrack), borderWidth: 3.2 });
    if (fraction <= 0) return;
    const angle = 2 * Math.PI * Math.min(fraction, 0.9999) - Math.PI / 2;
    path(
      `M ${cx} ${cy - 5} A 5 5 0 ${fraction > 0.5 ? 1 : 0} 1 ${cx + 5 * Math.cos(angle)} ${cy + 5 * Math.sin(angle)}`,
      { borderColor: color(COLORS.donutValue), borderWidth: 3.2 }
    );
  };

  const heartBadge = (cx, cy) => {
    dot(cx, cy, 11, COLORS.heartFill);
    path(
      `M ${cx} ${cy + 5.5} C ${cx - 3} ${cy + 3.5} ${cx - 6.5} ${cy + 1.5} ${cx - 6.5} ${cy - 1.5} ` +
      `C ${cx - 6.5} ${cy - 6} ${cx - 1.2} ${cy - 6.5} ${cx} ${cy - 2.8} ` +
      `C ${cx + 1.2} ${cy - 6.5} ${cx + 6.5} ${cy - 6} ${cx + 6.5} ${cy - 1.5} ` +
      `C ${cx + 6.5} ${cy + 1.5} ${cx + 3} ${cy + 3.5} ${cx} ${cy + 5.5} Z`,
      { color: color(COLORS.heart), borderWidth: 0 }
    );
  };

  /* ── Pagine ────────────────────────────────────────────────────────────── */

  const startPage = () => {
    page = pdf.addPage([PAGE.width, PAGE.height]);
    rect(0, 0, PAGE.width, HEADER, COLORS.band);
    text(t.overview(period), MARGIN, 12, 400, { size: 9, hex: COLORS.soft });
    text(input.subjectName, MARGIN, 26, 420, { size: 17 });
    if (input.age != null) text(t.years(input.age), MARGIN, 50, 200, { size: 9, hex: COLORS.soft });
    text("KidBox", PAGE.width - MARGIN - 120, 12, 120, { size: 12, font: bold, right: true });
    y = HEADER + 28;
  };

  /** Va a pagina nuova se il blocco non ci sta intero. */
  const ensure = (height) => {
    if (y + height > BOTTOM) startPage();
  };

  /** La barra verticale che raccoglie un blocco di righe. */
  const bar = (from, to) => rect(MARGIN, from, 2, Math.max(0, to - from), COLORS.heart);

  startPage();
  text(t.title, MARGIN, y, CONTENT, { size: 26 });
  y += 42;

  /* ── Sezione «Cuore» ───────────────────────────────────────────────────── */

  heartBadge(MARGIN + 11, y + 11);
  text(t.heart, MARGIN + 30, y + 3, 300, { size: 15, hex: COLORS.heartText });
  y += 36;

  let blockTop = y;
  text(t.bloodPressure, MARGIN + INDENT, y, 300, { size: 13 });
  y += 28;

  const second = MARGIN + INDENT + 190;
  const third = MARGIN + INDENT + 305;
  const countX = PAGE.width - MARGIN - 120;
  const mmHg = (v) => (v ? `${v.systolic}/${v.diastolic} mmHg` : "–");
  const small = { size: 8, hex: COLORS.soft };
  const count = (n, top) => text(t.count(n), countX, top + 10, 120, { size: 8.5, hex: COLORS.soft, right: true });

  const endRow = () => {
    y += 34;
    separator(y - 3, MARGIN + INDENT);
  };

  const summaryRow = (label, value, caption, total = null) => {
    text(label, MARGIN + INDENT, y + 8, 180);
    text(value, second, y + 3, 110, { size: 11 });
    text(caption, second, y + 18, 150, small);
    if (total != null) count(total, y);
    endRow();
  };

  summaryRow(t.allReadings, mmHg(data.average), t.averageValue, data.rows.length);

  if (input.showsCategories) {
    for (const share of data.shares) {
      text(w.categories[share.category], MARGIN + INDENT, y + 8, 180);
      donut(second + 7, y + 10, share.percent / 100);
      text(`${share.percent} %`, second + 18, y + 4, 80, { size: 11 });
      text(t.ofReadings, second, y + 18, 110, small);
      dot(third + 4, y + 10, 4, CATEGORY_COLORS[share.category]);
      text(mmHg(share.average), third + 13, y + 4, 110, { size: 11 });
      text(t.averageValue, third, y + 18, 110, small);
      count(share.count, y);
      endRow();
    }
  }

  if (data.averagePulse != null) {
    text(t.pulseDuring, MARGIN + INDENT, y + 8, 185);
    text(`${data.averagePulse} bpm`, second, y + 3, 110, { size: 11 });
    text(t.averageValue, second, y + 18, 110, small);
    text(`${Math.min(...data.pulses)}–${Math.max(...data.pulses)} bpm`, third, y + 3, 130, { size: 11 });
    text(t.range, third, y + 18, 130, small);
    count(data.pulses.length, y);
    endRow();
  }

  for (const [label, row] of [
    [w.maxSystolic, data.highestSystolic],
    [w.maxDiastolic, data.highestDiastolic],
    [w.minSystolic, data.lowestSystolic],
  ]) {
    if (row) summaryRow(label, mmHg(row), `${day.format(row.date)}, ${time.format(row.date)}`);
  }
  bar(blockTop, y - 3);

  if (input.showsCategories) {
    y += 6;
    y += wrapped(t.legend, MARGIN + INDENT, y, CONTENT - INDENT) + 4;
  }

  /* ── Tutte le misurazioni ──────────────────────────────────────────────── */

  const tableHeader = () => {
    const head = { size: 8, font: bold, hex: COLORS.soft };
    text(t.date, COLUMNS.date, y, 140, head);
    text(t.time, COLUMNS.time, y, 70, head);
    text(t.pressure, COLUMNS.pressure, y, 100, head);
    text(t.pulseColumn, COLUMNS.pulse, y, 72, head);
    if (input.showsCategories) text(t.category, COLUMNS.category, y, 100, head);
    y += 15;
    separator(y - 2, MARGIN + INDENT, COLORS.soft);
  };

  y += 18;
  // Titolo, intestazione e almeno due righe devono stare insieme.
  ensure(110);
  blockTop = y;
  text(t.list, MARGIN + INDENT, y, 300, { size: 13 });
  y += 26;
  tableHeader();

  for (const row of data.rows) {
    // Sotto la riga: le singole letture (se più d'una) e la nota.
    const details = [];
    if (row.readings.length > 1) {
      const list = row.readings
        .map((r) => `${r.systolic}/${r.diastolic}${r.pulse != null ? ` (${r.pulse} bpm)` : ""}`)
        .join("  ·  ");
      details.push(t.averageOfReadings(row.readings.length, list));
    }
    const note = (row.notes || "").trim();
    // Una nota lunghissima non deve sfondare la pagina.
    if (note) details.push(t.note(note.length > 600 ? `${note.slice(0, 600)}…` : note));

    const detailWidth = CONTENT - INDENT;
    const heights = details.map((d) => wrappedHeight(d, detailWidth, 8));
    const height = 19 + heights.reduce((a, h) => a + h + 1, 0) + (details.length ? 3 : 0);

    if (y + height > BOTTOM) {
      bar(blockTop, y);
      startPage();
      blockTop = y;
      tableHeader();
    }

    const top = y + 3;
    text(rowDay.format(row.date), COLUMNS.date, top, 148, { size: 9.5 });
    text(time.format(row.date), COLUMNS.time, top, 72, { size: 9.5 });
    text(`${row.systolic}/${row.diastolic}`, COLUMNS.pressure, top, 100, { size: 10, font: bold });
    text(row.pulse != null ? String(row.pulse) : "–", COLUMNS.pulse, top, 60, { size: 9.5 });
    if (input.showsCategories) {
      dot(COLUMNS.category + 3.5, top + 5, 3.5, CATEGORY_COLORS[row.category]);
      text(w.categories[row.category], COLUMNS.category + 12, top, 90, { size: 9.5 });
    }
    let detailY = y + 17;
    details.forEach((detail, i) => {
      wrapped(detail, COLUMNS.date, detailY, detailWidth);
      detailY += heights[i] + 1;
    });
    y += height;
    separator(y - 1, MARGIN + INDENT);
  }
  bar(blockTop, y);

  y += 12;
  ensure(wrappedHeight(w.disclaimer, CONTENT, 8.5) + 4);
  wrapped(w.disclaimer, MARGIN, y, CONTENT, { size: 8.5 });

  // Il piè di pagina per ultimo: «pagina 2 di 5» si sa solo alla fine.
  const pages = pdf.getPages();
  pages.forEach((current, i) => {
    const top = PAGE.height - FOOTER;
    rect(0, top, PAGE.width, FOOTER, COLORS.band, current);
    text(t.generated(day.format(generatedAt)), MARGIN, top + 11, 240, { size: 8, on: current });
    text(`${input.subjectName}  •  ${t.page(i + 1, pages.length)}`, PAGE.width - MARGIN - 270, top + 11, 270, {
      size: 8, right: true, on: current,
    });
  });

  return pdf.save();
}
