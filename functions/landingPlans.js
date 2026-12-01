/* eslint-disable max-len */
/**
 * Listino dei piani per la landing (`kidboxapp.com`), al rewrite di Hosting
 * `/api/plans`: stessa origine della pagina, niente CORS e niente chiave API.
 *
 * Perché esiste (01/12/2026): la landing leggeva `config/plans` con la REST di
 * Firestore e senza App Check. Con l'enforcement di App Check su Firestore
 * quella lettura verrebbe rifiutata e le card tornerebbero in silenzio a
 * quelle generate al deploy. L'Admin SDK non passa da App Check.
 *
 * Costo: la risposta porta `s-maxage`, quindi la CDN di Hosting la serve dalla
 * cache e la funzione (con una lettura Firestore) gira al massimo una volta
 * ogni pochi minuti per nodo della CDN, non a ogni visita. Un listino
 * cambiato dalla console admin compare entro `s-maxage`.
 *
 * Risposta: `{plans}` con lo stesso oggetto che `assets/plans.js` ricavava
 * dalla REST: mappe, liste, numeri, stringhe, booleani e null; i tipi senza
 * equivalente JSON (Timestamp, GeoPoint, riferimenti) diventano null, come
 * faceva `fromFirestore` lato pagina.
 */

const {onRequest} = require("firebase-functions/v2/https");
const {getFirestore} = require("firebase-admin/firestore");
const logger = require("firebase-functions/logger");

/**
 * Riduce un valore letto dall'Admin SDK a JSON puro.
 * @param {*} v
 * @return {*}
 */
function plain(v) {
  if (v === null || v === undefined) return null;
  if (typeof v === "string" || typeof v === "number" || typeof v === "boolean") return v;
  if (Array.isArray(v)) return v.map(plain);
  if (typeof v === "object" && Object.getPrototypeOf(v) === Object.prototype) {
    const out = {};
    for (const [k, x] of Object.entries(v)) out[k] = plain(x);
    return out;
  }
  return null;
}

exports.landingPlans = onRequest(
    {
      region: "europe-west1",
      cors: false,
      maxInstances: 2,
      // Come landingLike: il processo carica tutto index.js, 128MiB non basta.
      memory: "256MiB",
    },
    async (req, res) => {
      if (req.method !== "GET" && req.method !== "HEAD") {
        res.status(405).send("");
        return;
      }
      try {
        const snap = await getFirestore().collection("config").doc("plans").get();
        const plans = snap.exists ? plain(snap.get("plans")) : null;
        if (!plans) {
          // Niente cache su un vuoto: la pagina tiene le card del deploy.
          res.set("Cache-Control", "no-store").status(404).json({error: "not_found"});
          return;
        }
        res.set("Cache-Control", "public, max-age=60, s-maxage=300").json({plans});
      } catch (e) {
        logger.error("landingPlans: failed", {error: e.message});
        res.set("Cache-Control", "no-store").status(500).json({error: "internal"});
      }
    },
);

exports._plain = plain;
