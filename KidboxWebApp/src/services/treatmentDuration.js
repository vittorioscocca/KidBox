/**
 * La durata di una cura in mesi di calendario. Allineato a iOS
 * `KBTreatmentDuration` e ad Android `TreatmentDuration`.
 *
 * I mesi non sono un campo salvato: si scrive sempre `durationDays`, che leggono
 * griglia delle dosi, calendario, promemoria dei telefoni e build vecchie.
 * «2 mesi» diventa i giorni che coprono due mesi di calendario dalla data
 * d'inizio, e da lì si riconosce.
 */
export const MAX_MONTHS = 24;

const AVERAGE_MONTH_DAYS = 30.436875;
const DAY_MILLIS = 24 * 60 * 60 * 1000;

/** Mezzogiorno locale: il cambio dell'ora non sposta il conto dei giorni. */
function noon(millis) {
  const date = new Date(millis);
  date.setHours(12, 0, 0, 0);
  return date;
}

/** Giorni coperti da `months` mesi di calendario a partire da `startMillis`. */
export function daysForMonths(months, startMillis) {
  const first = noon(startMillis);
  // Come sui telefoni, il 31 gennaio più un mese è il 28 febbraio:
  // `setMonth` da solo scivolerebbe al 3 marzo.
  const end = new Date(first);
  end.setDate(1);
  end.setMonth(end.getMonth() + months);
  const lastDay = new Date(end.getFullYear(), end.getMonth() + 1, 0).getDate();
  end.setDate(Math.min(first.getDate(), lastDay));
  return Math.round((end - first) / DAY_MILLIS);
}

/** I mesi, se `days` copre esattamente dei mesi di calendario interi; altrimenti `null`. */
export function wholeMonths(days, startMillis) {
  if (!startMillis) return null;
  const months = Math.round(days / AVERAGE_MONTH_DAYS);
  return months >= 1 && daysForMonths(months, startMillis) === days ? months : null;
}

/** L'ultimo giorno della cura, l'`endDate` dei telefoni: inizio + giorni − 1. */
export function endDateFor(days, startMillis) {
  const date = new Date(startMillis);
  date.setDate(date.getDate() + days - 1);
  return date.getTime();
}

/** «2 mesi» oppure «10 giorni», con i testi di `health.treatments`. */
export function durationLabel(days, startMillis, texts) {
  const months = wholeMonths(days, startMillis);
  return months != null ? texts.months(months) : texts.days(days);
}
