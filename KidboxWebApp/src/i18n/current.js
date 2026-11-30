/**
 * La lingua dell'app anche fuori dai componenti: la usa `LocaleContext` per
 * partire e i servizi per i messaggi che finiscono a schermo.
 */
import { translations } from "./translations";

export const LOCALE_STORAGE_KEY = "kidbox:locale";

/** La scelta salvata, altrimenti la lingua del browser, altrimenti italiano. */
export function currentLocale() {
  let stored = null;
  try {
    stored = localStorage.getItem(LOCALE_STORAGE_KEY);
  } catch {
    // Archiviazione bloccata: si ripiega sulla lingua del browser.
  }
  if (stored && translations[stored]) return stored;
  const browser = (globalThis.navigator?.language || "it").slice(0, 2);
  return translations[browser] ? browser : "it";
}

export const currentTexts = () => translations[currentLocale()];
