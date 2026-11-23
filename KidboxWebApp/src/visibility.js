/**
 * Visibilità dei contenuti di famiglia, specchio di KBVisibilityScope su iOS.
 * Vale per eventi, to-do e note (wallet e password hanno le proprie varianti,
 * con default «solo io» invece di «tutta la famiglia»).
 */

export const VISIBILITY_FAMILY = "family";
export const VISIBILITY_MEMBERS = "members";
/** Valore salvato per «Solo io». */
export const VISIBILITY_PRIVATE = "private";

/** `KBVisibilityScope.normalized`: vuoto o ignoto → tutta la famiglia. */
export function normalizedVisibilityScope(raw) {
  if (raw === VISIBILITY_MEMBERS || raw === VISIBILITY_PRIVATE) return raw;
  return VISIBILITY_FAMILY;
}

/** `KBVisibilityScope.isVisible`: chi ha creato il contenuto lo vede sempre. */
export function isVisibleTo({ visibilityScope, visibilityMemberIds, createdBy }, uid) {
  if (!uid) return false;
  switch (normalizedVisibilityScope(visibilityScope)) {
    case VISIBILITY_FAMILY:
      return true;
    case VISIBILITY_MEMBERS:
      return createdBy === uid || (visibilityMemberIds || []).includes(uid);
    default:
      return createdBy === uid;
  }
}

/**
 * Assegnatario e visibilità di un to-do devono andare d'accordo: chi è
 * assegnato deve poter vedere il to-do, altrimenti la push «Nuovo To-Do» gli
 * porta il titolo di qualcosa che l'app poi nasconde.
 *
 * - «Solo io»: l'unico assegnatario sensato è chi l'ha creato (iOS e Android
 *   lo forzano già; il web no, fino al 23/11/2026).
 * - «Membri selezionati»: l'assegnatario entra fra i selezionati.
 * - «Tutta la famiglia»: niente da fare.
 *
 * @param {{scope: string, assignedTo: ?string, memberIds: string[], ownerUid: string}} args
 *   `ownerUid` è chi ha creato il to-do (chi lo sta scrivendo, se è nuovo).
 * @returns {{assignedTo: ?string, memberIds: string[]}}
 */
export function reconcileAssignee({ scope, assignedTo, memberIds, ownerUid }) {
  const ids = Array.isArray(memberIds) ? memberIds : [];
  switch (normalizedVisibilityScope(scope)) {
    case VISIBILITY_PRIVATE:
      return { assignedTo: ownerUid, memberIds: [] };
    case VISIBILITY_MEMBERS:
      if (assignedTo && assignedTo !== ownerUid && !ids.includes(assignedTo)) {
        return { assignedTo, memberIds: [...ids, assignedTo].sort() };
      }
      return { assignedTo, memberIds: ids };
    default:
      return { assignedTo, memberIds: [] };
  }
}
