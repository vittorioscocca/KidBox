/**
 * Enforcement di App Check **per famiglia**, sulle callable.
 *
 * Perché non l'interruttore di prodotto: Firestore, Storage e Auth si
 * accendono dalla console per **tutto il progetto**, e al 23/11/2026 il 12%
 * delle richieste Firestore arriva senza attestazione valida — non per abuso,
 * ma perché di notte i telefoni si svegliano in background e sparano le
 * richieste prima che il token si rinnovi. Quel rinnovo fallisce per rete, il
 * client allega un token segnaposto, e la richiesta risulta non valida.
 * Accendere lì negherebbe il sync notturno alle famiglie vere. Qui invece si
 * sceglie **chi**, si parte dalla propria famiglia, e nessun utente resta
 * fuori per sbaglio.
 *
 * Perché funziona con `enforceAppCheck: false`: la documentazione di
 * firebase-functions dice *«When false, requests with invalid tokens set
 * event.app to undefined»*. Quindi `request.app` è già una prova di
 * attestazione, senza che nessuna callable cambi per gli altri.
 *
 * Configurazione, senza deploy: `config/appCheck`
 *   { enforcedFamilyIds: ["<familyId>", …] }
 * Lista vuota o documento assente = nessuno applicato, solo log.
 *
 * ⚠️ **Fail-open per costruzione.** Se la lettura di config fallisce si tiene
 * l'ultimo valore noto, e se non ce n'è uno la lista è vuota: un problema di
 * Firestore non deve mai trasformarsi in un blocco dell'AI. Stessa regola di
 * `aiSwitch`.
 */
const admin = require("firebase-admin");
const logger = require("firebase-functions/logger");
const {HttpsError} = require("firebase-functions/v2/https");

const TTL_MS = 30 * 1000;
let cache = {at: 0, ids: [], loaded: false};

/** @return {Promise<string[]>} famiglie su cui App Check è applicato. */
async function enforcedFamilyIds() {
  const now = Date.now();
  if (cache.loaded && now - cache.at < TTL_MS) return cache.ids;
  try {
    const snap = await admin.firestore()
        .collection("config").doc("appCheck").get();
    const raw = snap.exists ? snap.get("enforcedFamilyIds") : null;
    const ids = Array.isArray(raw) ?
      raw.filter((x) => typeof x === "string" && x) : [];
    cache = {at: now, ids, loaded: true};
  } catch (e) {
    logger.warn("appCheckGate: lettura config/appCheck fallita, " +
        "tengo l'ultimo valore", {error: e.message});
    cache = {...cache, at: now};
  }
  return cache.ids;
}

/**
 * Da chiamare DOPO `assertFamilyMember` (così `familyId` è già verificato) e
 * PRIMA di scalare la quota: una chiamata negata non deve consumare nulla.
 *
 * Per le famiglie non in lista non blocca: logga soltanto, così si vede in
 * anticipo quanto verrebbe negato allargando la lista.
 *
 * @param {object} request la CallableRequest
 * @param {string} familyId famiglia già verificata
 * @param {string} where nome della callable, per i log
 */
async function assertAppCheck(request, familyId, where) {
  if (request.app) return; // attestazione presente e valida
  const ids = await enforcedFamilyIds();
  const enforced = ids.includes(familyId);
  logger[enforced ? "warn" : "info"](
      enforced ?
        "appCheckGate: chiamata NEGATA, nessuna attestazione" :
        "appCheckGate: nessuna attestazione (famiglia non applicata)",
      {where, familyId, uid: request.auth?.uid, enforced});
  if (!enforced) return;
  throw new HttpsError("permission-denied",
      "Questa richiesta non supera la verifica di sicurezza dell'app. " +
      "Aggiorna KidBox all'ultima versione dallo store e riprova.",
      {reason: "app-check"});
}

module.exports = {assertAppCheck, enforcedFamilyIds};
