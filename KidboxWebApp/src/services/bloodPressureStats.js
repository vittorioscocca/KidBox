/**
 * Logica pura della scheda Pressione, porting di `BloodPressureStats.swift`,
 * `BloodPressureReport.swift` e di `BPReadings`/`BPCategory` in
 * `KBBloodPressure.swift`: periodi, bucket del grafico, statistiche, fasce,
 * programma e dati del rapporto.
 *
 * Nessun import: la usano le view, il PDF e il contesto dell'assistente, e si
 * prova con Node senza Firebase.
 */

/**
 * I tempi della procedura. Sono scritti anche nei testi della sessione e del
 * programma (traduzioni): se cambiano qui, vanno cambiati anche lì.
 */
export const BP_PROTOCOL = { restSeconds: 5 * 60, gapSeconds: 60 };

export const BP_RANGES = {
  systolic: { min: 60, max: 260 },
  diastolic: { min: 30, max: 160 },
  pulse: { min: 30, max: 220 },
};

export const BP_PLAN_DURATIONS = ["week", "month", "year", "twoYears", "forever"];
export const BP_MAX_REMINDERS = 6;
export const BP_DEFAULT_REMINDERS = [8 * 60, 20 * 60];

const DAY_MS = 24 * 3600 * 1000;

const mean = (values) =>
  values.length ? Math.round(values.reduce((a, b) => a + b, 0) / values.length) : null;

/* ── Letture ─────────────────────────────────────────────────────────────── */

/** Stessa forma dei client nativi: `[{"s":120,"d":80,"p":60}]`, `p` assente se ignoto. */
export function encodeReadings(readings) {
  return JSON.stringify(
    readings.map((r) => ({
      s: r.systolic,
      d: r.diastolic,
      ...(r.pulse != null ? { p: r.pulse } : {}),
    }))
  );
}

export function decodeReadings(json) {
  try {
    const list = JSON.parse(json || "[]");
    if (!Array.isArray(list)) return [];
    return list
      .filter((r) => Number.isFinite(r?.s) && Number.isFinite(r?.d))
      .map((r) => ({ systolic: r.s, diastolic: r.d, pulse: Number.isFinite(r.p) ? r.p : null }));
  } catch {
    return [];
  }
}

/** Una lettura è salvabile se i valori stanno nelle stesse scale delle rotelle di iOS. */
export function isValidReading(reading) {
  const within = (v, { min, max }) => Number.isInteger(v) && v >= min && v <= max;
  return (
    within(reading.systolic, BP_RANGES.systolic) &&
    within(reading.diastolic, BP_RANGES.diastolic) &&
    (reading.pulse == null || within(reading.pulse, BP_RANGES.pulse))
  );
}

/** Media aritmetica arrotondata. `null` se non ci sono letture. */
export function averageReadings(readings) {
  if (!readings.length) return null;
  return {
    systolic: mean(readings.map((r) => r.systolic)),
    diastolic: mean(readings.map((r) => r.diastolic)),
    pulse: mean(readings.map((r) => r.pulse).filter((p) => p != null)),
  };
}

/* ── Fasce ───────────────────────────────────────────────────────────────── */

/**
 * Fasce indicative (ESH/ESC per adulti). Non è una diagnosi: serve solo a
 * colorare il grafico. Per i figli le soglie sono diverse e non si colora.
 */
export function categoryOf(systolic, diastolic) {
  if (systolic >= 160 || diastolic >= 100) return "high";
  if (systolic >= 130 || diastolic >= 85) return "elevated";
  if (systolic < 90 || diastolic < 60) return "low";
  return "normal";
}

export const CATEGORY_COLORS = {
  low: "#4d8ce6",
  normal: "#3d8547",
  elevated: "#f59429",
  high: "#db4540",
};

/* ── Date ────────────────────────────────────────────────────────────────── */

export const startOfDay = (ms) => {
  const d = new Date(ms);
  d.setHours(0, 0, 0, 0);
  return d.getTime();
};

/** Aggiunge giorni di calendario (non 24 ore: il cambio dell'ora non sposta il giorno). */
export const addDays = (ms, n) => {
  const d = new Date(ms);
  d.setDate(d.getDate() + n);
  return d.getTime();
};

/** Aggiunge mesi senza sforare: il 31 gennaio più un mese è l'ultimo di febbraio. */
export const addMonths = (ms, n) => {
  const d = new Date(ms);
  const day = d.getDate();
  d.setDate(1);
  d.setMonth(d.getMonth() + n);
  const last = new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate();
  d.setDate(Math.min(day, last));
  return d.getTime();
};

export const sameDay = (a, b) => startOfDay(a) === startOfDay(b);

const capitalize = (s) => (s ? s.charAt(0).toUpperCase() + s.slice(1) : s);

const format = (ms, tag, options) => new Intl.DateTimeFormat(tag, options).format(new Date(ms));

/** Primo giorno della settimana: domenica per l'inglese americano, lunedì altrove. */
const weekStartsOn = (tag) => (tag === "en-US" ? 0 : 1);

/* ── Periodi del grafico ─────────────────────────────────────────────────── */

/** Intervallo [inizio, fine) del periodo, spostato di `offset` unità (0 = corrente). */
export function periodInterval(period, offset, tag, now = Date.now()) {
  if (period === "week") {
    const today = startOfDay(now);
    const back = (new Date(today).getDay() - weekStartsOn(tag) + 7) % 7;
    const start = addDays(today, -back + offset * 7);
    return { start, end: addDays(start, 7) };
  }
  const d = new Date(now);
  if (period === "month") {
    const start = new Date(d.getFullYear(), d.getMonth() + offset, 1).getTime();
    return { start, end: addMonths(start, 1) };
  }
  const start = new Date(d.getFullYear() + offset, 0, 1).getTime();
  return { start, end: new Date(d.getFullYear() + offset + 1, 0, 1).getTime() };
}

export function periodTitle(period, interval, tag) {
  const last = interval.end - 1;
  if (period === "year") return String(new Date(interval.start).getFullYear());
  if (period === "month") {
    return capitalize(format(interval.start, tag, { month: "short", year: "numeric" }));
  }
  const to = format(last, tag, { day: "numeric", month: "short", year: "numeric" });
  // Settimana a cavallo di due mesi: «30 giu – 6 lug 2024».
  if (new Date(interval.start).getMonth() !== new Date(last).getMonth()) {
    return `${format(interval.start, tag, { day: "numeric", month: "short" })} – ${to}`;
  }
  if (tag === "en-US") {
    return `${format(interval.start, tag, { month: "short", day: "numeric" })}–${to}`;
  }
  return `${new Date(interval.start).getDate()}–${to}`;
}

/** Le misurazioni vive dentro l'intervallo, dalla più recente. */
export function entriesIn(entries, interval) {
  return entries
    .filter((e) => !e.isDeleted && e.measuredAt >= interval.start && e.measuredAt < interval.end)
    .sort((a, b) => b.measuredAt - a.measuredAt);
}

function bucket(id, label, axisLabel, entries, interval, tooltipTitle, listTitle) {
  const sys = entries.map((e) => e.avgSystolic);
  const dia = entries.map((e) => e.avgDiastolic);
  return {
    id,
    label,
    axisLabel,
    entries,
    interval,
    tooltipTitle,
    listTitle,
    isEmpty: entries.length === 0,
    sysMax: sys.length ? Math.max(...sys) : 0,
    sysMin: sys.length ? Math.min(...sys) : 0,
    diaMax: dia.length ? Math.max(...dia) : 0,
    diaMin: dia.length ? Math.min(...dia) : 0,
    avgSystolic: mean(sys) ?? 0,
    avgDiastolic: mean(dia) ?? 0,
  };
}

/** Un punto del grafico: un giorno (settimana, mese) o un mese (anno). */
export function buckets(period, interval, entries, tag) {
  const dayBucket = (i, day, label, axisLabel) =>
    bucket(
      i,
      label,
      axisLabel,
      entries.filter((e) => sameDay(e.measuredAt, day)),
      { start: day, end: addDays(day, 1) },
      format(day, tag, { day: "numeric", month: "short" }),
      format(day, tag, { day: "numeric", month: "long", year: "numeric" })
    );

  if (period === "week") {
    return Array.from({ length: 7 }, (_, i) => {
      const day = addDays(interval.start, i);
      const label = capitalize(format(day, tag, { weekday: "short" }));
      return dayBucket(i, day, label, label);
    });
  }
  if (period === "month") {
    const first = new Date(interval.start);
    const days = new Date(first.getFullYear(), first.getMonth() + 1, 0).getDate();
    return Array.from({ length: days }, (_, i) => {
      const n = i + 1;
      return dayBucket(i, addDays(interval.start, i), String(n), n % 5 === 0 ? String(n) : null);
    });
  }
  return Array.from({ length: 12 }, (_, i) => {
    const month = addMonths(interval.start, i);
    const end = addMonths(month, 1);
    const name = format(month, tag, { month: "narrow" }).toUpperCase();
    return bucket(
      i,
      name,
      name,
      entries.filter((e) => e.measuredAt >= month && e.measuredAt < end),
      { start: month, end },
      capitalize(format(month, tag, { month: "long" })),
      capitalize(format(month, tag, { month: "long", year: "numeric" }))
    );
  });
}

export function summary(entries) {
  if (!entries.length) return null;
  const pick = (better) => entries.reduce((best, e) => (better(e, best) ? e : best), entries[0]);
  return {
    avgSystolic: mean(entries.map((e) => e.avgSystolic)),
    avgDiastolic: mean(entries.map((e) => e.avgDiastolic)),
    avgPulse: mean(entries.map((e) => e.avgPulse).filter((p) => p != null)),
    maxSystolic: pick((e, best) => e.avgSystolic > best.avgSystolic),
    maxDiastolic: pick((e, best) => e.avgDiastolic > best.avgDiastolic),
    minSystolic: pick((e, best) => e.avgSystolic < best.avgSystolic),
  };
}

/** Limiti dell'asse del grafico: almeno 40–140, a passi di 20. */
export function chartRange(list) {
  const filled = list.filter((b) => !b.isEmpty);
  const highest = filled.length ? Math.max(...filled.map((b) => b.sysMax)) : 0;
  const lowest = filled.length ? Math.min(...filled.map((b) => b.diaMin)) : 60;
  return {
    top: Math.max(140, Math.ceil(highest / 20) * 20),
    bottom: Math.min(40, Math.floor(lowest / 20) * 20),
  };
}

/* ── Programma ───────────────────────────────────────────────────────────── */

/** Data di fine a partire dall'inizio; `null` = per sempre. */
export function planEndDate(duration, startMs) {
  const day = startOfDay(startMs);
  switch (duration) {
    case "week": return addDays(day, 7);
    case "month": return addMonths(day, 1);
    case "year": return addMonths(day, 12);
    case "twoYears": return addMonths(day, 24);
    default: return null;
  }
}

/** Attivo e non scaduto. */
export function isPlanRunning(plan, now = Date.now()) {
  if (!plan?.isActive || plan.isDeleted) return false;
  if (plan.endDate != null && plan.endDate <= now) return false;
  return (plan.startDate ?? 0) <= now + DAY_MS;
}

/** Sessioni completate oggi per questo programma. */
export function sessionsToday(plan, entries, now = Date.now()) {
  return entries.filter(
    (e) => !e.isDeleted && e.planId === plan.id && sameDay(e.measuredAt, now)
  ).length;
}

export function timeString(minutes) {
  return `${String(Math.floor(minutes / 60)).padStart(2, "0")}:${String(minutes % 60).padStart(2, "0")}`;
}

export function minutesFromTime(value) {
  const [h, m] = String(value || "").split(":").map(Number);
  return Number.isFinite(h) && Number.isFinite(m) ? h * 60 + m : null;
}

/** Un orario nuovo a quattro ore dall'ultimo, per non partire da mezzanotte. */
export function nextSuggestedMinutes(times) {
  const last = times.length ? Math.max(...times) : 8 * 60;
  return Math.min(last + 4 * 60, 23 * 60);
}

/* ── Rapporto ────────────────────────────────────────────────────────────── */

export const BP_REPORT_RANGES = ["month", "threeMonths", "sixMonths", "year", "all", "custom"];

/** Intervallo [inizio, fine) a giorni interi. `null` = tutte le misurazioni. */
export function reportInterval(range, customFrom, customTo, now = Date.now()) {
  const today = startOfDay(now);
  const tomorrow = addDays(today, 1);
  const back = (months) => ({ start: addMonths(today, -months), end: tomorrow });
  switch (range) {
    case "month": return back(1);
    case "threeMonths": return back(3);
    case "sixMonths": return back(6);
    case "year": return back(12);
    case "custom":
      return {
        start: startOfDay(Math.min(customFrom, customTo)),
        end: addDays(startOfDay(Math.max(customFrom, customTo)), 1),
      };
    default: return null;
  }
}

/**
 * Resti più grandi: arrotondando ogni fascia per conto suo il totale può fare
 * 99 o 101, e su un documento per il medico si nota.
 */
export function percentages(counts) {
  const total = counts.reduce((a, b) => a + b, 0);
  if (!total) return counts.map(() => 0);
  const out = counts.map((c) => Math.floor((c * 100) / total));
  const missing = 100 - out.reduce((a, b) => a + b, 0);
  counts
    .map((c, i) => ({ i, rest: (c * 100) % total }))
    .sort((a, b) => (a.rest === b.rest ? a.i - b.i : b.rest - a.rest))
    .slice(0, missing)
    .forEach(({ i }) => { out[i] += 1; });
  return out;
}

/** I numeri del rapporto, dalle righe (dalla più recente). */
export function reportData(rows) {
  const average = (list) =>
    list.length
      ? { systolic: mean(list.map((r) => r.systolic)), diastolic: mean(list.map((r) => r.diastolic)) }
      : null;
  const rowsWithCategory = rows.map((r) => ({ ...r, category: categoryOf(r.systolic, r.diastolic) }));
  const order = ["high", "elevated", "normal", "low"];
  const groups = order.map((c) => rowsWithCategory.filter((r) => r.category === c));
  const percent = percentages(groups.map((g) => g.length));
  const pulses = rows.map((r) => r.pulse).filter((p) => p != null);
  const pick = (better) =>
    rows.length ? rowsWithCategory.reduce((best, r) => (better(r, best) ? r : best)) : null;
  return {
    rows: rowsWithCategory,
    average: average(rows),
    shares: order.map((category, i) => ({
      category,
      count: groups[i].length,
      percent: percent[i],
      average: average(groups[i]),
    })),
    pulses,
    averagePulse: mean(pulses),
    highestSystolic: pick((r, best) => r.systolic > best.systolic),
    highestDiastolic: pick((r, best) => r.diastolic > best.diastolic),
    lowestSystolic: pick((r, best) => r.systolic < best.systolic),
  };
}
