/**
 * Voci di elenco in quattro lingue e formati di data.
 *
 * Qui, e solo qui, si sceglie la lingua di un elenco o di una data. I ternari
 * «inglese o italiano» sparsi nelle pagine facevano vedere l'italiano a francesi
 * e spagnoli: per un testo nuovo si scrivono le quattro lingue e si passa da qui.
 */
const LOCALE_TAGS = { it: "it-IT", en: "en-US", fr: "fr-FR", es: "es-ES" };

export const localeTag = (locale) => LOCALE_TAGS[locale] || "it-IT";

/** Nome del giorno, 0 = lunedì (il 2024 comincia di lunedì). */
export function weekdayName(index, locale) {
  const name = new Intl.DateTimeFormat(localeTag(locale), { weekday: "long" }).format(
    new Date(2024, 0, 1 + index)
  );
  return name.charAt(0).toUpperCase() + name.slice(1);
}

/** La voce `{ it, en, fr, es }` nella lingua dell'app; se manca, inglese e poi italiano. */
export const pick = (info, locale) => (info ? (info[locale] ?? info.en ?? info.it) : "");
