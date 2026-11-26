/**
 * Scadenze del veicolo: ripetizione e nomi liberi. Funzioni pure, gemelle di
 * `VehicleDeadlineRecurrence` e `VehicleCustomDeadline` su iOS e Android.
 *
 * La data salvata è quella di partenza e non si riscrive: la prossima si
 * calcola sempre da lì (`partenza + k × N`), così «31 gennaio, ogni mese»
 * torna al 31 dopo febbraio.
 */

export const FIXED_KINDS = ["insurance", "revision", "tax", "service"];
export const FIXED_FIELDS = {
  insurance: "insuranceExpiryDate",
  revision: "revisionExpiryDate",
  tax: "taxExpiryDate",
  service: "nextServiceDate",
};
/** Nomi delle fisse per il quaderno dell'assistente, che è in italiano. */
export const DEADLINE_LABELS_IT = {
  insurance: "Assicurazione",
  revision: "Revisione",
  tax: "Bollo",
  service: "Tagliando",
};
const UNIT_IT = {
  day: ["giorno", "giorni"],
  week: ["settimana", "settimane"],
  month: ["mese", "mesi"],
  year: ["anno", "anni"],
};
export const repeatIt = (rule) =>
  rule.every === 1 ? `ogni ${UNIT_IT[rule.unit][0]}` : `ogni ${rule.every} ${UNIT_IT[rule.unit][1]}`;

export const REPEAT_UNITS = ["day", "week", "month", "year"];

/** `{ unit, every }`, o null: la scadenza non si ripete. */
export function parseRepeat(unit, every) {
  if (!REPEAT_UNITS.includes(unit) || !Number.isInteger(every) || every < 1) return null;
  return { unit, every };
}

/** Formato `"month:2"` di `deadlineRepeats`. */
export function decodeRepeat(encoded) {
  const [unit, every] = String(encoded || "").split(":");
  return parseRepeat(unit, Number(every));
}

export const encodeRepeat = (rule) => (rule ? `${rule.unit}:${rule.every}` : "");

const startOfDay = (ms) => {
  const d = new Date(ms);
  return new Date(d.getFullYear(), d.getMonth(), d.getDate()).getTime();
};

/** L'occorrenza numero `index`, stessa ora della partenza (ora locale). */
function occurrence(anchor, rule, index) {
  const d = new Date(anchor);
  if (rule.unit === "day" || rule.unit === "week") {
    d.setDate(d.getDate() + index * rule.every * (rule.unit === "week" ? 7 : 1));
    return d.getTime();
  }
  const months = index * rule.every * (rule.unit === "year" ? 12 : 1);
  const day = d.getDate();
  d.setDate(1);
  d.setMonth(d.getMonth() + months);
  // Mese più corto: ultimo giorno, senza scivolare in quello dopo.
  const last = new Date(d.getFullYear(), d.getMonth() + 1, 0).getDate();
  d.setDate(Math.min(day, last));
  return d.getTime();
}

/** Le prime `count` occorrenze dal giorno di `from` in poi (compreso). */
export function occurrences(anchor, rule, from, count) {
  const floor = startOfDay(from);
  const periodDays = { day: 1, week: 7, month: 31, year: 366 }[rule.unit] * rule.every;
  // Stima per difetto: i giorni di un mese e di un anno sono presi al massimo.
  let index = Math.max(0, Math.floor((floor - anchor) / (periodDays * 86_400_000)) - 1);
  const result = [];
  while (result.length < count) {
    const date = occurrence(anchor, rule, index);
    if (startOfDay(date) >= floor) result.push(date);
    index += 1;
  }
  return result;
}

/** La data da mostrare: senza ripetizione è quella salvata. */
export function upcomingDate(anchor, rule, now = Date.now()) {
  if (!anchor || !rule) return anchor || null;
  return occurrences(anchor, rule, now, 1)[0];
}

/** Scaduta solo da ieri in giù: il giorno stesso è ancora «in scadenza». */
export const isPastDay = (ms, now = Date.now()) => startOfDay(ms) < startOfDay(now);

/**
 * Tutte le scadenze impostate di un veicolo letto da `readVehicle`, dalla più
 * vicina: `{ key, kind, customId, title, anchor, date, repeat }`. `title` solo
 * per quelle libere (vuoto se il nome non si apre).
 */
export function vehicleDeadlines(vehicle, now = Date.now()) {
  const fixed = FIXED_KINDS.filter((kind) => vehicle[FIXED_FIELDS[kind]]).map((kind) => {
    const anchor = vehicle[FIXED_FIELDS[kind]];
    const repeat = decodeRepeat(vehicle.deadlineRepeats?.[kind]);
    return { key: kind, kind, customId: null, title: null, anchor, date: upcomingDate(anchor, repeat, now), repeat };
  });
  const custom = (vehicle.customDeadlines || []).map((c) => {
    const repeat = parseRepeat(c.repeatUnit, c.repeatEvery);
    return {
      key: `custom_${c.id}`,
      kind: "custom",
      customId: c.id,
      title: c.title,
      anchor: c.date,
      date: upcomingDate(c.date, repeat, now),
      repeat,
    };
  });
  return [...fixed, ...custom].sort((a, b) => a.date - b.date);
}
