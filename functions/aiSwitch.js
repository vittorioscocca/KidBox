/**
 * Interruttore generale dell'AI: `config/ai.enabled`.
 *
 * Con `enabled: false` nessuna funzione chiama Anthropic: le callable
 * rispondono `unavailable` con `reason: "ai-disabled"` prima di scalare
 * messaggi, i trigger e gli scheduler si fermano al punto della chiamata,
 * la chat della landing risponde col ripiego del tetto giornaliero. Si
 * riaccende mettendo `enabled: true` (o cancellando il campo): nessun deploy.
 *
 * Il valore resta in memoria 30 secondi per istanza. Documento assente =
 * acceso; lettura fallita = ultimo valore letto (acceso se non ce n'è uno).
 */
const {getFirestore} = require("firebase-admin/firestore");
const logger = require("firebase-functions/logger");
const {HttpsError} = require("firebase-functions/v2/https");

const TTL_MS = 30 * 1000;
let cache = {at: 0, enabled: true, loaded: false};

/** @return {Promise<boolean>} */
async function aiEnabled() {
  const now = Date.now();
  if (cache.loaded && now - cache.at < TTL_MS) return cache.enabled;
  try {
    const snap = await getFirestore().collection("config").doc("ai").get();
    const off = snap.exists && snap.get("enabled") === false;
    cache = {at: now, enabled: !off, loaded: true};
  } catch (e) {
    logger.warn("aiSwitch: lettura config/ai fallita, tengo l'ultimo valore",
        {error: e.message});
    cache = {...cache, at: now};
  }
  return cache.enabled;
}

/** Per le callable: errore leggibile dai client, prima di toccare le quote. */
async function assertAIEnabled() {
  if (!(await aiEnabled())) {
    throw new HttpsError("unavailable",
        "L'assistente AI è momentaneamente sospeso.", {reason: "ai-disabled"});
  }
}

/** Per i punti di chiamata (trigger, scheduler, helper): errore semplice. */
async function guardAICall(where) {
  if (!(await aiEnabled())) {
    logger.info("aiSwitch: chiamata AI saltata, interruttore spento", {where});
    const err = new Error("ai-disabled");
    err.code = "ai-disabled";
    throw err;
  }
}

module.exports = {aiEnabled, assertAIEnabled, guardAICall};
