/**
 * Visibilità degli elementi di famiglia che hanno una scelta di condivisione
 * (eventi del calendario, note): «Tutta la famiglia», «Membri selezionati»,
 * «Solo io». Stessi valori di `KBVisibilityScope` su iOS e Android, della web
 * app e di `isVisibleTo` in `calendarExport.js`: `family` (anche assente o
 * sconosciuto), `members`, `private`.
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
 * @return {string[]} chi può essere avvisato
 */
function membersWhoCanSee(data, memberUids) {
  const scope = data && data.visibilityScope;
  if (scope === "private") return [];
  if (scope === "members") {
    const allowed = new Set(
      Array.isArray(data.visibilityMemberIds) ? data.visibilityMemberIds : []);
    return memberUids.filter((uid) => allowed.has(uid));
  }
  return memberUids;
}

module.exports = {membersWhoCanSee};
