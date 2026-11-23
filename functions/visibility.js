/**
 * Visibilità degli elementi di famiglia che hanno una scelta di condivisione
 * (eventi del calendario, note, documenti, tessere fedeltà, biglietti del
 * Wallet): «Tutta la famiglia», «Membri selezionati», «Solo io». Stessi valori
 * di `KBVisibilityScope` su iOS e Android, della web app e di `isVisibleTo` in
 * `calendarExport.js`: `family`, `members`, `private`. Un valore assente o
 * sconosciuto vale `family`, tranne per i biglietti del Wallet, dove i client
 * leggono «Solo io» (`normalizedVisibilityScopeForWallet`, `normalizedWallet`).
 */

/**
 * Tra i membri da avvisare per un elemento nuovo tiene solo chi lo può vedere.
 * Il creatore va escluso **prima**: qui non si guarda chi l'ha scritto.
 *
 * Perché serve: le push partono da un trigger sul documento e non sapevano
 * nulla della visibilità, quindi un evento «Solo io» arrivava comunque
 * all'altro genitore con nome, data e titolo (verificato sui log il
 * 23/11/2026).
 *
 * @param {object} data documento (`visibilityScope`, `visibilityMemberIds`)
 * @param {string[]} memberUids membri candidati, creatore escluso
 * @param {string} [fallbackScope] cosa vale un `visibilityScope` assente o
 *     sconosciuto: `family` salvo i biglietti del Wallet (`private`)
 * @return {string[]} chi può essere avvisato
 */
function membersWhoCanSee(data, memberUids, fallbackScope = "family") {
  const raw = data && typeof data.visibilityScope === "string" ?
    data.visibilityScope.trim() : "";
  const known = raw === "private" || raw === "members" || raw === "family";
  const scope = known ? raw : fallbackScope;
  if (scope === "private") return [];
  if (scope === "members") {
    const allowed = new Set(
      Array.isArray(data.visibilityMemberIds) ? data.visibilityMemberIds : []);
    return memberUids.filter((uid) => allowed.has(uid));
  }
  return memberUids;
}

/**
 * Se un singolo utente può vedere l'elemento: chi l'ha creato sempre, gli
 * altri secondo la visibilità. Serve dove il destinatario è uno solo e già
 * scelto (l'assegnatario di un to-do): la push «Nuovo To-Do» non deve
 * arrivare per qualcosa che l'app poi gli nasconde.
 *
 * @param {object} data documento (`createdBy`, `visibilityScope`, ...)
 * @param {string} uid utente da verificare
 * @param {string} [fallbackScope] vedi `membersWhoCanSee`
 * @return {boolean}
 */
function canSee(data, uid, fallbackScope = "family") {
  if (!uid) return false;
  if (data && data.createdBy === uid) return true;
  return membersWhoCanSee(data, [uid], fallbackScope).length > 0;
}

module.exports = {membersWhoCanSee, canSee};
