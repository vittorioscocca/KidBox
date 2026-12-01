/* eslint-disable max-len */
const {onCall, HttpsError} = require("firebase-functions/v2/https");
const {onDocumentCreated, onDocumentDeleted, onDocumentWritten} = require("firebase-functions/v2/firestore");
const logger = require("firebase-functions/logger");
const admin = require("firebase-admin");
const {onSchedule} = require("firebase-functions/v2/scheduler");
// Analytics utenti attivi — internal/analytics-active-users.md. I trigger di
// scrittura stanno in analytics.js; qui serve solo per `askAI`, che è l'unica
// azione di valore senza una scrittura Firestore dietro.
const {
  logEvent: logAnalyticsEvent,
  LAST_OPEN_DOC,
} = require("./analytics");
// Catalogo piani: quote/prezzi/feature vivono SOLO in functions/plans.json.
// Vedi functions/plansConfig.js e internal/plans-source-of-truth.md.
const plansConfig = require("./plansConfig");
const proTrial = require("./proTrial");
const {stripExpiredInviteSecrets} = require("./invitesCleanup");
const deletedContent = require("./deletedContent");
const {membersWhoCanSee, canSee} = require("./visibility");
// Testi delle notifiche push per lingua: il client scrive la lingua scelta su
// `users/{uid}.notificationLanguage`, qui si traduce la cornice prima di inviare.
const {
  DEFAULT_LANG,
  normalizeLang,
  t: tn,
  walletKindLabel,
  formatLongDate,
  formatShortDateTime,
  formatCurrency,
} = require("./notificationsI18n");
const STORAGE_BUCKET = "kidbox-42cd7-eu";

/** Stima foto visita pediatrica (allineata a initStorageUsage / client). */
const VISIT_PHOTO_ESTIMATE_BYTES = 200 * 1024;

/**
 * Pagina per le cancellazioni massive. Il limite duro di un batch Firestore è
 * 500 operazioni: si sta sotto con margine, così un eventuale write aggiuntivo
 * nello stesso batch non fa saltare il commit.
 */
const BATCH_DELETE_PAGE = 450;

admin.initializeApp();

/**
 * Ref al documento stats/storage di una famiglia.
 * @param {string} familyId
 * @return {FirebaseFirestore.DocumentReference}
 */
function storageStatsRef(familyId) {
  return admin.firestore()
      .collection("families").doc(familyId)
      .collection("stats").doc("storage");
}

/**
 * Aggiorna usedBytes e il breakdown per sezione con un delta atomico.
 * @param {string} familyId
 * @param {number} delta - Byte da aggiungere (positivo) o sottrarre (negativo).
 * @param {string|null} section - Sezione da aggiornare.
 * @return {Promise<void>}
 */
async function updateStorageBytes(familyId, delta, section = null) {
  if (delta === 0) return;

  const update = {
    usedBytes: admin.firestore.FieldValue.increment(delta),
    lastUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };

  if (section) {
    // Oggetto annidato, NON la chiave `sections.${section}`: in `set()` un
    // punto nel nome del campo è letterale e non un percorso — solo `update()`
    // lo interpreta. Scritta così, per mesi questa funzione ha incrementato
    // campi di primo livello chiamati "sections.documents", "sections.chat"…
    // che nessuno leggeva, mentre la mappa `sections` che legge
    // getStorageUsage restava ferma all'ultimo ricalcolo completo.
    // Verificato l'11/09/2026 sul documento reale, che conteneva entrambi.
    update.sections = {
      [section]: admin.firestore.FieldValue.increment(delta),
    };
  }

  await storageStatsRef(familyId).set(update, {merge: true});
}

/**
 * Cartelle Storage degli allegati sanitari. Esami, visite e terapie salvano i
 * loro allegati come normali record in `families/{id}/documents`, quindi senza
 * questa distinzione i loro byte finivano nella sezione «Documenti» e «Salute»
 * restava a zero. Il totale era giusto, la ripartizione no.
 * I percorsi li costruiscono `ExamAttachmentService`/`VisitAttachmentService`/
 * `TreatmentAttachmentService` (iOS) e `HealthAttachmentService` (Android):
 * gli allegati di veicoli, animali e casa restano documenti.
 */
const SALUTE_ATTACHMENT_FOLDERS = new Set([
  "exam-attachments",
  "visit-attachments",
  "treatment-attachments",
]);

/**
 * Sezione di spazio a cui appartiene un record di `documents`, dal suo
 * `storagePath` (`families/{familyId}/{cartella}/…`).
 * @param {object|null} data - Dati del documento Firestore.
 * @return {string} `"salute"` oppure `"documents"`.
 */
function documentStorageSection(data) {
  const path = typeof data?.storagePath === "string" ? data.storagePath : "";
  const parts = path.split("/");
  if (parts[0] === "families" && SALUTE_ATTACHMENT_FOLDERS.has(parts[2])) {
    return "salute";
  }
  return "documents";
}

/**
 * Returns wallet ticket PDF size in bytes (>= 0).
 * @param {object|null} data
 * @return {number}
 */
function walletPdfBytes(data) {
  const raw = data?.pdfStorageBytes;
  if (typeof raw !== "number" || !Number.isFinite(raw) || raw <= 0) return 0;
  return Math.round(raw);
}

/**
 * Resolves wallet PDF size, with fallback to Storage metadata for legacy docs.
 * @param {string} familyId
 * @param {string} ticketId
 * @param {object|null} data
 * @return {Promise<number>}
 */
async function resolveWalletPdfBytes(familyId, ticketId, data) {
  const explicit = walletPdfBytes(data);
  if (explicit > 0) return explicit;

  const path = `families/${familyId}/wallet/${ticketId}/ticket.pdf.kbenc`;
  try {
    const bucket = admin.storage().bucket(STORAGE_BUCKET);
    const [meta] = await bucket.file(path).getMetadata();
    const size = Number(meta?.size || 0);
    if (!Number.isFinite(size) || size <= 0) return 0;
    return Math.round(size);
  } catch (e) {
    logger.warn("resolveWalletPdfBytes: metadata lookup failed", {familyId, ticketId, path, err: e.message});
    return 0;
  }
}

/**
 * Ricalcola byte “media” (Firebase Storage + stime visite) dalla sola Firestore,
 * escludendo record con isDeleted === true. Allineato a initStorageUsage.
 * @param {string} familyId
 * @return {Promise<{docBytes: number, walletBytes: number, chatBytes: number, photoBytes: number, saluteBytes: number}>}
 */
async function computeMediaStorageBytesForFamily(familyId) {
  const kb = 1024;
  const mediaTypes = ["photo", "video", "audio", "document"];
  const db = admin.firestore();

  const [docsSnap, walletSnap, chatSnap, photosSnap, visitsSnap] = await Promise.all([
    db.collection("families").doc(familyId).collection("documents").where("isDeleted", "==", false).get(),
    db.collection("families").doc(familyId).collection("walletTickets").where("isDeleted", "==", false).get(),
    db.collection("families").doc(familyId).collection("chatMessages").where("isDeleted", "==", false).get(),
    db.collection("families").doc(familyId).collection("photos").where("isDeleted", "==", false).get(),
    db.collection("families").doc(familyId).collection("medicalVisits").where("isDeleted", "==", false).get(),
  ]);

  let docBytes = 0;
  let saluteAttachmentBytes = 0;
  docsSnap.forEach((d) => {
    const size = d.get("fileSize");
    if (typeof size !== "number" || size <= 0) return;
    if (documentStorageSection(d.data()) === "salute") saluteAttachmentBytes += size;
    else docBytes += size;
  });

  let walletBytes = 0;
  for (const d of walletSnap.docs) {
    walletBytes += await resolveWalletPdfBytes(familyId, d.id, d.data());
  }

  let chatBytes = 0;
  chatSnap.forEach((d) => {
    const hasMedia = d.get("mediaStoragePath");
    const type = d.get("type") || "";
    if (hasMedia && mediaTypes.includes(type)) {
      const size = d.get("mediaFileSize");
      chatBytes += (typeof size === "number" && size > 0) ? size : 512 * kb;
    }
  });

  let photoBytes = 0;
  photosSnap.forEach((d) => {
    const size = d.get("fileSize");
    if (typeof size === "number" && size > 0) photoBytes += size;
  });

  let saluteBytes = saluteAttachmentBytes;
  visitsSnap.forEach((d) => {
    const photoURLs = d.get("photoURLs");
    if (Array.isArray(photoURLs) && photoURLs.length > 0) {
      saluteBytes += photoURLs.length * VISIT_PHOTO_ESTIMATE_BYTES;
    }
  });

  return {
    docBytes,
    walletBytes,
    chatBytes,
    photoBytes,
    saluteBytes,
  };
}

/**
 * Sums notification counters from the given data.
 * @param {object} data - The counter data object.
 * @return {object}
 */
function sumCounters(data) {
  const chat = data?.chat || 0;
  const documents = data?.documents || 0;
  const location = data?.location || 0;
  const todos = data?.todos || 0;
  const shopping = data?.shopping || 0;
  const notes = data?.notes || 0;
  const calendar = data?.calendar || 0;
  const expenses = data?.expenses || 0;
  const wallet = data?.wallet || 0;

  const total = chat + documents + location + todos + shopping + notes + calendar + expenses + wallet;
  return {chat, documents, location, todos, shopping, notes, calendar, expenses, wallet, total};
}

/**
 * Increments a notification counter and returns the updated badge count.
 * @param {object} params
 * @param {string} params.familyId
 * @param {string} params.uid
 * @param {string} params.field
 * @return {Promise<number>}
 */
async function incrementCounterAndGetBadge({familyId, uid, field}) {
  const ref = admin.firestore()
      .collection("families").doc(familyId)
      .collection("counters").doc(uid);

  const now = admin.firestore.FieldValue.serverTimestamp();

  return await admin.firestore().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    const data = snap.exists ? snap.data() : {};
    const counters = sumCounters(data);

    const next = {
      chat: counters.chat + (field === "chat" ? 1 : 0),
      documents: counters.documents + (field === "documents" ? 1 : 0),
      location: counters.location + (field === "location" ? 1 : 0),
      todos: counters.todos + (field === "todos" ? 1 : 0),
      shopping: counters.shopping + (field === "shopping" ? 1 : 0),
      notes: counters.notes + (field === "notes" ? 1 : 0),
      calendar: counters.calendar + (field === "calendar" ? 1 : 0),
      expenses: counters.expenses + (field === "expenses" ? 1 : 0),
      wallet: counters.wallet + (field === "wallet" ? 1 : 0),
    };

    let badge = Math.floor(
        next.chat + next.documents + next.location + next.todos + next.shopping + next.notes + next.calendar + next.expenses + next.wallet,
    );

    if (!Number.isFinite(badge) || badge < 0) badge = 0;

    tx.set(ref, {
      [field]: admin.firestore.FieldValue.increment(1),
      updatedAt: now,
    }, {merge: true});

    return badge;
  });
}

/**
 * Incrementa il contatore di più destinatari in parallelo.
 *
 * Ogni destinatario resta una transazione a sé: il badge deve restare esatto
 * anche con due notifiche in volo sullo stesso utente, e la transazione è ciò
 * che lo garantisce. Quello che cambia è che non sono più in SERIE — un
 * messaggio in una famiglia da 5 rispondeva a 5 round trip uno dopo l'altro.
 * @param {{familyId: string, uids: string[], field: string}} params
 * @return {Promise<Map<string, number>>} uid → badge
 */
async function incrementCountersAndGetBadges({familyId, uids, field}) {
  const entries = await Promise.all(uids.map(async (uid) => [
    uid,
    await incrementCounterAndGetBadge({familyId, uid, field}),
  ]));
  return new Map(entries);
}

/**
 * Interruttore delle push, sul documento del TOKEN: `fcmTokens/{token}.enabled`.
 * Regola storica come ogni altra preferenza: **assente = acceso**.
 *
 * Sta lì e non su `users/{uid}` perché la scelta è della coppia
 * account+dispositivo: lo stesso utente può volere le notifiche spente sul
 * tablet e accese sul telefono, e chi si logga dopo sullo stesso telefono con
 * un altro account parte dalle proprie, accese — ha un token suo.
 *
 * È un gate SERVER-side di proposito. Spegnere cancellando il documento non
 * funzionerebbe: iOS e Android ripersistono il token a ogni avvio, quindi il
 * silenzio durerebbe fino al primo lancio dell'app. Qui invece passa ogni
 * invio, una volta sola. Il client, dal canto suo, tiene una copia locale
 * della scelta per uid e la riscrive a ogni registrazione: senza, la prima
 * rotazione del token (reinstallazione, ripristino, cambio account) la
 * perderebbe e le notifiche si riaccenderebbero da sole, in silenzio.
 */
const TOKEN_ENABLED_FIELD = "enabled";

/**
 * Token FCM di più utenti in una volta sola.
 *
 * Prima ogni destinatario costava 2 round trip in serie (doc `users/{uid}`
 * per le preferenze + query sui token). Qui le preferenze arrivano da un solo
 * `getAll` e le query sui token vanno in parallelo: le letture FATTURATE sono
 * le stesse, la latenza no — ed è la latenza che si paga in GB-secondi.
 *
 * Ritorna anche i `DocumentReference` dei token, così `pruneInvalidFcmTokens`
 * non deve rileggerli dopo l'invio, e la lingua scelta dal destinatario, con cui
 * chi invia traduce titolo e corpo prima della push.
 * Salta i dispositivi che hanno spento le notifiche
 * (`fcmTokens/{token}.enabled === false`): vedi
 * [TOKEN_ENABLED_FIELD]{@link TOKEN_ENABLED_FIELD}.
 * @param {string[]} uids
 * @param {?(string|string[])} prefField campo di `notificationPrefs` da
 *     rispettare; `null` per ignorare le preferenze di categoria (notifiche
 *     senza una categoria da spegnere, es. i broadcast). Con un array vince il
 *     primo campo effettivamente impostato: serve a introdurre una preferenza
 *     nuova senza tradire chi aveva già espresso una scelta su quella vecchia.
 *     NON scavalca l'interruttore del dispositivo.
 * @param {?{bypassOptOut: boolean}} opts `bypassOptOut` include anche i
 *     dispositivi spenti, marcando l'utente `optedOut: true`. È una deroga per
 *     la comunicazione indispensabile, da chiedere ESPLICITAMENTE sul singolo
 *     invio: il default resta rispettare la scelta dell'utente.
 * @return {Promise<Map<string, {tokens: string[], lang: string, optedOut:
 *     boolean, refsByToken: Map<string, FirebaseFirestore.DocumentReference>}>>}
 *     Un utente i cui dispositivi sono tutti spenti resta nella mappa con
 *     `tokens` vuoto, come chi non ha mai registrato un token: i chiamanti
 *     filtrano già con `tokensByUid.get(uid)?.tokens.length`.
 */
async function getTokensForUsers(uids, prefField = null, opts = {}) {
  const bypassOptOut = opts.bypassOptOut === true;
  const out = new Map();
  const unique = [...new Set(uids.filter(Boolean))];
  if (unique.length === 0) return out;

  const db = admin.firestore();
  const userRefs = unique.map((uid) => db.collection("users").doc(uid));

  // I doc di TUTTI i destinatari in una sola chiamata. Si leggono sempre, anche
  // senza `prefField`: serve comunque `notificationLanguage`, e una notifica
  // nella lingua sbagliata vale meno della lettura risparmiata.
  const userSnaps = await db.getAll(...userRefs);

  const wanted = [];
  const langByUid = new Map();
  unique.forEach((uid, i) => {
    const snap = userSnaps[i];
    const exists = snap && snap.exists;
    langByUid.set(uid, normalizeLang(exists ? snap.get("notificationLanguage") : null));
    const prefs = exists ? snap.get("notificationPrefs") : null;

    if (!prefField) {
      wanted.push(uid);
      return;
    }
    // Assenza di preferenze = tutto attivo: è il default storico, cambiarlo
    // silenzierebbe gli utenti che non hanno mai aperto le impostazioni.
    const fields = Array.isArray(prefField) ? prefField : [prefField];
    const chosen = prefs ?
      fields.map((f) => prefs[f]).find((v) => typeof v === "boolean") :
      undefined;
    if (chosen !== false) wanted.push(uid);
  });

  // A blocchi: `sendBroadcast` arriva a 2000 destinatari e 2000 query
  // simultanee saturerebbero il pool di connessioni gRPC. 50 alla volta è
  // già due ordini di grandezza meglio della versione in serie.
  const CHUNK = 50;
  for (let i = 0; i < wanted.length; i += CHUNK) {
    await Promise.all(wanted.slice(i, i + CHUNK).map(async (uid) => {
      const tokensSnap = await db.collection("users").doc(uid)
          .collection("fcmTokens").get();
      const tokens = [];
      const refsByToken = new Map();
      // Vero se almeno un dispositivo spento è entrato grazie alla deroga.
      // Serve a dirlo a chi ha spedito: scavalcare un opt-out è una cosa che si
      // deve vedere, non una che si scopre dalle lamentele.
      let optedOut = false;
      tokensSnap.forEach((t) => {
        const tok = t.get("token");
        if (!tok) return;
        // Questo dispositivo ha spento le notifiche. Vale anche per quelle
        // senza categoria — i broadcast della console, cioè proprio gli
        // annunci che chi ha spento percepisce come marketing. La deroga per
        // la comunicazione indispensabile esiste ma va chiesta sul singolo
        // invio: qui dentro non c'è nessuna eccezione implicita.
        if (t.get(TOKEN_ENABLED_FIELD) === false) {
          if (!bypassOptOut) return;
          optedOut = true;
        }
        tokens.push(tok);
        refsByToken.set(tok, t.ref);
      });
      out.set(uid, {tokens, refsByToken, lang: langByUid.get(uid), optedOut});
    }));
  }

  return out;
}

/**
 * Token FCM e lingua scelta di un utente (nessun filtro sulle preferenze).
 * @param {string} uid
 * @return {Promise<{tokens: string[], lang: string}>}
 */
async function getTokensAndLangForUser(uid) {
  const entry = await getTokensForUsers([uid], null).then((m) => m.get(uid));
  return {tokens: entry?.tokens || [], lang: entry?.lang || DEFAULT_LANG};
}

/**
 * Action dichiarata da `MainActivity` in AndroidManifest.xml per il tap sulle
 * notifiche mostrate dal sistema (app in background o killed).
 *
 * Senza `clickAction`, l'SDK Firebase usa l'intent MAIN/LAUNCHER: con il task
 * già esistente Android lo riporta avanti SENZA consegnare l'intent, quindi gli
 * extra col `type`/`familyId` non arrivano e il deep link non parte. Deve
 * restare identica alla stringa nel manifest.
 */
const ANDROID_NOTIFICATION_CLICK_ACTION = "it.vittorioscocca.kidbox.NOTIFICATION_CLICK";

/**
 * Indirizzo della web app. Le push web ci atterrano sopra al clic: senza un
 * link esplicito il browser aprirebbe la radice del sito, lasciando all'utente
 * il compito di ritrovare la cosa di cui parlava la notifica.
 */
const WEB_APP_BASE_URL = "https://app.kidboxapp.com";

/** `data.type` → rotta della web app. Le stesse voci della barra laterale. */
const WEB_ROUTES = {
  text: "/chat",
  todo_assigned: "/todo",
  todo_due_changed: "/todo",
  todo_reminder: "/todo",
  new_calendar_event: "/calendario",
  new_document: "/documenti",
  new_expense: "/spese",
  new_grocery_item: "/spesa",
  new_note: "/note",
  new_wallet_ticket: "/wallet",
  new_loyalty_card: "/wallet",
  wallet_ticket_reminder: "/wallet",
  geofenceEvent: "/posizione",
  // Le richieste («Chi prende Marco giovedì?»): vedi `webpushOptions`.
  family_request: "/",
  family_request_resolved: "/",
};

/**
 * Blocco `webpush` del messaggio FCM.
 *
 * Serve solo ai browser e viene ignorato da iOS e Android, quindi si può
 * aggiungere a ogni invio senza toccare il comportamento delle app native.
 * @param {?object} data payload `data` del messaggio, da cui si legge il `type`.
 * @return {object} opzioni `webpush` con link di destinazione e icona.
 */
function webpushOptions(data) {
  let route = (data && WEB_ROUTES[data.type]) || "/";
  // Una richiesta di famiglia si apre in Home, nella sua modale: la rotta
  // generica (/todo) porterebbe in una pagina dove la richiesta non c'è.
  if (data && data.requestId &&
      (data.type === "family_request" || data.type === "family_request_resolved")) {
    route = `/?richiesta=${encodeURIComponent(data.requestId)}` +
      `&famiglia=${encodeURIComponent(data.familyId || "")}`;
  }
  return {
    fcmOptions: {link: `${WEB_APP_BASE_URL}${route}`},
    notification: {
      icon: `${WEB_APP_BASE_URL}/favicon-192.png`,
      badge: `${WEB_APP_BASE_URL}/favicon-192.png`,
    },
  };
}

let chatDataOnlyCache = {at: 0, all: false, uids: new Set()};

/**
 * Chi riceve la chat come push SOLO `data` su Android, così l'anteprima si
 * decifra sul telefono (`textEnc`). Interruttore in `config/chatPush`:
 * `dataOnlyAll: true` = tutti; altrimenti solo gli account di test
 * (`config/internalUsers.uids`). Si spegne cambiando quel campo, senza deploy.
 * Il rischio è lo stesso di sempre: una ROM che non risveglia l'app a processo
 * killed (Xiaomi) fa sparire la notifica. Letto al massimo ogni 5 minuti per
 * istanza. Documenti illeggibili = nessuno, cioè il comportamento di prima.
 * @return {Promise<{all: boolean, uids: Set<string>}>}
 */
async function chatDataOnlyConfig() {
  if (Date.now() - chatDataOnlyCache.at < 5 * 60 * 1000) return chatDataOnlyCache;
  let all = false;
  let uids = new Set();
  try {
    const db = admin.firestore();
    const [push, internal] = await Promise.all([
      db.collection("config").doc("chatPush").get(),
      db.collection("config").doc("internalUsers").get(),
    ]);
    all = push.exists && push.data().dataOnlyAll === true;
    const list = (internal.exists && internal.data().uids) || [];
    uids = new Set(Array.isArray(list) ? list.filter((u) => typeof u === "string") : []);
  } catch (e) {
    logger.warn("chatDataOnlyConfig: config non leggibile", {error: e.message});
  }
  chatDataOnlyCache = {at: Date.now(), all, uids};
  return chatDataOnlyCache;
}

/**
 * Costruisce un messaggio FCM con `notification` + `data` insieme.
 *
 * `notification` (e `android.notification`) restano necessari per
 * l'affidabilità di consegna: è il sistema a mostrare la push quando l'app è
 * in background o KILLED, senza eseguire codice dell'app — con un messaggio
 * di soli dati, invece, serve che il sistema svegli il processo per farlo
 * passare da `onMessageReceived`, e su diverse ROM Android (es. Xiaomi
 * HyperOS/MIUI) questo risveglio in background è bloccato di default senza
 * il permesso "avvio automatico"/l'esenzione risparmio energia: a processo
 * killed la push non arriverebbe proprio.
 *
 * Il deep link funziona comunque anche quando è il sistema a mostrare la
 * notifica: `data` viaggia sempre nell'intent di lancio (letto da
 * `NotificationDeepLinkRouter` con fallback alle chiavi raw, es. `familyId`
 * oltre a `push_family_id`), quindi non serve che sia `onMessageReceived` a
 * girare per navigare nella sezione giusta. `title`/`body` restano anche
 * dentro `data` per quando è invece il nostro `onMessageReceived` a costruire
 * la notifica (app in foreground).
 * @param {object} params
 * @param {string[]} params.tokens
 * @param {string} params.title
 * @param {string} params.body
 * @param {Object<string, string>} params.data
 * @param {?number} params.badge omesso per i reminder, che non toccano il
 *     contatore: mettere `0` esplicito azzererebbe un badge già accumulato.
 * @return {object} messaggio pronto per `sendEachForMulticast`
 */
function buildDataOnlyMessage({tokens, title, body, data, badge}) {
  const aps = {alert: {title, body}, sound: "default"};
  if (typeof badge === "number") aps.badge = badge;
  return {
    tokens,
    notification: {title, body},
    data: {...data, title, body},
    apns: {payload: {aps}},
    webpush: webpushOptions(data),
    android: {
      priority: "high",
      notification: {
        sound: "default",
        channelId: "family_updates_v2",
        clickAction: ANDROID_NOTIFICATION_CLICK_ACTION,
        // `priority` sopra è la priorità di CONSEGNA del messaggio; questa è la
        // priorità della notifica mostrata. Da Android 8 a decidere il banner
        // "heads-up" è l'importanza del canale, ma diverse ROM (Xiaomi in
        // testa) guardano ancora questo campo per gli avvisi flottanti,
        // soprattutto quando l'app non è in esecuzione.
        notificationPriority: "PRIORITY_MAX",
        defaultSound: true,
        defaultVibrateTimings: true,
        visibility: "PUBLIC",
      },
    },
  };
}

/** Oltre questa lunghezza il blob `secure` non viaggia nella push (limite 4 KB di FCM/APNs). */
const SECURE_PUSH_MAX_CHARS = 2500;

/**
 * Il blob cifrato di un documento, se il testo che la push userebbe è vuoto.
 *
 * Cifratura delle sezioni (internal/cifratura-sezioni.md, secondo giro §5): un
 * documento sigillato ha i campi di testo a `""` e il valore vero in `secure`.
 * Il server non può leggerlo; la push porta il blob e il telefono lo decifra.
 * Se il campo in chiaro non è vuoto vince quello (regola di lettura), e la push
 * resta quella di sempre.
 * @param {?object} doc dati del documento
 * @param {string} field campo di testo usato dalla push (es. `title`)
 * @return {?string} il blob, o `null` se la push resta quella di sempre
 */
function secureBlobFor(doc, field) {
  if (!doc || typeof doc.secure !== "string" || doc.secure.trim() === "") return null;
  const plain = doc[field];
  if (typeof plain === "string" && plain.trim() !== "") return null;
  return doc.secure;
}

/**
 * Trasforma un messaggio di `buildDataOnlyMessage` in una push «da decifrare».
 *
 * In `data` aggiunge `secure` (solo se ≤ SECURE_PUSH_MAX_CHARS), `secureColl`,
 * `secureFamilyId`, `titleTpl`/`bodyTpl` già tradotti con segnaposto `{campo}`
 * e `fallbackBody`. `title`/`body` del messaggio devono già essere la versione
 * generica, senza testo dell'utente. iOS: `mutable-content: 1`, così parte la
 * Notification Service Extension. Android: con `dataOnly` niente
 * `notification` né `android.notification`, così gira `onMessageReceived` —
 * stessa regola e stesso schema della chat (`chatDataOnlyConfig`).
 * @param {object} msg messaggio costruito da `buildDataOnlyMessage`
 * @param {object} p
 * @param {string} p.secure blob del documento
 * @param {string} p.coll nome della collezione (es. `todos`)
 * @param {string} p.familyId
 * @param {string} p.titleTpl titolo con segnaposto, nella lingua del destinatario
 * @param {string} p.bodyTpl testo con segnaposto, nella lingua del destinatario
 * @param {boolean} p.dataOnly push solo dati su Android per questo destinatario
 * @return {object} lo stesso messaggio, modificato
 */
function applySecurePush(msg, {secure, coll, familyId, titleTpl, bodyTpl, dataOnly}) {
  const title = msg.data.title;
  const body = msg.data.body;
  const extra = {
    secureColl: coll,
    secureFamilyId: familyId,
    titleTpl,
    bodyTpl,
    fallbackBody: body,
  };
  if (secure.length <= SECURE_PUSH_MAX_CHARS) extra.secure = secure;
  msg.data = {...msg.data, ...extra};
  msg.apns.payload.aps["mutable-content"] = 1;
  if (dataOnly) {
    // Come la chat: senza `notification` il sistema non mostra niente da sé e
    // la push passa da `onMessageReceived`, che decifra. Il web perde il
    // `notification` di primo livello, quindi titolo e testo vanno nel suo.
    delete msg.notification;
    msg.android = {priority: "high"};
    msg.webpush = {...msg.webpush, notification: {...msg.webpush.notification, title, body}};
  }
  return msg;
}

/**
 * Removes invalid FCM token documents after a multicast send.
 * @param {string} uid
 * @param {string[]} tokens
 * @param {import("firebase-admin/messaging").SendResponse[]} responses
 * @param {?Map<string, FirebaseFirestore.DocumentReference>} refsByToken
 *     riferimenti già noti da `getTokensForUsers`. Se mancano, i token
 *     vengono riletti — una query in più per ogni invio con token morti.
 * @return {Promise<void>}
 */
async function pruneInvalidFcmTokens(uid, tokens, responses, refsByToken = null) {
  const invalidCodes = new Set([
    "messaging/registration-token-not-registered",
    "messaging/invalid-registration-token",
  ]);

  let tokenToRef = refsByToken;
  if (!tokenToRef) {
    const userRef = admin.firestore().collection("users").doc(uid);
    const tokensSnap = await userRef.collection("fcmTokens").get();
    tokenToRef = new Map();
    tokensSnap.forEach((t) => {
      const tok = t.get("token");
      if (tok) tokenToRef.set(tok, t.ref);
    });
  }

  const batch = admin.firestore().batch();
  let removed = 0;

  responses.forEach((resp, i) => {
    if (resp.success) return;
    const code = resp.error?.code || "";
    if (!invalidCodes.has(code)) return;
    const tok = tokens[i];
    const ref = tokenToRef.get(tok);
    if (ref) {
      batch.delete(ref);
      removed++;
    }
  });

  if (removed > 0) {
    await batch.commit();
    logger.info("pruneInvalidFcmTokens: removed stale tokens", {uid, removed});
  }
}

/**
 * Invia i messaggi già composti e ripulisce i token morti di ogni destinatario.
 *
 * `owners[i]` descrive il destinatario di `messages[i]`: le due liste si
 * riempiono fianco a fianco nello stesso giro di ciclo. Se per qualunque motivo
 * non combaciano, si invia comunque e si salta la pulizia — cancellare il token
 * di un altro è peggio che lasciarne uno morto.
 *
 * Il fallimento di invio è `warn`, mai `error`: la causa quasi sempre è un
 * token morto (app disinstallata), cioè funzionamento normale, e un ERROR
 * farebbe suonare l'allarme applicativo. Vedi `/notifiche`.
 * @param {Array<object>} messages messaggi multicast pronti
 * @param {Array<{uid: string, tokens: string[], refsByToken?: Map}>} owners
 * @param {string} label nome della funzione chiamante, per i log
 * @return {Promise<{successCount: number, failureCount: number}>}
 */
async function sendMulticastAndPrune(messages, owners, label) {
  const results = await Promise.allSettled(
      messages.map((msg) => admin.messaging().sendEachForMulticast(msg)),
  );

  const aligned = Array.isArray(owners) && owners.length === messages.length;
  if (!aligned) {
    logger.warn(`${label}: destinatari non allineati, pulizia saltata`, {
      messages: messages.length, owners: Array.isArray(owners) ? owners.length : null,
    });
  }

  let successCount = 0;
  let failureCount = 0;
  for (let i = 0; i < results.length; i++) {
    const r = results[i];
    if (r.status !== "fulfilled") {
      // Una promise rifiutata è un invio intero andato male, non un token:
      // si conta come uno e non c'è niente da ripulire.
      failureCount += 1;
      logger.warn(`${label}: invio non riuscito`, {err: String(r.reason)});
      continue;
    }
    successCount += r.value.successCount;
    failureCount += r.value.failureCount;
    if (r.value.failureCount === 0 || !aligned) continue;

    const owner = owners[i];
    const codes = r.value.responses
        .filter((resp) => !resp.success)
        .map((resp) => resp.error?.code || "sconosciuto");
    logger.warn(`${label}: invio fallito`, {uid: owner.uid, codes});
    // Senza la pulizia quel destinatario non riceve più questa notifica, mai
    // più, e nulla lo segnala: `successCount` resta a zero in silenzio.
    await pruneInvalidFcmTokens(
        owner.uid, owner.tokens, r.value.responses, owner.refsByToken || null,
    ).catch(() => {});
  }

  return {successCount, failureCount};
}

// ─────────────────────────────────────────────────────────────────────────────
// DOCUMENTI
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewDocument = onDocumentCreated(
    {
      document: "families/{familyId}/documents/{docId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const docId = event.params.docId;

      const docData = event.data ? event.data.data() : null;
      if (!docData) {
        logger.warn("notifyNewDocument: missing doc data");
        return;
      }

      const uploaderUid = docData.updatedBy || docData.createdBy || null;
      if (!uploaderUid) {
        logger.warn("notifyNewDocument: missing uploader uid");
        return;
      }

      logger.info("notifyNewDocument triggered", {familyId, docId, uploaderUid});

      // ── Storage tracking: fileSize reale ──
      if (!docData.isDeleted && typeof docData.fileSize === "number" && docData.fileSize > 0) {
        await updateStorageBytes(familyId, docData.fileSize, documentStorageSection(docData));
      }

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewDocument: members subcollection is empty");
        return;
      }

      // Solo chi vede il documento: «Solo io» non avvisa nessuno, «Membri
      // selezionati» solo i selezionati.
      const memberUids = membersWhoCanSee(
          docData,
          membersSnap.docs
              .map((d) => d.id)
              .filter((uid) => uid && uid !== uploaderUid));

      if (memberUids.length === 0) {
        logger.info(
            "notifyNewDocument: no targets (only uploader or restricted visibility)",
            {scope: docData.visibilityScope || "family"});
        return;
      }

      const docLabel = docData.title || docData.fileName || null;
      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      // `notifyOnNewDocument` è la preferenza dei documenti, separata da quella
      // del Wallet: prima erano lo stesso interruttore, e chi spegneva le
      // notifiche dei biglietti si ritrovava muti anche i documenti senza
      // capire perché. `notifyOnWallet` resta come ricaduta per chi l'aveva già
      // spenta e non ha ancora visto il toggle nuovo.
      const tokensByUid = await getTokensForUsers(
          memberUids, ["notifyOnNewDocument", "notifyOnWallet"]);
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "documents"});

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;

        notifyTargets.push({uid, tokens, refsByToken});
        messagesToSend.push(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "document.title"),
          body: docLabel || tn(lang, "document.fallback"),
          data: {type: "new_document", familyId, docId},
          badge,
        }));
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewDocument: no per-user notifications to send");
        return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewDocument");

      logger.info("notifyNewDocument: send result", {successCount: totalSuccess, failureCount: totalFailure});
    },
);

exports.onDocumentHardDeleted = onDocumentWritten(
    {
      document: "families/{familyId}/documents/{docId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before || after) return;

      // Soft-delete aveva già sottratto i byte; alla cancellazione fisica non ricalcolare.
      if (before.isDeleted === true) return;

      const sizeBefore = typeof before.fileSize === "number" ? before.fileSize : 0;
      if (sizeBefore <= 0) return;

      logger.info("onDocumentHardDeleted: removing bytes", {familyId, sizeBefore});
      await updateStorageBytes(familyId, -sizeBefore, documentStorageSection(before));
    },
);

/** Soft-delete documento (isDeleted → true): toglie subito byte da stats (come iOS dopo init/live). */
exports.onDocumentSoftDeleted = onDocumentWritten(
    {
      document: "families/{familyId}/documents/{docId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before || !after) return;
      if (before.isDeleted === true) return;
      if (after.isDeleted !== true) return;

      const size = typeof before.fileSize === "number" ? before.fileSize : 0;
      if (size <= 0) return;

      logger.info("onDocumentSoftDeleted: removing bytes", {familyId, size});
      await updateStorageBytes(familyId, -size, documentStorageSection(before));
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// CHAT
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewChatMessage = onDocumentCreated(
    {
      document: "families/{familyId}/chatMessages/{messageId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const messageId = event.params.messageId;

      const msgData = event.data ? event.data.data() : null;
      if (!msgData) {
        logger.warn("notifyNewChatMessage: missing message data");
        return;
      }

      if (msgData.isDeleted === true) return;

      // ── Storage tracking: solo file media, dimensione reale ──────────────
      // I messaggi di testo NON occupano Firebase Storage → non contati.
      // mediaFileSize è il campo aggiunto a KBChatMessage: contiene la dimensione
      // reale del file caricato su Storage. Fallback 512KB per messaggi precedenti.
      if (msgData.mediaStoragePath) {
        const mediaTypes = ["photo", "video", "audio", "document"];
        if (mediaTypes.includes(msgData.type || "")) {
          const mediaFileSize = (typeof msgData.mediaFileSize === "number" && msgData.mediaFileSize > 0) ?
            msgData.mediaFileSize :
            512 * 1024;
          await updateStorageBytes(familyId, mediaFileSize, "chat");
          logger.info("notifyNewChatMessage: storage tracked", {
            familyId,
            messageId,
            bytes: mediaFileSize,
            source: msgData.mediaFileSize ? "real" : "fallback",
          });
        }
      }

      const senderUid = msgData.senderId;
      const senderName = msgData.senderName || "Qualcuno";
      if (!senderUid) {
        logger.warn("notifyNewChatMessage: missing senderId");
        return;
      }

      logger.info("notifyNewChatMessage triggered", {familyId, messageId, senderUid});

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewChatMessage: no members found");
        return;
      }

      const memberUids = membersSnap.docs
          .map((d) => d.id)
          .filter((uid) => uid && uid !== senderUid);

      if (memberUids.length === 0) {
        logger.info("notifyNewChatMessage: no targets (only sender in family)");
        return;
      }

      const msgType = msgData.type || "text";
      // Il testo di un messaggio è contenuto dell'utente e non si traduce; per
      // gli allegati il corpo è tutto nostro, quindi va nella lingua di chi legge.
      let textPreview = null;
      if (msgType === "text" && msgData.text) {
        textPreview = msgData.text.length > 100 ?
          msgData.text.substring(0, 97) + "…" :
          msgData.text;
      }
      const bodyKeyByType = {
        photo: "chat.photo",
        video: "chat.video",
        audio: "chat.audio",
        document: "chat.document",
      };
      const bodyKey = bodyKeyByType[msgType] || "chat.newMessage";
      const bodyFor = (lang) => textPreview || tn(lang, bodyKey);

      // ── Menzioni ────────────────────────────────────────────────────────
      // I client salvano `mentionedUids` come array piatto degli UID citati
      // con `@` e `mentions` come array di mappe {uid, displayName}.
      // I destinatari menzionati ricevono una push dedicata (type=chat_mention)
      // con un titolo diverso; gli altri ricevono la push standard.
      const mentionedUids = Array.isArray(msgData.mentionedUids) ?
        msgData.mentionedUids.filter((u) => typeof u === "string" && u && u !== senderUid) :
        [];
      const mentionedSet = new Set(mentionedUids);

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnNewMessages");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "chat"});
      const dataOnlyCfg = await chatDataOnlyConfig();

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        const isMention = mentionedSet.has(uid);
        const pushType = isMention ? "chat_mention" : "new_chat_message";
        const title = isMention ?
          tn(lang, "chat.mentionTitle", {name: senderName}) :
          senderName;
        const body = bodyFor(lang);
        const data = {
          type: pushType,
          familyId,
          messageId,
          senderId: senderUid,
          senderName,
          msgType,
          fallbackBody: body, // used by the iOS extension if decryption fails
        };
        if (typeof msgData.textEnc === "string" && msgData.textEnc.length > 0) {
          data.textEnc = msgData.textEnc;
        }
        if (isMention) {
          data.isMention = "1";
          // La Notification Service Extension iOS non ha un proprio catalogo di
          // stringhe: il sottotitolo della menzione deve arrivarle già tradotto.
          data.mentionSubtitle = tn(lang, "chat.mentionSubtitle");
        }

        notifyTargets.push({uid, tokens, refsByToken});
        if (dataOnlyCfg.all || dataOnlyCfg.uids.has(uid)) {
          // Su Android niente `notification`, così
          // gira `onMessageReceived` e il client decifra `textEnc` per l'anteprima.
          // iOS e web restano serviti da `apns`/`webpush`.
          messagesToSend.push({
            tokens,
            data: {...data, title, body},
            webpush: {...webpushOptions(data), notification: {...webpushOptions(data).notification, title, body}},
            apns: {
              payload: {
                aps: {
                  "mutable-content": 1,
                  "alert": {title, body},
                  "sound": "default",
                  badge,
                },
              },
            },
            android: {priority: "high"},
          });
          continue;
        }
        messagesToSend.push({
          tokens,
          // `notification` + `android.notification` restano necessari per l'affidabilità
          // di consegna a processo killed (vedi commento su `buildDataOnlyMessage`): li
          // mostra il sistema senza eseguire codice dell'app. Il deep link funziona
          // comunque, perché `NotificationDeepLinkRouter` legge `data` dall'intent di
          // lancio con fallback alle chiavi raw (`familyId`, `type`) anche quando è il
          // sistema a costruire quell'intent, non solo quando gira `onMessageReceived`.
          notification: {title, body},
          data,
          webpush: webpushOptions(data),
          apns: {
            payload: {
              aps: {
                // mutable-content tells iOS to invoke the Notification Service Extension
                // so it can decrypt textEnc client-side before the notification is displayed.
                "mutable-content": 1,
                "alert": {title, body},
                "sound": "default",
                badge,
              },
            },
          },
          android: {
            priority: "high",
            notification: {
              sound: "default",
              channelId: "family_updates_v2",
              clickAction: ANDROID_NOTIFICATION_CLICK_ACTION,
            },
          },
        });
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewChatMessage: no per-user notifications to send");
        return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewChatMessage");

      logger.info("notifyNewChatMessage: send result", {
        successCount: totalSuccess,
        failureCount: totalFailure,
        userTargets: messagesToSend.length,
      });
    },
);

// Sottrae i bytes quando un messaggio con media viene soft-deleted.
// Usa mediaFileSize reale; fallback 512KB per messaggi precedenti al campo.
exports.onChatMessageSoftDeleted = onDocumentWritten(
    {
      document: "families/{familyId}/chatMessages/{messageId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before || !after) return;
      if (before.isDeleted === true) return;
      if (after.isDeleted !== true) return;

      const mediaPath = after.mediaStoragePath || before.mediaStoragePath || "";
      if (!mediaPath) return;

      const mediaTypes = ["photo", "video", "audio", "document"];
      const type = after.type || before.type || "";
      if (!mediaTypes.includes(type)) return;

      // Usa il fileSize reale registrato sul messaggio.
      // Fallback 512KB per messaggi anteriori all'introduzione del campo.
      const mediaFileSize = after.mediaFileSize || before.mediaFileSize || null;
      const delta = (typeof mediaFileSize === "number" && mediaFileSize > 0) ?
        -mediaFileSize :
        -(512 * 1024);

      logger.info("onChatMessageSoftDeleted: freeing bytes", {
        familyId,
        messageId: event.params.messageId,
        bytes: Math.abs(delta),
        source: mediaFileSize ? "real" : "fallback",
      });

      await updateStorageBytes(familyId, delta, "chat");
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// FOTO ALBUM CONDIVISO
// ─────────────────────────────────────────────────────────────────────────────

exports.onPhotoCreated = onDocumentCreated(
    {
      document: "families/{familyId}/photos/{photoId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const data = event.data ? event.data.data() : null;
      if (!data) return;

      if (!data.isDeleted && typeof data.fileSize === "number" && data.fileSize > 0) {
        logger.info("onPhotoCreated: adding bytes", {familyId, fileSize: data.fileSize});
        await updateStorageBytes(familyId, data.fileSize, "photos");
      }
    },
);

exports.onPhotoHardDeleted = onDocumentWritten(
    {
      document: "families/{familyId}/photos/{photoId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before || after) return;

      // Stesso comportamento dei documenti: soft-delete aveva già liberato byte.
      if (before.isDeleted === true) return;

      const sizeBefore = typeof before.fileSize === "number" ? before.fileSize : 0;
      if (sizeBefore <= 0) return;

      logger.info("onPhotoHardDeleted: removing bytes", {familyId, sizeBefore});
      await updateStorageBytes(familyId, -sizeBefore, "photos");
    },
);

/** Soft-delete foto album (isDeleted → true): allinea stats a Firebase (solo hard delete decrementava prima). */
exports.onPhotoSoftDeleted = onDocumentWritten(
    {
      document: "families/{familyId}/photos/{photoId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before || !after) return;
      if (before.isDeleted === true) return;
      if (after.isDeleted !== true) return;

      const sizeBefore = typeof before.fileSize === "number" ? before.fileSize : 0;
      if (sizeBefore <= 0) return;

      logger.info("onPhotoSoftDeleted: removing bytes", {familyId, sizeBefore});
      await updateStorageBytes(familyId, -sizeBefore, "photos");
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// SALUTE — foto visite pediatriche
// Quando una visita viene creata/aggiornata con photoURLs, aggiorna lo storage.
// Stima 200KB per foto (compressa, media mobile) perché non c'è fileSize nel modello.
// ─────────────────────────────────────────────────────────────────────────────

exports.onMedicalVisitWritten = onDocumentWritten(
    {
      document: "families/{familyId}/medicalVisits/{visitId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      // Hard delete: rimuovi i bytes delle foto che c'erano
      if (before && !after) {
        const photosBefore = Array.isArray(before.photoURLs) ? before.photoURLs.length : 0;
        if (photosBefore > 0) {
          const delta = -(photosBefore * VISIT_PHOTO_ESTIMATE_BYTES);
          logger.info("onMedicalVisitWritten: hard delete, freeing photo bytes", {familyId, delta});
          await updateStorageBytes(familyId, delta, "salute");
        }
        return;
      }

      if (!after) return;

      const photosAfter = Array.isArray(after.photoURLs) ? after.photoURLs.length : 0;
      const photosBefore = before && Array.isArray(before.photoURLs) ? before.photoURLs.length : 0;
      const photoDelta = photosAfter - photosBefore;

      if (photoDelta === 0) return;

      const bytesDelta = photoDelta * VISIT_PHOTO_ESTIMATE_BYTES;
      logger.info("onMedicalVisitWritten: photo delta", {familyId, photoDelta, bytesDelta});
      await updateStorageBytes(familyId, bytesDelta, "salute");
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// POSIZIONE
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Cancella `locations/{uid}/live/current` di chi ha smesso di condividere
 * (stop dal telefono o scadenza della condivisione temporanea).
 *
 * Prima l'ultima posizione restava sul server per sempre, leggibile da ogni
 * membro con una lettura diretta anche se nessuna mappa la mostra più: il
 * 30/09/2026 erano 7, la più vecchia di 40 giorni.
 *
 * In transazione, e solo se la condivisione risulta ancora spenta: chi la
 * riaccende subito scrive prima `isSharing: true` e poi la prima coordinata,
 * quindi la transazione o vede `true` e lascia stare, o cancella la posizione
 * vecchia prima che arrivi quella nuova.
 *
 * @param {string} familyId
 * @param {string} uid
 * @return {Promise<void>}
 */
async function deleteLiveLocationIfStopped(familyId, uid) {
  const db = admin.firestore();
  const locRef = db.collection("families").doc(familyId).collection("locations").doc(uid);
  const liveRef = locRef.collection("live").doc("current");
  try {
    const deleted = await db.runTransaction(async (tx) => {
      const [status, live] = await tx.getAll(locRef, liveRef);
      if (!live.exists || status.get("isSharing") === true) return false;
      tx.delete(liveRef);
      return true;
    });
    logger.info("posizione live allo stop", {familyId, uid, deleted});
  } catch (err) {
    logger.error("posizione live allo stop: cancellazione fallita", {familyId, uid, err: String(err)});
  }
}

exports.notifyLocationSharingChanged = onDocumentWritten(
    {
      document: "families/{familyId}/locations/{uid}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const subjectUid = event.params.uid;

      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!after) return;

      const beforeIsSharing = before?.isSharing === true;
      const afterIsSharing = after?.isSharing === true;

      if (beforeIsSharing === afterIsSharing) return;

      logger.info("notifyLocationSharingChanged triggered", {familyId, subjectUid, from: beforeIsSharing, to: afterIsSharing});

      // Prima del cooldown: la cancellazione delle coordinate vale per ogni
      // stop, anche quando la push viene saltata.
      if (!afterIsSharing) {
        await deleteLiveLocationIfStopped(familyId, subjectUid);
      }

      const locRef = admin.firestore()
          .collection("families").doc(familyId)
          .collection("locations").doc(subjectUid);

      const COOLDOWN_MS = 15 * 1000;
      let shouldSend = false;

      await admin.firestore().runTransaction(async (tx) => {
        const snap = await tx.get(locRef);
        const data = snap.exists ? snap.data() : {};
        const last = data?.lastNotifyAt?.toDate ? data.lastNotifyAt.toDate() : null;

        const now = new Date();
        if (!last || (now.getTime() - last.getTime()) >= COOLDOWN_MS) {
          shouldSend = true;
          tx.set(locRef, {lastNotifyAt: admin.firestore.FieldValue.serverTimestamp()}, {merge: true});
        }
      });

      if (!shouldSend) {
        logger.info("notifyLocationSharingChanged skipped (cooldown)", {familyId, subjectUid});
        return;
      }

      const subjectName = after.name || "Qualcuno";

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyLocationSharingChanged: members subcollection is empty");
        return;
      }

      // `sharedWith` vuoto o assente = tutta la famiglia. Lo stop non lo
      // tocca, quindi anche «ha smesso» va alle stesse persone.
      const onlyUids = Array.isArray(after.sharedWith) && after.sharedWith.length > 0 ?
        new Set(after.sharedWith) : null;
      const targetUids = membersSnap.docs
          .map((d) => d.id)
          .filter((uid) => uid && uid !== subjectUid && (!onlyUids || onlyUids.has(uid)));

      if (targetUids.length === 0) {
        logger.info("notifyLocationSharingChanged: no targets (only subject?)");
        return;
      }

      const bodyKey = afterIsSharing ? "location.started" : "location.stopped";

      const mode = after.mode || null;
      const expiresAt = after.expiresAt || null;
      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(targetUids, "notifyOnLocationSharing");
      const recipients = targetUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "location"});

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;

        notifyTargets.push({uid, tokens, refsByToken});
        messagesToSend.push(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "location.title"),
          body: tn(lang, bodyKey, {name: subjectName}),
          data: {
            type: afterIsSharing ? "location_sharing_started" : "location_sharing_stopped",
            familyId,
            uid: subjectUid,
            name: subjectName,
            mode: mode ? String(mode) : "",
            expiresAt: expiresAt ? String(expiresAt.seconds || "") : "",
          },
          badge,
        }));
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyLocationSharingChanged: no per-user notifications to send");
        return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyLocationSharingChanged");

      logger.info("notifyLocationSharingChanged: send result", {successCount: totalSuccess, failureCount: totalFailure});
    },
);

exports.expireTemporaryLocations = onSchedule(
    {
      schedule: "every 5 minutes",
      region: "europe-west1",
      maxInstances: 1,
      timeZone: "Europe/Rome",
    },
    async () => {
      const now = admin.firestore.Timestamp.now();

      const q = admin.firestore()
          .collectionGroup("locations")
          .where("isSharing", "==", true)
          .where("mode", "==", "temporary")
          .where("expiresAt", "<=", now);

      const snap = await q.get();
      if (snap.empty) {
        logger.info("expireTemporaryLocations: nothing to expire");
        return;
      }

      logger.info("expireTemporaryLocations: expiring count=" + snap.size);

      const batchSize = 300;
      let batch = admin.firestore().batch();
      let i = 0;

      for (const doc of snap.docs) {
        batch.set(doc.ref, {
          isSharing: false,
          stoppedReason: "expired",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true});

        i++;
        if (i % batchSize === 0) {
          await batch.commit();
          batch = admin.firestore().batch();
        }
      }

      if (i % batchSize !== 0) {
        await batch.commit();
      }

      logger.info("expireTemporaryLocations: completed expired=" + i);
    },
);

/** Tipo della push silenziosa di ripresa. Stesso valore in KidBoxFirebaseMessagingService (Android). */
const LOCATION_RESUME_TYPE = "location_resume";
/** Il servizio Android riscrive la posizione almeno ogni 15 min anche da fermo: oltre 40, è morto. */
const LOCATION_RESUME_STALE_MS = 40 * 60 * 1000;
/** Oltre questo il telefono è spento, disinstallato o perso: si smette di provare. */
const LOCATION_RESUME_GIVE_UP_MS = 3 * 24 * 60 * 60 * 1000;
/** Una prova ogni tanto per persona, non a ogni giro. */
const LOCATION_RESUME_EVERY_MS = 2 * 60 * 60 * 1000;

/**
 * Riaccende la condivisione posizione dei telefoni Android su cui si è fermata.
 *
 * Il servizio in primo piano che invia la posizione muore (sistema, risparmio
 * energetico del produttore) e da Android 12 non può ripartire da solo da
 * background: il watchdog viene respinto. Il 30/09/2026 un telefono risultava
 * «in condivisione» con la posizione ferma da 10 giorni, mentre mandava arrivi
 * e uscite da una zona. Una push dati ad alta priorità è uno dei pochi momenti
 * in cui Android permette di riavviarlo.
 *
 * Si distingue «fermo» da «morto» perché dalla build che gestisce questa push
 * il servizio riscrive `live/current` almeno ogni 15 minuti anche senza
 * muoversi. La push va solo ai token con `locationResume == true`: le build
 * precedenti la mostrerebbero come «Nuova notifica», e senza il permesso
 * posizione «sempre» il servizio non ripartirebbe comunque (il client scrive
 * il campo solo se ce l'ha). iOS non ne ha bisogno: la riprende da sé.
 *
 * `resumeCheckedAt` sta su `live/current`, che la query legge già: il limite
 * di una prova ogni 2 ore non costa letture in più.
 */
exports.resumeStaleLocationSharing = onSchedule(
    {
      schedule: "every 30 minutes",
      region: "europe-west1",
      maxInstances: 1,
      timeZone: "Europe/Rome",
    },
    async () => {
      const db = admin.firestore();
      const now = Date.now();
      const stale = await db.collectionGroup("live")
          .where("lastUpdateAt", "<", admin.firestore.Timestamp.fromMillis(now - LOCATION_RESUME_STALE_MS))
          .where("lastUpdateAt", ">", admin.firestore.Timestamp.fromMillis(now - LOCATION_RESUME_GIVE_UP_MS))
          .get();
      if (stale.empty) return;

      let sent = 0;
      for (const liveDoc of stale.docs) {
        // families/{familyId}/locations/{uid}/live/current
        const statusRef = liveDoc.ref.parent.parent;
        if (liveDoc.id !== "current" || !statusRef || statusRef.parent.id !== "locations") continue;
        const checkedAt = liveDoc.get("resumeCheckedAt")?.toMillis?.() ?? 0;
        if (now - checkedAt < LOCATION_RESUME_EVERY_MS) continue;

        const familyId = statusRef.parent.parent.id;
        const uid = statusRef.id;
        try {
          await liveDoc.ref.update({resumeCheckedAt: admin.firestore.FieldValue.serverTimestamp()});

          const status = await statusRef.get();
          if (status.get("isSharing") !== true) continue;

          const tokensSnap = await db.collection("users").doc(uid)
              .collection("fcmTokens").where("locationResume", "==", true).get();
          const refsByToken = new Map();
          tokensSnap.forEach((t) => {
            const tok = t.get("token") || t.id;
            if (tok) refsByToken.set(tok, t.ref);
          });
          const tokens = [...refsByToken.keys()];
          if (tokens.length === 0) continue;

          const result = await admin.messaging().sendEachForMulticast({
            tokens,
            data: {type: LOCATION_RESUME_TYPE, familyId},
            android: {priority: "high", ttl: 10 * 60 * 1000},
          });
          await pruneInvalidFcmTokens(uid, tokens, result.responses, refsByToken);
          sent += result.successCount;
          logger.info("resumeStaleLocationSharing: push di ripresa", {
            familyId, uid,
            fermaDaMin: Math.round((now - liveDoc.get("lastUpdateAt").toMillis()) / 60000),
            successCount: result.successCount, failureCount: result.failureCount,
          });
        } catch (err) {
          logger.error("resumeStaleLocationSharing: fallito", {familyId, uid, err: String(err)});
        }
      }
      if (sent > 0) logger.info("resumeStaleLocationSharing: completato", {candidati: stale.size, sent});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// GEOFENCE — arrivo / partenza zona
// ─────────────────────────────────────────────────────────────────────────────

/** Oltre questo ritardo fra evento sul telefono e arrivo al server, niente avviso. */
const GEOFENCE_STALE_MS = 15 * 60 * 1000;

/** Quanto aspetta l'avviso di uscita, per scartare le uscite lampo (scelta dell'utente, 24/09/2026). */
const GEOFENCE_LEAVE_DELAY_MS = 5 * 60 * 1000;

/**
 * Zona solo-arrivo: entro questo tempo dall'arrivo precedente un nuovo arrivo
 * è un doppione, oltre è un arrivo nuovo. Vedi il commento in onGeofenceEvent.
 */
const GEOFENCE_ARRIVE_ONLY_DEDUP_MS = 30 * 60 * 1000;

/** Quanto resta un evento di zona prima che la TTL di Firestore lo cancelli (scelta dell'utente, 30/09/2026). */
const GEOFENCE_EVENT_RETENTION_MS = 30 * 24 * 60 * 60 * 1000;

/**
 * Manda l'avviso di arrivo/uscita da una zona ai destinatari configurati.
 * Condiviso fra onGeofenceEvent (arrivi, subito) e sendDueGeofenceLeaves
 * (uscite, dopo GEOFENCE_LEAVE_DELAY_MS).
 *
 * @param {object} p parametri
 * @param {string} p.familyId famiglia
 * @param {string} p.geofenceId zona
 * @param {object} p.geofence dati della zona
 * @param {string} p.senderUid chi si è mosso
 * @param {string} p.displayName nome di chi si è mosso
 * @param {string} p.transitionType "arrive" | "leave"
 * @param {string} p.geofenceEventId evento d'origine
 * @return {Promise<void>}
 */
async function sendGeofenceNotification({
  familyId, geofenceId, geofence, senderUid, displayName, transitionType, geofenceEventId,
}) {
  const geofenceName = (geofence.name || "").trim() || "una zona";
  const notifyMembers = Array.isArray(geofence.notifyMembers) ? geofence.notifyMembers : [];

  let targetUids = [];

  if (notifyMembers.length === 0) {
    const membersSnap = await admin.firestore()
        .collection("families").doc(familyId)
        .collection("members")
        .get();

    if (membersSnap.empty) {
      logger.warn("geofence: members subcollection is empty", {familyId});
      return;
    }

    targetUids = membersSnap.docs
        .map((d) => d.id)
        .filter((uid) => uid && uid !== senderUid);
  } else {
    targetUids = notifyMembers.filter((uid) => uid && uid !== senderUid);
  }

  if (targetUids.length === 0) {
    logger.info("geofence: no notification targets", {familyId, geofenceId});
    return;
  }

  const isArrival = transitionType === "arrive";
  const titleKey = isArrival ? "geofence.arriveTitle" : "geofence.leaveTitle";
  const bodyKey = isArrival ? "geofence.arriveBody" : "geofence.leaveBody";

  const messagesToSend = [];

  // Preferenze e token di tutti i destinatari in una volta sola, poi i
  // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
  const tokensByUid = await getTokensForUsers(targetUids, null);
  const recipients = targetUids.filter(
      (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
  const badgeByUid = await incrementCountersAndGetBadges(
      {familyId, uids: recipients, field: "location"});

  for (const uid of recipients) {
    const {tokens, refsByToken, lang} = tokensByUid.get(uid);
    const badge = badgeByUid.get(uid) || 0;

    messagesToSend.push({
      uid,
      refsByToken,
      ...buildDataOnlyMessage({
        tokens,
        title: tn(lang, titleKey, {name: displayName}),
        body: tn(lang, bodyKey, {place: geofenceName}),
        data: {
          type: "geofenceEvent",
          familyId,
          geofenceId,
          geofenceEventId,
        },
        badge,
      }),
    });
  }

  if (messagesToSend.length === 0) {
    logger.info("geofence: no per-user notifications to send", {familyId, geofenceId});
    return;
  }

  let totalSuccess = 0;
  let totalFailure = 0;

  for (const msg of messagesToSend) {
    const result = await admin.messaging().sendEachForMulticast({
      tokens: msg.tokens,
      notification: msg.notification,
      data: msg.data,
      apns: msg.apns,
      android: msg.android,
    });

    totalSuccess += result.successCount;
    totalFailure += result.failureCount;

    // `refsByToken` arriva già da getTokensForUsers: senza, il prune
    // rileggerebbe la sottocollezione token appena letta.
    await pruneInvalidFcmTokens(msg.uid, msg.tokens, result.responses, msg.refsByToken);
  }

  logger.info("geofence: send result", {
    familyId,
    geofenceId,
    geofenceEventId,
    successCount: totalSuccess,
    failureCount: totalFailure,
    userTargets: messagesToSend.length,
  });
}


exports.onGeofenceEvent = onDocumentCreated(
    {
      document: "families/{familyId}/geofenceEvents/{eventId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const geofenceEventId = event.params.eventId;

      const eventData = event.data ? event.data.data() : null;
      if (!eventData) {
        logger.warn("onGeofenceEvent: missing event data", {familyId, geofenceEventId});
        return;
      }

      // Scadenza letta dalla TTL di Firestore su `geofenceEvents.expireAt`.
      // Gli eventi sono lo storico degli spostamenti di persone vere e servono
      // solo a ricostruire un avviso sbagliato: non si tengono per sempre. Il
      // client non può aggiornare l'evento (rules), l'Admin SDK sì; l'update
      // non riaccende questo trigger, che osserva solo le creazioni.
      await event.data.ref.update({
        expireAt: admin.firestore.Timestamp.fromMillis(Date.now() + GEOFENCE_EVENT_RETENTION_MS),
      }).catch((err) => {
        logger.warn("onGeofenceEvent: expireAt non scritto", {familyId, geofenceEventId, err: String(err)});
      });

      const geofenceId = eventData.geofenceId;
      const senderUid = eventData.uid;
      const displayName = (eventData.displayName || "").trim() || "Qualcuno";
      const transitionType = eventData.type;

      if (!geofenceId || !senderUid) {
        logger.warn("onGeofenceEvent: missing geofenceId or uid", {familyId, geofenceEventId});
        return;
      }

      if (transitionType !== "arrive" && transitionType !== "leave") {
        logger.warn("onGeofenceEvent: invalid type", {familyId, geofenceEventId, transitionType});
        return;
      }

      logger.info("onGeofenceEvent triggered", {familyId, geofenceEventId, geofenceId, senderUid, transitionType});

      const geofenceSnap = await admin.firestore()
          .collection("families").doc(familyId)
          .collection("geofences").doc(geofenceId)
          .get();

      if (!geofenceSnap.exists) {
        logger.info("onGeofenceEvent: geofence not found", {familyId, geofenceId});
        return;
      }

      const geofence = geofenceSnap.data() || {};

      if (geofence.isDeleted === true || geofence.isActive === false) {
        logger.info("onGeofenceEvent: geofence inactive or deleted", {familyId, geofenceId});
        return;
      }


      // Gate per-utente autoritativo: la zona vale solo per i membri in
      // monitoredMemberIds. Array vuoto/assente = si applica a chiunque (vedi
      // modello KBGeofence). I client filtrano già al momento della registrazione,
      // ma le regioni restano registrate a livello OS: se monitoredMemberIds cambia
      // mentre l'app non viene aperta, il device potrebbe ancora emettere un evento
      // per un utente non più monitorato. Questo check è la rete di sicurezza.
      const monitoredMemberIds = Array.isArray(geofence.monitoredMemberIds) ?
          geofence.monitoredMemberIds : [];
      if (monitoredMemberIds.length > 0 && !monitoredMemberIds.includes(senderUid)) {
        logger.info("onGeofenceEvent: sender not monitored for this geofence",
            {familyId, geofenceId, senderUid});
        return;
      }

      // ── Solo i CAMBI di stato diventano notifiche ────────────────────────
      //
      // Il telefono di chi si muove non manda solo attraversamenti veri. Sui 484
      // eventi di «Casa genitore» (Famiglia Scocca, giugno-settembre 2026) 356
      // ripetevano il tipo precedente: «è arrivato» su «è arrivato», anche tre
      // nello stesso secondo, quando la coda offline di Firestore si svuota o
      // Play services ri-registra le zone. Per chi riceve, ognuno era un avviso
      // falso con la persona ferma a casa. Qui si tiene l'ultimo stato per zona e
      // persona e si notifica solo se cambia. La transazione serve perché gli
      // eventi di una raffica arrivano insieme e i trigger girano in parallelo.
      //
      // Stesso posto per gli eventi in ritardo: se il client dichiara quando è
      // successo (`clientAt`, dalle build che lo scrivono) e sono passati più di
      // GEOFENCE_STALE_MS, lo stato si aggiorna ma l'avviso no — «è uscito»
      // un'ora dopo, a persona già rientrata, è falso quanto un doppione.
      const stateRef = admin.firestore()
          .collection("families").doc(familyId)
          .collection("geofenceState").doc(`${geofenceId}_${senderUid}`);
      const clientAtMs = typeof eventData.clientAt === "number" ? eventData.clientAt :
          (eventData.clientAt?.toMillis ? eventData.clientAt.toMillis() : null);
      const isStale = clientAtMs !== null && Date.now() - clientAtMs > GEOFENCE_STALE_MS;

      // Chi può ricevere questo tipo di avviso, deciso PRIMA della transazione:
      // anche un evento che non si notifica deve aggiornare lo stato, o il
      // successivo sembrerebbe un doppione.
      const notifiable = !isStale && (transitionType === "arrive" ?
          geofence.notifyOnArrive !== false : geofence.notifyOnLeave !== false);

      // Esiti: "same" (doppione) · "silent" (cambio senza avviso) · "notify"
      // (arrivo da avvisare subito) · "deferred" (uscita in attesa) ·
      // "cancelled" (rientro prima che l'uscita fosse avvisata).
      //
      // L'uscita aspetta GEOFENCE_LEAVE_DELAY_MS: metà delle uscite di Cosimo
      // rientravano in meno di 5 minuti, GPS che oscilla sul bordo con la persona
      // ferma in casa. Se il rientro arriva prima, per chi riceve non è successo
      // niente: si annullano tutti e due. Le uscite in attesa le manda
      // sendDueGeofenceLeaves, ogni minuto.
      //
      // Zona solo-arrivo (il default: negli editor di iOS e Android l'uscita
      // nasce spenta). I client pubblicati al 30/09/2026 registrano sul
      // telefono solo il passaggio da avvisare, quindi l'uscita non arriva mai
      // e `lastType` resta «arrive»: col solo confronto di tipo, dopo il primo
      // avviso ogni arrivo sembrava un doppione e la zona taceva per sempre.
      // Qui il doppione si riconosce dal tempo: un arrivo entro
      // GEOFENCE_ARRIVE_ONLY_DEDUP_MS dal precedente (finestra che scorre a ogni
      // arrivo) è la stessa permanenza, oltre è un arrivo nuovo.
      //
      // Il prezzo, misurato il 30/09 simulando «Casa genitore» come se fosse
      // solo-arrivo: dal 24/09, 10 arrivi giusti, 3 persi e 8 in più. Gli 8 sono
      // il GPS che oscilla sul bordo dopo ore di permanenza: senza l'uscita il
      // server non li distingue da un rientro vero. Dicono però una cosa vera
      // (la persona è lì), a differenza di un'uscita falsa: per questo
      // l'eccezione vale solo per gli arrivi. La cura vera è nei client,
      // mandare sempre entrambi i passaggi e lasciar decidere il server; per
      // quando lo faranno, `leftAt` scarta il rientro dopo un'uscita lampo
      // anche dove l'uscita non si avvisa (e quindi non resta in attesa).
      const arriveOnly = transitionType === "arrive" && geofence.notifyOnLeave === false;
      const eventAtMs = clientAtMs ?? Date.now();
      const outcome = await admin.firestore().runTransaction(async (tx) => {
        const snap = await tx.get(stateRef);
        const state = snap.exists ? snap.data() : {};
        if (state.lastType === transitionType) {
          if (!arriveOnly) return "same";
          const lastAtMs = state.lastEventAt?.toMillis?.() ?? state.updatedAt?.toMillis?.() ?? 0;
          if (eventAtMs - lastAtMs < GEOFENCE_ARRIVE_ONLY_DEDUP_MS) {
            if (eventAtMs > lastAtMs) {
              tx.update(stateRef, {lastEventAt: admin.firestore.Timestamp.fromMillis(eventAtMs)});
            }
            return "same";
          }
        }
        const base = {
          familyId,
          geofenceId,
          uid: senderUid,
          lastType: transitionType,
          lastEventId: geofenceEventId,
          lastEventAt: admin.firestore.Timestamp.fromMillis(eventAtMs),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
        if (transitionType === "leave") {
          tx.set(stateRef, {
            ...base,
            leftAt: admin.firestore.Timestamp.fromMillis(eventAtMs),
            pendingLeaveDueAt: notifiable ?
              admin.firestore.Timestamp.fromMillis(Date.now() + GEOFENCE_LEAVE_DELAY_MS) : null,
            pendingDisplayName: notifiable ? displayName : null,
          });
          return notifiable ? "deferred" : "silent";
        }
        tx.set(stateRef, {...base, pendingLeaveDueAt: null, pendingDisplayName: null});
        if (state.pendingLeaveDueAt) return "cancelled";
        const leftAtMs = state.lastType === "leave" ? state.leftAt?.toMillis?.() : null;
        if (leftAtMs && eventAtMs - leftAtMs < GEOFENCE_LEAVE_DELAY_MS) return "cancelled";
        return notifiable ? "notify" : "silent";
      });
      if (outcome === "same") {
        logger.info("onGeofenceEvent: stesso stato di prima, nessuna notifica",
            {familyId, geofenceId, senderUid, transitionType});
        return;
      }
      if (outcome === "silent") {
        logger.info("onGeofenceEvent: stato aggiornato senza notifica",
            {familyId, geofenceId, senderUid, transitionType, isStale,
              ritardoMin: isStale ? Math.round((Date.now() - clientAtMs) / 60000) : null});
        return;
      }
      if (outcome === "cancelled") {
        logger.info("onGeofenceEvent: rientro prima dell'avviso di uscita, entrambi annullati",
            {familyId, geofenceId, senderUid});
        return;
      }
      if (outcome === "deferred") {
        logger.info("onGeofenceEvent: uscita in attesa, avviso fra 5 minuti se non rientra",
            {familyId, geofenceId, senderUid});
        return;
      }

      await sendGeofenceNotification({
        familyId, geofenceId, geofence, senderUid, displayName, transitionType, geofenceEventId,
      });
    },
);

/**
 * Manda gli avvisi di uscita la cui attesa è scaduta senza un rientro.
 *
 * Ogni minuto, quindi l'avviso arriva fra 5 e 6 minuti dopo l'uscita. La query
 * restituisce solo gli stati con un'uscita in attesa (quasi sempre nessuno:
 * costa una lettura a giro). Ogni stato si riverifica in transazione, perché
 * un rientro può essere arrivato fra la query e l'invio; e la zona si rilegge,
 * perché nel frattempo può essere stata spenta o modificata.
 */
exports.sendDueGeofenceLeaves = onSchedule(
    {schedule: "every 1 minutes", region: "europe-west1", timeoutSeconds: 120, maxInstances: 1},
    async () => {
      const db = admin.firestore();
      const now = admin.firestore.Timestamp.now();
      const due = await db.collectionGroup("geofenceState")
          .where("pendingLeaveDueAt", "<=", now)
          .limit(50)
          .get();
      if (due.empty) return;

      for (const doc of due.docs) {
        const claimed = await db.runTransaction(async (tx) => {
          const snap = await tx.get(doc.ref);
          const state = snap.exists ? snap.data() : null;
          if (!state || state.lastType !== "leave" || !state.pendingLeaveDueAt ||
              state.pendingLeaveDueAt.toMillis() > Date.now()) {
            return null;
          }
          tx.update(doc.ref, {pendingLeaveDueAt: null, pendingDisplayName: null});
          return state;
        });
        if (!claimed) continue;

        const familyId = doc.ref.parent.parent.id;
        const {geofenceId, uid: senderUid, lastEventId} = claimed;
        const geofenceSnap = await db.collection("families").doc(familyId)
            .collection("geofences").doc(geofenceId).get();
        const geofence = geofenceSnap.exists ? geofenceSnap.data() : null;
        if (!geofence || geofence.isDeleted === true || geofence.isActive === false ||
            geofence.notifyOnLeave === false) {
          logger.info("sendDueGeofenceLeaves: zona spenta o cambiata, uscita non avvisata",
              {familyId, geofenceId, senderUid});
          continue;
        }
        try {
          await sendGeofenceNotification({
            familyId,
            geofenceId,
            geofence,
            senderUid,
            displayName: (claimed.pendingDisplayName || "").trim() || "Qualcuno",
            transitionType: "leave",
            geofenceEventId: lastEventId || "",
          });
        } catch (err) {
          logger.error("sendDueGeofenceLeaves: invio fallito", {familyId, geofenceId, err: String(err)});
        }
      }
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// TODO
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Cancella i to-do di una lista quando la lista viene cancellata.
 *
 * Il cascade lo fanno già tutti e tre i client (iOS, Android, web app), ma
 * ognuno può cancellare solo i to-do che ha **in mano in quel momento**: se la
 * lista viene eliminata mentre la sincronizzazione dei to-do non è ancora
 * arrivata — o da una versione vecchia dell'app — restano to-do vivi che
 * puntano a una lista che non c'è più. Sono invisibili in ogni schermata
 * (i client mostrano i to-do dentro le liste), ma continuano a essere contati e
 * il motore promemoria continua a notificarli. Trovati 2 casi reali il
 * 10/09/2026, di cui uno da una lista cancellata cinque mesi prima.
 *
 * Qui il cascade è di sicurezza e vale per tutti i client insieme, presenti e
 * passati. Quello lato client resta: serve a far sparire i to-do subito, anche
 * offline.
 */
exports.cascadeDeleteTodosOfList = onDocumentWritten(
    {
      document: "families/{familyId}/todoLists/{listId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const listId = event.params.listId;

      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!before) return;
      if (after?.isDeleted === true) {
        // Il nome di una lista cancellata non serve più (deletedContent.js).
        try {
          await deletedContent.blankDeletedContent("todoLists", event.data.after.ref, after);
        } catch (e) {
          logger.warn("blankDeletedContent failed", {familyId, listId, error: e.message});
        }
      }
      // Soft delete (isDeleted da false a true) oppure documento rimosso davvero:
      // in entrambi i casi la lista non esiste più e i suoi to-do vanno chiusi.
      const softDeleted = after && before.isDeleted !== true && after.isDeleted === true;
      const hardDeleted = !after;
      if (!softDeleted && !hardDeleted) return;

      // Un solo filtro di uguaglianza e `isDeleted` scartato in codice: i to-do
      // di una lista sono pochi, e così non serve alcun indice composito.
      const db = admin.firestore();
      const snap = await db.collection("families").doc(familyId)
          .collection("todos").where("listId", "==", listId).get();
      const stale = snap.docs.filter((d) => d.get("isDeleted") !== true);
      if (stale.length === 0) return;

      const updatedBy = (after?.updatedBy || before.updatedBy || "system").toString();
      const now = admin.firestore.FieldValue.serverTimestamp();

      // A blocchi: il limite di un batch Firestore è 500 scritture.
      for (let i = 0; i < stale.length; i += 400) {
        const batch = db.batch();
        for (const doc of stale.slice(i, i + 400)) {
          batch.set(doc.ref, {isDeleted: true, updatedAt: now, updatedBy}, {merge: true});
        }
        await batch.commit();
      }

      logger.info("cascadeDeleteTodosOfList: to-do chiusi con la lista", {
        familyId, listId, count: stale.length, hardDeleted,
      });
    },
);

/**
 * Un to-do nato senza nessuno può avere una richiesta aperta che lo chiede
 * agli altri (avviso proattivo → «Chiedi agli altri», `sourceTodoId`). Se
 * intanto qualcuno lo prende dall'app, lo fa o lo cancella, la richiesta non
 * serve più: si chiude, così niente sollecito per una cosa già sistemata.
 * Gira dentro `notifyTodoAssigned` per non aggiungere un trigger su ogni
 * scrittura di un to-do.
 * @param {string} familyId
 * @param {string} todoId
 * @param {object|null} before
 * @param {object} after
 * @return {Promise<void>}
 */
async function closeRequestsForSettledTodo(familyId, todoId, before, after) {
  const taken = (t) => (t.assignedTo || "") !== "" || (t.assignedExternalName || "") !== "";
  const settled = (t) => t.isDeleted === true || t.isDone === true || taken(t);
  if (!before || settled(before) || !settled(after)) return;
  // Preso tramite la richiesta stessa: la transazione l'ha già chiusa.
  if (after.requestId && after.requestId !== before.requestId) return;

  const open = await admin.firestore()
      .collection("families").doc(familyId).collection("requests")
      .where("sourceTodoId", "==", todoId)
      .get();
  const stillOpen = open.docs.filter((d) => d.get("status") === "open");
  if (!stillOpen.length) return;
  const batch = admin.firestore().batch();
  for (const d of stillOpen) {
    batch.update(d.ref, {
      status: "cancelled",
      cancelledAt: admin.firestore.FieldValue.serverTimestamp(),
      resolvedAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      closedReason: "source_taken",
    });
  }
  await batch.commit();
  logger.info("closeRequestsForSettledTodo", {familyId, todoId, closed: stillOpen.length});
}

exports.notifyTodoAssigned = onDocumentWritten(
    {
      document: "families/{familyId}/todos/{todoId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const todoId = event.params.todoId;

      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      if (!after) return;
      try {
        await closeRequestsForSettledTodo(familyId, todoId, before, after);
      } catch (e) {
        logger.warn("closeRequestsForSettledTodo failed", {familyId, todoId, error: e.message});
      }
      if (after.isDeleted === true) {
        // Titolo e note di un to-do cancellato non servono più (deletedContent.js).
        try {
          await deletedContent.blankDeletedContent("todos", event.data.after.ref, after);
        } catch (e) {
          logger.warn("blankDeletedContent failed", {familyId, todoId, error: e.message});
        }
        return;
      }

      const newAssignee = after.assignedTo || null;
      const oldAssignee = before?.assignedTo || null;
      const updatedBy = after.updatedBy;

      if (!newAssignee) return;
      if (newAssignee === updatedBy) return;

      let shouldNotify = false;
      let notificationType = "todo_assigned";

      if (!before) {
        shouldNotify = true;
      }
      if (before && oldAssignee !== newAssignee) {
        shouldNotify = true;
      }
      if (before && oldAssignee === newAssignee) {
        const beforeDue = before.dueAt?.toMillis?.() || null;
        const afterDue = after.dueAt?.toMillis?.() || null;
        if (beforeDue !== afterDue) {
          shouldNotify = true;
          notificationType = "todo_due_changed";
        }
      }

      if (!shouldNotify) return;

      // L'assegnatario deve poter vedere il to-do: un «Solo io» assegnato a
      // un altro (il web lo permetteva) o un «Membri selezionati» con
      // l'assegnatario fuori elenco gli porterebbe il titolo di qualcosa che
      // l'app poi nasconde. Si salta prima di token e contatori.
      if (!canSee(after, newAssignee)) {
        logger.info("notifyTodoAssigned: assignee cannot see the todo, skip",
            {familyId, todoId, scope: after.visibilityScope || "family"});
        return;
      }

      logger.info("notifyTodoAssigned triggered", {familyId, todoId, newAssignee});

      // Con la lingua (serve ai testi della push cifrata) e i ref dei token
      // (per la pulizia).
      const entry = (await getTokensForUsers([newAssignee], "notifyOnTodoAssigned")).get(newAssignee);
      const tokens = entry?.tokens || [];
      if (tokens.length === 0) return;

      const badge = await incrementCounterAndGetBadge({familyId, uid: newAssignee, field: "todos"});

      const data = {type: notificationType, familyId, childId: after.childId || "", listId: after.listId || "", todoId};
      const secure = secureBlobFor(after, "title");
      let payload;
      if (secure) {
        // Titolo cifrato: testo generico nella lingua del destinatario, il
        // telefono lo sostituisce col titolo decifrato.
        const lang = entry.lang || DEFAULT_LANG;
        const dataOnlyCfg = await chatDataOnlyConfig();
        payload = applySecurePush(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "todo.assignedTitle"),
          body: tn(lang, "todo.assignedFallback"),
          data,
          badge,
        }), {
          secure,
          coll: "todos",
          familyId,
          titleTpl: tn(lang, "todo.assignedTitle"),
          bodyTpl: tn(lang, "todo.assignedBody"),
          dataOnly: dataOnlyCfg.all || dataOnlyCfg.uids.has(newAssignee),
        });
      } else {
        payload = buildDataOnlyMessage({
          tokens,
          title: "Nuovo To-Do",
          body: after.title || "Hai un nuovo promemoria",
          data,
          badge,
        });
      }

      const result = await admin.messaging().sendEachForMulticast(payload);
      if (result.failureCount > 0) {
        // `warn` e non `error`: la causa quasi sempre è un token morto (app
        // disinstallata), cioè funzionamento normale. Con `console.error` questo
        // punto scriveva severity ERROR e faceva suonare l'allarme applicativo
        // per una disinstallazione — l'unico posto in tutte le functions che lo
        // facesse.
        const codes = result.responses
            .filter((resp) => !resp.success)
            .map((resp) => resp.error?.code || "sconosciuto");
        logger.warn("notifyTodoAssigned: invio fallito", {uid: newAssignee, codes});
        // E il token morto va tolto: senza la pulizia quel destinatario non
        // riceve più nulla a ogni to-do assegnato, per sempre. I ref arrivano
        // già da `getTokensForUsers`: nessuna query in più.
        await pruneInvalidFcmTokens(newAssignee, tokens, result.responses, entry.refsByToken).catch(() => {});
      }

      logger.info("notifyTodoAssigned send result", {successCount: result.successCount, failureCount: result.failureCount});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// HELPERS
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Resolves a display name for a uid within a family.
 * @param {string} familyId
 * @param {string} uid
 * @return {Promise<string>}
 */
async function resolveMemberName(familyId, uid) {
  try {
    const memberSnap = await admin.firestore()
        .collection("families").doc(familyId)
        .collection("members").doc(uid)
        .get();

    if (memberSnap.exists) {
      const name = memberSnap.get("displayName") || memberSnap.get("name");
      if (name) return name;
    }

    const userSnap = await admin.firestore().collection("users").doc(uid).get();
    if (userSnap.exists) {
      const name = userSnap.get("displayName") || userSnap.get("name");
      if (name) return name;
    }
  } catch (e) {
    logger.warn("resolveMemberName failed", {uid, error: e.message});
  }

  return "Un membro della famiglia";
}

// ─────────────────────────────────────────────────────────────────────────────
// SPESA
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewGroceryItem = onDocumentCreated(
    {
      document: "families/{familyId}/groceries/{itemId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const itemId = event.params.itemId;

      const itemData = event.data ? event.data.data() : null;
      if (!itemData) {
        logger.warn("notifyNewGroceryItem: missing item data"); return;
      }
      if (itemData.isDeleted === true) return;

      const creatorUid = itemData.createdBy || itemData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewGroceryItem: missing creatorUid"); return;
      }

      logger.info("notifyNewGroceryItem triggered", {familyId, itemId, creatorUid});

      const creatorName = await resolveMemberName(familyId, creatorUid);

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewGroceryItem: members subcollection is empty"); return;
      }

      const memberUids = membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid);
      if (memberUids.length === 0) {
        logger.info("notifyNewGroceryItem: no targets"); return;
      }

      const itemName = itemData.name || null;
      const messagesToSend = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnNewGroceryItem");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "shopping"});

      for (const uid of recipients) {
        const {tokens, refsByToken, lang} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        // Si porta dietro uid, token e riferimenti: servono dopo l'invio per
        // dire QUALE destinatario ha fallito e per cancellarne i token morti.
        // Prima si sapeva solo che il conteggio dei fallimenti era diverso da
        // zero, che a debug non serve a niente.
        messagesToSend.push({
          uid,
          tokens,
          refsByToken,
          msg: buildDataOnlyMessage({
            tokens,
            title: tn(lang, "grocery.title"),
            body: tn(lang, "grocery.body", {
              name: creatorName,
              item: itemName || tn(lang, "grocery.fallback"),
            }),
            data: {type: "new_grocery_item", familyId, itemId},
            badge,
          }),
        });
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewGroceryItem: no per-user notifications to send"); return;
      }

      const results = await Promise.allSettled(
          messagesToSend.map((m) => admin.messaging().sendEachForMulticast(m.msg)),
      );
      let totalSuccess = 0; let totalFailure = 0;
      for (const [i, r] of results.entries()) {
        const target = messagesToSend[i];
        if (r.status === "fulfilled") {
          totalSuccess += r.value.successCount; totalFailure += r.value.failureCount;

          if (r.value.failureCount > 0) {
            const codes = r.value.responses
                .filter((resp) => !resp.success)
                .map((resp) => resp.error?.code || "sconosciuto");
            logger.warn("notifyNewGroceryItem: invio fallito", {uid: target.uid, codes});
            // Un token morto resta morto: senza la pulizia il destinatario
            // continua a non ricevere nulla a ogni articolo, per sempre.
            await pruneInvalidFcmTokens(
                target.uid, target.tokens, r.value.responses, target.refsByToken,
            ).catch(() => {});
          }
        } else {
          totalFailure += 1;
          logger.warn("notifyNewGroceryItem: invio rifiutato", {
            uid: target.uid, err: String(r.reason),
          });
        }
      }
      logger.info("notifyNewGroceryItem: send result", {successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// NOTE
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewNote = onDocumentCreated(
    {
      document: "families/{familyId}/notes/{noteId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const noteId = event.params.noteId;

      const noteData = event.data ? event.data.data() : null;
      if (!noteData) {
        logger.warn("notifyNewNote: missing note data"); return;
      }
      if (noteData.isDeleted === true) return;

      const creatorUid = noteData.createdBy || noteData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewNote: missing creatorUid"); return;
      }

      logger.info("notifyNewNote triggered", {familyId, noteId, creatorUid});

      const creatorName = await resolveMemberName(familyId, creatorUid);

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewNote: members subcollection is empty"); return;
      }

      // Solo chi vede la nota: «Solo io» non avvisa nessuno, «Membri selezionati»
      // solo i selezionati (prima partiva a tutti).
      const memberUids = membersWhoCanSee(
          noteData,
          membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid));
      if (memberUids.length === 0) {
        logger.info("notifyNewNote: no targets (only creator or restricted visibility)",
            {scope: noteData.visibilityScope || "family"});
        return;
      }

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnNewNote");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "notes"});

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        notifyTargets.push({uid, tokens, refsByToken});
        messagesToSend.push(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "note.title"),
          body: tn(lang, "note.body", {name: creatorName}),
          data: {type: "new_note", familyId, noteId},
          badge,
        }));
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewNote: no per-user notifications to send"); return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewNote");
      logger.info("notifyNewNote: send result", {successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// AI — askAI + getAIUsage
// ─────────────────────────────────────────────────────────────────────────────

const {defineSecret} = require("firebase-functions/params");
const ANTHROPIC_API_KEY = defineSecret("ANTHROPIC_API_KEY");
const GOOGLE_PLACES_API_KEY = defineSecret("GOOGLE_PLACES_API_KEY");
/** Chat, note, todo e task non clinici. */
const ANTHROPIC_MODEL_DEFAULT = "claude-haiku-4-5-20251001";
const ANTHROPIC_INPUT_USD_PER_1M_HAIKU = 1.0;
const ANTHROPIC_OUTPUT_USD_PER_1M_HAIKU = 5.0;
/**
 * Cartella clinica + PDF: richiede ragionamento contestuale (non summarization).
 * NON usare Haiku — confonde date GG/MM con pressione e fonde lesioni distinte.
 *
 * Sonnet 5 dal 15/09/2026 (era Sonnet 4.5): costa meno per token (2/10 $ per
 * milione contro 3/15) ed è più capace. Due cose da sapere:
 * - il tokenizer nuovo produce ~30% di token in più per lo stesso testo, quindi
 *   il risparmio per richiesta è ~1/3 e non 1/3+1/3;
 * - se si omette `thinking`, Sonnet 5 ragiona da solo (adattivo) consumando
 *   `max_tokens` e tempo: sulla cartella clinica a 4096 e sui piani fitness a
 *   8192 troncherebbe il JSON. Per questo `SONNET_THINKING` lo spegne e il
 *   comportamento resta quello di Sonnet 4.5. Esperimento possibile:
 *   `{type: "adaptive"}` + `output_config: {effort: "low"}` alzando i
 *   max_tokens, da misurare su latenza e troncamenti prima di adottarlo.
 */
const ANTHROPIC_MODEL_CLINICAL_RECORD = "claude-sonnet-5";
const ANTHROPIC_INPUT_USD_PER_1M_SONNET = 2.0;
const ANTHROPIC_OUTPUT_USD_PER_1M_SONNET = 10.0;
const SONNET_THINKING = {type: "disabled"};
const CLINICAL_RECORD_MAX_TOKENS = 4096;
// Le chat (incluso l'assistente Salute) ragionano su visite/esami/cure/referti:
// 1024 token tagliavano le risposte a metà frase. Haiku costa poco in output e si
// paga solo ciò che genera, quindi diamo ampio margine.
const CHAT_MAX_TOKENS = 4096;
// Unità minime scalate dal limite giornaliero per una generazione cartella clinica.
// Sonnet costa ~2× Haiku per token + niente caching (one-shot) → costo fisso più alto.
const CLINICAL_RECORD_MIN_UNITS = 3;
// Piano alimentare: gira su HAIKU (non Sonnet). È una generazione lunga ma di
// scrittura, non di ragionamento clinico: Sonnet costava ~0,135 $ a piano contro
// i ~4,99-9,99 €/mese dell'abbonamento familiare, ed era anche ~3× più lento
// (163-187 s misurati) fino a sforare il timeout. Resta one-shot senza caching e
// con max_tokens doppio rispetto alla chat, quindi un costo fisso in unità più
// alto. Parity con `AIAskAIPayload.mealPlanMinUnits`.
const MEAL_PLAN_MIN_UNITS = 5;
const MEAL_PLAN_MAX_TOKENS = 8192;
// Piano fitness: dal 14/09/2026 tutto il modulo (generazione, spostamento
// seduta, adeguamento settimanale, copilota) gira su Sonnet, per scelta del
// prodotto. Output JSON su 4 settimane, one-shot senza caching. Sonnet costa
// ~3× Haiku per token, quindi ogni chiamata del modulo scala il triplo delle
// unità: il piano 3 × max(5, payload), le chiamate brevi 3 × payload.
// Parity con `AIAskAIPayload.fitnessPlanMinUnits` e `fitnessUnitsMultiplier`.
const FITNESS_PLAN_MIN_UNITS = 5;
const FITNESS_UNITS_MULTIPLIER = 3;
const FITNESS_PLAN_MAX_TOKENS = 8192;

/** Regole server aggiunte al system prompt cartella clinica (affiancano il prompt client). */
const CLINICAL_RECORD_SYSTEM_RULES = `
VINCOLI SERVER (cartella clinica):
Prosa narrativa continua per ogni sezione: vietati bullet, trattini elenco, elenchi numerati.
NON inferire valori assenti nei dati. Date GG/MM non sono pressione arteriosa.
Lesioni distinte per tipo, sede e mm. Confronto temporale solo con ≥2 misure della stessa entità.
Se manca un dato: "Non sono disponibili misurazioni per questo parametro".
Se tendi a elencare, riformula con "inoltre", "mentre", "al contrario".
UNITÀ FARMACI: compresse/capsule → mg o mcg (mai ml); liquidi orali → ml; iniettabili → mg/ml o UI (es. Ezetimibe 10 mg, NON 10 ml).
TRANSAMINASI+STATINA: se terapia sospesa e rialzo GOT/GPT nello stesso periodo, esplicita il nesso causale in prosa.
NO sezione standalone PRESSIONE ARTERIOSA: i dati PA solo in CARDIOLOGIA.
Se >4 misure PA nello stesso anno: range min-max, ultimo valore, tendenza (non elencare tutte).
APPLE HEALTH: sezione opzionale con disclaimer wearable consumer; FC a riposo, VO2, minuti attività, SpO2 notturna, passi, HRV; fasce età per VO2; sintesi attività fisica.
`.trim();

/** Regole server aggiunte al system prompt piano alimentare (affiancano il prompt client). */
const MEAL_PLAN_SYSTEM_RULES = `
VINCOLI SERVER (piano alimentare):
Non sei un medico e non formuli diagnosi: il piano è educativo e va validato dal medico o dal nutrizionista curante.
VIETATO proporre diete estreme, digiuni prolungati, restrizioni sotto il fabbisogno minimo, integratori da prescrizione o metodi pericolosi.
VIETATO generare piani ipocalorici per minori di 18 anni, in gravidanza o allattamento: in questi casi fornisci solo indicazioni educative su equilibrio dei pasti e rimanda al pediatra o allo specialista.
Usa INTERVALLI (es. 1800-2000 kcal) invece di falsa precisione, e ricorda le normali fluttuazioni del peso corporeo.
Non usare mai valori clinici assenti nei dati forniti: se un dato manca, dillo esplicitamente e spiega come procedere senza.
Se emergono condizioni cliniche, terapie in corso o allergie nei dati, adatta il piano e segnala esplicitamente l'adattamento.
Priorità a progresso sostenibile, mantenimento della massa muscolare e salute generale.
LUNGHEZZA: l'intero piano deve stare in circa 1200 parole. È un vincolo, non un suggerimento.
Con max_tokens 8192 un piano prolisso viene troncato a metà e il client scade prima di riceverlo:
meglio sezioni asciutte che un piano tagliato. Frasi brevi, niente introduzioni, niente
riepiloghi, niente ripetizioni delle regole. Arriva sempre in fondo all'ultima sezione: se stai
correndo lungo, accorcia le sezioni successive.
`.trim();

/** Regole server aggiunte al system prompt del piano fitness (affiancano il prompt client). */
const FITNESS_PLAN_SYSTEM_RULES = `
VINCOLI SERVER (piano fitness):
Non sei un medico e non formuli diagnosi: il piano e' educativo e va validato dal medico curante.
SICUREZZA PRIMA DI TUTTO: adatta intensita', esercizi e volumi alle controindicazioni che emergono dai
dati clinici forniti (referti, patologie, terapie in corso) e dichiara ogni adattamento in "safetyNotes".
VIETATO proporre carichi massimali, progressioni aggressive o allenamenti ad alta intensita' a chi ha
patologie cardiovascolari o respiratorie, assume farmaci che alterano il battito, e' in gravidanza o
allattamento, o ha meno di 18 anni: in questi casi resta su attivita' moderata e rimanda allo specialista.
Non usare mai valori clinici assenti dai dati: se un dato manca, dillo e spiega come procedere senza.
Allena solo nei giorni indicati come disponibili, usando esclusivamente gli offset ammessi.
FORMATO: rispondi con un solo oggetto JSON valido, senza testo attorno, senza Markdown, senza blocchi
di codice. Un JSON prolisso viene troncato dal limite di token e il client non riesce a leggerlo:
testi brevi, e arriva sempre alla chiusura del JSON.
`.trim();

/**
 * Sonnet solo per generazione cartella clinica (non chat Salute: visite, esami, home).
 * Il client deve inviare purpose esplicito; niente euristica su testo/prompt.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isClinicalRecordAskAI(data) {
  return data?.purpose === "clinicalRecord";
}

/**
 * Sonnet + max_tokens esteso per la generazione del piano alimentare.
 * Il client deve inviare purpose esplicito; niente euristica su testo/prompt.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isMealPlanAskAI(data) {
  return data?.purpose === "mealPlan";
}

/**
 * Lettura di una busta paga o di un contratto (scheda Lavoro): solo Pro e Max.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isWorkDocAskAI(data) {
  return data?.purpose === "workDoc";
}

/**
 * Generazione del piano fitness: Sonnet + max_tokens esteso, output JSON.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isFitnessPlanAskAI(data) {
  return data?.purpose === "fitnessPlan";
}

/**
 * Chiamate brevi del modulo fitness (spostamento seduta, adeguamento
 * settimanale, copilota): costano come una chat, ma restano riservate ai piani
 * a pagamento come il piano che modificano.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isFitnessAssistAskAI(data) {
  return data?.purpose === "fitnessAdjust" || data?.purpose === "fitnessCopilot";
}

/**
 * L'assistente unico (Home e pulsanti di Salute), dal 02/10/2026. Serve solo a
 * riconoscerlo in log e analytics: modello, unità, `max_tokens` e prompt
 * caching restano quelli della chat. Disegno in internal/assistente-unico.md.
 * @param {object} data body della callable
 * @return {boolean}
 */
function isFamilyAgentAskAI(data) {
  return data?.purpose === "familyAgent";
}

/**
 * Surface analytics per askAI.
 * @param {boolean} clinicalRecord
 * @param {boolean} mealPlan
 * @param {string|undefined} purpose
 * @return {string}
 */
function askAISurface(clinicalRecord, mealPlan, purpose) {
  if (clinicalRecord) return "clinicalRecord";
  if (mealPlan) return "mealPlan";
  if (isFitnessPlanAskAI({purpose}) || isFitnessAssistAskAI({purpose})) return purpose;
  if (isFamilyAgentAskAI({purpose})) return purpose;
  if (isWorkDocAskAI({purpose})) return purpose;
  return "chat";
}

/**
 * Purpose restituito al client (undefined per le chat standard).
 * @param {boolean} clinicalRecord
 * @param {boolean} mealPlan
 * @param {string|undefined} purpose
 * @return {string|undefined}
 */
function askAIPurposeEcho(clinicalRecord, mealPlan, purpose) {
  if (clinicalRecord) return "clinicalRecord";
  if (mealPlan) return "mealPlan";
  if (isFitnessPlanAskAI({purpose}) || isFitnessAssistAskAI({purpose})) return purpose;
  if (isFamilyAgentAskAI({purpose})) return purpose;
  if (isWorkDocAskAI({purpose})) return purpose;
  return undefined;
}

/**
 * Returns today's date as YYYY-MM-DD in Europe/Rome timezone.
 * @return {string}
 */
function aiTodayKey() {
  return new Date().toLocaleDateString("sv-SE", {timeZone: "Europe/Rome"});
}

/**
 * Piano effettivo per quote (AI giornaliero, storage): allineato a iOS KBSubscriptionManager.
 * Preferisce families/{familyId}.planOverride se "pro" | "max", altrimenti families.plan,
 * altrimenti users/{uid}.plan.
 * @param {string|null|undefined} uid
 * @param {string|null|undefined} familyId
 * @return {Promise<string>}
 */
async function resolveFamilyPlanForQuotas(uid, familyId) {
  return (await resolveFamilyPlanDetailed(uid, familyId)).plan;
}

/**
 * Come [resolveFamilyPlanForQuotas], con in più da dove viene il piano
 * (`planSource`: "ios", "android", "trial", "override"…). Serve a dare alla
 * prova Pro la sua quota AI invece di quella del Pro pagato.
 * @param {string|null|undefined} uid
 * @param {string|null|undefined} familyId
 * @return {Promise<{plan: string, source: ?string}>}
 */
async function resolveFamilyPlanDetailed(uid, familyId) {
  let plan = "free";
  let source = null;
  let expiredByDate = false;
  try {
    if (familyId) {
      const familySnap = await admin.firestore().collection("families").doc(familyId).get();
      if (familySnap.exists) {
        const d = familySnap.data() || {};
        const ov = d.planOverride;
        if (ov === "pro" || ov === "max") {
          // L'override amministrativo dalla console non scade mai.
          plan = ov;
          source = "override";
        } else {
          plan = d.plan || "free";
          source = typeof d.planSource === "string" ? d.planSource : null;
          // Scadenza autorevole lato server: `planExpiresAt` è scritto solo da
          // validatePurchase a partire dalla ricevuta verificata. Senza questo
          // controllo un abbonamento scaduto resterebbe Pro per sempre, perché
          // il client non può più declassarsi da solo scrivendo su Firestore.
          // Campo assente = famiglia precedente a validatePurchase: non si tocca.
          const expiresAt = d.planExpiresAt;
          if (plan !== "free" && expiresAt && typeof expiresAt.toMillis === "function") {
            if (expiresAt.toMillis() <= Date.now()) {
              logger.info("Piano scaduto, declassato a free", {familyId, plan, expiresAt: expiresAt.toMillis()});
              plan = "free";
              expiredByDate = true;
            }
          }
        }
      }
    }
    // Il fallback su users/{uid}.plan serve solo agli account precedenti alla
    // fonte-di-verità sulla famiglia. Va saltato quando il piano è appena stato
    // declassato per scadenza, altrimenti resusciterebbe l'abbonamento scaduto.
    if (plan === "free" && uid && !expiredByDate) {
      const userSnap = await admin.firestore().collection("users").doc(uid).get();
      if (userSnap.exists) {
        plan = userSnap.data().plan || "free";
        source = plan === "free" ? source : "user";
      }
    }
    return {plan, source};
  } catch (e) {
    logger.warn("resolveFamilyPlanForQuotas failed", {uid, familyId, error: e.message});
    return {plan: "free", source: null};
  }
}

/**
 * Quota storage in byte, dal catalogo piani (`config/plans`, con il JSON
 * deployato come rete di sicurezza). Asincrona perché il listino è modificabile
 * dalla console: vedi functions/plansConfig.js.
 * @param {string|null|undefined} plan
 * @return {Promise<number>}
 */
function storageQuotaBytesForPlan(plan) {
  return plansConfig.storageQuotaBytesForPlan(plan);
}

/**
 * Motivo macchina-leggibile spedito nei `details` di un permission-denied per
 * mancata appartenenza. Il client lo usa per distinguere «non sei (più) di
 * questa famiglia» — che va gestito smettendo di chiamare e ricalcolando la
 * famiglia attiva — da un rifiuto qualsiasi, che invece si può ritentare.
 * Cambiarlo qui senza cambiarlo sui client rompe quel presidio.
 */
const NOT_FAMILY_MEMBER = "not-family-member";

/**
 * Verifica che l'utente faccia davvero parte della famiglia richiesta.
 *
 * CRITICO per le callable AI: il contatore quota è indicizzato su `familyId`,
 * che arriva dal client. Senza questo controllo basterebbe cambiare la stringa
 * a ogni chiamata per ottenere ogni volta un contatore vergine — cioè AI
 * illimitata a spese nostre. Lo usano anche prova Pro, acquisti e spazio.
 *
 * Stesso criterio di `isMemberOrOwner` nelle rules: membro attivo
 * (`isActiveMember`: non cancellato E con `role`) oppure proprietario. Fino al
 * 01/10/2026 bastava che il documento membro esistesse: passavano il membro
 * revocato da Android (`isDeleted: true`) e il documento senza `role` ricreato
 * dal rinomina dopo una revoca, mentre restava fuori il proprietario senza
 * documento membro (iOS lo scrive best-effort dopo la famiglia) — e il suo
 * client, ricevuto `NOT_FAMILY_MEMBER`, partiva con la verifica di revoca.
 * @param {string} uid
 * @param {string} familyId
 * @return {Promise<void>}
 */
async function assertFamilyMember(uid, familyId) {
  const familyRef = admin.firestore().collection("families").doc(familyId);
  const memberSnap = await familyRef.collection("members").doc(uid).get();
  // Il caso comune costa una lettura sola, come prima: il documento famiglia
  // si legge solo se il documento membro non basta. `getStorageUsage` passa di
  // qui e le sue letture contano (vedi /letture-firestore).
  if (memberSnap.exists && isActiveMember(memberSnap.data())) return;
  const familySnap = await familyRef.get();
  if (!(familySnap.exists && familySnap.get("ownerUid") === uid)) {
    logger.warn("Callable: familyId di una famiglia di cui l'utente non fa parte", {uid, familyId});
    // `details` è la parte che il client sa leggere: senza un motivo
    // macchina-leggibile un permission-denied è indistinguibile da un rifiuto
    // di piano, e il client continua a chiamare all'infinito una famiglia che
    // non è più sua. Vedi KBFamilyAccessGuard su iOS.
    throw new HttpsError(
        "permission-denied",
        "Non sei membro di questa famiglia.",
        {reason: NOT_FAMILY_MEMBER, familyId},
    );
  }
}

/**
 * Messaggi AI totali per famiglia sul piano Free: bonus UNA TANTUM, non si
 * resetta mai (a differenza della quota giornaliera di Pro/Max). Una volta
 * esauriti, la famiglia Free resta senza AI finché non passa a Pro/Max —
 * esattamente come prima dell'introduzione di questo bonus.
 */
const AI_FREE_LIFETIME_LIMIT = plansConfig.AI_FREE_LIFETIME_LIMIT;

/**
 * Quota messaggi AI per famiglia: periodo e limite arrivano dal catalogo
 * (functions/plans.json), non da costanti scritte qui.
 * Usa [resolveFamilyPlanForQuotas] così rispetta planOverride da console admin.
 * @param {string|null|undefined} uid
 * @param {string|null|undefined} familyId
 * @return {Promise<{period: "daily"|"lifetime"|"trial", limit: number}>}
 */
async function resolveAIQuota(uid, familyId = null) {
  try {
    const {plan, source} = await resolveFamilyPlanDetailed(uid, familyId);
    // Prova Pro: tutto il Pro tranne l'AI, che ha un totale suo per l'intera
    // prova. Il periodo "trial" non è "lifetime", quindi i pianificatori
    // riservati a Pro/Max (gate `quota.period === "lifetime"`) restano aperti.
    if (source === "trial" && plan !== "free") {
      // Il totale della prova, più il tetto mensile del piano provato: la prova
      // non deve poter spendere più di quanto un abbonato spende in un mese.
      const [trial, paid] = await Promise.all([proTrial.trialAIQuota(), plansConfig.aiQuotaForPlan(plan)]);
      return {...trial, monthlyLimit: paid.monthlyLimit || 0, plan: paid.plan};
    }
    return await plansConfig.aiQuotaForPlan(plan);
  } catch (e) {
    logger.warn("resolveAIQuota failed, using default", {uid, familyId, error: e.message});
    return {period: "lifetime", limit: AI_FREE_LIFETIME_LIMIT};
  }
}

/**
 * Free: le funzioni riservate a Pro/Max sono aperte finché dura il bonus
 * una tantum e si chiudono quando finisce. Vale anche per le letture che non
 * scalano (Notizie già pagate, Farmacie in cache): a bonus esaurito tutto si
 * chiude. Pro, Max e prova non sono toccati.
 * @param {string} familyId
 * @param {string} uid
 * @param {{period: string, limit: number}} quota
 * @param {string} message
 * @param {object} [details]
 * @return {Promise<void>}
 */
async function assertFreeBonusLeft(familyId, uid, quota, message, details = {reason: "plan"}) {
  if (quota.period !== "lifetime") return;
  const {familyRef, userRef} = proTrial.aiUsageRefs(admin.firestore(), familyId, uid, "lifetime", aiTodayKey());
  const [fam, usr] = await Promise.all([familyRef.get(), userRef ? userRef.get() : null]);
  const used = Math.max(fam.exists ? (fam.data().count || 0) : 0, usr && usr.exists ? (usr.data().count || 0) : 0);
  if (quota.limit <= 0 || used >= quota.limit) {
    throw new HttpsError("permission-denied", message, details);
  }
}

/** Caratteri payload (system + messages) considerati 1 messaggio sul contatore giornaliero. */
const AI_STANDARD_PAYLOAD_CHARS = 50000;
/** Limite assoluto anti-abuso / errori API (oltre questo si rifiuta la richiesta). */
const AI_ABSOLUTE_MAX_PAYLOAD_CHARS = 500000;
/** Vision: max blocchi immagine per messaggio (content Array). */
const AI_MAX_IMAGE_BLOCKS_PER_MESSAGE = 5;
/** Vision: max byte immagine decodificata (base64 → ~length * 0.75). */
const AI_MAX_IMAGE_DECODED_BYTES = 5_000_000;
/**
 * Costo in "caratteri equivalenti" di un blocco immagine sul contatore.
 * Pari a AI_STANDARD_PAYLOAD_CHARS → ogni immagine = 1 messaggio scalato.
 * Serve a far pagare la vision (es. Document Intelligence: 1 unità per pagina).
 */
const AI_IMAGE_CHAR_EQUIVALENT = AI_STANDARD_PAYLOAD_CHARS;

/**
 * Conta caratteri testuali in content (String o Array multimodale Anthropic),
 * più un costo fisso per ogni blocco immagine così che la vision sia conteggiata
 * sul rate limit payload (1 immagine ≈ 1 messaggio).
 * @param {string|Array<object>} content
 * @return {number}
 */
function askAIContentCharCount(content) {
  if (typeof content === "string") return content.length;
  if (!Array.isArray(content)) return 0;
  return content.reduce((acc, block) => {
    if (block?.type === "text" && typeof block.text === "string") {
      return acc + block.text.length;
    }
    if (block?.type === "image") {
      return acc + AI_IMAGE_CHAR_EQUIVALENT;
    }
    return acc;
  }, 0);
}

/**
 * Valida un blocco content Anthropic (testo o immagine base64).
 * @param {object} block
 * @return {boolean}
 */
function isValidAskAIContentBlock(block) {
  if (!block || typeof block !== "object") return false;
  if (block.type === "text") {
    return typeof block.text === "string";
  }
  if (block.type === "image") {
    const src = block.source;
    if (!src || typeof src !== "object" || src.type !== "base64") return false;
    if (typeof src.media_type !== "string" || !src.media_type.startsWith("image/")) {
      return false;
    }
    if (typeof src.data !== "string" || src.data.length === 0) return false;
    return src.data.length * 0.75 <= AI_MAX_IMAGE_DECODED_BYTES;
  }
  return false;
}

/**
 * content: String (legacy) oppure Array di blocchi {type:text} / {type:image, source:...}.
 * @param {string|Array<object>} content
 * @return {boolean}
 */
function validateAskAIMessageContent(content) {
  if (typeof content === "string") return true;
  if (!Array.isArray(content) || content.length === 0) return false;
  let imageBlocks = 0;
  let hasText = false;
  for (const block of content) {
    if (!isValidAskAIContentBlock(block)) return false;
    if (block.type === "image") imageBlocks += 1;
    if (block.type === "text" && block.text.trim().length > 0) hasText = true;
  }
  if (imageBlocks > AI_MAX_IMAGE_BLOCKS_PER_MESSAGE) return false;
  return hasText || imageBlocks > 0;
}

/**
 * @param {Array<{role: string, content: string|Array<object>}>} messages
 * @param {string} systemPrompt
 * @param {?string} systemPromptStable parte stabile del prompt, se mandata a parte
 * @param {?string} systemPromptTail coda del prompt che cambia a ogni domanda
 * @return {number}
 */
function totalAskAIPayloadChars(messages, systemPrompt, systemPromptStable = null, systemPromptTail = null) {
  const msgChars = messages.reduce(
      (acc, m) => acc + askAIContentCharCount(m.content),
      0,
  );
  return msgChars + (systemPrompt?.length || 0) + (systemPromptStable?.length || 0) +
    (systemPromptTail?.length || 0);
}

/**
 * Messaggi da scalare sul contatore: 1 fino a 50k caratteri, poi +1 ogni blocco da 50k.
 * @param {number} totalChars
 * @return {number}
 */
function askAIMessageUnitsForPayload(totalChars) {
  const chars = Math.max(0, Math.floor(Number(totalChars)) || 0);
  return Math.max(1, Math.ceil(chars / AI_STANDARD_PAYLOAD_CHARS));
}

/**
 * Avvolge il system prompt in un blocco `text` con `cache_control: ephemeral`.
 * Anthropic prompt caching è un prefix-match: render order tools → system →
 * messages. Mettendo il breakpoint sull'ultimo blocco system, tools+system
 * vengono cachati insieme. Le chat (specie Salute) rimandano lo stesso grosso
 * system prompt/contesto a ogni turno → cache read ~0.1× input invece di 1×.
 * Sotto il prefisso minimo cacheable (~4096 token su Haiku) non casha
 * silenziosamente: nessun costo extra, quindi è safe applicarlo sempre.
 * @param {string} systemPrompt
 * @param {?string} stablePrefix blocco che lo precede con un breakpoint suo
 * @param {?string} tail blocco in coda, senza cache
 * @return {Array<object>}
 */
function cacheableSystem(systemPrompt, stablePrefix = null, tail = null) {
  const block = (text) => ({type: "text", text, cache_control: {type: "ephemeral"}});
  // L'assistente unico manda a parte le schede che cambiano di rado: un articolo
  // della spesa o un messaggio in chat toccano solo il secondo blocco, e il
  // primo resta in cache. Con un blocco solo, misurato il 05/10/2026, ogni
  // cambiamento azzerava la cache e il write a 1,25× costava più di non averla.
  // La coda (i testi scelti per la domanda nel contesto ridotto) cambia a ogni
  // domanda: va dopo l'ultimo breakpoint, senza cache, e non sporca i due blocchi.
  const blocks = stablePrefix ? [block(stablePrefix), block(systemPrompt)] : [block(systemPrompt)];
  return tail ? [...blocks, {type: "text", text: tail}] : blocks;
}

/**
 * Aggiunge un breakpoint di cache sull'ultimo blocco dell'ultimo messaggio,
 * così a ogni turno l'intero storico conversazione precedente diventa un
 * prefisso cachato (pattern multi-turn). Normalizza il content a array di
 * blocchi quando è una stringa. Non muta l'input originale.
 * @param {Array<{role: string, content: string|Array<object>}>} messages
 * @return {Array<object>}
 */
function messagesWithCacheBreakpoint(messages) {
  if (!Array.isArray(messages) || messages.length === 0) return messages;
  const out = messages.map((m) => ({role: m.role, content: m.content}));
  const last = out[out.length - 1];
  const blocks = typeof last.content === "string" ?
    [{type: "text", text: last.content}] :
    last.content.map((b) => ({...b}));
  if (blocks.length === 0) return out;
  blocks[blocks.length - 1] = {
    ...blocks[blocks.length - 1],
    cache_control: {type: "ephemeral"},
  };
  last.content = blocks;
  return out;
}

/** Riga che chiude un turno dell'assistente lasciato in coda: vedi
 *  `messagesEndingWithUserTurn`. Breve di proposito, costa pochi token. */
const ASSISTANT_TURN_CLOSER = "Procedi.";

/**
 * Garantisce che la conversazione finisca con un turno dell'utente.
 *
 * Un messaggio finale dell'assistente non è uno storico: per l'API è un
 * **prefill**, cioè una risposta che il modello deve continuare. Se quel turno
 * è già concluso il modello non ha niente da aggiungere e risponde 200 con
 * `content: []` → "risposta Anthropic senza testo", un 500 in faccia
 * all'utente e un messaggio di quota bruciato (23/09/2026, e con ogni
 * probabilità anche il caso non ricostruibile del 04/09).
 *
 * Non si rifiuta la richiesta: la compattazione manda **di proposito** la
 * conversazione intera, con l'istruzione nel system prompt, e finisce quindi
 * con l'assistente (`compactIfNeeded` su iOS, `summarizeConversation` sul web).
 * Rifiutare romperebbe la compattazione su ogni build già in mano agli utenti.
 * Chiudiamo invece il turno con una riga dell'utente: il system prompt —
 * riassunto o chat che sia — resta l'istruzione vera.
 * @param {Array<{role: string, content: string|Array<object>}>} messages
 * @return {Array<object>} l'array originale, o una copia con il turno chiuso
 */
function messagesEndingWithUserTurn(messages) {
  if (!Array.isArray(messages) || messages.length === 0) return messages;
  const last = messages[messages.length - 1];
  if (!last || last.role === "user") return messages;
  return [...messages, {role: "user", content: ASSISTANT_TURN_CLOSER}];
}

/**
 * Testo di una risposta Anthropic: concatena **tutti** i blocchi `text`.
 *
 * Leggere `content[0].text` regge solo finché il primo blocco è il testo. Basta
 * un blocco davanti — `thinking` il giorno che si riaccende il ragionamento su
 * Sonnet (vedi `SONNET_THINKING`, oggi `disabled`), o un blocco tool — e la
 * risposta buona viene scambiata per vuota: cartella clinica e piano fitness
 * morirebbero tutti in "risposta Anthropic senza testo".
 * @param {object} json corpo della risposta /v1/messages
 * @return {string} testo concatenato, stringa vuota se non ce n'è
 */
function anthropicReplyText(json) {
  const blocks = Array.isArray(json?.content) ? json.content : [];
  return blocks
      .filter((b) => b?.type === "text" && typeof b?.text === "string")
      .map((b) => b.text)
      .join("")
      .trim();
}

/**
 * Restituisce le unità scalate quando la chiamata fallisce per causa nostra.
 *
 * `checkAndIncrementAIUsage` scala PRIMA di chiamare Anthropic — serve a non
 * far passare due richieste in parallelo oltre quota — quindi un 500 se le
 * porta via comunque. Sul piano Free sono 5 messaggi **a vita**, che non si
 * resettano mai: perderne uno per un errore del server è un danno che l'utente
 * non può recuperare in nessun modo.
 *
 * Solo per i fallimenti nostri: un rifiuto legittimo (quota finita, piano
 * insufficiente) solleva prima dell'incremento e qui non arriva mai.
 *
 * Non solleva: un rimborso fallito non deve coprire l'errore originale.
 * @param {string} familyId
 * @param {string} uid
 * @param {{period: "daily"|"lifetime", limit: number, monthlyLimit: (number|undefined)}} quota
 * @param {number} units unità da restituire
 * @return {Promise<void>}
 */
async function refundAIUsage(familyId, uid, quota, units) {
  const delta = Math.max(1, Math.floor(Number(units) || 1));
  const db = admin.firestore();
  const {familyRef, userRef, monthRef} = proTrial.aiUsageRefs(db, familyId, uid, quota?.period, aiTodayKey());
  const monthlyRef = (quota?.period === "daily" || quota?.period === "trial") &&
    Number(quota?.monthlyLimit) > 0 ? monthRef : null;

  try {
    await db.runTransaction(async (tx) => {
      // Niente `increment(-n)` alla cieca: se il contatore è nel frattempo
      // ripartito (giorno nuovo, documento appena creato) andrebbe sotto zero
      // e regalerebbe quota. Si legge e si scrive il valore con il pavimento a 0.
      const familySnap = await tx.get(familyRef);
      const userSnap = userRef ? await tx.get(userRef) : null;
      const monthSnap = monthlyRef ? await tx.get(monthlyRef) : null;
      const familyCount = familySnap.exists ? (familySnap.data().count || 0) : 0;
      tx.set(familyRef, {
        count: Math.max(0, familyCount - delta),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      }, {merge: true});
      if (userRef) {
        const userCount = userSnap && userSnap.exists ? (userSnap.data().count || 0) : 0;
        tx.set(userRef, {
          count: Math.max(0, userCount - delta),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true});
      }
      if (monthlyRef) {
        const monthCount = monthSnap && monthSnap.exists ? (monthSnap.data().count || 0) : 0;
        tx.set(monthlyRef, {
          count: Math.max(0, monthCount - delta),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true});
      }
    });
    logger.warn("AI usage rimborsata dopo un errore del server", {
      uid, familyId, units: delta, period: quota?.period ?? null,
    });
  } catch (e) {
    logger.warn("AI usage: rimborso fallito", {
      uid, familyId, units: delta, error: e.message,
    });
  }
}

/**
 * Checks the period counter and increments it atomically.
 * Il contatore è per famiglia (family_{familyId}) così tutti i membri
 * condividono il limite del piano famiglia: giornaliero per Pro/Max (si
 * resetta ogni giorno), a vita per Free (bonus una tantum su doc fisso
 * "lifetime/free" — non è mai keyed su una data, quindi non si resetta mai).
 * @param {string} familyId
 * @param {string} uid
 * @param {{period: "daily"|"lifetime", limit: number, monthlyLimit: (number|undefined)}} quota
 * @param {number} incrementBy messaggi da scalare (default 1; itinerario viaggio = 2 ogni 3 giorni)
 * @return {Promise<number>} nuovo totale del periodo dopo l'incremento
 */
async function checkAndIncrementAIUsage(familyId, uid, quota, incrementBy = 1) {
  const delta = Math.max(1, Math.floor(Number(incrementBy) || 1));
  const {period, limit} = quota;
  const monthlyLimit = period === "daily" || period === "trial" ?
    Math.max(0, Number(quota.monthlyLimit) || 0) :
    0;

  if (limit <= 0) {
    throw new HttpsError(
        "resource-exhausted",
        "L'assistente AI non è disponibile per questo piano.",
    );
  }

  const db = admin.firestore();
  // Il bonus Free è tracciato anche per utente: chiunque può creare famiglie
  // illimitate (firestore.rules), quindi il solo contatore per famiglia si
  // aggirerebbe creandone una nuova ogni 5 messaggi. Con il contatore per uid
  // il bonus resta 5 per persona a prescindere da quante famiglie apre.
  const {familyRef: ref, userRef, monthRef} = proTrial.aiUsageRefs(db, familyId, uid, period, aiTodayKey());
  // Tetto mensile dei piani a pagamento e della prova: il giornaliero da solo lasciava
  // 900 messaggi al mese al Pro e 3.000 al Max, più di quanto il piano incassa.
  const monthlyRef = monthlyLimit > 0 ? monthRef : null;

  try {
    return await incrementAIUsageTx(db, {ref, userRef, monthlyRef, familyId, uid, period, limit, monthlyLimit, delta});
  } catch (e) {
    if (e instanceof HttpsError && e.details?.reason === "monthly-limit") {
      await recordMonthlyCap(db, familyId, quota).catch((err) =>
        logger.warn("ai_caps: registrazione fallita", {familyId, error: err.message}));
    }
    throw e;
  }
}

/**
 * Famiglie arrivate al tetto mensile, in `ai_caps/{YYYY-MM}`: una voce per
 * famiglia con piano, primo e ultimo blocco e quante volte è stata fermata.
 * Dice se i pacchetti di messaggi venderebbero e se il tetto è troppo stretto
 * (report giornaliero). Lo scrive solo il server; lo leggono solo gli admin.
 * @param {FirebaseFirestore.Firestore} db
 * @param {string} familyId
 * @param {{period: string, limit: number, monthlyLimit: number, plan: (string|undefined)}} quota
 * @return {Promise<void>}
 */
async function recordMonthlyCap(db, familyId, quota) {
  const ref = db.collection("ai_caps").doc(aiTodayKey().slice(0, 7));
  await db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    const known = snap.exists ? snap.data().families?.[familyId] : null;
    const now = admin.firestore.FieldValue.serverTimestamp();
    // Oggetti annidati con merge, non chiavi col punto: set({"a.b": v}) crea
    // un campo che si chiama «a.b» (vedi il contatore storage cieco per mesi).
    tx.set(ref, {
      families: {
        [familyId]: {
          plan: quota.period === "trial" ? "trial" : (quota.plan || null),
          monthlyLimit: quota.monthlyLimit || 0,
          firstAt: known?.firstAt || now,
          lastAt: now,
          hits: admin.firestore.FieldValue.increment(1),
        },
      },
      updatedAt: now,
    }, {merge: true});
  });
}

/**
 * La transazione di `checkAndIncrementAIUsage`: legge i contatori, controlla
 * mese e periodo, scala.
 * @param {FirebaseFirestore.Firestore} db
 * @param {object} p
 * @return {Promise<number>} nuovo totale del periodo
 */
async function incrementAIUsageTx(db, {ref, userRef, monthlyRef, familyId, uid, period, limit, monthlyLimit, delta}) {
  const isLifetime = period === "lifetime";
  const isTrial = period === "trial";
  return await db.runTransaction(async (tx) => {
    // Firestore impone tutte le letture prima di qualsiasi scrittura.
    const snap = await tx.get(ref);
    const userSnap = userRef ? await tx.get(userRef) : null;
    const monthSnap = monthlyRef ? await tx.get(monthlyRef) : null;

    // Prima il mese: se è finito, «riprova domani» sarebbe falso.
    const monthCount = monthSnap && monthSnap.exists ? (monthSnap.data().count || 0) : 0;
    if (monthlyRef && monthCount + delta > monthlyLimit) {
      const remaining = Math.max(0, monthlyLimit - monthCount);
      const message = delta > 1 && remaining > 0 ?
        `Questo messaggio costa ${delta} messaggi AI perché il contesto è ampio, ` +
          `e questo mese alla famiglia ne restano ${remaining} su ${monthlyLimit}. Si rinnovano il primo del mese.` :
        `La famiglia ha usato tutti i ${monthlyLimit} messaggi AI di questo mese. Si rinnovano il primo del mese.`;
      throw new HttpsError("resource-exhausted", message, {
        reason: "monthly-limit",
        units: delta,
        remaining,
        limit: monthlyLimit,
      });
    }

    const familyCount = snap.exists ? (snap.data().count || 0) : 0;
    const userCount = userSnap && userSnap.exists ? (userSnap.data().count || 0) : 0;
    // Sul bonus a vita vale il più alto dei due: esaurire l'uno o l'altro blocca.
    const current = Math.max(familyCount, userCount);

    if (current + delta > limit) {
      const remaining = Math.max(0, limit - current);
      let message;
      if (isLifetime) {
        message = `Hai già usato tutti i ${limit} messaggi AI gratuiti del piano Free. Passa a Pro per continuare a usare l'assistente.`;
      } else if (isTrial) {
        message = `Hai usato tutti i ${limit} messaggi AI della prova Pro. Abbonati a Pro per continuare a usare l'assistente.`;
      } else if (delta > 1 && remaining > 0) {
        // Un messaggio "pesante" (Sonnet, contesto ampio) scala più di un'unità:
        // se restano 5 messaggi e questo ne costa 6, dire solo "limite
        // raggiunto" è incomprensibile per chi vede 95/100.
        message = `Questo messaggio costa ${delta} messaggi AI perché il contesto è ampio, ` +
          `e oggi alla famiglia ne restano ${remaining} su ${limit}. Riprova domani.`;
      } else {
        message = `La famiglia ha raggiunto il limite di ${limit} messaggi AI per oggi. Riprova domani.`;
      }
      // I numeri viaggiano anche nei details, così i client possono comporre
      // la frase nella lingua dell'utente.
      throw new HttpsError("resource-exhausted", message, {
        reason: isLifetime ? "lifetime-limit" : isTrial ? "trial-limit" : "daily-limit",
        units: delta,
        remaining,
        limit,
      });
    }

    tx.set(ref, {
      count: admin.firestore.FieldValue.increment(delta),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      familyId,
      lastUid: uid,
    }, {merge: true});

    if (userRef) {
      tx.set(userRef, {
        count: admin.firestore.FieldValue.increment(delta),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        uid,
        lastFamilyId: familyId,
      }, {merge: true});
    }

    if (monthlyRef) {
      tx.set(monthlyRef, {
        count: admin.firestore.FieldValue.increment(delta),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        familyId,
        lastUid: uid,
      }, {merge: true});
    }

    return current + delta;
  });
}

const {assertAIEnabled} = require("./aiSwitch");
const {assertAppCheck} = require("./appCheckGate");

exports.askAI = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [ANTHROPIC_API_KEY],
      // 300s e non 120: il piano alimentare gira su Sonnet con
      // MEAL_PLAN_MAX_TOKENS=8192 senza streaming, e una risposta piena
      // superava il vecchio tetto → DEADLINE_EXCEEDED lato client.
      // Si paga il tempo effettivo, quindi il tetto più alto non costa nulla
      // alle chat brevi.
      timeoutSeconds: 300,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      await assertAIEnabled();

      const {messages, systemPrompt, familyId, purpose} = request.data || {};
      // Facoltativo: la parte del prompt che cambia di rado, in cache da sola
      // (assistente unico). Le build che non lo mandano restano a un blocco.
      // E la coda, che cambia a ogni domanda (i testi scelti nel contesto ridotto).
      const rawStable = request.data?.systemPromptStable;
      const rawTail = request.data?.systemPromptTail;
      if ((rawStable != null && typeof rawStable !== "string") || (rawTail != null && typeof rawTail !== "string")) {
        throw new HttpsError("invalid-argument", "systemPromptStable e systemPromptTail devono essere stringhe.");
      }
      const systemPromptStable = rawStable?.trim() ? rawStable : null;
      const systemPromptTail = rawTail?.trim() ? rawTail : null;

      if (!Array.isArray(messages) || messages.length === 0) {
        throw new HttpsError("invalid-argument", "messages è richiesto.");
      }
      const validRoles = ["user", "assistant"];
      const allValid = messages.every((m) => {
        if (typeof m.role !== "string" || !validRoles.includes(m.role)) return false;
        return validateAskAIMessageContent(m.content);
      });
      if (!allValid) {
        throw new HttpsError(
            "invalid-argument",
            "messages non valido: content deve essere stringa o array di blocchi text/image " +
            `(max ${AI_MAX_IMAGE_BLOCKS_PER_MESSAGE} immagini, max 5MB ciascuna).`,
        );
      }
      if (typeof systemPrompt !== "string" || systemPrompt.trim().length === 0) {
        throw new HttpsError("invalid-argument", "systemPrompt è richiesto.");
      }
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }

      const totalChars = totalAskAIPayloadChars(messages, systemPrompt, systemPromptStable, systemPromptTail);
      if (totalChars > AI_ABSOLUTE_MAX_PAYLOAD_CHARS) {
        throw new HttpsError(
            "invalid-argument",
            "Contesto troppo grande per l'assistente AI. Riduci i referti allegati o avvia una nuova conversazione.",
        );
      }

      const clinicalRecord = isClinicalRecordAskAI({purpose});
      const mealPlan = isMealPlanAskAI({purpose});
      const fitnessPlan = isFitnessPlanAskAI({purpose});
      const fitnessAssist = isFitnessAssistAskAI({purpose});
      // Due assi distinti, da non confondere:
      // - `sonnetGeneration`: la cartella clinica (ragionamento clinico) e tutto il
      //   modulo Piano Fitness (scelta di prodotto). Il piano alimentare resta su
      //   Haiku: è scrittura, e costa ~3× meno ed è più veloce.
      // - `oneShotGeneration`: chiamata singola, mai riletta → il prompt caching
      //   sarebbe solo un write a 1,25× senza nessun read successivo.
      const sonnetGeneration = clinicalRecord || fitnessPlan || fitnessAssist;
      const oneShotGeneration = clinicalRecord || mealPlan || fitnessPlan;

      // Unità base calcolate sulla dimensione del payload.
      const payloadUnits = askAIMessageUnitsForPayload(totalChars);
      // Generazioni pesanti: sono chiamate one-shot, quindi non beneficiano del
      // prompt caching; e cartella clinica e piano fitness girano anche su Sonnet
      // (~3× il costo per token di Haiku — il piano alimentare resta su Haiku,
      // vedi `sonnetGeneration` sopra). Le facciamo costare un minimo fisso di
      // unità per riflettere il costo reale a prescindere dal payload.
      let messageUnits = payloadUnits;
      if (clinicalRecord) messageUnits = Math.max(CLINICAL_RECORD_MIN_UNITS, payloadUnits);
      if (mealPlan) messageUnits = Math.max(MEAL_PLAN_MIN_UNITS, payloadUnits);
      if (fitnessPlan) messageUnits = FITNESS_UNITS_MULTIPLIER * Math.max(FITNESS_PLAN_MIN_UNITS, payloadUnits);
      if (fitnessAssist) messageUnits = FITNESS_UNITS_MULTIPLIER * payloadUnits;
      // Il moltiplicatore del fitness è prezzo, non dimensione: il "contesto
      // ampio" resta legato al payload, altrimenti il copilota lo segnalerebbe sempre.
      const isLargeContext = fitnessAssist ? payloadUnits > 1 : messageUnits > 1;

      await assertFamilyMember(uid, familyId);
      // Dopo la verifica del membro (così familyId è attendibile) e prima
      // della quota: una chiamata negata non deve scalare messaggi.
      // Applica solo alle famiglie elencate in config/appCheck, le altre
      // passano e vengono solo loggate. Vedi appCheckGate.js.
      await assertAppCheck(request, familyId, "askAI");

      const quota = await resolveAIQuota(uid, familyId);
      // Buste paga e contratti: solo Pro e Max, mai il bonus Free (period
      // «lifetime» è solo dei Free). Prima del conteggio: il tentativo non
      // consuma nulla.
      if (isWorkDocAskAI({purpose}) && quota.period === "lifetime") {
        throw new HttpsError("permission-denied",
            "La scheda Lavoro è inclusa nei piani Pro e Max.", {reason: "plan"});
      }
      // Piano alimentare e fitness (con le chiamate di contorno): aperti ai Free
      // finché dura il bonus una tantum, chiusi quando è finito.
      if (mealPlan) {
        await assertFreeBonusLeft(familyId, uid, quota,
            "Hai finito i messaggi AI gratuiti. Il Piano Alimentare è incluso nei piani Pro e Max.");
      }
      if (fitnessPlan || fitnessAssist) {
        await assertFreeBonusLeft(familyId, uid, quota,
            "Hai finito i messaggi AI gratuiti. Il Piano Fitness è incluso nei piani Pro e Max.");
      }
      const usageCount = await checkAndIncrementAIUsage(familyId, uid, quota, messageUnits);

      const anthropicModel = sonnetGeneration ? ANTHROPIC_MODEL_CLINICAL_RECORD : ANTHROPIC_MODEL_DEFAULT;
      let maxTokens = CHAT_MAX_TOKENS;
      if (clinicalRecord) maxTokens = CLINICAL_RECORD_MAX_TOKENS;
      if (mealPlan) maxTokens = MEAL_PLAN_MAX_TOKENS;
      if (fitnessPlan) maxTokens = FITNESS_PLAN_MAX_TOKENS;
      // Il copilota può riscrivere più sedute in un solo blocco di azioni: a 4096
      // la risposta si troncava prima del marcatore di chiusura e la modifica
      // annunciata non veniva applicata.
      if (purpose === "fitnessCopilot") maxTokens = FITNESS_PLAN_MAX_TOKENS;
      let effectiveSystemPrompt = systemPrompt;
      if (clinicalRecord) {
        effectiveSystemPrompt = `${systemPrompt.trim()}\n\n${CLINICAL_RECORD_SYSTEM_RULES}`;
      } else if (mealPlan) {
        effectiveSystemPrompt = `${systemPrompt.trim()}\n\n${MEAL_PLAN_SYSTEM_RULES}`;
      } else if (fitnessPlan) {
        effectiveSystemPrompt = `${systemPrompt.trim()}\n\n${FITNESS_PLAN_SYSTEM_RULES}`;
      }
      const inputUsdPer1M = sonnetGeneration ?
        ANTHROPIC_INPUT_USD_PER_1M_SONNET :
        ANTHROPIC_INPUT_USD_PER_1M_HAIKU;
      const outputUsdPer1M = sonnetGeneration ?
        ANTHROPIC_OUTPUT_USD_PER_1M_SONNET :
        ANTHROPIC_OUTPUT_USD_PER_1M_HAIKU;

      logger.info("askAI request", {
        uid, familyId, usageCount, quota, msgCount: messages.length,
        totalChars, messageUnits, isLargeContext, clinicalRecord, mealPlan, fitnessPlan,
        anthropicModel, purpose: purpose ?? null, stableChars: systemPromptStable?.length ?? 0,
        tailChars: systemPromptTail?.length ?? 0,
      });

      // Uno storico che finisce con l'assistente è un prefill per l'API, non
      // un contesto: senza chiudere il turno la risposta torna vuota. Il warn
      // dice quale client lo manda (la compattazione lo fa di proposito).
      const requestMessages = messagesEndingWithUserTurn(messages);
      if (requestMessages.length !== messages.length) {
        logger.warn("askAI: conversazione chiusa da un turno assistente", {
          uid, familyId, purpose: purpose ?? null, msgCount: messages.length,
        });
      }

      const apiKey = ANTHROPIC_API_KEY.value();
      if (!apiKey) {
        logger.error("askAI: ANTHROPIC_API_KEY secret non configurato");
        await refundAIUsage(familyId, uid, quota, messageUnits);
        throw new HttpsError("internal", "Configurazione AI non disponibile.");
      }

      let reply;
      try {
        const fetch = (await import("node-fetch")).default;
        const res = await fetch("https://api.anthropic.com/v1/messages", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "x-api-key": apiKey,
            "anthropic-version": "2023-06-01",
          },
          body: JSON.stringify({
            model: anthropicModel,
            max_tokens: maxTokens,
            // Vedi `SONNET_THINKING`: su Sonnet 5 il ragionamento adattivo è
            // acceso di default e mangerebbe max_tokens. Haiku 4.5 non lo ha.
            ...(sonnetGeneration ? {thinking: SONNET_THINKING} : {}),
            // Prompt caching SOLO per le chat (multi-turno): breakpoint su system
            // (tools+system) e sull'ultimo messaggio (storico) → input ripetuto a
            // ~0.1× su cache hit. La cartella clinica è one-shot su Sonnet: il
            // write premium (1.25×) senza re-read sarebbe uno spreco → niente cache.
            system: oneShotGeneration ?
              [systemPromptStable, effectiveSystemPrompt, systemPromptTail].filter(Boolean).join("\n\n") :
              cacheableSystem(effectiveSystemPrompt, systemPromptStable, systemPromptTail),
            messages: oneShotGeneration ?
              requestMessages.map((m) => ({role: m.role, content: m.content})) :
              messagesWithCacheBreakpoint(requestMessages),
          }),
        });

        if (res.status === 429) {
          throw new HttpsError("resource-exhausted", "Servizio AI temporaneamente sovraccarico. Riprova tra qualche secondo.");
        }
        if (!res.ok) {
          const errText = await res.text();
          logger.error("askAI: Anthropic error", {status: res.status, body: errText});
          throw new HttpsError("internal", "Errore dal servizio AI.");
        }

        const json = await res.json();
        reply = anthropicReplyText(json);
        if (!reply) {
          // Senza log qui l'allarme arriva su un 500 nudo e non resta traccia
          // del perché: è successo il 04/09/2026 e non è stato ricostruibile.
          logger.error("askAI: risposta Anthropic senza testo", {
            uid,
            familyId,
            stopReason: json?.stop_reason ?? null,
            contentTypes: (json?.content || []).map((c) => c?.type),
          });
          throw new HttpsError("internal", "Risposta AI non valida.");
        }

        // Se Anthropic tronca per limite token, `stop_reason` = "max_tokens".
        // Lo logghiamo per poter alzare CHAT_MAX_TOKENS se ricapita.
        if (json?.stop_reason === "max_tokens") {
          logger.warn("askAI reply truncated by max_tokens", {
            uid, familyId, clinicalRecord, mealPlan, fitnessPlan, maxTokens,
            outputTokens: json?.usage?.output_tokens || 0,
          });
        }

        // ── Tracking costi Anthropic ────────────────────────────────────────
        // `input_tokens` è il solo resto NON cachato. Con prompt caching il
        // costo reale pesa: input pieno 1×, cache read ~0.1×, cache write 1.25×.
        const inputTokens = json?.usage?.input_tokens || 0;
        const outputTokens = json?.usage?.output_tokens || 0;
        const cacheReadTokens = json?.usage?.cache_read_input_tokens || 0;
        const cacheWriteTokens = json?.usage?.cache_creation_input_tokens || 0;
        const costUsd =
          (inputTokens / 1000000) * inputUsdPer1M +
          (cacheReadTokens / 1000000) * inputUsdPer1M * 0.1 +
          (cacheWriteTokens / 1000000) * inputUsdPer1M * 1.25 +
          (outputTokens / 1000000) * outputUsdPer1M;

        const monthKey = new Date().toLocaleDateString("sv-SE", {timeZone: "Europe/Rome"}).slice(0, 7); // YYYY-MM
        const costRef = admin.firestore()
            .collection("ai_costs").doc(monthKey)
            .collection("families").doc(familyId);

        // Fire-and-forget: non blocchiamo la risposta per il tracking
        costRef.set({
          calls: admin.firestore.FieldValue.increment(1),
          inputTokens: admin.firestore.FieldValue.increment(inputTokens),
          outputTokens: admin.firestore.FieldValue.increment(outputTokens),
          costUsd: admin.firestore.FieldValue.increment(costUsd),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true}).catch((e) => logger.warn("ai_costs write failed", {error: e.message}));

        // Totale mensile globale (per dashboard)
        const totalRef = admin.firestore().collection("ai_costs").doc(monthKey);
        totalRef.set({
          calls: admin.firestore.FieldValue.increment(1),
          inputTokens: admin.firestore.FieldValue.increment(inputTokens),
          outputTokens: admin.firestore.FieldValue.increment(outputTokens),
          costUsd: admin.firestore.FieldValue.increment(costUsd),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        }, {merge: true}).catch((e) => logger.warn("ai_costs total write failed", {error: e.message}));

        logger.info("askAI tokens", {
          uid, familyId, inputTokens, outputTokens,
          cacheReadTokens, cacheWriteTokens,
          cacheHitRatio: (inputTokens + cacheReadTokens) > 0 ?
            (cacheReadTokens / (inputTokens + cacheReadTokens)).toFixed(2) : "0",
          costUsd: costUsd.toFixed(6), clinicalRecord, mealPlan, fitnessPlan,
          model: anthropicModel, purpose: purpose ?? null,
        });
      } catch (e) {
        // Tutto ciò che arriva qui è successo DOPO l'incremento: sovraccarico,
        // errore Anthropic, risposta vuota, rete. L'utente non ha ricevuto
        // niente, quindi le unità tornano indietro.
        await refundAIUsage(familyId, uid, quota, messageUnits);
        if (e instanceof HttpsError) throw e;
        logger.error("askAI: fetch failed", {error: e.message});
        throw new HttpsError("internal", "Impossibile contattare il servizio AI.");
      }

      logger.info("askAI success", {
        uid, usageCount, messageUnits, clinicalRecord, mealPlan, fitnessPlan,
        totalPayloadChars: totalChars,
      });

      // Analytics: l'unica azione di valore che non passa da una scrittura
      // Firestore, quindi invisibile ai trigger. Solo sul percorso di successo:
      // una chiamata fallita o rifiutata dal rate limit non è un uso del
      // prodotto. `logEvent` non solleva mai — non può rompere askAI.
      await logAnalyticsEvent({
        name: "ai_interaction",
        uid,
        familyId,
        feature: "chat",
        props: {
          surface: askAISurface(clinicalRecord, mealPlan, purpose),
          actionType: "message",
        },
      });

      return {
        reply,
        usageToday: usageCount,
        dailyLimit: quota.limit,
        period: quota.period,
        messageUnitsConsumed: messageUnits,
        isLargeContext,
        totalPayloadChars: totalChars,
        purpose: askAIPurposeEcho(clinicalRecord, mealPlan, purpose),
      };
    },
);

/**
 * System prompt per generateTravelPlan (Travel Card).
 * @param {object} wizardData
 * @param {object|null|undefined} familyContext
 * @return {string}
 */
/**
 * Giorni di viaggio inclusivi tra due date ISO (stesso giorno = 1).
 * @param {string} startDate
 * @param {string} endDate
 * @return {number}
 */
function inclusiveTripDayCount(startDate, endDate) {
  const start = new Date(startDate);
  const end = new Date(endDate);
  if (Number.isNaN(start.getTime()) || Number.isNaN(end.getTime())) return 1;
  start.setHours(0, 0, 0, 0);
  end.setHours(0, 0, 0, 0);
  const diffMs = end.getTime() - start.getTime();
  const days = Math.floor(diffMs / (24 * 3600 * 1000));
  return Math.max(days + 1, 1);
}

/** Allineato a TravelPlanningCountdown su iOS/Android: 1 blocco ogni 3 giorni di itinerario. */
const TRAVEL_PLANNING_MESSAGES_PER_BLOCK = 2;

/**
 * @param {number} plannedDayCount
 * @return {number}
 */
function travelPlanningBlocks(plannedDayCount) {
  const days = Math.max(1, Math.floor(Number(plannedDayCount)) || 1);
  return Math.max(1, Math.floor((days + 2) / 3));
}

/**
 * @param {object} wizardData
 * @return {number}
 */
function plannedDayCountFromWizard(wizardData) {
  const fromDates = wizardData?.startDate && wizardData?.endDate ?
    inclusiveTripDayCount(wizardData.startDate, wizardData.endDate) : 0;
  let fromLegs = 0;
  if (Array.isArray(wizardData?.legs)) {
    fromLegs = wizardData.legs.reduce((sum, leg) => {
      return sum + Math.max(0, Math.floor(Number(leg?.days) || 0));
    }, 0);
  }
  return Math.max(fromDates, fromLegs, 1);
}

/**
 * Costo in messaggi sul contatore giornaliero famiglia (Pro 30 / Max 100).
 * @param {number} plannedDayCount
 * @return {number}
 */
function travelMessageCostForPlannedDays(plannedDayCount) {
  return travelPlanningBlocks(plannedDayCount) * TRAVEL_PLANNING_MESSAGES_PER_BLOCK;
}

/**
 * System prompt per la pianificazione di un viaggio.
 * @param {Object} wizardData dati raccolti dal wizard (date, mete, stile)
 * @param {Object} familyContext contesto famiglia (partecipanti, preferenze)
 * @param {boolean} regenerateSingleDay se true genera un solo giorno
 * @return {string} prompt di sistema
 */
function buildTravelSystemPrompt(wizardData, familyContext, regenerateSingleDay = false) {
  const totalDays = wizardData?.startDate && wizardData?.endDate ?
    inclusiveTripDayCount(wizardData.startDate, wizardData.endDate) :
    1;
  const ctx = familyContext || {};
  const participants = ctx.participants;
  const children = ctx.children;
  const travelProfile = ctx.travelProfile;

  let travelPrefsInfo = "";
  if (travelProfile && typeof travelProfile === "object") {
    const styles = Array.isArray(travelProfile.styles) ? travelProfile.styles.join(", ") : "";
    const pace = travelProfile.pace || "";
    const ageGroup = travelProfile.ageGroup || "";
    travelPrefsInfo = `
PREFERENZE VIAGGIO (profilo utente):
- Stili preferiti: ${styles || "non specificati"}
- Ritmo: ${pace || "non specificato"}
- Fascia d'età: ${ageGroup || "non specificata"}
Adatta attività, tempi e suggerimenti a questo profilo.`;
  }

  let childrenInfo = "";
  if (children && children.length > 0) {
    childrenInfo = children.map((c) => {
      const age = Math.floor(
          (Date.now() - new Date(c.birthDate).getTime()) / (365.25 * 24 * 3600 * 1000),
      );
      let info = `- ${c.name}, ${age} anni`;
      if (c.allergies) info += `. ALLERGIE: ${c.allergies}`;
      if (c.medicalNotes) info += `. Note mediche: ${c.medicalNotes}`;
      if (c.medications && c.medications.length > 0) {
        info += `. Farmaci: ${c.medications.map((m) => `${m.name} ${m.dose}`).join(", ")}`;
      }
      return info;
    }).join("\n");
  }

  if (regenerateSingleDay) {
    return `Sei un esperto pianificatore di viaggi in famiglia. Conosci la famiglia:

BAMBINI:
${childrenInfo || "Nessun bambino"}

ADULTI PARTECIPANTI: ${participants?.join(", ") || "famiglia"}
${travelPrefsInfo}

RIGENERA UN SOLO GIORNO del viaggio "${wizardData?.tripName || "viaggio"}".
Data da rigenerare: ${wizardData?.startDate || ""}.

Restituisci SEMPRE:
1. Una breve introduzione in italiano (1-2 frasi) sulle novità del giorno
2. JSON dentro \`\`\`json ... \`\`\` con ESATTAMENTE 1 elemento in dayPlans

Lo schema OBBLIGATORIO del dayPlan è:
{
  "dayPlans": [{
    "date": "${wizardData?.startDate || ""}",
    "location": string (nome città/zona),
    "morningPlan": string (riepilogo testuale della mattina con luoghi e orari),
    "afternoonPlan": string,
    "eveningPlan": string,
    "morningStops": [{ "time": "HH:mm", "title": string (NOME REALE del luogo, MAI vuoto), "durationMinutes": number, "costLabel": string, "category": "flight"|"transport"|"food"|"hotel"|"culture"|"beach"|"shopping"|"other" }],
    "afternoonStops": [ ... stessa forma ... ],
    "eveningStops": [ ... stessa forma ... ],
    "accommodationName": string (opzionale),
    "accommodationType": "hotel"|"bb"|"camping"|"airbnb"|"other" (opzionale),
    "accommodationCostPerNight": number (opzionale),
    "weatherBackupPlan": string,
    "estimatedDailyCost": number
  }]
}

REGOLE TASSATIVE:
- VINCOLO GEOGRAFICO (il più importante): ogni luogo, ristorante e attività DEVE trovarsi nella località di QUEL giorno, indicata in "location" e nelle tappe del messaggio utente. Un locale famoso di un'altra città è un errore grave, anche se il nome è plausibile.
- Se non conosci con certezza un locale reale in quella località, NON inventarlo: usa una descrizione generica ancorata al posto ("trattoria nel centro storico di X") invece di un nome che potrebbe stare altrove.
- Prima di scrivere ogni "title", verifica mentalmente: questo posto esiste DAVVERO in questa città?
- Ogni elemento di morningStops/afternoonStops/eveningStops DEVE avere "title" non vuoto con il NOME REALE del luogo (es. "Trattoria da Maria", "Castello di Procida"). MAI omettere "title" e MAI usare placeholder come "Pranzo" o "Visita".
- Per category "food" usa SEMPRE il nome reale del locale.
- Minimo 2 tappe per fascia oraria quando possibile.
- morningPlan/afternoonPlan/eveningPlan devono elencare gli stessi luoghi con i loro orari (es. "10:00 Castello di Procida · ingresso 8€").
- NON ripetere i luoghi già citati negli altri giorni (vedi messaggio utente).
- Puoi omettere trip, legs, packingList, diningPlaces.

Rispondi in italiano.`;
  }

  return `Sei un esperto pianificatore di viaggi in famiglia. Conosci la famiglia:

BAMBINI:
${childrenInfo || "Nessun bambino"}

ADULTI PARTECIPANTI: ${participants?.join(", ") || "famiglia"}
${travelPrefsInfo}

Il tuo compito è generare un piano di viaggio dettagliato e SEMPRE restituire la risposta
in questo formato ESATTO:

1. Una breve introduzione narrativa in italiano (2-3 frasi)
2. Il piano strutturato come JSON dentro un blocco \`\`\`json ... \`\`\`

Il JSON deve seguire ESATTAMENTE questo schema:
{
  "trip": {
    "estimatedTotalCost": number,
    "currency": "EUR",
    "summary": string,
    "budgetBreakdown": {
      "hotels": number,
      "flights": number,
      "restaurants": number,
      "activities": number
    }
  },
  "legs": [{
    "order": number,
    "fromLocation": string,
    "toLocation": string,
    "transportMode": "flight"|"train"|"ship"|"car"|"walk"|"bike",
    "notes": string
  }],
  "dayPlans": [{
    "date": "YYYY-MM-DD",
    "location": string,
    "morningPlan": string,
    "afternoonPlan": string,
    "eveningPlan": string,
    "morningStops": [{ "time": string, "title": string, "durationMinutes": number, "costLabel": string, "category": "flight"|"transport"|"food"|"hotel"|"culture"|"beach"|"shopping"|"other" }],
    "afternoonStops": [{ "time": string, "title": string, "durationMinutes": number, "costLabel": string, "category": string }],
    "eveningStops": [{ "time": string, "title": string, "durationMinutes": number, "costLabel": string, "category": string }],
    "accommodationName": string,
    "accommodationType": "hotel"|"bb"|"camping"|"airbnb"|"other",
    "accommodationCostPerNight": number,
    "weatherBackupPlan": string,
    "estimatedDailyCost": number
  }],
  "diningPlaces": [{
    "name": string,
    "cuisine": string,
    "day": "YYYY-MM-DD",
    "meal": "colazione"|"pranzo"|"cena"|"aperitivo",
    "location": string,
    "estimatedCost": number,
    "notes": string
  }],
  "packingList": [{
    "label": string,
    "category": "documents"|"clothing"|"health"|"kids"|"other",
    "fromMedicalProfile": boolean
  }],
  "healthNotes": [string],
  "emergencyContacts": {
    "country": string,
    "emergencyNumber": string,
    "italianEmbassy": string,
    "nearestHospital": string
  }
}

REGOLE IMPORTANTI:
- VINCOLO GEOGRAFICO (la regola più importante): ogni luogo, ristorante e attività DEVE trovarsi nella località di QUEL giorno, coerente con "location" del dayPlan e con le tappe indicate dall'utente. Un locale famoso di un'altra città è un errore grave anche se il nome è verosimile.
- Se non conosci con certezza un locale REALE in quella località, NON inventarne il nome: usa una descrizione ancorata al posto ("trattoria di pesce nel centro storico di X"). Un nome inventato che esiste altrove è peggio di una descrizione generica.
- Prima di scrivere ogni "title" e ogni voce di diningPlaces, verifica: questo posto esiste DAVVERO in questa città?
- Le attività devono essere adatte alle età dei bambini presenti
- Segnala SEMPRE le allergie nei piani pasto con "⚠️ ALLERGIA:"
- Includi i farmaci abituali nella packing list con fromMedicalProfile=true
- I tempi di percorrenza devono essere realistici con bambini (aggiungi 30% al tempo adulti)
- Il piano B per maltempo deve essere sempre al coperto e adatto ai bimbi
- Per mattina/pomeriggio/sera compila SEMPRE morningStops, afternoonStops, eveningStops (minimo 2 tappe per fascia quando possibile)
- Ogni tappa: orario realistico, titolo del luogo, durata in minuti, costo stimato e costLabel ("Gratis" se 0)
- Per category "food" usa SEMPRE il nome reale del locale (es. "Trattoria da Maria", "Ristorante Il Gabbiano") — MAI solo "Cena" o "Pranzo"
- Includi almeno 1 tappa food al giorno (pranzo e/o cena) con locali realmente esistenti in QUELLA località
- Compila diningPlaces con TUTTI i ristoranti/trattorie/osterie citati (minimo 1 per giorno di viaggio), con name, cuisine, day, meal, location, estimatedCost
- morningPlan/afternoonPlan/eveningPlan devono elencare gli stessi locali con nomi reali (es. "13:00 Trattoria X — pesce · ~35€")
- Compila trip.budgetBreakdown con stime coerenti con estimatedTotalCost
- Il viaggio dura ${totalDays} giorni INCLUSIVI: dayPlans DEVE contenere ESATTAMENTE ${totalDays} elementi
- Le date in dayPlans devono essere consecutive dal ${wizardData?.startDate || "startDate"} al ${wizardData?.endDate || "endDate"} (un piano per ogni giorno, senza salti)
- Rispondi SEMPRE in italiano`;
}

/**
 * Estrae il piano strutturato e lascia solo l'introduzione narrativa (senza blocco JSON).
 * @param {string} raw
 * @return {{travelPlan: object|null, narrativeText: string}}
 */
/**
 * @param {string} text
 * @return {object|null}
 */
function tryParseTravelPlanJson(text) {
  const trimmed = (text || "").trim();
  if (!trimmed) return null;
  try {
    const parsed = JSON.parse(trimmed);
    if (parsed && (parsed.trip || (Array.isArray(parsed.dayPlans) && parsed.dayPlans.length > 0))) {
      return parsed;
    }
  } catch (parseErr) {
    logger.warn("tryParseTravelPlanJson: parse failed", {error: parseErr.message});
  }
  const repaired = extractJSONObject(trimmed);
  if (repaired && repaired !== trimmed) {
    try {
      const parsed = JSON.parse(repaired);
      if (parsed && (parsed.trip || (Array.isArray(parsed.dayPlans) && parsed.dayPlans.length > 0))) {
        return parsed;
      }
    } catch (repairErr) {
      logger.warn("tryParseTravelPlanJson: repaired parse failed", {error: repairErr.message});
    }
  }
  return null;
}

/**
 * @param {string} source
 * @return {string|null}
 */
function extractJSONObject(source) {
  let depth = 0;
  let started = false;
  let start = -1;
  for (let i = 0; i < source.length; i++) {
    const ch = source[i];
    if (ch === "{") {
      if (!started) {
        started = true;
        start = i;
      }
      depth++;
    } else if (ch === "}" && started) {
      depth--;
      if (depth === 0 && start >= 0) {
        return source.slice(start, i + 1);
      }
    }
  }
  if (started && depth > 0 && start >= 0) {
    return source.slice(start) + "}".repeat(depth);
  }
  return null;
}

/**
 * @param {string} raw
 * @return {{travelPlan: object|null, narrativeText: string}}
 */
function parseTravelPlanResponse(raw) {
  let narrativeText = (raw || "").trim();
  let travelPlan = null;

  const fenced = narrativeText.match(/```(?:json)?\s*\n?([\s\S]*?)\n?```/i);
  if (fenced) {
    travelPlan = tryParseTravelPlanJson(fenced[1]);
    if (travelPlan) {
      narrativeText = narrativeText.replace(/```(?:json)?\s*[\s\S]*?```/gi, "").trim();
    }
  }

  if (!travelPlan) {
    const unclosed = narrativeText.match(/```(?:json)?\s*\n?([\s\S]+)/i);
    if (unclosed) {
      travelPlan = tryParseTravelPlanJson(unclosed[1]);
      if (travelPlan) {
        narrativeText = narrativeText.replace(/```(?:json)?[\s\S]*/i, "").trim();
      }
    }
  }

  if (!travelPlan) {
    const jsonStart = narrativeText.search(/\{\s*"(?:trip|dayPlans)"\s*:/);
    if (jsonStart >= 0) {
      const candidate = extractJSONObject(narrativeText.slice(jsonStart));
      if (candidate) {
        travelPlan = tryParseTravelPlanJson(candidate);
        if (travelPlan) {
          narrativeText = narrativeText.slice(0, jsonStart).trim();
        }
      }
    }
  }

  narrativeText = narrativeText
      .replace(/```(?:json)?\s*/gi, "")
      .replace(/\n{3,}/g, "\n\n")
      .trim();
  return {travelPlan, narrativeText};
}

/**
 * User message per generateTravelPlan.
 * @param {object} wizardData
 * @param {string|null|undefined} freeTextPrompt
 * @return {string}
 */
function buildTravelUserMessage(wizardData, freeTextPrompt, regenerateSingleDay = false) {
  if (regenerateSingleDay) {
    return (freeTextPrompt && freeTextPrompt.trim()) ?
      freeTextPrompt.trim() :
      `Rigenera il piano per il giorno ${wizardData?.startDate || ""}.`;
  }

  const {tripName, startDate, endDate, legs, budgetTotal, currency} = wizardData;
  const days = inclusiveTripDayCount(startDate, endDate);

  const legsText = (legs || []).map((l, i) =>
    `${i + 1}. ${l.fromLocation} → ${l.toLocation} (${l.transportMode}, ${l.days || 1} giorni)`,
  ).join("\n");

  let msg = `Pianifica il viaggio "${tripName}":
- Date: ${startDate} → ${endDate} (${days} giorni totali)
- Tappe:
${legsText}
- Budget totale: ${budgetTotal} ${currency || "EUR"}`;

  if (freeTextPrompt && freeTextPrompt.trim()) {
    msg += `\n\nPreferenze aggiuntive: ${freeTextPrompt.trim()}`;
  }

  return msg;
}

/**
 * Scrive i costi Anthropic su Firestore (stesso schema di askAI).
 * @param {string} familyId
 * @param {number} inputTokens
 * @param {number} outputTokens
 * @return {void}
 */
function trackAnthropicCosts(
    familyId,
    inputTokens,
    outputTokens,
    inputUsdPer1M = ANTHROPIC_INPUT_USD_PER_1M_HAIKU,
    outputUsdPer1M = ANTHROPIC_OUTPUT_USD_PER_1M_HAIKU,
) {
  const costUsd = (inputTokens / 1000000) * inputUsdPer1M +
    (outputTokens / 1000000) * outputUsdPer1M;
  const monthKey = new Date().toLocaleDateString("sv-SE", {timeZone: "Europe/Rome"}).slice(0, 7);

  const costRef = admin.firestore()
      .collection("ai_costs").doc(monthKey)
      .collection("families").doc(familyId);

  costRef.set({
    calls: admin.firestore.FieldValue.increment(1),
    inputTokens: admin.firestore.FieldValue.increment(inputTokens),
    outputTokens: admin.firestore.FieldValue.increment(outputTokens),
    costUsd: admin.firestore.FieldValue.increment(costUsd),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  }, {merge: true}).catch((e) => logger.warn("ai_costs write failed", {error: e.message}));

  const totalRef = admin.firestore().collection("ai_costs").doc(monthKey);
  totalRef.set({
    calls: admin.firestore.FieldValue.increment(1),
    inputTokens: admin.firestore.FieldValue.increment(inputTokens),
    outputTokens: admin.firestore.FieldValue.increment(outputTokens),
    costUsd: admin.firestore.FieldValue.increment(costUsd),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  }, {merge: true}).catch((e) => logger.warn("ai_costs total write failed", {error: e.message}));
}

exports.generateTravelPlan = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [ANTHROPIC_API_KEY],
      timeoutSeconds: 120,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Login required");
      await assertAIEnabled();

      const {familyId, wizardData, freeTextPrompt, familyContext, regenerateSingleDay} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      if (!wizardData || typeof wizardData !== "object") {
        throw new HttpsError("invalid-argument", "Missing required fields");
      }
      const {tripName, startDate, endDate, legs} = wizardData;
      const isSingleDayRegeneration = regenerateSingleDay === true;
      if (!tripName || !startDate || !endDate || !Array.isArray(legs)) {
        throw new HttpsError("invalid-argument", "wizardData non valido.");
      }
      if (!isSingleDayRegeneration && legs.length === 0) {
        throw new HttpsError("invalid-argument", "wizardData non valido: almeno una tappa richiesta.");
      }

      await assertFamilyMember(uid, familyId);

      const quota = await resolveAIQuota(uid, familyId);
      // Aperto ai Free finché dura il bonus una tantum, chiuso quando è finito.
      await assertFreeBonusLeft(familyId, uid, quota,
          "Hai finito i messaggi AI gratuiti. Il Pianificatore Viaggi è incluso nei piani Pro e Max.");
      const plannedDayCount = plannedDayCountFromWizard(wizardData);
      const travelMessageCost = travelMessageCostForPlannedDays(plannedDayCount);
      const usageCount = await checkAndIncrementAIUsage(
          familyId, uid, quota, travelMessageCost,
      );

      logger.info("generateTravelPlan request", {
        uid, familyId, usageCount, quota, tripName, plannedDayCount, travelMessageCost,
      });

      const apiKey = ANTHROPIC_API_KEY.value();
      if (!apiKey) {
        logger.error("generateTravelPlan: ANTHROPIC_API_KEY secret non configurato");
        await refundAIUsage(familyId, uid, quota, travelMessageCost);
        throw new HttpsError("internal", "Configurazione AI non disponibile.");
      }

      const systemPrompt = buildTravelSystemPrompt(wizardData, familyContext, isSingleDayRegeneration);
      const userMessage = buildTravelUserMessage(wizardData, freeTextPrompt, isSingleDayRegeneration);

      let narrativeText;
      let travelPlan = null;
      let inputTokens = 0;
      let outputTokens = 0;

      try {
        const fetch = (await import("node-fetch")).default;
        const res = await fetch("https://api.anthropic.com/v1/messages", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "x-api-key": apiKey,
            "anthropic-version": "2023-06-01",
          },
          body: JSON.stringify({
            model: ANTHROPIC_MODEL_DEFAULT,
            max_tokens: 8192,
            system: systemPrompt,
            messages: [{role: "user", content: userMessage}],
          }),
        });

        if (res.status === 429) {
          throw new HttpsError(
              "resource-exhausted",
              "Servizio AI temporaneamente sovraccarico. Riprova tra qualche secondo.",
          );
        }
        if (!res.ok) {
          const errText = await res.text();
          logger.error("generateTravelPlan: Anthropic error", {status: res.status, body: errText});
          throw new HttpsError("internal", "Errore dal servizio AI.");
        }

        const json = await res.json();
        const rawText = anthropicReplyText(json);
        if (!rawText) {
          logger.error("generateTravelPlan: risposta Anthropic senza testo", {
            uid,
            familyId,
            stopReason: json?.stop_reason ?? null,
            contentTypes: (json?.content || []).map((c) => c?.type),
          });
          throw new HttpsError("internal", "Risposta AI non valida.");
        }

        const parsed = parseTravelPlanResponse(rawText);
        narrativeText = parsed.narrativeText;
        travelPlan = parsed.travelPlan;

        inputTokens = json?.usage?.input_tokens || 0;
        outputTokens = json?.usage?.output_tokens || 0;
        trackAnthropicCosts(familyId, inputTokens, outputTokens);
        logger.info("generateTravelPlan tokens", {
          uid, familyId, inputTokens, outputTokens,
          costUsd: ((inputTokens / 1000000) * ANTHROPIC_INPUT_USD_PER_1M_HAIKU +
            (outputTokens / 1000000) * ANTHROPIC_OUTPUT_USD_PER_1M_HAIKU).toFixed(6),
        });
      } catch (e) {
        // Un itinerario costa 2 unità ogni 3 giorni di viaggio: bruciarle su un
        // errore nostro è la perdita più cara delle tre callable AI.
        await refundAIUsage(familyId, uid, quota, travelMessageCost);
        if (e instanceof HttpsError) throw e;
        logger.error("generateTravelPlan: fetch failed", {error: e.message});
        throw new HttpsError("internal", "Impossibile contattare il servizio AI.");
      }

      logger.info("generateTravelPlan success", {uid, familyId, hasPlan: !!travelPlan});
      return {
        travelPlan,
        narrativeText,
        usageToday: usageCount,
        dailyLimit: quota.limit,
        period: quota.period,
        plannedDayCount,
        messageCost: travelMessageCost,
      };
    },
);

/**
 * @param {string} raw
 * @return {{destinations: object[], profileSummary: string}|null}
 */
function parseTravelSuggestionsResponse(raw) {
  let text = (raw || "").trim();
  const fenced = text.match(/```(?:json)?\s*\n?([\s\S]*?)\n?```/i);
  if (fenced) {
    text = fenced[1].trim();
  }
  try {
    const parsed = JSON.parse(text);
    if (parsed && Array.isArray(parsed.destinations)) {
      return {
        destinations: parsed.destinations,
        profileSummary: typeof parsed.profileSummary === "string" ? parsed.profileSummary : "",
      };
    }
  } catch (e) {
    logger.warn("parseTravelSuggestionsResponse failed", {error: e.message});
  }
  return null;
}

/**
 * @param {object|null|undefined} travelProfile
 * @return {string}
 */
function buildTravelSuggestionsSystemPrompt(travelProfile) {
  const profile = travelProfile && typeof travelProfile === "object" ? travelProfile : {};
  const styles = Array.isArray(profile.styles) ? profile.styles.join(", ") : "";
  const pace = profile.pace || "";
  const ageGroup = profile.ageGroup || "";
  return `Sei un consulente di viaggi per famiglie italiane. Suggerisci destinazioni in Europa (e Mediterraneo) adatte al profilo.

PROFILO UTENTE:
- Stili: ${styles || "non specificati"}
- Ritmo: ${pace || "non specificato"}
- Fascia d'età: ${ageGroup || "non specificata"}

Rispondi SOLO con JSON valido (nessun testo fuori dal JSON) nel formato:
{
  "profileSummary": "breve frase in italiano es. ritmo equilibrato, coppia",
  "destinations": [
    {
      "id": "slug-unico",
      "name": "Nome città",
      "region": "Paese, area",
      "tagline": "una riga teaser",
      "whyForYou": "2-3 frasi perché è adatta al profilo",
      "aiHeadline": "titolo breve card AI",
      "estimatedCost": "~€1,100",
      "durationDays": "4-6",
      "bestTime": "Apr-Giu",
      "bestTimeNote": "nota breve periodo migliore",
      "isTopMatch": true,
      "previewPlan": {
        "trip": {
          "estimatedTotalCost": 950,
          "currency": "EUR",
          "summary": "titolo breve del viaggio",
          "budgetBreakdown": {
            "hotels": 340,
            "flights": 210,
            "restaurants": 220,
            "activities": 180
          }
        },
        "dayPlans": [
          {
            "date": "2026-06-01",
            "location": "Nome città",
            "estimatedDailyCost": 160,
            "morningStops": [
              {
                "time": "09:30",
                "title": "Attività mattina",
                "durationMinutes": 90,
                "costLabel": "Gratis",
                "category": "culture"
              }
            ],
            "afternoonStops": [
              {
                "time": "14:00",
                "title": "Attività pomeriggio",
                "durationMinutes": 120,
                "costLabel": "~35",
                "category": "food"
              }
            ],
            "eveningStops": [
              {
                "time": "19:30",
                "title": "Cena",
                "durationMinutes": 90,
                "costLabel": "~45",
                "category": "food"
              }
            ]
          }
        ]
      }
    }
  ]
}

REGOLE:
- Esattamente 3 destinazioni; la prima con isTopMatch true, le altre false.
- Costi e durate realistici per viaggi da Italia.
- Ogni destinazione DEVE includere previewPlan con 2-4 dayPlans e tappe strutturate (morningStops, afternoonStops, eveningStops) con time, title, durationMinutes, costLabel, category (flight|transport|food|hotel|culture|beach|shopping|other).
- Le tappe food devono usare nomi reali di locali (trattoria/osteria/ristorante), non titoli generici come "Cena".
- estimatedTotalCost in previewPlan.trip deve essere coerente con estimatedCost della card.
- Tutto in italiano.`;
}

exports.suggestTravelDestinations = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [ANTHROPIC_API_KEY],
      timeoutSeconds: 90,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Login required");
      await assertAIEnabled();

      const {familyId, travelProfile} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }

      await assertFamilyMember(uid, familyId);

      const quota = await resolveAIQuota(uid, familyId);
      const usageCount = await checkAndIncrementAIUsage(familyId, uid, quota, 1);

      const apiKey = ANTHROPIC_API_KEY.value();
      if (!apiKey) {
        logger.error("suggestTravelDestinations: ANTHROPIC_API_KEY secret non configurato");
        await refundAIUsage(familyId, uid, quota, 1);
        throw new HttpsError("internal", "Configurazione AI non disponibile.");
      }

      const systemPrompt = buildTravelSuggestionsSystemPrompt(travelProfile);
      const userMessage = "Suggerisci 3 destinazioni personalizzate per questo profilo.";

      try {
        const fetch = (await import("node-fetch")).default;
        const res = await fetch("https://api.anthropic.com/v1/messages", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "x-api-key": apiKey,
            "anthropic-version": "2023-06-01",
          },
          body: JSON.stringify({
            model: ANTHROPIC_MODEL_DEFAULT,
            max_tokens: 2048,
            system: systemPrompt,
            messages: [{role: "user", content: userMessage}],
          }),
        });

        if (res.status === 429) {
          throw new HttpsError(
              "resource-exhausted",
              "Servizio AI temporaneamente sovraccarico. Riprova tra qualche secondo.",
          );
        }
        if (!res.ok) {
          const errText = await res.text();
          logger.error("suggestTravelDestinations: Anthropic error", {status: res.status, body: errText});
          throw new HttpsError("internal", "Errore dal servizio AI.");
        }

        const json = await res.json();
        const rawText = anthropicReplyText(json);
        const parsed = parseTravelSuggestionsResponse(rawText);
        if (!parsed || !parsed.destinations.length) {
          logger.error("suggestTravelDestinations: risposta non parsabile", {
            uid,
            familyId,
            stopReason: json?.stop_reason ?? null,
            rawTextSample: rawText.slice(0, 400),
          });
          throw new HttpsError("internal", "Risposta suggerimenti non valida.");
        }

        const inputTokens = json?.usage?.input_tokens || 0;
        const outputTokens = json?.usage?.output_tokens || 0;
        trackAnthropicCosts(familyId, inputTokens, outputTokens);

        return {
          destinations: parsed.destinations,
          profileSummary: parsed.profileSummary,
          usageToday: usageCount,
          dailyLimit: quota.limit,
          period: quota.period,
        };
      } catch (e) {
        await refundAIUsage(familyId, uid, quota, 1);
        if (e instanceof HttpsError) throw e;
        logger.error("suggestTravelDestinations failed", {error: e.message});
        throw new HttpsError("internal", "Impossibile contattare il servizio AI.");
      }
    },
);

/**
 * Risolve URL foto Places (redirect) senza esporre la API key al client.
 * @param {string} photoName
 * @param {string} apiKey
 * @return {Promise<string|null>}
 */
async function resolveGooglePlacePhotoUrl(photoName, apiKey) {
  if (!photoName || !apiKey) return null;
  const mediaUrl =
    `https://places.googleapis.com/v1/${photoName}/media` +
    `?maxWidthPx=800&skipHttpRedirect=true&key=${encodeURIComponent(apiKey)}`;
  try {
    const res = await fetch(mediaUrl);
    if (!res.ok) return null;
    const json = await res.json();
    return json.photoUri || null;
  } catch (e) {
    logger.warn("resolveGooglePlacePhotoUrl failed", {photoName, err: e.message});
    return null;
  }
}

/** Campi Text Search (Pro). Evitare reviews/editorialSummary qui (SKU Enterprise). */
const PLACES_SEARCH_FIELD_MASK = [
  "places.id",
  "places.displayName",
  "places.formattedAddress",
  "places.location",
  "places.rating",
  "places.userRatingCount",
  "places.photos",
  "places.types",
  "places.primaryType",
  "places.primaryTypeDisplayName",
  "places.googleMapsUri",
].join(",");

/** Dettaglio luogo localizzato (italiano) incluso recensioni e descrizione. */
const PLACE_DETAILS_FIELD_MASK = [
  "id",
  "displayName",
  "formattedAddress",
  "location",
  "rating",
  "userRatingCount",
  "photos",
  "types",
  "primaryType",
  "primaryTypeDisplayName",
  "googleMapsUri",
  "reviews",
  "reviews.publishTime",
  "editorialSummary",
].join(",");

/** Etichette italiane per tipi Google (fallback se l'API non localizza). */
const IT_PLACE_TYPE_LABELS = {
  restaurant: "Ristorante",
  food: "Ristorante",
  meal_takeaway: "Asporto",
  meal_delivery: "Consegna a domicilio",
  cafe: "Caffè",
  bar: "Bar",
  bakery: "Panetteria",
  hotel: "Hotel",
  lodging: "Alloggio",
  bed_and_breakfast: "Bed and breakfast",
  guest_house: "Ospitalità",
  hostel: "Ostello",
  resort_hotel: "Resort",
  motel: "Motel",
  tourist_attraction: "Attrazione turistica",
  museum: "Museo",
  art_gallery: "Galleria d'arte",
  park: "Parco",
  church: "Chiesa",
  shopping_mall: "Centro commerciale",
  store: "Negozio",
  supermarket: "Supermercato",
  night_club: "Discoteca",
  spa: "Spa",
  gym: "Palestra",
  beach: "Spiaggia",
};

const DEFAULT_PLACES_LANGUAGE_CODE = "it";
const DEFAULT_PLACES_REGION_CODE = "IT";

/**
 * Lingua Places richiesta dal client (iOS/Android); default italiano.
 * @param {string|undefined} raw
 * @return {string}
 */
function resolvePlacesLanguageCode(raw) {
  const code = (typeof raw === "string" ? raw : "").trim().toLowerCase();
  if (code.startsWith("it")) return "it";
  return DEFAULT_PLACES_LANGUAGE_CODE;
}

/**
 * @param {string} languageCode
 * @return {string}
 */
function placesAcceptLanguageHeader(languageCode) {
  const code = resolvePlacesLanguageCode(languageCode);
  return code === "it" ? "it-IT,it;q=0.9" : `${code};q=0.9`;
}

/**
 * @param {string} languageCode
 * @return {string|undefined}
 */
function placesRegionCode(languageCode) {
  return resolvePlacesLanguageCode(languageCode) === "it" ?
    DEFAULT_PLACES_REGION_CODE :
    undefined;
}

/**
 * Data recensione in forma relativa localizzata (es. «2 settimane fa»).
 * @param {string|undefined} publishTime
 * @param {string} languageCode
 * @return {string}
 */
function formatRelativePublishTime(publishTime, languageCode) {
  if (!publishTime) return "";
  const date = new Date(publishTime);
  if (Number.isNaN(date.getTime())) return "";
  const locale = resolvePlacesLanguageCode(languageCode) === "it" ? "it-IT" : languageCode;
  const diffMs = date.getTime() - Date.now();
  try {
    const rtf = new Intl.RelativeTimeFormat(locale, {numeric: "auto"});
    const diffSec = Math.round(diffMs / 1000);
    if (Math.abs(diffSec) < 60) return rtf.format(diffSec, "second");
    const diffMin = Math.round(diffMs / 60000);
    if (Math.abs(diffMin) < 60) return rtf.format(diffMin, "minute");
    const diffHour = Math.round(diffMs / 3600000);
    if (Math.abs(diffHour) < 24) return rtf.format(diffHour, "hour");
    const diffDay = Math.round(diffMs / 86400000);
    if (Math.abs(diffDay) < 30) return rtf.format(diffDay, "day");
    const diffMonth = Math.round(diffMs / (86400000 * 30.4375));
    if (Math.abs(diffMonth) < 12) return rtf.format(diffMonth, "month");
    const diffYear = Math.round(diffMs / (86400000 * 365.25));
    return rtf.format(diffYear, "year");
  } catch (e) {
    return "";
  }
}

/**
 * Query di ricerca dal più specifico al più generico.
 * @param {string} placeName
 * @param {string} locationContext
 * @return {string[]}
 */
function buildPlaceSearchQueries(placeName, locationContext) {
  const queries = [];
  const ctx = (locationContext || "").trim();
  if (ctx) {
    queries.push(`${placeName}, ${ctx}, Italia`);
    queries.push(`${placeName}, ${ctx}`);
  }
  queries.push(`${placeName}, Italia`);
  queries.push(placeName);
  const seen = new Set();
  return queries.filter((q) => {
    const key = q.toLowerCase();
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

/**
 * Text Search (New) — un singolo tentativo.
 * @param {string} textQuery
 * @param {string} apiKey
 * @return {Promise<object|null>}
 */
async function googlePlacesSearchText(textQuery, apiKey, languageCode) {
  const lang = resolvePlacesLanguageCode(languageCode);
  const region = placesRegionCode(lang);
  const res = await fetch("https://places.googleapis.com/v1/places:searchText", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-Goog-Api-Key": apiKey,
      "X-Goog-FieldMask": PLACES_SEARCH_FIELD_MASK,
      "Accept-Language": placesAcceptLanguageHeader(lang),
    },
    body: JSON.stringify({
      textQuery,
      languageCode: lang,
      ...(region ? {regionCode: region} : {}),
      maxResultCount: 1,
    }),
  });

  const bodyText = await res.text();
  if (!res.ok) {
    logger.warn("googlePlacesSearchText failed", {
      textQuery,
      status: res.status,
      body: bodyText.slice(0, 500),
    });
    if (res.status === 401 || res.status === 403) {
      const err = new Error("Google Places: chiave non valida o API non abilitata.");
      err.code = "PLACES_API_ERROR";
      throw err;
    }
    return null;
  }

  let json;
  try {
    json = JSON.parse(bodyText);
  } catch (e) {
    logger.warn("googlePlacesSearchText: invalid JSON", {textQuery, err: e.message});
    return null;
  }
  return json?.places?.[0] || null;
}

/**
 * @param {string} code
 * @return {boolean}
 */
function isItalianLanguageCode(code) {
  return (code || "").toLowerCase().startsWith("it");
}

/**
 * @param {object|undefined} field
 * @return {string}
 */
function localizedFieldText(field) {
  return (field?.text || "").trim();
}

/**
 * @param {object|undefined} field
 * @return {string}
 */
function localizedFieldLanguage(field) {
  return (field?.languageCode || "").toLowerCase();
}

/**
 * Categoria/tipo luogo in italiano.
 * @param {object} place
 * @return {string}
 */
function italianCategoryFromPlace(place) {
  const display = place.primaryTypeDisplayName;
  const displayText = localizedFieldText(display);
  const displayLang = localizedFieldLanguage(display);
  if (displayText && (isItalianLanguageCode(displayLang) || !displayLang)) {
    return displayText;
  }
  const primary = place.primaryType || (place.types && place.types[0]) || "";
  if (primary && IT_PLACE_TYPE_LABELS[primary]) {
    return IT_PLACE_TYPE_LABELS[primary];
  }
  if (primary) {
    return primary
        .replace(/_/g, " ")
        .replace(/\b\w/g, (c) => c.toUpperCase());
  }
  return displayText || "Luogo di interesse";
}

/**
 * Dettaglio Places (New) con languageCode=it.
 * @param {string} placeResourceId
 * @param {string} apiKey
 * @return {Promise<object|null>}
 */
async function googlePlacesGetDetails(placeResourceId, apiKey, languageCode) {
  if (!placeResourceId) return null;
  const lang = resolvePlacesLanguageCode(languageCode);
  const region = placesRegionCode(lang);
  const resource = placeResourceId.startsWith("places/") ?
    placeResourceId :
    `places/${placeResourceId}`;
  try {
    const params = new URLSearchParams({languageCode: lang});
    if (region) params.set("regionCode", region);
    const detailsUrl =
      `https://places.googleapis.com/v1/${resource}?${params.toString()}`;
    const res = await fetch(detailsUrl, {
      method: "GET",
      headers: {
        "X-Goog-Api-Key": apiKey,
        "X-Goog-FieldMask": PLACE_DETAILS_FIELD_MASK,
        "Accept-Language": placesAcceptLanguageHeader(lang),
      },
    });
    if (!res.ok) {
      const body = await res.text();
      logger.warn("googlePlacesGetDetails failed", {
        resource,
        status: res.status,
        body: body.slice(0, 400),
      });
      return null;
    }
    return await res.json();
  } catch (e) {
    logger.warn("googlePlacesGetDetails error", {resource, err: e.message});
    return null;
  }
}

/**
 * Traduce in batch i campi testuali non italiani del luogo.
 * @param {object} fields
 * @param {string} apiKey
 * @return {Promise<object>}
 */
async function localizePlaceDisplayFields(fields, apiKey) {
  const out = {...fields};
  const pending = [];
  const keys = [];

  const queue = (key, value, lang) => {
    const text = (value || "").trim();
    if (!text) return;
    if (lang && isItalianLanguageCode(lang)) return;
    pending.push(text);
    keys.push(key);
  };

  queue("name", fields.name, fields.nameLang);
  queue("address", fields.address, fields.addressLang);
  queue("category", fields.category, fields.categoryLang);
  queue("about", fields.about, fields.aboutLang);

  if (!pending.length) return out;

  const translated = await translateTextsToItalian(pending, apiKey);
  if (translated) {
    keys.forEach((key, index) => {
      if (translated[index]) out[key] = translated[index];
    });
  }
  return out;
}

/**
 * Testo recensione da tradurre: preferisce italiano, altrimenti testo più utile per traduzione.
 * @param {object} review
 * @return {{text: string, lang: string}}
 */
function pickReviewText(review) {
  const localized = (review.text?.text || "").trim();
  const localizedLang = (review.text?.languageCode || "").toLowerCase();
  const original = (review.originalText?.text || "").trim();
  const originalLang = (review.originalText?.languageCode || "").toLowerCase();

  if (localized && isItalianLanguageCode(localizedLang)) {
    return {text: localized, lang: localizedLang};
  }
  if (original && isItalianLanguageCode(originalLang)) {
    return {text: original, lang: originalLang};
  }
  const fallback = localized || original;
  const lang = localized ? localizedLang : originalLang;
  return {text: fallback, lang};
}

/**
 * @param {string} text
 * @return {string}
 */
function decodeTranslationEntities(text) {
  return (text || "")
      .replace(/&amp;/g, "&")
      .replace(/&lt;/g, "<")
      .replace(/&gt;/g, ">")
      .replace(/&quot;/g, "\"")
      .replace(/&#39;/g, "'")
      .replace(/&apos;/g, "'");
}

/**
 * Traduce in italiano (Cloud Translation API) se abilitata sulla stessa chiave progetto.
 * @param {string[]} texts
 * @param {string} apiKey
 * @return {Promise<string[]|null>}
 */
async function translateTextsToItalian(texts, apiKey) {
  const payload = texts.map((t) => (t || "").trim()).filter(Boolean);
  if (!payload.length || !apiKey) return null;
  try {
    const res = await fetch(
        `https://translation.googleapis.com/language/translate/v2?key=${encodeURIComponent(apiKey)}`,
        {
          method: "POST",
          headers: {"Content-Type": "application/json"},
          body: JSON.stringify({q: payload, target: "it", format: "text"}),
        },
    );
    if (!res.ok) {
      const body = await res.text();
      logger.warn("translateTextsToItalian skipped (abilita Cloud Translation API)", {
        status: res.status,
        body: body.slice(0, 200),
      });
      return null;
    }
    const json = await res.json();
    const out = (json?.data?.translations || []).map((t) =>
      decodeTranslationEntities(t.translatedText || ""),
    );
    return out.length === payload.length ? out : null;
  } catch (e) {
    logger.debug("translateTextsToItalian failed", {err: e.message});
    return null;
  }
}

/**
 * Recensioni in italiano: Places (languageCode=it) + traduzione opzionale.
 * @param {object[]} rawReviews
 * @param {string} apiKey
 * @return {Promise<object[]>}
 */
async function buildItalianReviews(rawReviews, apiKey, languageCode) {
  const lang = resolvePlacesLanguageCode(languageCode);
  const slice = (rawReviews || []).slice(0, 5);
  const drafts = slice.map((r, index) => {
    const picked = pickReviewText(r);
    const relativeFromPublish = formatRelativePublishTime(r.publishTime, lang);
    return {
      id: `review-${index}`,
      authorName: r.authorAttribution?.displayName || "Utente Google",
      text: picked.text,
      rating: r.rating || 0,
      relativeTime: relativeFromPublish ||
        r.relativePublishTimeDescription || "",
      profilePhotoUrl: r.authorAttribution?.photoUri || null,
      lang: picked.lang,
    };
  }).filter((r) => r.text.length > 0);

  const toTranslateIdx = [];
  const toTranslateTexts = [];
  const relativeIdx = [];
  const relativeTexts = [];

  drafts.forEach((d, i) => {
    if (!isItalianLanguageCode(d.lang)) {
      toTranslateIdx.push(i);
      toTranslateTexts.push(d.text);
    }
    const rel = (d.relativeTime || "").trim();
    if (rel && /\b(ago|week|month|year|day|hour|minute)\b/i.test(rel)) {
      relativeIdx.push(i);
      relativeTexts.push(rel);
    }
  });

  if (toTranslateTexts.length > 0) {
    const translated = await translateTextsToItalian(toTranslateTexts, apiKey);
    if (translated) {
      toTranslateIdx.forEach((draftIndex, j) => {
        if (translated[j]) drafts[draftIndex].text = translated[j];
      });
    }
  }

  if (relativeTexts.length > 0) {
    const translatedRel = await translateTextsToItalian(relativeTexts, apiKey);
    if (translatedRel) {
      relativeIdx.forEach((draftIndex, j) => {
        if (translatedRel[j]) drafts[draftIndex].relativeTime = translatedRel[j];
      });
    }
  }

  return drafts.map(({lang, ...rest}) => rest);
}

/**
 * Cerca un luogo su Google Places (New) e restituisce dettagli per la scheda viaggio.
 * @param {string} placeName
 * @param {string} locationContext
 * @param {string} apiKey
 * @return {Promise<object|null>}
 */
async function fetchGooglePlaceDetails(placeName, locationContext, apiKey, languageCode) {
  const lang = resolvePlacesLanguageCode(languageCode);
  const queries = buildPlaceSearchQueries(placeName, locationContext);
  let place = null;

  for (const textQuery of queries) {
    const hit = await googlePlacesSearchText(textQuery, apiKey, lang);
    if (hit) {
      place = hit;
      logger.info("fetchGooglePlaceDetails: match", {textQuery, placeId: hit.id});
      break;
    }
  }

  if (!place) return null;

  const detailed = await googlePlacesGetDetails(place.id, apiKey, lang);
  if (detailed) place = detailed;

  const photoNames = (place.photos || []).slice(0, 10).map((p) => p.name).filter(Boolean);
  const photoUrls = [];
  for (const name of photoNames.slice(0, 6)) {
    const url = await resolveGooglePlacePhotoUrl(name, apiKey);
    if (url) photoUrls.push(url);
  }

  const reviews = await buildItalianReviews(place.reviews, apiKey, lang);

  let name = localizedFieldText(place.displayName) || placeName;
  let category = italianCategoryFromPlace(place);
  let address = place.formattedAddress || "";
  let about = localizedFieldText(place.editorialSummary);

  const localized = await localizePlaceDisplayFields({
    name,
    nameLang: localizedFieldLanguage(place.displayName),
    address,
    addressLang: "",
    category,
    categoryLang: localizedFieldLanguage(place.primaryTypeDisplayName),
    about,
    aboutLang: localizedFieldLanguage(place.editorialSummary),
  }, apiKey);

  name = localized.name || name;
  category = localized.category || category;
  address = localized.address || address;
  about = localized.about || about;

  return {
    placeId: place.id || "",
    name,
    category,
    address,
    latitude: place.location?.latitude ?? 0,
    longitude: place.location?.longitude ?? 0,
    rating: place.rating ?? null,
    reviewCount: place.userRatingCount ?? 0,
    about,
    photoUrls,
    reviews,
    googleMapsUri: place.googleMapsUri || null,
  };
}

const PLACES_AUTOCOMPLETE_FIELD_MASK = [
  "suggestions.placePrediction.placeId",
  "suggestions.placePrediction.text",
  "suggestions.placePrediction.structuredFormat",
].join(",");

/**
 * Autocomplete destinazioni viaggio (Places API New).
 * @param {string} input
 * @param {string} apiKey
 * @return {Promise<object[]>}
 */
async function googlePlacesAutocomplete(input, apiKey, languageCode) {
  const lang = resolvePlacesLanguageCode(languageCode);
  const region = placesRegionCode(lang);
  const res = await fetch("https://places.googleapis.com/v1/places:autocomplete", {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-Goog-Api-Key": apiKey,
      "X-Goog-FieldMask": PLACES_AUTOCOMPLETE_FIELD_MASK,
      "Accept-Language": placesAcceptLanguageHeader(lang),
    },
    body: JSON.stringify({
      input,
      languageCode: lang,
      ...(region ? {regionCode: region} : {}),
    }),
  });

  const bodyText = await res.text();
  if (!res.ok) {
    logger.warn("googlePlacesAutocomplete failed", {
      input,
      status: res.status,
      body: bodyText.slice(0, 400),
    });
    if (res.status === 401 || res.status === 403) {
      const err = new Error("Google Places: chiave non valida o API non abilitata.");
      err.code = "PLACES_API_ERROR";
      throw err;
    }
    return [];
  }

  let json;
  try {
    json = JSON.parse(bodyText);
  } catch (e) {
    logger.warn("googlePlacesAutocomplete: invalid JSON", {input, err: e.message});
    return [];
  }

  return (json?.suggestions || [])
      .map((s) => s.placePrediction)
      .filter(Boolean)
      .slice(0, 6)
      .map((prediction) => {
        const main = prediction.structuredFormat?.mainText?.text ||
          prediction.text?.text || "";
        const secondary = prediction.structuredFormat?.secondaryText?.text || "";
        return {
          placeId: prediction.placeId || "",
          title: main.trim(),
          subtitle: secondary.trim(),
        };
      })
      .filter((item) => item.title.length > 0);
}

exports.searchTravelDestinations = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [GOOGLE_PLACES_API_KEY],
      timeoutSeconds: 20,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Login required");

      const {familyId, query, languageCode} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      const input = typeof query === "string" ? query.trim() : "";
      if (input.length < 2) {
        return {suggestions: []};
      }
      const lang = resolvePlacesLanguageCode(languageCode);

      const apiKey = GOOGLE_PLACES_API_KEY.value();
      if (!apiKey) {
        throw new HttpsError("failed-precondition", "Google Places non configurato.");
      }

      try {
        const suggestions = await googlePlacesAutocomplete(input, apiKey, lang);
        return {suggestions};
      } catch (e) {
        if (e instanceof HttpsError) throw e;
        if (e && e.code === "PLACES_API_ERROR") {
          throw new HttpsError(
              "failed-precondition",
              "Google Places non configurato correttamente (API o chiave).",
          );
        }
        logger.error("searchTravelDestinations failed", {error: e.message});
        throw new HttpsError("internal", "Impossibile cercare la destinazione.");
      }
    },
);

/**
 * Ricerca luoghi REALI di una categoria in una località (Places Text Search).
 *
 * Nasce perché le liste "Ristoranti"/"Hotel"/"Attività" erano ricavate dal
 * testo dell'itinerario generato: ne uscivano frasi ("Pranzo presso una
 * trattoria di pesce") e spezzoni ("del Borgo con specialità pugliesi"), e
 * niente voti, perché quei nomi su Google non esistono. Qui i risultati sono
 * locali veri della località, e il voto arriva nella stessa risposta senza una
 * chiamata per riga.
 */
exports.searchTravelPlaces = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [GOOGLE_PLACES_API_KEY],
      timeoutSeconds: 30,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Login required");

      const {locationContext, kind, languageCode} = request.data || {};
      const location = (locationContext || "").trim();
      if (!location) {
        throw new HttpsError("invalid-argument", "locationContext richiesto.");
      }

      const apiKey = GOOGLE_PLACES_API_KEY.value();
      if (!apiKey) {
        throw new HttpsError("failed-precondition", "Google Places non configurato.");
      }

      // Query in linguaggio naturale: Text Search rende bene con questa forma
      // e non richiede coordinate, che qui non abbiamo.
      const queryByKind = {
        restaurant: `ristoranti a ${location}`,
        hotel: `hotel a ${location}`,
        attraction: `cosa vedere a ${location}`,
      };
      const textQuery = queryByKind[kind] || queryByKind.restaurant;

      try {
        const lang = resolvePlacesLanguageCode(languageCode);
        const region = placesRegionCode(lang);
        const res = await fetch("https://places.googleapis.com/v1/places:searchText", {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            "X-Goog-Api-Key": apiKey,
            "X-Goog-FieldMask": PLACES_SEARCH_FIELD_MASK,
            "Accept-Language": placesAcceptLanguageHeader(lang),
          },
          body: JSON.stringify({
            textQuery,
            languageCode: lang,
            ...(region ? {regionCode: region} : {}),
            maxResultCount: 20,
          }),
        });

        const bodyText = await res.text();
        if (!res.ok) {
          // failed-precondition (400), non internal (500): un errore di Google
          // Places non è un guasto nostro, ed è già come lo trattano
          // searchTravelDestinations e getTravelPlaceDetails. Il codice conta:
          // un 5xx accende l'allarme "errore applicativo", il warn qui no.
          logger.warn("searchTravelPlaces failed", {status: res.status, body: bodyText.slice(0, 400)});
          throw new HttpsError("failed-precondition", "Ricerca luoghi non riuscita.");
        }

        const parsed = JSON.parse(bodyText);
        const places = (parsed.places || []).map((p) => ({
          placeId: p.id || "",
          name: p.displayName?.text || "",
          address: p.formattedAddress || "",
          rating: typeof p.rating === "number" ? p.rating : null,
          reviewCount: typeof p.userRatingCount === "number" ? p.userRatingCount : 0,
          category: p.primaryTypeDisplayName?.text || "",
          googleMapsUri: p.googleMapsUri || "",
          // Coordinate: servono alla mappa della lista, che disegna tutti i
          // locali insieme senza chiedere i dettagli uno per uno.
          latitude: typeof p.location?.latitude === "number" ? p.location.latitude : null,
          longitude: typeof p.location?.longitude === "number" ? p.location.longitude : null,
        })).filter((p) => p.name);

        // Prima i più votati: una lista ordinata per rilevanza Google mette in
        // cima locali con pochissime recensioni.
        places.sort((a, b) => (b.rating || 0) - (a.rating || 0));

        logger.info("searchTravelPlaces", {location, kind, count: places.length});
        return {places};
      } catch (e) {
        if (e instanceof HttpsError) throw e;
        logger.error("searchTravelPlaces error", {error: e.message});
        throw new HttpsError("internal", "Ricerca luoghi non riuscita.");
      }
    },
);

exports.getTravelPlaceDetails = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      secrets: [GOOGLE_PLACES_API_KEY],
      timeoutSeconds: 30,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Login required");

      const {familyId, placeName, locationContext, languageCode} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      const name = typeof placeName === "string" ? placeName.trim() : "";
      if (!name) {
        throw new HttpsError("invalid-argument", "placeName è richiesto.");
      }
      const context = typeof locationContext === "string" ? locationContext.trim() : "";
      const lang = resolvePlacesLanguageCode(languageCode);

      const apiKey = GOOGLE_PLACES_API_KEY.value();
      if (!apiKey) {
        throw new HttpsError("failed-precondition", "Google Places non configurato.");
      }

      try {
        const details = await fetchGooglePlaceDetails(name, context, apiKey, lang);
        if (!details) {
          logger.info("getTravelPlaceDetails: no match", {placeName: name, locationContext: context});
          return {found: false};
        }
        return {found: true, place: details};
      } catch (e) {
        if (e instanceof HttpsError) throw e;
        if (e && e.code === "PLACES_API_ERROR") {
          throw new HttpsError(
              "failed-precondition",
              "Google Places non configurato correttamente (API o chiave).",
          );
        }
        logger.error("getTravelPlaceDetails failed", {error: e.message});
        throw new HttpsError("internal", "Impossibile recuperare i dettagli del luogo.");
      }
    },
);

exports.getAIUsage = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");

      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }

      await assertFamilyMember(uid, familyId);

      const quota = await resolveAIQuota(uid, familyId);
      const db = admin.firestore();
      const {familyRef: ref, userRef, monthRef} = proTrial.aiUsageRefs(db, familyId, uid, quota.period, aiTodayKey());

      const snap = await ref.get();
      const familyCount = snap.exists ? (snap.data().count || 0) : 0;

      // Allineato a checkAndIncrementAIUsage: sul bonus a vita conta il massimo
      // tra contatore famiglia e contatore utente, così la UI blocca quando blocca il server.
      let count = familyCount;
      if (userRef) {
        const userSnap = await userRef.get();
        const userCount = userSnap.exists ? (userSnap.data().count || 0) : 0;
        count = Math.max(familyCount, userCount);
      }

      // Tetto mensile (Pro, Max e prova Pro): 0 = nessun tetto. Le build che non lo
      // leggono vedono solo il giornaliero, e il server le ferma comunque.
      const monthlyLimit = quota.period === "daily" || quota.period === "trial" ?
        Number(quota.monthlyLimit) || 0 :
        0;
      let monthlyUsage = 0;
      if (monthlyLimit > 0 && monthRef) {
        const monthSnap = await monthRef.get();
        monthlyUsage = monthSnap.exists ? (monthSnap.data().count || 0) : 0;
      }

      return {usageToday: count, dailyLimit: quota.limit, period: quota.period, monthlyUsage, monthlyLimit};
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// CALENDARIO
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewCalendarEvent = onDocumentCreated(
    {
      document: "families/{familyId}/calendarEvents/{eventId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const eventId = event.params.eventId;

      const eventData = event.data ? event.data.data() : null;
      if (!eventData) {
        logger.warn("notifyNewCalendarEvent: missing event data"); return;
      }
      if (eventData.isDeleted === true) return;

      const creatorUid = eventData.createdBy || eventData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewCalendarEvent: missing creatorUid"); return;
      }

      logger.info("notifyNewCalendarEvent triggered", {familyId, eventId, creatorUid});

      const creatorName = await resolveMemberName(familyId, creatorUid);

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewCalendarEvent: members subcollection is empty"); return;
      }

      // Solo chi vede l'evento: «Solo io» non avvisa nessuno, «Membri selezionati»
      // solo i selezionati (prima partiva a tutti, titolo compreso).
      const memberUids = membersWhoCanSee(
          eventData,
          membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid));
      if (memberUids.length === 0) {
        logger.info("notifyNewCalendarEvent: no targets (only creator or restricted visibility)",
            {scope: eventData.visibilityScope || "family"});
        return;
      }

      const eventTitle = eventData.title || null;
      const startDate = eventData.startDate?.toDate?.() || null;

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnNewCalendarEvent");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "calendar"});
      // Titolo cifrato (`secure`): la push porta il blob e il telefono lo
      // decifra; il testo visibile resta quello generico di sempre.
      const secure = secureBlobFor(eventData, "title");
      const dataOnlyCfg = secure ? await chatDataOnlyConfig() : null;

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        /**
         * Testo della push con l'evento dato.
         * @param {string} event titolo o segnaposto
         * @return {string}
         */
        const bodyWith = (event) => startDate ?
          tn(lang, "calendar.body", {
            name: creatorName, event, date: formatLongDate(startDate, lang),
          }) :
          tn(lang, "calendar.bodyNoDate", {name: creatorName, event});
        const event = eventTitle || tn(lang, "calendar.fallback");
        notifyTargets.push({uid, tokens, refsByToken});
        const msg = buildDataOnlyMessage({
          tokens,
          title: tn(lang, "calendar.title"),
          body: bodyWith(event),
          data: {type: "new_calendar_event", familyId, eventId},
          badge,
        });
        if (secure) {
          applySecurePush(msg, {
            secure,
            coll: "calendarEvents",
            familyId,
            titleTpl: tn(lang, "calendar.title"),
            bodyTpl: bodyWith("{title}"),
            dataOnly: dataOnlyCfg.all || dataOnlyCfg.uids.has(uid),
          });
        }
        messagesToSend.push(msg);
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewCalendarEvent: no per-user notifications to send"); return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewCalendarEvent");
      logger.info("notifyNewCalendarEvent: send result", {successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// SPESE
// ─────────────────────────────────────────────────────────────────────────────

exports.notifyNewExpense = onDocumentCreated(
    {
      document: "families/{familyId}/expenses/{expenseId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const expenseId = event.params.expenseId;

      const expenseData = event.data ? event.data.data() : null;
      if (!expenseData) {
        logger.warn("notifyNewExpense: missing expense data"); return;
      }
      if (expenseData.isDeleted) {
        logger.info("notifyNewExpense: isDeleted=true, skip", {familyId, expenseId}); return;
      }

      const creatorUid = expenseData.createdByUid || expenseData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewExpense: missing creatorUid", {familyId, expenseId}); return;
      }

      logger.info("notifyNewExpense triggered", {familyId, expenseId, creatorUid});

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewExpense: members subcollection is empty", {familyId}); return;
      }

      const memberUids = membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid);
      if (memberUids.length === 0) {
        logger.info("notifyNewExpense: no targets (only creator)", {familyId}); return;
      }

      const expenseTitle = expenseData.title || null;
      const amount = typeof expenseData.amount === "number" ? expenseData.amount : null;

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnNewExpense");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const skipped = memberUids.filter((uid) => !recipients.includes(uid));
      if (skipped.length > 0) {
        logger.info("notifyNewExpense: opted out or no tokens", {uids: skipped});
      }
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "expenses"});
      // Spesa cifrata (`secure`): come per il calendario, la push porta il blob
      // e il telefono rimette il titolo al posto di «Spesa».
      const secure = secureBlobFor(expenseData, "title");
      const dataOnlyCfg = secure ? await chatDataOnlyConfig() : null;

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        /**
         * Testo della push con il titolo dato.
         * @param {string} label titolo o segnaposto
         * @return {string}
         */
        const bodyWith = (label) => amount === null ?
          label :
          tn(lang, "expense.body", {title: label, amount: formatCurrency(amount, lang)});
        const label = expenseTitle || tn(lang, "expense.fallback");
        notifyTargets.push({uid, tokens, refsByToken});
        const msg = buildDataOnlyMessage({
          tokens,
          title: tn(lang, "expense.title"),
          body: bodyWith(label),
          data: {type: "new_expense", familyId, expenseId},
          badge,
        });
        if (secure) {
          applySecurePush(msg, {
            secure,
            coll: "expenses",
            familyId,
            titleTpl: tn(lang, "expense.title"),
            bodyTpl: bodyWith("{title}"),
            dataOnly: dataOnlyCfg.all || dataOnlyCfg.uids.has(uid),
          });
        }
        messagesToSend.push(msg);
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewExpense: no per-user notifications to send", {familyId}); return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewExpense");
      logger.info("notifyNewExpense: send result", {familyId, expenseId, successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// STORAGE — getStorageUsage
// ─────────────────────────────────────────────────────────────────────────────


/** Sezioni media mantenute dai trigger in `families/{id}/stats/storage`. */
const MEDIA_SECTIONS = {
  documents: "docBytes",
  wallet: "walletBytes",
  chat: "chatBytes",
  photos: "photoBytes",
  salute: "saluteBytes",
};

/**
 * Ogni quanto si rifà la scansione completa per riallineare il contatore.
 * Non è la freschezza del dato — quella la garantiscono i trigger, che
 * incrementano a ogni scrittura — ma solo il passo della riconciliazione.
 */
const MEDIA_RECONCILE_EVERY_MS = 24 * 60 * 60 * 1000;

/**
 * Byte dei media: dal contatore mantenuto quando c'è ed è stato riconciliato
 * di recente, altrimenti ricalcolati e riscritti.
 *
 * Le cinque sezioni media sono già tenute aggiornate da undici trigger
 * (`notifyNewDocument`, `onDocumentHardDeleted`, `onDocumentSoftDeleted`,
 * `notifyNewChatMessage`, `onChatMessageSoftDeleted`, `onPhotoCreated`,
 * `onPhotoHardDeleted`, `onPhotoSoftDeleted`, `onMedicalVisitWritten` ×2,
 * `onWalletTicketStorageChanged`) via `updateStorageBytes`, che usa
 * `FieldValue.increment`. Sono trigger Firestore: scattano server-side su
 * qualsiasi scrittura, da qualsiasi client, hard delete inclusi.
 *
 * `getStorageUsage` però li ignorava e rifaceva cinque scansioni di collezione
 * intera a ogni invocazione — su una famiglia reale ~290 documenti per
 * chiamata, a ogni avvio dell'app di ogni utente, perché il client la invoca
 * in `prefetchForGate` per il gate degli upload.
 *
 * La riconciliazione periodica serve solo contro la deriva: se un trigger
 * fallisce o un documento viene scritto aggirandoli, il valore si riallinea
 * al più tardi dopo `MEDIA_RECONCILE_EVERY_MS`.
 *
 * @param {string} familyId
 * @param {object} legacy - Documento `stats/storage` già letto.
 * @param {object} rawSections - `legacy.sections` (o oggetto vuoto).
 * @return {Promise<{docBytes: number, walletBytes: number, chatBytes: number,
 *                   photoBytes: number, saluteBytes: number}>}
 */
async function resolveMediaBytes(familyId, legacy, rawSections) {
  const hasEverySection = Object.keys(MEDIA_SECTIONS)
      .every((k) => typeof rawSections[k] === "number");

  const reconciledAtMs = legacy.mediaReconciledAt?.toMillis?.() ?? 0;
  const fresh = Date.now() - reconciledAtMs < MEDIA_RECONCILE_EVERY_MS;

  if (hasEverySection && fresh) {
    const fromCounter = {};
    for (const [section, field] of Object.entries(MEDIA_SECTIONS)) {
      fromCounter[field] = Math.max(0, Math.round(rawSections[section]));
    }
    return fromCounter;
  }

  const media = await computeMediaStorageBytesForFamily(familyId);

  // Riallinea il contatore con i valori appena misurati. `merge: true` e
  // scrittura per campo: non si tocca ciò che non riguarda i media.
  const sections = {};
  for (const [section, field] of Object.entries(MEDIA_SECTIONS)) {
    sections[section] = Math.max(0, Math.round(media[field]));
  }
  // Annidato, per la stessa ragione spiegata in `updateStorageBytes`.
  const update = {
    sections,
    mediaReconciledAt: admin.firestore.FieldValue.serverTimestamp(),
  };
  await storageStatsRef(familyId).set(update, {merge: true})
      .catch((e) => logger.warn("riconciliazione storage non scritta", {familyId, err: String(e)}));

  logger.info("getStorageUsage: riconciliazione media", {
    familyId,
    motivo: hasEverySection ? "scaduta" : "contatore incompleto",
    media,
  });
  return media;
}

exports.getStorageUsage = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");

      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId richiesto.");
      }

      await assertFamilyMember(uid, familyId);

      const snap = await storageStatsRef(familyId).get();
      const legacy = snap.exists ? snap.data() : {};
      const legacyUsed = Math.max(0, Math.round(legacy.usedBytes || 0));
      const rawSections = legacy.sections || {};

      const db = admin.firestore();
      const fam = db.collection("families").doc(familyId);

      // Di queste quattro collezioni serve SOLO il conteggio, quindi si usa
      // l'aggregazione `count()` e non `.get()`: un count costa una lettura
      // ogni 1.000 voci di indice, un get ne costa una per documento. Misurato
      // l'11/09/2026: questa callable era responsabile di circa l'87% delle
      // letture Firestore del progetto — 2.057 letture/ora nelle ore in cui
      // veniva invocata contro 151 nelle ore di pari attività senza, cioè
      // ~624 letture per chiamata. Solo queste quattro erano ~241 documenti
      // trasferiti per produrre quattro interi.
      const [
        media,
        notesAgg,
        calendarAgg,
        todoAgg,
        expensesAgg,
      ] = await Promise.all([
        resolveMediaBytes(familyId, legacy, rawSections),
        fam.collection("notes").where("isDeleted", "==", false).count().get(),
        fam.collection("calendarEvents").where("isDeleted", "==", false).count().get(),
        fam.collection("todos").where("isDeleted", "==", false).count().get(),
        fam.collection("expenses").where("isDeleted", "==", false).count().get(),
      ]);

      const documentsSection = Math.max(0, Math.round(media.docBytes));
      const walletSection = Math.max(0, Math.round(media.walletBytes));
      const chatSection = Math.max(0, Math.round(media.chatBytes));
      const photosSection = Math.max(0, Math.round(media.photoBytes));
      const saluteSection = Math.max(0, Math.round(media.saluteBytes));

      const notesCount = notesAgg.data().count;
      const calendarCount = calendarAgg.data().count;
      const todoCount = todoAgg.data().count;
      const expensesCount = expensesAgg.data().count;

      const estimatedNotesBytes = notesCount * 3 * 1024;
      const estimatedCalendarBytes = calendarCount * 1024;
      const estimatedTodoBytes = todoCount * 1024;
      const estimatedExpensesBytes = expensesCount * 1024;

      const notesBytes = Math.max(
          0,
          Math.round(rawSections.notes || 0),
          estimatedNotesBytes,
      );
      const calendarBytes = Math.max(
          0,
          Math.round(rawSections.calendar || 0),
          estimatedCalendarBytes,
      );
      const todoBytes = Math.max(
          0,
          Math.round(rawSections.todo || 0),
          estimatedTodoBytes,
      );
      const expensesBytes = Math.max(
          0,
          Math.round(rawSections.expenses || 0),
          estimatedExpensesBytes,
      );

      /** Totale coerente con la somma delle sezioni esposte (come la UI iOS dopo merge). */
      const usedBytes = Math.round(
          documentsSection +
        walletSection +
        chatSection +
        photosSection +
        saluteSection +
        expensesBytes +
        notesBytes +
        calendarBytes +
        todoBytes,
      );

      const plan = await resolveFamilyPlanForQuotas(uid, familyId);
      const quotaBytes = await storageQuotaBytesForPlan(plan);
      logger.info("getStorageUsage", {
        uid,
        familyId,
        usedBytes,
        legacyStoredUsed: legacyUsed,
        plan,
        quotaBytes,
        sectionsLive: media,
      });

      return {
        usedBytes,
        quotaBytes,
        sections: {
          documents: documentsSection,
          wallet: walletSection,
          chat: chatSection,
          photos: photosSection,
          salute: saluteSection,
          expenses: expensesBytes,
          notes: notesBytes,
          calendar: calendarBytes,
          todo: todoBytes,
        },
        counts: {
          notes: notesCount,
          calendar: calendarCount,
          todo: todoCount,
          expenses: expensesCount,
        },
      };
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// STORAGE — initStorageUsage (ricalcolo completo da zero)
//
// Conteggio per sezione:
// • documents → fileSize reale da KBDocument
// • wallet    → pdfStorageBytes reale da walletTickets (PDF cifrato su Storage)
// • chat      → mediaFileSize reale per ogni messaggio con media;
//               fallback 512KB per messaggi senza il campo (retrocompatibilità)
//               I messaggi di testo NON occupano Firebase Storage.
// • photos    → fileSize reale da KBFamilyPhoto (album condiviso)
// • salute    → foto visite pediatriche (photoURLs), stima 200KB/foto.
//               KBMedicalExam, KBTreatment, KBVaccine non hanno allegati su Storage.
// • expenses  → KBExpense.attachedDocumentId punta a KBDocument (già in documents).
//               KBExpense.receiptThumbnailData è Data locale SwiftData, non su Storage.
//               → expenses = 0 per Storage.
// • notes/calendar/todo → solo Firestore, niente file su Storage.
// ─────────────────────────────────────────────────────────────────────────────

exports.initStorageUsage = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");

      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId richiesto.");
      }

      await assertFamilyMember(uid, familyId);

      logger.info("initStorageUsage: starting", {uid, familyId});

      const {
        docBytes,
        walletBytes,
        chatBytes,
        photoBytes,
        saluteBytes,
      } = await computeMediaStorageBytesForFamily(familyId);

      const expensesBytes = 0;

      const totalBytes = docBytes + walletBytes + chatBytes + photoBytes + saluteBytes + expensesBytes;

      await storageStatsRef(familyId).set({
        usedBytes: totalBytes,
        sections: {
          documents: docBytes,
          wallet: walletBytes,
          chat: chatBytes,
          photos: photoBytes,
          salute: saluteBytes,
          expenses: expensesBytes,
        },
        lastUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
        initializedAt: admin.firestore.FieldValue.serverTimestamp(),
        initializedBy: uid,
      }, {merge: false});

      const plan = await resolveFamilyPlanForQuotas(uid, familyId);
      const quotaBytes = await storageQuotaBytesForPlan(plan);

      logger.info("initStorageUsage: completed", {
        familyId,
        plan,
        quotaBytes,
        docBytes,
        walletBytes,
        chatBytes,
        photoBytes,
        saluteBytes,
        expensesBytes,
        totalBytes,
      });

      return {
        docBytes,
        walletBytes,
        chatBytes,
        photoBytes,
        saluteBytes,
        expensesBytes,
        totalBytes,
        quotaBytes,
      };
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// STORAGE — initStorageUsageAdmin (reset globale per tutte le famiglie)
//
// Chiamata solo dalla console admin. Non verifica la membership.
// Itera su tutte le famiglie e ricalcola stats/storage per ognuna.
// ─────────────────────────────────────────────────────────────────────────────

const ADMIN_UIDS = ["efw85HN41nb1rmslevC3wkFpVUo1"]; // aggiungi il tuo UID Firebase Auth

exports.initStorageUsageAdmin = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public", timeoutSeconds: 540, memory: "512MiB"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      if (!ADMIN_UIDS.includes(uid)) throw new HttpsError("permission-denied", "Non autorizzato.");

      const db = admin.firestore();

      logger.info("initStorageUsageAdmin: start", {uid});

      const familiesSnap = await db.collection("families").get();
      let totalFamilies = 0;
      let grandTotalBytes = 0;

      for (const familyDoc of familiesSnap.docs) {
        const familyId = familyDoc.id;

        const {
          docBytes,
          walletBytes,
          chatBytes,
          photoBytes,
          saluteBytes,
        } = await computeMediaStorageBytesForFamily(familyId);

        const totalBytes = docBytes + walletBytes + chatBytes + photoBytes + saluteBytes;
        grandTotalBytes += totalBytes;

        await storageStatsRef(familyId).set({
          usedBytes: totalBytes,
          sections: {
            documents: docBytes,
            wallet: walletBytes,
            chat: chatBytes,
            photos: photoBytes,
            salute: saluteBytes,
            expenses: 0,
          },
          lastUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
          initializedAt: admin.firestore.FieldValue.serverTimestamp(),
          initializedBy: uid,
        }, {merge: false});

        logger.info("initStorageUsageAdmin: family done", {familyId, totalBytes});
        totalFamilies++;
      }

      logger.info("initStorageUsageAdmin: complete", {totalFamilies, grandTotalBytes});
      return {totalFamilies, grandTotalBytes};
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// ACCOUNT DELETION
// ─────────────────────────────────────────────────────────────────────────────

const FAMILY_SUBCOLLECTIONS = [
  // ── Famiglia & accesso ──────────────────────────────────────────
  "members",
  "children",
  "invites",
  // ── Documenti ──────────────────────────────────────────────────
  "documents",
  "documentCategories",
  // ── Todo & lista spesa ─────────────────────────────────────────
  "todos",
  "groceries",
  // ── Richieste («Chi prende…?») ─────────────────────────────────
  "requests",
  // ── Calendario ─────────────────────────────────────────────────
  "calendarEvents",
  "calendarFeeds",
  // ── Spese ──────────────────────────────────────────────────────
  "expenses",
  // ── Salute ─────────────────────────────────────────────────────
  "medicalVisits",
  "medicalExams",
  "treatments",
  "vaccines",
  "bloodPressureEntries",
  "bloodPressurePlans",
  "pediatricProfiles",
  // ── Localizzazione ─────────────────────────────────────────────
  "locations",
  // ── Foto album condiviso ────────────────────────────────────────
  "photos",
  // ── Note ───────────────────────────────────────────────────────
  "notes",
  // ── Chat ───────────────────────────────────────────────────────
  "chatMessages",
  // ── Routine ────────────────────────────────────────────────────
  "routines",
  "routineChecks",
  // ── Contatori e statistiche ─────────────────────────────────────
  "counters",
  "stats",
  // ── Animali ────────────────────────────────────────────────────
  "pets",
  "petEvents",
  // ── Casa ───────────────────────────────────────────────────────
  "homeItems",
  "housePayments",
  // ── Garage ─────────────────────────────────────────────────────
  "vehicles",
  "vehicleEvents",
  // ── Wallet ─────────────────────────────────────────────────────
  "walletTickets",
  "loyaltyCards",
  // Carte di pagamento: campi cifrati, ma restavano orfani come i backup
  // delle chiavi se non comparivano qui.
  "paymentCards",
  // Lavoro: schede e documenti di busta paga/contratto (cifrati).
  "workProfiles",
  "workRecords",
  // ── Notizie (accensione, luogo e lingua della famiglia) ────────
  "news",
  // ── Zone di arrivo ─────────────────────────────────────────────
  "geofences",
  "geofenceEvents",
  "geofenceState",
  // ── Backup cifrati della master key, uno per membro ────────────
  // Mancavano: alla cancellazione della famiglia restavano orfani, con
  // dentro la chiave wrappata di ogni membro.
  "memberKeyBackups",
];

/**
 * Deletes all documents in a Firestore collection.
 * @param {object} colRef
 * @param {number} batchSize
 * @return {Promise<void>}
 */
async function deleteCollection(colRef, batchSize = 300) {
  let snap = await colRef.limit(batchSize).get();
  while (!snap.empty) {
    const batch = admin.firestore().batch();
    snap.docs.forEach((d) => batch.delete(d.ref));
    await batch.commit();
    snap = await colRef.limit(batchSize).get();
  }
}

/**
 * Rimuove ogni traccia analytics di un utente: gli eventi grezzi e il suo uid
 * dagli array dei rollup.
 *
 * I rollup restano validi come aggregati — `dau`, `byFeature` e i conteggi non
 * vengono ritoccati: sono già stati calcolati e non identificano nessuno. Si
 * toglie solo l'identificatore. Il costo è che le finestre WAU/MAU dei giorni
 * successivi non conteranno più questo utente, il che è esattamente ciò che
 * deve succedere dopo una cancellazione.
 *
 * @param {string} uid utente da rimuovere
 * @return {Promise<void>}
 */
async function purgeAnalyticsForUid(uid) {
  const db = admin.firestore();

  // 1) Eventi grezzi. `deleteCollection` accetta anche una Query: ha
  //    `.limit()` e `.get()` come una CollectionReference.
  await deleteCollection(
      db.collection("analyticsEvents").where("uid", "==", uid),
  ).catch(() => {});

  // 2) Uid dentro i rollup. Solo gli array-contains: una scansione completa di
  //    `metrics/` crescerebbe per sempre.
  const snap = await db.collection("metrics")
      .where("uids", "array-contains", uid)
      .get()
      .catch(() => null);
  if (!snap || snap.empty) return;

  const batch = db.batch();
  snap.docs.forEach((d) => {
    batch.update(d.ref, {
      uids: admin.firestore.FieldValue.arrayRemove(uid),
    });
  });
  await batch.commit();

  logger.info("purgeAnalyticsForUid done", {uid, rollups: snap.size});
}

/**
 * Deletes all files in Cloud Storage with a given prefix.
 * @param {string} prefix
 * @return {Promise<void>}
 */
async function deleteStoragePrefix(prefix) {
  const bucket = admin.storage().bucket(STORAGE_BUCKET);
  const [files] = await bucket.getFiles({prefix});
  if (!files.length) return;

  const chunkSize = 50;
  for (let i = 0; i < files.length; i += chunkSize) {
    const chunk = files.slice(i, i + chunkSize);
    await Promise.allSettled(chunk.map((f) => f.delete()));
  }
}

/**
 * Chi chiama ha titolo su questa famiglia? Stesso criterio di
 * `isMemberOrOwner` nelle rules: proprietario (`ownerUid`) oppure membro
 * attivo (`members/{uid}` non cancellato e con `role`, vedi `isActiveMember`).
 *
 * Mai dall'indice `users/{uid}/memberships`: le rules lo lasciano scrivere
 * all'utente stesso, quindi non prova niente. Fino al 01/10/2026 `deleteFamily`
 * non controllava affatto il chiamante e `deleteAccount` si fidava
 * dell'indice: a chiunque conoscesse un `familyId` — che sta nei QR e nei link
 * d'invito — bastava una chiamata per cancellare per intero una famiglia con
 * un solo membro attivo.
 *
 * @param {string} familyId
 * @param {string} uid
 * @return {Promise<{exists: boolean, isOwner: boolean, isMember: boolean}>}
 */
async function callerStandingInFamily(familyId, uid) {
  const familyRef = admin.firestore().collection("families").doc(familyId);
  const [familySnap, memberSnap] = await Promise.all([
    familyRef.get(),
    familyRef.collection("members").doc(uid).get(),
  ]);
  return {
    exists: familySnap.exists,
    isOwner: familySnap.exists && familySnap.get("ownerUid") === uid,
    isMember: memberSnap.exists && isActiveMember(memberSnap.data()),
  };
}

/**
 * Quanti membri attivi ha la famiglia OLTRE a `uid`.
 *
 * Contare gli altri e non il totale: col totale un proprietario senza
 * documento membro (o con il proprio soft-deleted) e un solo altro membro
 * attivo davano 1, e la famiglia veniva cancellata con dentro qualcuno.
 * Un documento legacy `{familyId}_{uid}` senza `uid` nei dati conta come
 * «altro»: nel dubbio la famiglia non si cancella.
 *
 * @param {string} familyId
 * @param {string} uid
 * @return {Promise<number>}
 */
async function countOtherActiveMembers(familyId, uid) {
  const snap = await admin.firestore()
      .collection("families").doc(familyId).collection("members").get();
  return snap.docs.filter((d) => isActiveMember(d.data()) &&
    d.id !== uid && memberUidFrom(d.data(), d.id, familyId) !== uid).length;
}

/**
 * Completely deletes a family and all its data.
 * @param {string} familyId
 * @return {Promise<void>}
 */
async function deleteFamilyCompletely(familyId) {
  const db = admin.firestore();
  for (const sub of FAMILY_SUBCOLLECTIONS) {
    if (sub === "locations") {
      // Ogni doc `locations/{uid}` ha una sottocollezione `live/current` con
      // le coordinate correnti: `deleteCollection` cancella solo i doc di
      // primo livello e lascerebbe quei figli orfani. `recursiveDelete`
      // sull'intera collection scende in ogni doc.
      await db.recursiveDelete(db.collection(`families/${familyId}/locations`));
      continue;
    }
    await deleteCollection(db.collection(`families/${familyId}/${sub}`));
  }
  await db.collection("families").doc(familyId).delete().catch(() => {});
  await deleteStoragePrefix(`families/${familyId}/`);

  // Offerte su misura delle Notizie: nate dalle bollette e dalla spesa della
  // famiglia, non le sopravvivono.
  await db.collection("news_offers").doc(familyId).delete().catch(() => {});

  // Farmacie di turno: la scelta manuale del sito è della famiglia e se ne va con lei.
  await Promise.all([
    db.collection("pharmacy_family").doc(familyId).delete(),
    db.collection("pharmacy_sources").doc(`manual_${familyId}`).delete(),
    db.collection("pharmacy_shifts").doc(`manual_${familyId}`).delete(),
  ]).catch(() => {});

  // Rimuovi contatore AI famiglia
  await deleteCollection(db.collection(`ai_usage/family_${familyId}/daily`)).catch(() => {});
  await db.collection("ai_usage").doc(`family_${familyId}`).delete().catch(() => {});

  // Collegamenti Alexa della famiglia (account, voci, codici non usati): senza
  // famiglia non aprono più niente — la skill li scarta al primo uso — ma sono
  // dati di chi li ha creati, e se ne vanno con la famiglia.
  for (const coll of ["alexaLinks", "alexaPersonLinks", "alexaPairings"]) {
    await deleteCollection(db.collection(coll).where("familyId", "==", familyId)).catch((e) => {
      logger.warn("alexa cleanup failed", {familyId, coll, err: String(e)});
    });
  }
}

/**
 * Passa la proprietà della famiglia a un altro membro, se serve.
 *
 * Senza questo, cancellando l'account del proprietario la famiglia restava con
 * `ownerUid` che punta a un utente inesistente: `isOwner()` nelle rules non
 * corrispondeva più a nessuno, quindi nessuno poteva più cancellare le zone di
 * arrivo o rimuovere altri membri, e la famiglia continuava a pesare sulla
 * quota `user_quotas` di un account che non c'è più.
 *
 * Sceglie il membro attivo più anziano (`createdAt` più vecchio): è un criterio
 * stabile e prevedibile, e di norma è il secondo genitore entrato.
 *
 * @param {string} familyId
 * @param {string} leavingUid uid dell'account in cancellazione
 * @return {Promise<string|null>} uid del nuovo proprietario, o null se non serviva
 */
async function transferFamilyOwnershipIfNeeded(familyId, leavingUid) {
  const db = admin.firestore();
  const familyRef = db.collection("families").doc(familyId);
  const familySnap = await familyRef.get();
  if (!familySnap.exists) return null;

  const currentOwner = familySnap.get("ownerUid");
  if (currentOwner !== leavingUid) return null;

  // `isActiveMember` e non solo `isDeleted`: un documento senza `role` (il
  // fantasma ricreato dal rinomina dopo una revoca) non ha `createdAt`, quindi
  // finirebbe primo nell'ordinamento e diventerebbe proprietario.
  const membersSnap = await familyRef.collection("members").get();
  const candidates = membersSnap.docs
      .filter((d) => d.id !== leavingUid && isActiveMember(d.data()))
      .sort((a, b) => {
        const ta = a.get("createdAt")?.toMillis?.() ?? 0;
        const tb = b.get("createdAt")?.toMillis?.() ?? 0;
        return ta - tb;
      });

  if (!candidates.length) return null;
  const newOwner = candidates[0].id;

  await familyRef.set({
    ownerUid: newOwner,
    updatedBy: newOwner,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  }, {merge: true});

  await familyRef.collection("members").doc(newOwner).set({
    role: "owner",
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  }, {merge: true});

  await db.collection("users").doc(newOwner)
      .collection("memberships").doc(familyId)
      .set({role: "owner"}, {merge: true})
      .catch(() => {});

  logger.info("ownership transferred", {familyId, from: leavingUid, to: newOwner});
  return newOwner;
}

/**
 * Rimuove i dati personali di un membro da una famiglia che resta in vita.
 *
 * Sono documenti indicizzati per uid dentro la famiglia: non sono contenuti
 * condivisi (quelli — chat, foto, documenti, spese — restano agli altri
 * membri) ma dati del singolo, che alla cancellazione dell'account devono
 * sparire. La posizione in particolare è l'ultima nota dell'utente.
 *
 * @param {string} familyId
 * @param {string} uid
 * @return {Promise<void>}
 */
async function deleteMemberPrivateFamilyData(familyId, uid) {
  const db = admin.firestore();
  const familyRef = db.collection("families").doc(familyId);

  await Promise.allSettled([
    // Ultima posizione condivisa sulla mappa di famiglia. `recursiveDelete`
    // e non `.delete()`: il doc ha una sottocollezione `live/current` con le
    // coordinate correnti, che un delete semplice lascerebbe orfana.
    db.recursiveDelete(familyRef.collection("locations").doc(uid)),
    // Contatori di notifiche non lette, per utente.
    familyRef.collection("counters").doc(uid).delete(),
    // Backup cifrato della master key, derivato dal suo uid.
    familyRef.collection("memberKeyBackups").doc(uid).delete(),
  ]);

  // Avatar caricato nel contesto di questa famiglia.
  await deleteStoragePrefix(`families/${familyId}/avatars/${uid}`).catch(() => {});
}

/**
 * «Esci da tutti i dispositivi»: l'unico logout che regge anche contro un
 * client che non collabora.
 *
 * Il logout per singolo dispositivo è cooperativo — quel device ascolta il
 * proprio documento in `users/{uid}/sessions` e si slogga da sé. Va benissimo
 * per il vecchio portatile o il tablet di casa, ma un'app modificata potrebbe
 * ignorarlo. Qui invece si passa da `revokeRefreshTokens`, che è lato Firebase:
 * ogni refresh token emesso finora diventa inutilizzabile e nessun client può
 * più rinnovarsi.
 *
 * Due limiti da conoscere, perché decidono cosa promettere nell'interfaccia:
 *
 * 1. Gli ID token già emessi restano validi fino alla scadenza, **fino a
 *    un'ora**. Nell'immediato a chiudere la porta sono i documenti di sessione
 *    cancellati qui sotto, che i client vedono sparire in tempo reale; la
 *    revoca è la rete di sicurezza che arriva dopo.
 * 2. Le Security Rules non controllano la revoca da sole. Per bloccare un
 *    client ostile *dentro* quell'ora servirebbe confrontare in ogni regola
 *    `request.auth.token.auth_time` con `sessionsRevokedAt`, cioè una `get()`
 *    in più a ogni valutazione su tutto il ruleset. Il campo lo scriviamo già
 *    qui: se un giorno servirà, l'informazione c'è.
 *
 * Chi chiama viene disconnesso insieme agli altri: è quello che dice il
 * pulsante, e lasciarsi fuori sarebbe la sorpresa sbagliata dopo «tutti».
 */
exports.signOutAllDevices = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");

      const db = admin.firestore();

      // Prima i documenti di sessione: è la via veloce, quella che i client
      // online eseguono entro un secondo. La revoca dei refresh token, più
      // lenta ad arrivare, viene dopo.
      const sessionsRef = db.collection("users").doc(uid).collection("sessions");
      const sessionsSnap = await sessionsRef.get();
      await deleteCollection(sessionsRef).catch((err) => {
        logger.error("signOutAllDevices: sessioni non cancellate", {uid, err: String(err)});
        throw new HttpsError("internal", "Disconnessione non riuscita.");
      });

      await admin.auth().revokeRefreshTokens(uid);

      // L'istante da cui le sessioni sono da considerarsi morte. Non lo legge
      // ancora nessuno: serve a poter irrigidire le rules senza dover prima
      // aspettare che il campo si popoli su tutti gli account.
      await db.collection("users").doc(uid).set({
        sessionsRevokedAt: admin.firestore.FieldValue.serverTimestamp(),
      }, {merge: true}).catch((err) => {
        logger.warn("signOutAllDevices: sessionsRevokedAt non scritto", {uid, err: String(err)});
      });

      // I token push NON si toccano: dicono dove consegnare, non se un utente è
      // loggato. Li ripulisce il client quando esegue il proprio logout, e
      // quelli morti li toglie `pruneInvalidFcmTokens` al primo invio.
      logger.info("signOutAllDevices", {uid, sessions: sessionsSnap.size});
      return {ok: true, sessions: sessionsSnap.size};
    },
);

exports.deleteAccount = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Not authenticated");

      const db = admin.firestore();
      logger.info("deleteAccount started", {uid});

      const membershipsRef = db.collection("users").doc(uid).collection("memberships");
      const membershipsSnap = await membershipsRef.get();
      const familyIds = membershipsSnap.docs.map((d) => d.id);

      const newOwners = new Set();

      for (const familyId of familyIds) {
        // L'indice qui sopra lo scrive anche l'utente: che una famiglia ci
        // compaia non dice che ne faccia parte. Si decide dal documento
        // famiglia e dal documento membro (vedi `callerStandingInFamily`).
        let standing = null;
        let others = null;
        try {
          standing = await callerStandingInFamily(familyId, uid);
          others = await countOtherActiveMembers(familyId, uid);
        } catch (e) {
          // Prima un errore qui valeva «zero membri», e quindi cancellava la
          // famiglia. Ora nel dubbio se ne esce soltanto (ramo sotto).
          logger.error("deleteAccount: famiglia non verificabile, non la cancello",
              {familyId, uid, err: String(e)});
        }

        if (standing && !standing.isOwner && !standing.isMember) {
          // warn e non error: è una richiesta respinta, non un guasto nostro.
          logger.warn("deleteAccount: famiglia nell'indice senza titolo, ignorata",
              {familyId, callerUid: uid});
          await membershipsRef.doc(familyId).delete().catch(() => {});
          continue;
        }

        if (others !== 0) {
          // La famiglia sopravvive agli altri membri: se ne esce solo lui.
          // L'ordine conta — il passaggio di proprietà legge ancora la lista
          // membri, quindi va fatto PRIMA di rimuovere il suo documento.
          const promoted = await transferFamilyOwnershipIfNeeded(familyId, uid).catch((e) => {
            logger.error("ownership transfer failed", {familyId, uid, err: String(e)});
            return null;
          });
          if (promoted) newOwners.add(promoted);
          await db.collection("families").doc(familyId).collection("members").doc(uid).delete().catch(() => {});
          await deleteMemberPrivateFamilyData(familyId, uid).catch((e) => {
            logger.warn("member private data cleanup failed", {familyId, uid, err: String(e)});
          });
        } else {
          await deleteFamilyCompletely(familyId);
        }

        await membershipsRef.doc(familyId).delete().catch(() => {});
      }

      // La quota famiglie possedute non si aggiorna da sola: i trigger
      // `onFamilyCreatedQuota`/`onFamilyDeletedQuota` scattano solo su creazione
      // ed eliminazione del documento famiglia, non su un cambio di `ownerUid`.
      // Senza questo ricalcolo il nuovo proprietario risulterebbe con zero
      // famiglie possedute e potrebbe superare il limite creandone altre.
      for (const owner of newOwners) {
        await recomputeOwnedFamilies(owner).catch((e) => {
          logger.warn("recomputeOwnedFamilies failed", {owner, err: String(e)});
        });
      }
      await db.collection("user_quotas").doc(uid).delete().catch(() => {});

      await deleteCollection(db.collection(`users/${uid}/fcmTokens`)).catch(() => {});
      await deleteCollection(db.collection(`users/${uid}/memberships`)).catch(() => {});
      // Conversazioni con l'assistente AI: Firestore non cancella le
      // sottocollezioni insieme al documento padre, quindi senza questa riga
      // restavano in archivio anche dopo la sparizione di `users/{uid}`.
      await deleteCollection(db.collection(`users/${uid}/aiConversations`)).catch(() => {});
      // Notizie salvate col segnalibro (dal 04/10/2026): stessa ragione.
      await deleteCollection(db.collection(`users/${uid}/savedNews`)).catch(() => {});
      // Scarpe da corsa del Piano Fitness (dal 14/10/2026): stessa ragione.
      await deleteCollection(db.collection(`users/${uid}/fitnessShoes`)).catch(() => {});
      // Cassaforte della chiave di famiglia v2 (dal 09/11/2026): gli slot che
      // chiudono la chiave personale. Senza la riga resterebbero sul server
      // dopo l'account. Le copie v2 stanno in memberKeyBackups e se ne vanno
      // con quelle v1 (stesso documento).
      await deleteCollection(db.collection(`users/${uid}/keyVault`)).catch(() => {});
      // Collegamenti Alexa creati da questo account, in qualunque famiglia:
      // la skill ormai li scarta (vedi `resolveLink` in alexa.js), ma
      // resterebbero in archivio per sempre insieme allo userId Amazon.
      for (const coll of ["alexaLinks", "alexaPersonLinks", "alexaPairings"]) {
        await deleteCollection(db.collection(coll).where("uid", "==", uid)).catch((e) => {
          logger.warn("alexa cleanup failed", {uid, coll, err: String(e)});
        });
      }
      // Le offerte su misura delle Notizie nel vecchio formato per utente (fino
      // al 03/10/2026). Ora sono della famiglia (`news_offers/{familyId}`) e se
      // ne vanno con lei, in deleteFamilyCompletely.
      await db.collection("news_personal").doc(uid).delete().catch(() => {});
      await db.collection("users").doc(uid).delete().catch(() => {});
      await deleteStoragePrefix(`users/${uid}/`).catch(() => {});

      // ── AI usage: rimuovi contatore utente e, se ultimo membro, anche quello famiglia ──
      await deleteCollection(db.collection(`ai_usage/${uid}/daily`)).catch(() => {});
      await db.collection("ai_usage").doc(uid).delete().catch(() => {});
      // Il contatore famiglia (family_{familyId}) viene rimosso da deleteFamilyCompletely
      // se l'utente era l'ultimo membro — altrimenti resta per gli altri.

      // ── Analytics: eventi di utilizzo e tracce nei rollup ──
      // La privacy policy promette che alla cancellazione dell'account TUTTI i
      // dati associati spariscono. Non basta cancellare gli eventi grezzi: i
      // rollup in `metrics/` contengono l'array `uids` (serve per le finestre
      // WAU/MAU) e NON hanno TTL, quindi l'uid resterebbe lì per sempre.
      // Vedi internal/analytics-active-users.md.
      await purgeAnalyticsForUid(uid).catch((e) => {
        logger.warn("purgeAnalyticsForUid failed", {uid, err: String(e)});
      });

      // ── Ticket di assistenza e crash report ────────────────────────────
      // Sono dati personali dell'utente — contengono email, log dell'app e
      // conversazione col supporto — non contenuti condivisi con la famiglia,
      // quindi rientrano nella stessa promessa della privacy policy.
      // NOTA: questo cancella anche lo storico visibile nella console admin.
      await deleteCollection(
          db.collection("support_tickets").where("uid", "==", uid),
      ).catch((e) => logger.warn("support_tickets purge failed", {uid, err: String(e)}));
      await deleteCollection(
          db.collection("crash_reports").where("userId", "==", uid),
      ).catch((e) => logger.warn("crash_reports purge failed", {uid, err: String(e)}));

      await admin.auth().deleteUser(uid);

      logger.info("deleteAccount completed", {uid, families: familyIds.length});
      return {ok: true, familiesProcessed: familyIds.length};
    },
);

exports.deleteFamily = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Not authenticated");

      const familyId = request.data?.familyId;
      if (typeof familyId !== "string" || !familyId) {
        throw new HttpsError("invalid-argument", "familyId is required");
      }

      const db = admin.firestore();
      logger.info("deleteFamily started", {uid, familyId});

      const standing = await callerStandingInFamily(familyId, uid);
      if (!standing.exists) {
        logger.warn("deleteFamily: family not found", {uid, familyId});
        return {ok: true, skipped: true};
      }

      // Solo il proprietario o un membro attivo. Tutti i client chiamano
      // da dentro la famiglia (eliminazione dall'owner rimasto solo, pulizia
      // della famiglia vuota dell'onboarding): nessuno esce prima di chiamare.
      if (!standing.isOwner && !standing.isMember) {
        // warn, non error: è una richiesta respinta al client, non un guasto nostro.
        // L'allarme "errore applicativo" conta solo severity>=ERROR (vedi internal/monitoring.md).
        logger.warn("deleteFamily: chiamante estraneo alla famiglia", {familyId, callerUid: uid});
        throw new HttpsError("permission-denied", "Non fai parte di questa famiglia.");
      }

      // Anche se isDeleted=true, completa la pulizia (membership + subcollections)
      logger.info("deleteFamily: proceeding with cleanup", {uid, familyId});

      const memberCount = await countOtherActiveMembers(familyId, uid);
      if (memberCount > 0) {
        // warn, non error: è una richiesta respinta al client, non un guasto nostro.
        // L'allarme "errore applicativo" conta solo severity>=ERROR (vedi internal/monitoring.md).
        logger.warn("TENTATIVO DI CANCELLAZIONE ILLEGALE", {familyId, otherActiveMembers: memberCount, callerUid: uid});
        throw new HttpsError(
            "failed-precondition",
            "La famiglia ha ancora altri membri attivi. Rimuovili prima di eliminare la famiglia.",
        );
      }

      // Delete everything server-side
      await deleteFamilyCompletely(familyId);

      // Remove membership index for caller (best effort)
      await db.collection("users").doc(uid)
          .collection("memberships").doc(familyId)
          .delete().catch(() => {});

      logger.info("deleteFamily completed", {uid, familyId});
      return {ok: true};
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// ABBONAMENTI — validazione ricevute lato server
// ─────────────────────────────────────────────────────────────────────────────

/** Identità dedicata: nessuna chiave JSON, vedi purchases.js#googleAuth. */
const PLAY_VALIDATOR_SERVICE_ACCOUNT =
  "play-purchase-validator@kidbox-42cd7.iam.gserviceaccount.com";
const {
  verifyAppleTransaction,
  subscriptionFromAppleTransaction,
  verifyGooglePurchase,
} = require("./purchases");

/**
 * Valida una prova d'acquisto e scrive il piano della famiglia.
 *
 * È l'UNICO percorso legittimo per impostare `plan`: il client non deve più
 * scrivere quel campo su Firestore. Prima lo faceva, e le rules glielo
 * consentivano — chiunque poteva quindi regalarsi Pro/Max con una scrittura.
 *
 * `planOverride` resta intoccato: è la leva amministrativa della console
 * (setFamilyPlanOverride) e ha comunque la precedenza in lettura, quindi
 * chi è stato promosso a mano non viene mai declassato da qui.
 */
exports.validatePurchase = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      // Identità dedicata invece del default condiviso da tutte le altre
      // function: solo questa può interrogare la Play Developer API, e solo
      // lei va autorizzata in Play Console. Nessun secret da gestire.
      serviceAccount: PLAY_VALIDATOR_SERVICE_ACCOUNT,
      timeoutSeconds: 60,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");

      const {familyId, platform, signedTransaction, purchaseToken, productId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      if (platform !== "ios" && platform !== "android") {
        throw new HttpsError("invalid-argument", "platform deve essere 'ios' o 'android'.");
      }

      // Il piano è della famiglia: solo chi ne fa parte può cambiarlo.
      await assertFamilyMember(uid, familyId);

      let result;
      try {
        if (platform === "ios") {
          const payload = await verifyAppleTransaction(signedTransaction);
          result = subscriptionFromAppleTransaction(payload);
          logger.info("validatePurchase: transazione Apple verificata", {
            uid, familyId, productId: payload.productId,
            environment: payload.verifiedEnvironment,
            originalTransactionId: payload.originalTransactionId,
            reason: result.reason,
          });
        } else {
          if (!purchaseToken || typeof purchaseToken !== "string") {
            throw new HttpsError("invalid-argument", "purchaseToken è richiesto su Android.");
          }
          result = await verifyGooglePurchase(purchaseToken, productId);
          logger.info("validatePurchase: acquisto Google verificato", {
            uid, familyId, productId, reason: result.reason,
          });
        }
      } catch (e) {
        if (e instanceof HttpsError) throw e;
        // Una ricevuta non verificabile non concede nulla: nessun fallback permissivo.
        logger.warn("validatePurchase: verifica fallita", {uid, familyId, platform, error: e.message});
        throw new HttpsError("permission-denied", "Acquisto non verificabile.");
      }

      if (!result.plan || !result.isActive) {
        logger.info("validatePurchase: abbonamento non attivo", {
          uid, familyId, plan: result.plan, reason: result.reason,
        });
        throw new HttpsError(
            "failed-precondition",
            `Abbonamento non attivo (${result.reason}).`,
        );
      }

      const db = admin.firestore();
      // Da dove arrivava la famiglia prima di questo acquisto: se era in prova
      // (o l'aveva appena finita) è una conversione, e va segnata sul registro
      // delle prove per misurarle. Solo al primo acquisto: i client rimandano la
      // ricevuta a ogni refresh, e da lì in poi planSource è già "ios"/"android".
      const previousSource = (await db.collection("families").doc(familyId).get()).get("planSource");
      const planPayload = {
        plan: result.plan,
        planUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
        planSource: platform,
        planExpiresAt: result.expiresAtMs ?
          admin.firestore.Timestamp.fromMillis(result.expiresAtMs) :
          null,
        planVerifiedBy: uid,
      };

      await db.collection("families").doc(familyId).set(planPayload, {merge: true});
      // Retrocompatibilità: resolveFamilyPlanForQuotas usa users/{uid}.plan come fallback.
      await db.collection("users").doc(uid).set({
        plan: result.plan,
        planUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
      }, {merge: true});

      logger.info("validatePurchase: piano aggiornato", {
        uid, familyId, plan: result.plan, expiresAtMs: result.expiresAtMs,
      });

      if (previousSource === "trial" || previousSource === "trial_ended") {
        const trialSnap = await db.collection("trials").where("familyId", "==", familyId).limit(1).get();
        if (!trialSnap.empty) {
          await trialSnap.docs[0].ref.set({
            convertedAt: admin.firestore.FieldValue.serverTimestamp(),
            convertedPlan: result.plan,
            convertedDuringTrial: previousSource === "trial",
          }, {merge: true}).catch((e) => logger.warn("Prova Pro: conversione non segnata", {familyId, error: e.message}));
        }
      }

      return {
        plan: result.plan,
        isActive: true,
        expiresAtMs: result.expiresAtMs,
      };
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// LIMITE FAMIGLIE PER ACCOUNT
// ─────────────────────────────────────────────────────────────────────────────

/** Massimo numero di famiglie che un singolo account può creare. */
const MAX_FAMILIES_PER_USER = 2;

/**
 * Ricalcola il numero di famiglie possedute da `ownerUid` e lo scrive in
 * `user_quotas/{uid}`.
 *
 * Il contatore NON può vivere su `users/{uid}`: quel documento è scrivibile
 * dall'utente stesso (firestore.rules), quindi un contatore lì sarebbe
 * falsificabile e le rules non potrebbero fidarsene. `user_quotas` è invece
 * scrivibile solo dall'Admin SDK.
 *
 * Ricalcola con una query invece di incrementare: è auto-riparante, quindi
 * corregge da solo eventuali contatori disallineati o mai inizializzati
 * (utenti già esistenti prima dell'introduzione del limite).
 * @param {string|undefined|null} ownerUid
 * @return {Promise<void>}
 */
async function recomputeOwnedFamilies(ownerUid) {
  if (!ownerUid) return;
  const db = admin.firestore();
  try {
    const snap = await db.collection("families")
        .where("ownerUid", "==", ownerUid).get();
    await db.collection("user_quotas").doc(ownerUid).set({
      ownedFamilies: snap.size,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    }, {merge: true});
    logger.info("recomputeOwnedFamilies", {ownerUid, ownedFamilies: snap.size});
    // Le rules bloccano la creazione oltre il limite, ma sono valutate prima che
    // questo trigger aggiorni il contatore: una raffica di richieste concorrenti
    // può infilarsi nella finestra. Non cancelliamo nulla (sarebbe perdita di
    // dati su un falso positivo), lo segnaliamo per un controllo manuale.
    if (snap.size > MAX_FAMILIES_PER_USER) {
      logger.warn("Limite famiglie superato — possibile abuso", {
        ownerUid, ownedFamilies: snap.size, limit: MAX_FAMILIES_PER_USER,
      });
    }
  } catch (e) {
    logger.error("recomputeOwnedFamilies failed", {ownerUid, error: e.message});
  }
}

/**
 * Backfill una tantum dei contatori `user_quotas/{uid}.ownedFamilies`.
 *
 * Perché serve: il contatore lo scrivono solo i trigger su create/delete
 * famiglia, quindi chi possedeva famiglie PRIMA della loro introduzione non ha
 * il documento. Le rules leggono "assente = 0" (scelta voluta, per non bloccare
 * gli utenti esistenti), quindi chi ha già più di 2 famiglie potrebbe crearne
 * un paio in più prima che il trigger allinei da sé il conteggio.
 *
 * Idempotente: ricalcola sempre dai dati reali, si può rieseguire senza danni.
 * Con `dryRun: true` non scrive nulla e restituisce solo il riepilogo.
 */
exports.backfillFamilyQuotas = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public", timeoutSeconds: 540, memory: "512MiB"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const dryRun = request.data?.dryRun === true;
      const db = admin.firestore();

      // Legge solo `ownerUid`: il resto del documento famiglia non serve e
      // scaricarlo tutto costerebbe banda inutile.
      const snap = await db.collection("families").select("ownerUid").get();

      const countByOwner = new Map();
      let senzaProprietario = 0;
      snap.forEach((doc) => {
        const ownerUid = doc.data()?.ownerUid;
        if (!ownerUid || typeof ownerUid !== "string") {
          senzaProprietario += 1;
          return;
        }
        countByOwner.set(ownerUid, (countByOwner.get(ownerUid) || 0) + 1);
      });

      const oltreIlLimite = [];
      countByOwner.forEach((n, ownerUid) => {
        if (n > MAX_FAMILIES_PER_USER) oltreIlLimite.push({ownerUid, ownedFamilies: n});
      });

      let scritti = 0;
      if (!dryRun) {
        // Batch da 400 (il limite Firestore è 500): scrittura in blocchi per
        // non superarlo se il numero di proprietari cresce.
        const owners = Array.from(countByOwner.entries());
        for (let i = 0; i < owners.length; i += 400) {
          const batch = db.batch();
          for (const [ownerUid, n] of owners.slice(i, i + 400)) {
            batch.set(db.collection("user_quotas").doc(ownerUid), {
              ownedFamilies: n,
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
              backfilledAt: admin.firestore.FieldValue.serverTimestamp(),
            }, {merge: true});
          }
          await batch.commit();
          scritti += Math.min(400, owners.length - i);
        }
      }

      const esito = {
        dryRun,
        famiglieTotali: snap.size,
        proprietariDistinti: countByOwner.size,
        contatoriScritti: scritti,
        famiglieSenzaProprietario: senzaProprietario,
        proprietariOltreIlLimite: oltreIlLimite,
      };
      logger.info("backfillFamilyQuotas", esito);
      return esito;
    },
);

exports.onFamilyCreatedQuota = onDocumentCreated(
    {document: "families/{familyId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      await recomputeOwnedFamilies(event.data?.data()?.ownerUid);
    },
);

exports.onFamilyDeletedQuota = onDocumentDeleted(
    {document: "families/{familyId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      // Liberare lo slot alla cancellazione: il limite è "famiglie attive",
      // non "famiglie mai create".
      await recomputeOwnedFamilies(event.data?.data()?.ownerUid);
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// PROVA PRO — vedi functions/proTrial.js
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Ogni famiglia nuova parte in prova Pro, se chi la crea non l'ha mai avuta e
 * se `config/trial` ha `enabled` acceso e `autoGrant` non spento. Serve alle
 * app pubblicate prima del pulsante: con `autoGrant: false` la prova parte
 * solo da `startProTrial`. Trigger separato da onFamilyCreatedQuota perché un
 * errore qui non deve bloccare il conteggio delle famiglie.
 */
exports.grantProTrialOnFamilyCreated = onDocumentCreated(
    {document: "families/{familyId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      const familyId = event.params.familyId;
      const ownerUid = event.data?.data()?.ownerUid;
      if (!ownerUid) return;
      try {
        const cfg = await proTrial.loadTrialConfig();
        if (!cfg.autoGrant) return;
        const esito = await proTrial.grantTrial(familyId, ownerUid, {source: "family_created"});
        if (esito.granted) logger.info("Prova Pro concessa", {familyId, ownerUid, expiresAtMs: esito.expiresAtMs});
      } catch (e) {
        logger.warn("Prova Pro: concessione fallita", {familyId, ownerUid, error: e.message});
      }
    },
);

/**
 * Se mostrare il pulsante «Prova Pro per 14 giorni»: prova accesa, chi chiama
 * è il proprietario, non l'ha mai avuta, la famiglia non ha già un piano.
 */
exports.getProTrialStatus = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      await assertFamilyMember(uid, familyId);
      return proTrial.trialEligibility(familyId, uid);
    },
);

/**
 * Il pulsante della prova: la concede alla famiglia attiva del proprietario.
 * Stesse scritture del trigger e dello script regalo, `source: "button"`.
 */
exports.startProTrial = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      await assertFamilyMember(uid, familyId);
      const esito = await proTrial.grantTrial(familyId, uid, {source: "button", requireOwner: true});
      if (!esito.granted) {
        logger.info("Prova Pro: pulsante rifiutato", {familyId, uid, reason: esito.reason});
        throw new HttpsError("failed-precondition", "Prova non disponibile.", {reason: esito.reason});
      }
      logger.info("Prova Pro concessa dal pulsante", {familyId, uid, expiresAtMs: esito.expiresAtMs});
      return {granted: true, expiresAtMs: esito.expiresAtMs};
    },
);

/**
 * «Chiedi di attivarla»: un membro che non è il proprietario avvisa con una
 * push il proprietario, a cui la prova spetta ancora. Al massimo una richiesta
 * al giorno per membro; la push apre la sezione Abbonamento, dove c'è il pulsante.
 */
exports.askOwnerForProTrial = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      const {familyId} = request.data || {};
      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId è richiesto.");
      }
      await assertFamilyMember(uid, familyId);

      const stato = await proTrial.trialEligibility(familyId, uid);
      if (stato.reason !== "not-owner" || !stato.ownerCanStart) {
        throw new HttpsError("failed-precondition", "Prova non disponibile.", {reason: stato.reason});
      }
      if (stato.askedOwner) return {sent: true, alreadyAsked: true};

      const db = admin.firestore();
      const ownerUid = (await db.collection("families").doc(familyId).get()).get("ownerUid");
      const requesterName = await resolveMemberName(familyId, uid);
      const byUid = await getTokensForUsers([ownerUid], null);
      const entry = byUid.get(ownerUid);
      let delivered = false;
      if (entry?.tokens.length) {
        const message = buildDataOnlyMessage({
          tokens: entry.tokens,
          title: tn(entry.lang, "trial.requestTitle", {name: requesterName}),
          body: tn(entry.lang, "trial.requestBody", {days: stato.days}),
          data: {type: "pro_trial", stage: "request", familyId},
        });
        const {successCount} = await sendMulticastAndPrune(
            [message], [{uid: ownerUid, tokens: entry.tokens, refsByToken: entry.refsByToken}], "proTrialRequest",
        );
        delivered = successCount > 0;
      }
      // Registrata solo se consegnata: se il proprietario non ha un telefono
      // raggiungibile, il membro deve poter riprovare (o chiederlo a voce).
      if (delivered) {
        await proTrial.trialRequestRef(familyId, uid).set({
          familyId, uid, ownerUid,
          requestedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
      logger.info("Prova Pro: richiesta al proprietario", {familyId, uid, ownerUid, delivered});
      return {sent: delivered, alreadyAsked: false};
    },
);

/**
 * Manda la push della prova al proprietario, nella sua lingua.
 * @param {string} uid
 * @param {string} familyId
 * @param {"reminder"|"ended"} stage
 * @param {number} expiresAtMs
 * @return {Promise<boolean>} true se è partito almeno un invio
 */
async function sendProTrialPush(uid, familyId, stage, expiresAtMs) {
  const byUid = await getTokensForUsers([uid], null);
  const entry = byUid.get(uid);
  if (!entry?.tokens.length) return false;
  const lang = entry.lang;
  let title;
  let body;
  if (stage === "reminder") {
    const days = Math.max(1, Math.ceil((expiresAtMs - Date.now()) / proTrial.DAY_MS));
    title = days === 1 ?
      tn(lang, "trial.reminderTitleOne") :
      tn(lang, "trial.reminderTitle", {days});
    body = tn(lang, "trial.reminderBody", {date: formatLongDate(new Date(expiresAtMs), lang)});
  } else {
    title = tn(lang, "trial.endedTitle");
    body = tn(lang, "trial.endedBody");
  }
  const message = buildDataOnlyMessage({
    tokens: entry.tokens,
    title,
    body,
    data: {type: "pro_trial", stage, familyId},
  });
  const {successCount} = await sendMulticastAndPrune(
      [message], [{uid, tokens: entry.tokens, refsByToken: entry.refsByToken}], "proTrial",
  );
  return successCount > 0;
}

/**
 * Ogni ora: riporta al Free le prove scadute e avvisa i proprietari.
 *
 * Il server declassa già da solo per le quote (planExpiresAt in
 * resolveFamilyPlanDetailed), ma i client leggono `families.plan` senza
 * guardare la scadenza: senza questo giro una famiglia resterebbe Pro sulle
 * app per sempre. Gira anche a prova spenta, perché le prove già concesse
 * devono finire comunque.
 */
exports.expireProTrials = onSchedule(
    {schedule: "every 60 minutes", region: "europe-west1", timeZone: "Europe/Rome", maxInstances: 1},
    async () => {
      const db = admin.firestore();
      const cfg = await proTrial.loadTrialConfig();
      const now = Date.now();
      const snap = await db.collection("families").where("planSource", "==", "trial").get();
      let scadute = 0;
      let promemoria = 0;

      for (const doc of snap.docs) {
        const d = doc.data() || {};
        const expiresAtMs = d.planExpiresAt?.toMillis?.() ?? 0;
        const trialSnap = await db.collection("trials").where("familyId", "==", doc.id).limit(1).get();
        const trialDoc = trialSnap.empty ? null : trialSnap.docs[0];
        const uid = trialDoc?.id || d.ownerUid;

        if (expiresAtMs <= now) {
          // Transazione: tra la query e la scrittura un acquisto vero può aver
          // sostituito la prova, e quello non va mai declassato.
          const declassata = await db.runTransaction(async (tx) => {
            const fresh = await tx.get(doc.ref);
            if (fresh.data()?.planSource !== "trial") return false;
            tx.set(doc.ref, {
              plan: "free",
              planSource: "trial_ended",
              planUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
            }, {merge: true});
            if (trialDoc) {
              tx.set(trialDoc.ref, {endedAt: admin.firestore.FieldValue.serverTimestamp()}, {merge: true});
            }
            return true;
          });
          if (!declassata) continue;
          scadute++;
          if (uid && !trialDoc?.get("endNotifiedAt")) {
            const inviata = await sendProTrialPush(uid, doc.id, "ended", expiresAtMs).catch(() => false);
            if (trialDoc) await trialDoc.ref.set({endNotifiedAt: admin.firestore.FieldValue.serverTimestamp(), endPushDelivered: inviata}, {merge: true});
          }
          continue;
        }

        const reminderMs = cfg.reminderDaysBefore * proTrial.DAY_MS;
        if (reminderMs > 0 && expiresAtMs - now <= reminderMs && uid && trialDoc && !trialDoc.get("reminderSentAt")) {
          const inviata = await sendProTrialPush(uid, doc.id, "reminder", expiresAtMs).catch(() => false);
          await trialDoc.ref.set({reminderSentAt: admin.firestore.FieldValue.serverTimestamp(), reminderPushDelivered: inviata}, {merge: true});
          promemoria++;
        }
      }

      if (scadute || promemoria) logger.info("expireProTrials", {inProva: snap.size, scadute, promemoria});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// INDICE DELLE MEMBERSHIP — users/{uid}/memberships/{familyId}
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Un documento membro vale come appartenenza solo se non è cancellato E ha un
 * `role`: lo stesso criterio di `isMember` nelle rules.
 *
 * Il `role` non è un dettaglio. iOS e web aggiornano il nome con
 * `setData({displayName, updatedAt}, merge)` sul documento membro, e se nel
 * frattempo il membro era stato revocato cancellandone il documento quella
 * scrittura lo RICREA con solo nome e data. Contarlo come attivo riscriveva
 * l'indice a chi era stato tolto (o in famiglie ormai cancellate: al
 * 24/09/2026 due documenti così su famiglie inesistenti), e il client si
 * ritrovava in lista una famiglia che le rules non gli fanno leggere.
 *
 * @param {object|null} data dati del documento membro
 * @return {boolean} true se il documento descrive un membro attivo
 */
function isActiveMember(data) {
  return !!data && data.isDeleted !== true &&
    typeof data.role === "string" && data.role.trim() !== "";
}

/**
 * Deriva l'uid del membro dal documento `families/{familyId}/members/{memberId}`.
 *
 * L'id del documento è l'uid ovunque tranne che nelle righe legacy
 * `{familyId}_{uid}` scritte dalle prime versioni di iOS: lì l'id non è un uid e
 * indovinarlo scriverebbe l'indice sotto un account inesistente. Se i campi non
 * bastano a saperlo, meglio non fare niente.
 *
 * @param {object|null} data dati del documento membro
 * @param {string} memberId id del documento membro
 * @param {string} familyId id della famiglia
 * @return {string|null} uid del membro, o null se non è determinabile
 */
function memberUidFrom(data, memberId, familyId) {
  for (const candidato of [data?.uid, data?.userId]) {
    if (typeof candidato === "string" && candidato.trim()) return candidato.trim();
  }
  if (memberId.startsWith(`${familyId}_`)) return null;
  return memberId;
}

/**
 * Tiene `users/{uid}/memberships/{familyId}` allineato al documento membro.
 *
 * Quell'indice è l'unica mappa che i client hanno delle proprie famiglie: iOS,
 * Android e web partono tutti da lì, e una famiglia che non vi compare per loro
 * non esiste — non hanno modo di scoprirla. Finora lo scrivevano i client
 * stessi, best-effort (un `try?` dopo la creazione della famiglia, un `set`
 * dopo il join): bastava una scrittura persa e la famiglia diventava invisibile
 * per sempre, pur restando `families/{familyId}/members/{uid}` al suo posto —
 * che è la verità su cui si basano le rules.
 *
 * Non è un'ipotesi: il 23/09/2026 una famiglia con cinque membri, documenti e
 * note è sparita dal selettore di iOS per questo motivo, ed è tornata solo
 * ricreando a mano il documento indice.
 *
 * La verità resta il documento membro; qui se ne tiene la copia. Nessuna
 * ricorsione possibile: sotto `users/` non c'è nessun trigger.
 */
exports.syncMembershipIndex = onDocumentWritten(
    {
      document: "families/{familyId}/members/{memberId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const {familyId, memberId} = event.params;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;
      if (!before && !after) return;

      const uid = memberUidFrom(after || before, memberId, familyId);
      if (!uid) {
        logger.warn("syncMembershipIndex: uid non determinabile", {familyId, memberId});
        return;
      }

      // Un membro attivo deve avere l'indice; uno cancellato (hard o soft) o
      // senza ruolo no — vedi isActiveMember.
      const attivoPrima = isActiveMember(before);
      const attivoDopo = isActiveMember(after);

      // Rinomi e cambi di foto non toccano l'indice: senza questo filtro ogni
      // aggiornamento del profilo membro diventerebbe una scrittura in più.
      if (attivoPrima === attivoDopo && before?.role === after?.role) return;

      const ref = admin.firestore()
          .collection("users").doc(uid)
          .collection("memberships").doc(familyId);

      if (!attivoDopo) {
        await ref.delete().catch((err) => {
          logger.warn("syncMembershipIndex: delete fallita", {familyId, uid, err: String(err)});
        });
        logger.info("syncMembershipIndex: indice rimosso", {familyId, uid});
        return;
      }

      const payload = {familyId, role: after.role};
      // `createdAt` segue il documento membro quando c'è: l'indice non ha una
      // storia sua da raccontare.
      if (after.createdAt) payload.createdAt = after.createdAt;

      await ref.set(payload, {merge: true}).catch((err) => {
        logger.warn("syncMembershipIndex: set fallito", {familyId, uid, err: String(err)});
      });
      logger.info("syncMembershipIndex: indice allineato", {familyId, uid, role: payload.role});
    },
);

/**
 * Ricostruisce gli indici `users/{uid}/memberships` mancanti.
 *
 * Il trigger qui sopra tiene allineato ciò che cambia da ora in poi, ma non sa
 * niente degli indici già persi. Questa passata li ritrova: legge i membri di
 * ogni famiglia e scrive l'indice a chi non ce l'ha. Non cancella niente — un
 * indice che punta a una famiglia in cui non si è più membri è un problema
 * diverso, e cancellare dati non è mai un effetto collaterale di un backfill.
 */
exports.backfillMembershipIndex = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public", timeoutSeconds: 540, memory: "512MiB"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const dryRun = request.data?.dryRun === true;
      const db = admin.firestore();

      const famiglie = await db.collection("families").select().get();

      let membriAttivi = 0;
      let uidNonDeterminabili = 0;
      const mancanti = [];

      for (const famiglia of famiglie.docs) {
        const familyId = famiglia.id;
        const membri = await db.collection("families").doc(familyId).collection("members").get();

        for (const membro of membri.docs) {
          const data = membro.data();
          if (!isActiveMember(data)) continue;
          membriAttivi += 1;

          const uid = memberUidFrom(data, membro.id, familyId);
          if (!uid) {
            uidNonDeterminabili += 1;
            continue;
          }

          const indice = await db.collection("users").doc(uid)
              .collection("memberships").doc(familyId).get();
          if (indice.exists) continue;

          mancanti.push({uid, familyId, role: data.role, createdAt: data?.createdAt || null});
        }
      }

      let scritti = 0;
      if (!dryRun) {
        for (let i = 0; i < mancanti.length; i += 400) {
          const batch = db.batch();
          for (const m of mancanti.slice(i, i + 400)) {
            const payload = {familyId: m.familyId, role: m.role};
            payload.createdAt = m.createdAt || admin.firestore.FieldValue.serverTimestamp();
            batch.set(
                db.collection("users").doc(m.uid).collection("memberships").doc(m.familyId),
                payload,
                {merge: true},
            );
          }
          await batch.commit();
          scritti += Math.min(400, mancanti.length - i);
        }
      }

      const esito = {
        dryRun,
        famiglie: famiglie.size,
        membriAttivi,
        uidNonDeterminabili,
        indiciMancanti: mancanti.length,
        indiciScritti: scritti,
        esempi: mancanti.slice(0, 20),
      };
      logger.info("backfillMembershipIndex", esito);
      return esito;
    },
);

exports.setFamilyPlanOverride = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");

      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const {familyId, plan, note} = request.data || {};

      if (!familyId || typeof familyId !== "string") {
        throw new HttpsError("invalid-argument", "familyId richiesto.");
      }
      if (plan !== null && plan !== "pro" && plan !== "max") {
        throw new HttpsError("invalid-argument", "plan deve essere 'pro', 'max' o null.");
      }

      await admin.firestore()
          .collection("families").doc(familyId)
          .set({
            planOverride: plan,
            planOverrideNote: note || "",
            planOverrideSetAt: admin.firestore.FieldValue.serverTimestamp(),
            planOverrideSetBy: callerUid,
          }, {merge: true});

      logger.info("setFamilyPlanOverride", {callerUid, familyId, plan, note});
      return {success: true};
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// CATALOGO PIANI — config/plans
// ─────────────────────────────────────────────────────────────────────────────
//
// `config/plans` è la fonte di verità di quote, prezzi e feature: si modifica
// dalla console admin, senza deploy. Il JSON deployato con le functions resta
// la rete di sicurezza. Validazione e tetti stanno in functions/plansConfig.js,
// e valgono sia qui in scrittura sia in lettura.

/**
 * Scrive il listino su `config/plans` e ne conserva copia in `plansHistory`.
 * @param {object} plans - Listino GIÀ validato da plansConfig.validatePlans.
 * @param {string} publishedBy - uid admin, o "scheduler".
 * @param {string} nota - Motivo della modifica, per lo storico.
 * @return {Promise<{version: number, plans: number}>}
 */
async function writePlansConfigDoc(plans, publishedBy, nota = "") {
  const db = admin.firestore();
  const version = plansConfig.BUNDLED_VERSION;

  await db.collection("config").doc("plans").set({
    version,
    plans,
    publishedAt: admin.firestore.FieldValue.serverTimestamp(),
    publishedBy,
  }, {merge: false});

  // Storico: un listino modificabile da browser senza `git log` deve almeno
  // lasciare traccia di chi ha cambiato cosa e quando.
  await db.collection("plansHistory").add({
    at: admin.firestore.FieldValue.serverTimestamp(),
    by: publishedBy,
    note: String(nota || "").slice(0, 500),
    plans,
  });

  plansConfig.invalidateCache();
  return {version, plans: Object.keys(plans).length};
}

/** Listino corrente + tetti di validazione, per il form della console. */
exports.getPlansConfig = onCall(
    {region: "europe-west1", maxInstances: 5, invoker: "public"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }
      return await plansConfig.currentCatalog();
    },
);

/** Salva il listino modificato dalla console. */
exports.savePlansConfig = onCall(
    {region: "europe-west1", maxInstances: 5, invoker: "public"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const {ok, errors, plans} = plansConfig.validatePlans(request.data?.plans);
      if (!ok) {
        logger.warn("savePlansConfig rifiutato", {callerUid, errors});
        throw new HttpsError("invalid-argument", `Listino non valido:\n${errors.join("\n")}`);
      }

      const result = await writePlansConfigDoc(plans, callerUid, request.data?.note);
      logger.info("savePlansConfig", {callerUid, ...result});
      return {success: true, ...result};
    },
);

/**
 * Ripristina su `config/plans` il listino impacchettato col deploy.
 * Serve a tornare a uno stato noto dopo una modifica sbagliata da console.
 */
exports.publishPlansConfig = onCall(
    {region: "europe-west1", maxInstances: 5, invoker: "public"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Login richiesto.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const {ok, errors, plans} = plansConfig.validatePlans(plansConfig.bundledPlans());
      if (!ok) {
        logger.error("publishPlansConfig: il plans.json deployato non è valido", {callerUid, errors});
        throw new HttpsError("internal", `plans.json deployato non valido: ${errors.join("; ")}`);
      }

      const result = await writePlansConfigDoc(plans, callerUid, "ripristino dal deploy");
      logger.info("publishPlansConfig (ripristino)", {callerUid, ...result});
      return {success: true, ...result};
    },
);

/**
 * Rete di sicurezza: se `config/plans` manca o non supera la validazione, lo
 * riporta al listino deployato. Un documento valido NON viene mai toccato,
 * altrimenti lo scheduler cancellerebbe ogni notte le modifiche da console.
 */
exports.syncPlansConfig = onSchedule(
    {
      schedule: "30 3 * * *",
      timeZone: "Europe/Rome",
      region: "europe-west1",
      maxInstances: 1,
    },
    async () => {
      const snap = await admin.firestore().collection("config").doc("plans").get();
      const attuale = plansConfig.validatePlans(snap.data()?.plans);
      if (attuale.ok) {
        logger.info("syncPlansConfig: listino valido, nessuna scrittura");
        return;
      }

      const {ok, plans} = plansConfig.validatePlans(plansConfig.bundledPlans());
      if (!ok) {
        logger.error("syncPlansConfig: nemmeno il bundle è valido, non scrivo nulla");
        return;
      }
      const result = await writePlansConfigDoc(plans, "scheduler", "ripristino automatico");
      logger.warn("syncPlansConfig: listino assente o non valido, ripristinato dal deploy", {
        errors: attuale.errors, ...result,
      });
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// GARBAGE COLLECTOR NOTTURNO
// ─────────────────────────────────────────────────────────────────────────────

/**
 * familyId di un doc che sta in `families/{familyId}/{collection}/{docId}`.
 * Una collectionGroup pesca per NOME ovunque nel database: senza questo
 * controllo una futura collection omonima annidata altrove verrebbe
 * cancellata dal GC.
 * @param {FirebaseFirestore.DocumentReference} ref
 * @param {string} collection
 * @return {string|null}
 */
function familyIdFromPath(ref, collection) {
  const parts = ref.path.split("/");
  if (parts.length !== 4) return null;
  if (parts[0] !== "families" || parts[2] !== collection) return null;
  return parts[1];
}

/**
 * Hard-delete paginato dei doc `isDeleted == true` di una collection, con il
 * blob Storage associato.
 *
 * Perché collectionGroup e non un loop sulle famiglie: la versione precedente
 * faceva 1 + 4N query (N = numero famiglie), quasi tutte a vuoto e tutte in
 * serie — a poche migliaia di famiglie non rientrava più nei 540 s e la
 * pulizia smetteva di completare. Qui le query sono 1 per pagina di lavoro
 * EFFETTIVO: se non c'è niente da cancellare, è una query sola.
 *
 * @param {{collection: string,
 *          storagePathFor: function(string, string, Object): string,
 *          deadlineAt: number}} spec
 * @return {Promise<{docsDeleted: number, blobsDeleted: number,
 *                   exhausted: boolean}>}
 */
async function gcSoftDeleted({collection, storagePathFor, deadlineAt}) {
  const db = admin.firestore();
  const bucket = admin.storage().bucket(STORAGE_BUCKET);

  let docsDeleted = 0;
  let blobsDeleted = 0;
  let exhausted = true;

  for (;;) {
    if (Date.now() >= deadlineAt) {
      exhausted = false;
      break;
    }

    // I doc cancellati escono dal result set: la stessa query ripetuta
    // avanza da sola, non serve un cursore.
    const snap = await db.collectionGroup(collection)
        .where("isDeleted", "==", true)
        .limit(BATCH_DELETE_PAGE)
        .get();

    if (snap.empty) break;

    const targets = [];
    for (const doc of snap.docs) {
      const familyId = familyIdFromPath(doc.ref, collection);
      if (!familyId) continue;
      targets.push({doc, familyId});
    }

    // Pagina intera di doc fuori da `families/`: senza questa uscita la
    // stessa pagina tornerebbe all'infinito.
    if (targets.length === 0) break;

    // ── 1. Blob su Storage, in parallelo ──────────────────────────────────
    await Promise.all(targets.map(async ({doc, familyId}) => {
      const path = storagePathFor(familyId, doc.id, doc.data());
      if (!path) return;
      try {
        await bucket.file(path).delete();
        blobsDeleted++;
      } catch (e) {
        if (e.code !== 404) {
          logger.warn("GC: Storage delete failed", {collection, familyId, path, err: e.message});
        }
      }
    }));

    // ── 2. Doc Firestore in batch ─────────────────────────────────────────
    // La cancellazione fa scattare onDocumentHardDeleted / onPhotoHardDeleted,
    // che aggiornano i contatori storage: non serve toccarli qui.
    const batch = db.batch();
    for (const {doc} of targets) batch.delete(doc.ref);
    await batch.commit();
    docsDeleted += targets.length;

    if (snap.size < BATCH_DELETE_PAGE) break;
  }

  return {docsDeleted, blobsDeleted, exhausted};
}

/** Collection ripulite dal GC, con il path del blob associato a ogni doc. */
const GC_SPECS = [
  {
    collection: "documents",
    storagePathFor: (fid, id, d) => d.storagePath || d.firebasePath || "",
  },
  {
    collection: "chatMessages",
    storagePathFor: (fid, id, d) => d.mediaStoragePath || "",
  },
  {
    collection: "photos",
    storagePathFor: (fid, id, d) => d.storagePath || "",
  },
  {
    // Il PDF cifrato non è referenziato dal doc: il path è convenzionale.
    collection: "walletTickets",
    storagePathFor: (fid, id) => `families/${fid}/wallet/${id}/ticket.pdf.kbenc`,
  },
];

exports.garbageCollectDeleted = onSchedule(
    {
      // Giornaliero e non più ogni 5 giorni (`0 3 */5 * *`). Due ragioni:
      // a vuoto un giro sono 4 query che non tornano nulla, quindi il costo di
      // farlo 5 volte più spesso è ~4 letture al giorno; e una cadenza sopra le
      // 25h non è sorvegliabile, perché Cloud Monitoring non accetta finestre
      // più lunghe (vedi internal/monitoring.md). In più un documento cancellato
      // aspettava fino a 5 giorni la rimozione definitiva, ora al massimo uno.
      schedule: "0 3 * * *",
      timeZone: "Europe/Rome",
      region: "europe-west1",
      maxInstances: 1,
      timeoutSeconds: 540,
      memory: "512MiB",
    },
    async () => {
      const startedAt = Date.now();
      // Margine sui 540 s di timeout: ci si ferma prima e si lascia il resto
      // al giro successivo, invece di essere uccisi a metà di un batch.
      const deadlineAt = startedAt + 480 * 1000;

      logger.info("garbageCollectDeleted: start");

      const summary = {};
      let complete = true;

      for (const spec of GC_SPECS) {
        const res = await gcSoftDeleted({...spec, deadlineAt});
        summary[spec.collection] = res.docsDeleted;
        summary[`${spec.collection}Blobs`] = res.blobsDeleted;
        if (!res.exhausted) complete = false;
      }

      logger.info("garbageCollectDeleted: complete", {
        ...summary,
        complete,
        elapsedMs: Date.now() - startedAt,
      });
    },
);

// Inviti scaduti: via la chiave di famiglia wrappata. Il perché in
// `invitesCleanup.js`. Giornaliero per la stessa ragione di
// `garbageCollectDeleted`: sopra le 25h lo scheduler non è sorvegliabile.
exports.stripExpiredInvites = onSchedule(
    {
      schedule: "45 3 * * *",
      timeZone: "Europe/Rome",
      region: "europe-west1",
      maxInstances: 1,
      timeoutSeconds: 540,
    },
    async () => {
      const startedAt = Date.now();
      logger.info("stripExpiredInvites: start");
      const res = await stripExpiredInviteSecrets({deadlineAt: startedAt + 480 * 1000});
      logger.info("stripExpiredInvites: complete", {
        ...res,
        elapsedMs: Date.now() - startedAt,
      });
    },
);

// Contatore della pagina d'invito /join, il passaggio cieco del funnel.
// Il perché in `inviteLanding.js`.
exports.inviteLandingPing = require("./inviteLanding").inviteLandingPing;

// Chat «Chiedi a KidBox» della landing: il perché e i limiti di spesa in
// `landingChat/index.js`.
exports.landingChat = require("./landingChat").landingChat;

// ─────────────────────────────────────────────────────────────────────────────
// WALLET
// ─────────────────────────────────────────────────────────────────────────────

// Tracking storage wallet (PDF cifrati):
// - create/restore ticket   -> +pdfStorageBytes
// - soft/hard delete ticket -> -pdfStorageBytes
// - update ticket live      -> delta(after-before)
exports.onWalletTicketStorageChanged = onDocumentWritten(
    {
      document: "families/{familyId}/walletTickets/{ticketId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const ticketId = event.params.ticketId;
      const before = event.data?.before?.exists ? event.data.before.data() : null;
      const after = event.data?.after?.exists ? event.data.after.data() : null;

      const beforeLive = !!before && before.isDeleted !== true;
      const afterLive = !!after && after.isDeleted !== true;
      const beforeBytes = beforeLive ? await resolveWalletPdfBytes(familyId, ticketId, before) : 0;
      const afterBytes = afterLive ? await resolveWalletPdfBytes(familyId, ticketId, after) : 0;

      let delta = 0;
      if (!beforeLive && afterLive) {
        delta = afterBytes;
      } else if (beforeLive && !afterLive) {
        delta = -beforeBytes;
      } else if (beforeLive && afterLive) {
        delta = afterBytes - beforeBytes;
      }

      if (delta === 0) return;

      if (afterLive && after && walletPdfBytes(after) === 0 && afterBytes > 0) {
        await event.data.after.ref.set({pdfStorageBytes: afterBytes}, {merge: true});
      }

      logger.info("onWalletTicketStorageChanged: tracking delta", {
        familyId,
        ticketId,
        delta,
        beforeBytes,
        afterBytes,
      });
      await updateStorageBytes(familyId, delta, "wallet");
    },
);

// Notifica i membri della famiglia all'aggiunta di un nuovo biglietto wallet.
// I campi testuali (title, location, ecc.) sono cifrati end-to-end lato client,
// quindi il body usa solo metadati plaintext (kind, eventDate, createdByName).
exports.notifyNewWalletTicket = onDocumentCreated(
    {
      document: "families/{familyId}/walletTickets/{ticketId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const ticketId = event.params.ticketId;

      const ticketData = event.data ? event.data.data() : null;
      if (!ticketData) {
        logger.warn("notifyNewWalletTicket: missing ticket data"); return;
      }
      if (ticketData.isDeleted) {
        logger.info("notifyNewWalletTicket: isDeleted=true, skip", {familyId, ticketId}); return;
      }

      const creatorUid = ticketData.createdBy || ticketData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewWalletTicket: missing creatorUid", {familyId, ticketId}); return;
      }

      logger.info("notifyNewWalletTicket triggered", {familyId, ticketId, creatorUid});

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewWalletTicket: members subcollection is empty", {familyId}); return;
      }

      // Solo chi vede il biglietto. Il ripiego è «Solo io» (non la famiglia):
      // è come lo leggono i client quando il campo manca.
      const memberUids = membersWhoCanSee(
          ticketData,
          membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid),
          "private");
      if (memberUids.length === 0) {
        logger.info(
            "notifyNewWalletTicket: no targets (only creator or restricted visibility)",
            {familyId, scope: ticketData.visibilityScope || "private"});
        return;
      }

      const creatorName = (ticketData.createdByName || "").trim();
      const emitter = (ticketData.emitter || "").toString().trim();
      const eventDate = ticketData.eventDate?.toDate ? ticketData.eventDate.toDate() : null;

      // "Trenitalia · Treno" se emitter presente, altrimenti solo "Treno":
      // l'emittente è un nome proprio, l'etichetta del tipo va tradotta.
      const kindFor = (lang) => {
        const label = walletKindLabel(ticketData.kind, lang);
        return emitter ? `${emitter} · ${label}` : label;
      };

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnWallet");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const skipped = memberUids.filter((uid) => !recipients.includes(uid));
      if (skipped.length > 0) {
        logger.info("notifyNewWalletTicket: opted out or no tokens", {uids: skipped});
      }
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "wallet"});

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        const params = {who: creatorName, kind: kindFor(lang)};
        let bodyKey;
        if (creatorName) {
          bodyKey = eventDate ? "wallet.ticketBodyWithDate" : "wallet.ticketBody";
        } else {
          bodyKey = eventDate ? "wallet.ticketBodyNoWhoWithDate" : "wallet.ticketBodyNoWho";
        }
        if (eventDate) params.date = formatShortDateTime(eventDate, lang);
        notifyTargets.push({uid, tokens, refsByToken});
        messagesToSend.push(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "wallet.ticketTitle"),
          body: tn(lang, bodyKey, params),
          data: {type: "new_wallet_ticket", familyId, ticketId},
          badge,
        }));
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewWalletTicket: no per-user notifications to send", {familyId}); return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewWalletTicket");
      logger.info("notifyNewWalletTicket: send result", {familyId, ticketId, successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// Notifica i membri della famiglia all'aggiunta di una nuova carta fedeltà.
// Mirror strutturale di notifyNewWalletTicket: stesso badge "wallet" (le carte
// fedeltà vivono nella stessa sezione Wallet lato client) e stessa preferenza
// unificata "notifyOnWallet".
exports.notifyNewLoyaltyCard = onDocumentCreated(
    {
      document: "families/{familyId}/loyaltyCards/{cardId}",
      region: "europe-west1",
      maxInstances: 20,
    },
    async (event) => {
      const familyId = event.params.familyId;
      const cardId = event.params.cardId;

      const cardData = event.data ? event.data.data() : null;
      if (!cardData) {
        logger.warn("notifyNewLoyaltyCard: missing card data"); return;
      }
      if (cardData.isDeleted) {
        logger.info("notifyNewLoyaltyCard: isDeleted=true, skip", {familyId, cardId}); return;
      }

      const creatorUid = cardData.createdBy || cardData.updatedBy || null;
      if (!creatorUid) {
        logger.warn("notifyNewLoyaltyCard: missing creatorUid", {familyId, cardId}); return;
      }

      logger.info("notifyNewLoyaltyCard triggered", {familyId, cardId, creatorUid});

      const membersSnap = await admin.firestore()
          .collection("families").doc(familyId).collection("members").get();

      if (membersSnap.empty) {
        logger.warn("notifyNewLoyaltyCard: members subcollection is empty", {familyId}); return;
      }

      // Solo chi vede la tessera: «Solo io» non avvisa nessuno, «Membri
      // selezionati» solo i selezionati.
      const memberUids = membersWhoCanSee(
          cardData,
          membersSnap.docs.map((d) => d.id).filter((uid) => uid && uid !== creatorUid));
      if (memberUids.length === 0) {
        logger.info(
            "notifyNewLoyaltyCard: no targets (only creator or restricted visibility)",
            {familyId, scope: cardData.visibilityScope || "family"});
        return;
      }

      const brandName = (cardData.brandName || "").toString().trim();

      const messagesToSend = [];
      // Destinatario di messagesToSend[i], per la pulizia dei token morti.
      const notifyTargets = [];

      // Preferenze e token di tutti i destinatari in una volta sola, poi i
      // contatori in parallelo: prima erano ~3 round trip in SERIE per membro.
      const tokensByUid = await getTokensForUsers(memberUids, "notifyOnWallet");
      const recipients = memberUids.filter(
          (uid) => (tokensByUid.get(uid)?.tokens.length || 0) > 0);
      const skipped = memberUids.filter((uid) => !recipients.includes(uid));
      if (skipped.length > 0) {
        logger.info("notifyNewLoyaltyCard: opted out or no tokens", {uids: skipped});
      }
      const badgeByUid = await incrementCountersAndGetBadges(
          {familyId, uids: recipients, field: "wallet"});

      for (const uid of recipients) {
        const {tokens, lang, refsByToken} = tokensByUid.get(uid);
        const badge = badgeByUid.get(uid) || 0;
        notifyTargets.push({uid, tokens, refsByToken});
        messagesToSend.push(buildDataOnlyMessage({
          tokens,
          title: tn(lang, "wallet.loyaltyTitle"),
          body: brandName || tn(lang, "wallet.loyaltyFallback"),
          data: {type: "new_loyalty_card", familyId, cardId},
          badge,
        }));
      }

      if (messagesToSend.length === 0) {
        logger.info("notifyNewLoyaltyCard: no per-user notifications to send", {familyId}); return;
      }

      const {successCount: totalSuccess, failureCount: totalFailure} =
        await sendMulticastAndPrune(messagesToSend, notifyTargets, "notifyNewLoyaltyCard");
      logger.info("notifyNewLoyaltyCard: send result", {familyId, cardId, successCount: totalSuccess, failureCount: totalFailure, userTargets: messagesToSend.length});
    },
);

// Scheduler orario: invia promemoria per biglietti wallet imminenti.
// Finestre legacy: T-24h (23h30–24h30) e T-2h (1h30–2h30) per i biglietti senza
// reminderOffsetHours (campo assente = biglietto non ancora toccato dall'utente).
// Se reminderOffsetHours è presente: 0 = nessun promemoria (skip), >0 = finestra
// dinamica singola attorno a eventDate - reminderOffsetHours (±30min), idempotenza
// via `remindedCustom`. Il gate è solo sull'esistenza di token FCM validi
// (getUserTokens), la preferenza notifyOnWalletReminder non esiste più lato client.
exports.notifyUpcomingWalletTickets = onSchedule(
    {
      schedule: "every 60 minutes",
      region: "europe-west1",
      maxInstances: 1,
      timeZone: "Europe/Rome",
    },
    async () => {
      const db = admin.firestore();
      const now = new Date();
      const nowTs = admin.firestore.Timestamp.fromDate(now);

      // Cache per singola esecuzione: più biglietti della stessa famiglia che
      // scattano nella stessa ora rileggevano membri e token una volta each.
      const membersCache = new Map(); // familyId → uid[]
      const tokensCache = new Map(); // uid → token[]

      /**
       * Uid dei membri di una famiglia, letti una sola volta per esecuzione.
       * @param {string} familyId
       * @return {Promise<string[]>}
       */
      const memberUidsOf = async (familyId) => {
        if (membersCache.has(familyId)) return membersCache.get(familyId);
        const snap = await db.collection("families").doc(familyId)
            .collection("members").get();
        const uids = snap.docs.map((d) => d.id).filter(Boolean);
        membersCache.set(familyId, uids);
        return uids;
      };

      /**
       * Token FCM e lingua di un utente, letti una sola volta per esecuzione.
       * @param {string} uid
       * @return {Promise<{tokens: string[], lang: string}>}
       */
      const tokensOf = async (uid) => {
        if (tokensCache.has(uid)) return tokensCache.get(uid);
        const entry = await getTokensAndLangForUser(uid);
        tokensCache.set(uid, entry);
        return entry;
      };

      // Finestra massima: i prossimi 25 ore (copre 24h +30min).
      const upperBound = admin.firestore.Timestamp.fromDate(
          new Date(now.getTime() + 25 * 60 * 60 * 1000),
      );

      logger.info("notifyUpcomingWalletTickets: start", {now: now.toISOString()});

      const snap = await db.collectionGroup("walletTickets")
          .where("isDeleted", "==", false)
          .where("eventDate", ">=", nowTs)
          .where("eventDate", "<=", upperBound)
          .get();

      if (snap.empty) {
        logger.info("notifyUpcomingWalletTickets: no upcoming tickets");
        return;
      }

      logger.info("notifyUpcomingWalletTickets: scanning", {count: snap.size});

      let total24h = 0; let total2h = 0; let totalCustom = 0;

      for (const doc of snap.docs) {
        const data = doc.data();
        const ref = doc.ref;

        // Parent path: families/{familyId}/walletTickets/{ticketId}
        const pathParts = ref.path.split("/");
        const familyId = pathParts[1];
        const ticketId = doc.id;

        const eventDate = data.eventDate?.toDate?.();
        if (!eventDate) continue;

        const diffMs = eventDate.getTime() - now.getTime();
        const diffH = diffMs / (60 * 60 * 1000);

        const offsetHours = data.reminderOffsetHours;

        let windowType = null;
        if (offsetHours === undefined) {
          // Biglietto legacy: comportamento invariato, doppia finestra fissa.
          if (diffH >= 23.5 && diffH <= 24.5 && !data.reminded24h) {
            windowType = "24h";
          } else if (diffH >= 1.5 && diffH <= 2.5 && !data.reminded2h) {
            windowType = "2h";
          } else {
            continue;
          }
        } else if (offsetHours === 0) {
          // Utente ha scelto esplicitamente "Nessun promemoria".
          continue;
        } else if (offsetHours > 0) {
          if (diffH >= offsetHours - 0.5 && diffH <= offsetHours + 0.5 && !data.remindedCustom) {
            windowType = "custom";
          } else {
            continue;
          }
        } else {
          continue;
        }

        const emitter = (data.emitter || "").toString().trim();
        const kindFor = (lang) => {
          const label = walletKindLabel(data.kind, lang);
          return emitter ? `${emitter} · ${label}` : label;
        };

        /**
         * Titolo del promemoria nella lingua del destinatario.
         * @param {string} lang
         * @return {string}
         */
        const titleFor = (lang) => {
          if (windowType === "24h") return tn(lang, "wallet.reminderTomorrow");
          if (windowType === "2h") return tn(lang, "wallet.reminder2h");
          // Custom: adatta il testo in base all'offset (ore o giorni).
          if (offsetHours < 1) return tn(lang, "wallet.reminderSoon");
          if (offsetHours % 24 === 0) {
            const days = offsetHours / 24;
            return days === 1 ?
              tn(lang, "wallet.reminderTomorrow") :
              tn(lang, "wallet.reminderInDays", {count: days});
          }
          return tn(lang, "wallet.reminderInHours", {count: offsetHours});
        };

        const allMemberUids = await memberUidsOf(familyId);
        if (allMemberUids.length === 0) {
          logger.warn("notifyUpcomingWalletTickets: no members", {familyId, ticketId}); continue;
        }

        // Il promemoria va a chi vede il biglietto: chi l'ha creato sempre,
        // gli altri secondo la visibilità (ripiego «Solo io», come i client).
        // Senza un creatore noto non si restringe niente: meglio un promemoria
        // in più che uno perso. Se nessuno resta, si scrive comunque il flag.
        const ticketOwner = data.createdBy || data.updatedBy || null;
        const memberUids = ticketOwner ?
          allMemberUids.filter((uid) => uid === ticketOwner ||
            membersWhoCanSee(data, [uid], "private").length > 0) :
          allMemberUids;

        // I token dei membri in parallelo: erano N letture in serie, una per
        // membro, ripetute per ogni biglietto della stessa famiglia.
        const tokensPerMember = await Promise.all(memberUids.map(tokensOf));

        const messagesToSend = [];
        // Destinatario di messagesToSend[i]: qui il ciclo salta chi non ha
        // token, quindi l'indice NON coincide con quello di memberUids.
        const notifyTargets = [];
        for (let mi = 0; mi < memberUids.length; mi++) {
          const {tokens, lang} = tokensPerMember[mi];
          if (tokens.length === 0) continue;
          notifyTargets.push({uid: memberUids[mi], tokens});

          // NOTA: niente incrementCounterAndGetBadge qui — un reminder non è
          // un nuovo elemento in app, quindi il contatore wallet non cresce.
          // Il badge sistema verrà rinfrescato dal client all'apertura.
          messagesToSend.push(buildDataOnlyMessage({
            tokens,
            title: titleFor(lang),
            body: tn(lang, "wallet.reminderBody", {
              kind: kindFor(lang),
              date: formatShortDateTime(eventDate, lang),
            }),
            data: {type: "wallet_ticket_reminder", familyId, ticketId, window: windowType},
          }));
        }

        if (messagesToSend.length > 0) {
          const {successCount: ok, failureCount: ko} = await sendMulticastAndPrune(
              messagesToSend, notifyTargets, "notifyUpcomingWalletTickets",
          );
          logger.info("notifyUpcomingWalletTickets: sent", {familyId, ticketId, window: windowType, ok, ko, targets: messagesToSend.length});
        }

        // Idempotenza: flag il doc come promemoria inviato per questa finestra.
        let flagField;
        if (windowType === "24h") {
          flagField = "reminded24h";
        } else if (windowType === "2h") {
          flagField = "reminded2h";
        } else {
          flagField = "remindedCustom";
        }
        try {
          await ref.set({
            [flagField]: true,
            [`${flagField}At`]: admin.firestore.FieldValue.serverTimestamp(),
          }, {merge: true});
        } catch (e) {
          logger.warn("notifyUpcomingWalletTickets: flag write failed", {familyId, ticketId, window: windowType, err: e.message});
        }

        if (windowType === "24h") {
          total24h++;
        } else if (windowType === "2h") {
          total2h++;
        } else {
          totalCustom++;
        }
      }

      logger.info("notifyUpcomingWalletTickets: complete", {total24h, total2h, totalCustom});
    },
);

/**
 * Promemoria dei to-do: notifica alla scadenza impostata.
 *
 * **Perché due campi nuovi invece di riusare `dueAt`.** `dueAt` è la scadenza
 * mostrata in app, la mette l'utente e la cambia quando vuole; `remindAt` è
 * l'ordine di suonare. Tenerli separati permette una scadenza senza promemoria
 * (il caso normale: 19 to-do su 80 in produzione hanno `dueAt`, nessuno voleva
 * una notifica) e un promemoria a un'ora diversa dalla scadenza.
 *
 * **Perché non può suonare due volte.** I promemoria locali di iOS e Android
 * vivono su `reminderEnabled`/`reminderId`, campi che **non vengono mai
 * sincronizzati** su Firestore: il server non li vede e non li scrive. Un
 * to-do creato dal telefono continua a essere sveglia del telefono; solo chi
 * scrive `remindAt` (oggi: Alexa) passa da qui. Le due strade non si
 * incrociano per costruzione, non per accordo. Vedi la nota di memoria
 * "Promemoria locali = del device".
 *
 * **Perché la query filtra su `remindSentAt == null`.** È l'unico modo di
 * leggere *solo* i promemoria ancora da sparare: senza, ogni giro rileggerebbe
 * tutti quelli già inviati. Costo: chi scrive `remindAt` **deve** scrivere
 * anche `remindSentAt: null` esplicitamente — un campo assente non è uguale a
 * `null` e il documento resterebbe invisibile per sempre, in silenzio.
 *
 * Ogni 5 minuti: è la risoluzione del promemoria. Alexa accetta un orario al
 * minuto, quindi il ritardo massimo percepito è di 5 minuti.
 */
exports.notifyDueTodoReminders = onSchedule(
    {
      schedule: "every 5 minutes",
      region: "europe-west1",
      maxInstances: 1,
      timeZone: "Europe/Rome",
    },
    async () => {
      const db = admin.firestore();
      const now = new Date();
      const nowTs = admin.firestore.Timestamp.fromDate(now);

      // Nessun limite inferiore: se lo scheduler è stato fermo per ore, i
      // promemoria arretrati sono ancora `remindSentAt == null` e partono al
      // primo giro utile. Meglio in ritardo che mai — e comunque non si
      // accumulano, perché appena inviati escono dalla query.
      const snap = await db.collectionGroup("todos")
          .where("remindSentAt", "==", null)
          .where("remindAt", "<=", nowTs)
          .get();

      if (snap.empty) return;

      logger.info("notifyDueTodoReminders: start", {due: snap.size});

      // Cache per esecuzione: più promemoria della stessa famiglia nello stesso
      // giro rileggerebbero membri e token una volta ciascuno.
      const membersCache = new Map(); // familyId → uid[]
      const listNameCache = new Map(); // `${familyId}/${listId}` → nome

      /**
       * Uid dei membri di una famiglia, letti una sola volta per esecuzione.
       * @param {string} familyId
       * @return {Promise<string[]>}
       */
      const memberUidsOf = async (familyId) => {
        if (membersCache.has(familyId)) return membersCache.get(familyId);
        const s = await db.collection("families").doc(familyId)
            .collection("members").get();
        const uids = s.docs.map((d) => d.id).filter(Boolean);
        membersCache.set(familyId, uids);
        return uids;
      };

      /**
       * Nome della lista che contiene il to-do, per dare contesto al testo.
       * @param {string} familyId
       * @param {?string} listId
       * @return {Promise<string>} nome, o stringa vuota se non risolvibile.
       */
      const listNameOf = async (familyId, listId) => {
        if (!listId) return "";
        const key = `${familyId}/${listId}`;
        if (listNameCache.has(key)) return listNameCache.get(key);
        let name = "";
        try {
          const d = await db.collection("families").doc(familyId)
              .collection("todoLists").doc(listId).get();
          name = (d.exists && (d.get("name") || "").toString().trim()) || "";
        } catch (e) {
          logger.warn("notifyDueTodoReminders: list read failed", {familyId, listId, err: e.message});
        }
        listNameCache.set(key, name);
        return name;
      };

      let sent = 0; let skipped = 0;

      for (const doc of snap.docs) {
        const data = doc.data();
        const ref = doc.ref;

        // Path: families/{familyId}/todos/{todoId}
        const familyId = ref.path.split("/")[1];
        const todoId = doc.id;

        // Un to-do chiuso o cancellato non deve suonare. Il filtro sta qui e
        // non nella query perché aggiungerlo costringerebbe a un indice
        // composto in più senza ridurre le letture: i to-do con un promemoria
        // pendente sono comunque pochi.
        if (data.isDeleted === true || data.isDone === true) {
          await markSent(ref, {reason: data.isDone ? "done" : "deleted"});
          skipped++;
          continue;
        }

        // Destinatario: chi ha il to-do assegnato. Senza assegnatario il
        // promemoria è di famiglia e va a tutti — un promemoria che non
        // raggiunge nessuno è peggio di uno che raggiunge una persona in più.
        const assignedTo = (data.assignedTo || "").toString().trim();
        const targetUids = assignedTo ? [assignedTo] : await memberUidsOf(familyId);

        if (targetUids.length === 0) {
          logger.warn("notifyDueTodoReminders: no recipients", {familyId, todoId});
          await markSent(ref, {reason: "no_recipients"});
          skipped++;
          continue;
        }

        const title = (data.title || "").toString().trim();
        const secure = secureBlobFor(data, "title");
        const listName = await listNameOf(familyId, data.listId);

        const byUid = await getTokensForUsers(targetUids, "notifyOnTodoAssigned");

        let ok = 0; let ko = 0;
        for (const [uid, entry] of byUid) {
          const {tokens, refsByToken, lang} = entry;
          if (!tokens || tokens.length === 0) continue;

          /**
           * Testo del promemoria con il titolo dato.
           * @param {string} t titolo o segnaposto
           * @return {string}
           */
          const bodyWith = (t) => listName ?
            tn(lang, "todo.reminderBodyWithList", {title: t, list: listName}) :
            tn(lang, "todo.reminderBody", {title: t});
          const body = bodyWith(title || tn(lang, "todo.fallback"));

          // Nessun incremento dei contatori: come per i biglietti, un
          // promemoria non è un elemento nuovo in app, quindi il badge della
          // sezione to-do non deve crescere.
          const msg = buildDataOnlyMessage({
            tokens,
            title: tn(lang, "todo.reminderTitle"),
            body,
            data: {
              type: "todo_reminder",
              familyId,
              todoId,
              listId: (data.listId || "").toString(),
              // `childId` non serve più a filtrare niente, ma iOS lo pretende:
              // il ramo to-do di NotificationManager è un `guard let` su tutti
              // e quattro gli id, e senza questo campo scarta il deep link con
              // «Invalid todo payload». Stringa vuota è un valore valido.
              childId: (data.childId || "").toString(),
            },
          });
          // Titolo cifrato (`secure`): il telefono decifra e lo rimette al
          // posto di «Promemoria». Il nome della lista, se cifrato anche lui,
          // qui è vuoto e resta fuori da entrambe le versioni.
          if (secure) {
            const dataOnlyCfg = await chatDataOnlyConfig();
            applySecurePush(msg, {
              secure,
              coll: "todos",
              familyId,
              titleTpl: tn(lang, "todo.reminderTitle"),
              bodyTpl: bodyWith("{title}"),
              dataOnly: dataOnlyCfg.all || dataOnlyCfg.uids.has(uid),
            });
          }

          try {
            const res = await admin.messaging().sendEachForMulticast(msg);
            ok += res.successCount;
            ko += res.failureCount;
            await pruneInvalidFcmTokens(uid, tokens, res.responses, refsByToken);
          } catch (e) {
            ko += tokens.length;
            logger.warn("notifyDueTodoReminders: send failed", {familyId, todoId, uid, err: e.message});
          }
        }

        // Si marca come inviato in ogni caso, anche con zero token: altrimenti
        // un utente senza dispositivi registrati farebbe rileggere lo stesso
        // documento a ogni giro, per sempre.
        await markSent(ref, {ok, ko});
        sent++;
        logger.info("notifyDueTodoReminders: sent", {familyId, todoId, recipients: targetUids.length, ok, ko});
      }

      logger.info("notifyDueTodoReminders: complete", {sent, skipped});
    },
);

/**
 * Chiude un promemoria scrivendo `remindSentAt`, che lo fa uscire dalla query.
 *
 * È l'unico presidio contro il doppio invio, quindi un errore qui va loggato e
 * non ingoiato: un `remindSentAt` non scritto significa la stessa notifica a
 * ogni giro da qui all'eternità.
 * @param {FirebaseFirestore.DocumentReference} ref documento del to-do.
 * @param {object} meta informazioni diagnostiche da conservare sul documento.
 * @return {Promise<void>}
 */
async function markSent(ref, meta) {
  try {
    await ref.set({
      remindSentAt: admin.firestore.FieldValue.serverTimestamp(),
      remindResult: meta,
    }, {merge: true});
  } catch (e) {
    logger.error("notifyDueTodoReminders: markSent FAILED", {path: ref.path, err: e.message});
  }
}

// Disattivata: l'analisi AI-assisted via Gemini richiedeva una API key a pagamento.
// Risponde "nessun problema rilevato" senza mai chiamare l'API esterna, così eventuali
// build client precedenti che la invocano ancora non generano alcuna spesa. Il rilevamento
// crash resta gestito lato client via euristica locale sui marker di log.
exports.analyzeLogs = onCall(
    {
      region: "europe-west1",
      maxInstances: 20,
      invoker: "public",
      timeoutSeconds: 30,
    },
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) {
        throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      }
      return JSON.stringify({hasIssues: false, issues: []});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// CRASH REPORTING — gestione ticket da log iOS/Android
// ─────────────────────────────────────────────────────────────────────────────

const db = admin.firestore();

/**
 * Trigger: nuovo crash_report → crea o aggiorna caso in /cases
 */
exports.onNewCrashReport = onDocumentCreated(
    {document: "crash_reports/{reportId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      const report = event.data.data();
      const reportId = event.params.reportId;
      if (!report || !report.issues || report.issues.length === 0) return;

      for (const issue of report.issues) {
        if (!issue.affectedModule) continue;

        // Deduplication: stesso modulo + piattaforma nelle ultime 24h non risolto
        // Se l'indice non è ancora pronto, salta la dedup e crea un nuovo caso
        const since = new Date(Date.now() - 24 * 60 * 60 * 1000);
        let existing = {empty: true};
        try {
          existing = await db.collection("cases")
              .where("affectedModule", "==", issue.affectedModule)
              .where("platform", "==", report.platform)
              .where("status", "in", ["new", "taken"])
              .where("createdAt", ">", admin.firestore.Timestamp.fromDate(since))
              .limit(1)
              .get();
        } catch (dedupErr) {
          logger.warn("onNewCrashReport: dedup query fallita (indice non pronto?), creo nuovo caso", {error: dedupErr.message});
        }

        if (!existing.empty) {
          await existing.docs[0].ref.update({
            occurrences: admin.firestore.FieldValue.increment(1),
            lastSeenAt: admin.firestore.FieldValue.serverTimestamp(),
            lastReportId: reportId,
          });
          logger.info("onNewCrashReport: aggiornato caso esistente", {module: issue.affectedModule});
          continue;
        }

        // Crea nuovo caso
        await db.collection("cases").add({
          reportId,
          platform: report.platform || "unknown",
          appVersion: report.appVersion || "—",
          osVersion: report.osVersion || "—",
          device: report.device || "—",
          type: issue.type || "error",
          severity: issue.severity || "medium",
          category: issue.category || "app",
          affectedModule: issue.affectedModule,
          summary: issue.summary || "Nessuna descrizione",
          detail: issue.detail || "",
          status: "new",
          occurrences: 1,
          assignedTo: null,
          notes: "",
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
          lastSeenAt: admin.firestore.FieldValue.serverTimestamp(),
          resolvedAt: null,
          lastReportId: reportId,
        });
        logger.info("onNewCrashReport: creato nuovo caso", {module: issue.affectedModule, severity: issue.severity});
      }
    },
);

/**
 * Trigger: caso risolto → elimina raw logs, schedula cleanup
 */
exports.onCaseStatusChange = onDocumentWritten(
    {document: "cases/{caseId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      const before = event.data.before.exists ? event.data.before.data() : null;
      const after = event.data.after.exists ? event.data.after.data() : null;
      if (!before || !after) return;
      if (before.status === after.status) return;

      if (after.status === "resolved") {
      // Segna resolvedAt
        await event.data.after.ref.update({
          resolvedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        // Elimina i raw logs dal crash_report collegato
        if (after.reportId) {
          try {
            await db.collection("crash_reports").doc(after.reportId).delete();
            logger.info("onCaseStatusChange: crash_report eliminato", {reportId: after.reportId});
          } catch (e) {
            logger.warn("onCaseStatusChange: impossibile eliminare crash_report", {err: e.message});
          }
        }
      }
    },
);

/**
 * Callable: prendi in carico un caso (status → taken)
 */
exports.takeCase = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const {caseId} = request.data;
      if (!caseId) throw new HttpsError("invalid-argument", "caseId mancante");
      await db.collection("cases").doc(caseId).update({
        status: "taken",
        assignedTo: request.auth.token.email || request.auth.uid,
        takenAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      return {ok: true};
    },
);

/**
 * Callable: risolvi un caso (status → resolved)
 */
exports.resolveCase = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const {caseId, notes} = request.data;
      if (!caseId) throw new HttpsError("invalid-argument", "caseId mancante");
      await db.collection("cases").doc(caseId).update({
        status: "resolved",
        resolvedAt: admin.firestore.FieldValue.serverTimestamp(),
        notes: notes || "",
        assignedTo: request.auth.token.email || request.auth.uid,
      });
      return {ok: true};
    },
);

/**
 * Callable: elimina un caso manualmente
 */
exports.deleteCase = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const {caseId} = request.data;
      if (!caseId) throw new HttpsError("invalid-argument", "caseId mancante");
      const snap = await db.collection("cases").doc(caseId).get();
      if (snap.exists && snap.data().reportId) {
        try {
          await db.collection("crash_reports").doc(snap.data().reportId).delete();
        } catch {
          // Il crash report può essere già stato cancellato: il caso va
          // comunque rimosso, quindi l'errore qui non è un fallimento.
        }
      }
      await db.collection("cases").doc(caseId).delete();
      return {ok: true};
    },
);

/**
 * Cron giornaliero: elimina i casi risolti da più di 7 giorni
 */
exports.cleanupResolvedCases = onSchedule(
    // Cron a orario fisso, non `every 24 hours`: quello è un intervallo e
    // riparte a ogni deploy, quindi l'orario derivava (13:00 → 09:00 → 14:00 →
    // 11:00 → 18:00 → 00:00 fra il 20/08 e il 10/09) con gap fino a 45h. Così
    // non era sorvegliabile: nessuna finestra dell'allarme "scheduler muto"
    // può stare sotto le 45h senza suonare a ogni rilascio.
    // 02:00 e non 03:45 col resto del gruppo notturno perché è l'ora in cui
    // già girava: spostarlo più avanti avrebbe creato un buco di transizione
    // sopra la soglia dell'allarme, facendolo scattare una volta per nulla.
    {
      schedule: "0 2 * * *",
      timeZone: "Europe/Rome",
      region: "europe-west1",
      maxInstances: 1,
    },
    async () => {
      const cutoff = new Date(Date.now() - 7 * 24 * 60 * 60 * 1000);
      // Un batch Firestore accetta al massimo 500 operazioni: con una singola
      // query non paginata, oltre quella soglia il commit fallisce e la pulizia
      // non avviene PIÙ, per sempre. Si cancella a pagine.
      const PAGE = BATCH_DELETE_PAGE;
      let total = 0;

      for (;;) {
      // I doc cancellati escono dal result set, quindi la stessa query
      // ripetuta avanza da sola: non serve un cursore.
        const snap = await db.collection("cases")
            .where("status", "==", "resolved")
            .where("resolvedAt", "<=", admin.firestore.Timestamp.fromDate(cutoff))
            .limit(PAGE)
            .get();

        if (snap.empty) break;

        const batch = db.batch();
        snap.docs.forEach((d) => batch.delete(d.ref));
        await batch.commit();
        total += snap.size;

        if (snap.size < PAGE) break;
      }

      logger.info("cleanupResolvedCases: eliminati", {count: total});
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// NOTIFICA PUSH ADMIN — ticket critical
// ─────────────────────────────────────────────────────────────────────────────

/**
 * Trigger: nuovo caso critical → push a tutti gli admin registrati
 */
exports.notifyCriticalCase = onDocumentCreated(
    {document: "cases/{caseId}", region: "europe-west1", maxInstances: 20},
    async (event) => {
      const c = event.data.data();
      if (!c || c.severity !== "critical") return;

      // Leggi uid admin da /admin/config
      const cfgSnap = await db.collection("admin").doc("config").get();
      if (!cfgSnap.exists) {
        logger.warn("notifyCriticalCase: /admin/config non trovato");
        return;
      }
      const notifyUids = cfgSnap.data().notifyUids || [];
      if (notifyUids.length === 0) return;

      // Raccogli tutti i FCM token degli admin
      const tokens = [];
      // I token di più admin finiscono in un invio solo: senza queste due
      // mappe, a fallimento avvenuto non si saprebbe più di chi è il token
      // morto — e cancellare quello sbagliato è peggio che non cancellare.
      const ownerOfToken = new Map();
      const refsByToken = new Map();
      for (const uid of notifyUids) {
        const tSnap = await db.collection("users").doc(uid)
            .collection("fcmTokens").get();
        tSnap.forEach((t) => {
          const tok = t.get("token");
          if (!tok) return;
          tokens.push(tok);
          ownerOfToken.set(tok, uid);
          refsByToken.set(tok, t.ref);
        });
      }
      if (tokens.length === 0) {
        logger.warn("notifyCriticalCase: nessun token FCM admin trovato");
        return;
      }

      const platform = c.platform === "ios" ? "🍎 iOS" : "🤖 Android";
      const payload = {
        tokens,
        notification: {
          title: `🚨 Ticket Critical — ${c.affectedModule || "Unknown"}`,
          body: `${platform} · ${c.summary || "Nessuna descrizione"}`,
        },
        data: {
          type: "critical_case",
          caseId: event.params.caseId,
          affectedModule: c.affectedModule || "",
          platform: c.platform || "",
        },
        apns: {
          payload: {
            aps: {
              sound: "default",
              badge: 1,
            },
          },
        },
        android: {
          priority: "high",
          notification: {
            sound: "default",
            channelId: "critical_alerts",
          },
        },
      };

      const result = await admin.messaging().sendEachForMulticast(payload);
      if (result.failureCount > 0) {
        // Raggruppate per admin, tenendo token e risposta allineati: il helper
        // indicizza le risposte sulla posizione nei token che gli passi.
        const perOwner = new Map();
        result.responses.forEach((resp, i) => {
          if (resp.success) return;
          const owner = ownerOfToken.get(tokens[i]);
          if (!owner) return;
          if (!perOwner.has(owner)) perOwner.set(owner, {tokens: [], responses: []});
          const bucket = perOwner.get(owner);
          bucket.tokens.push(tokens[i]);
          bucket.responses.push(resp);
        });
        logger.warn("notifyCriticalCase: invio fallito", {
          codes: result.responses
              .filter((resp) => !resp.success)
              .map((resp) => resp.error?.code || "sconosciuto"),
        });
        for (const [owner, bucket] of perOwner) {
          await pruneInvalidFcmTokens(
              owner, bucket.tokens, bucket.responses, refsByToken,
          ).catch(() => {});
        }
      }
      logger.info("notifyCriticalCase: push inviata", {
        success: result.successCount,
        failure: result.failureCount,
        module: c.affectedModule,
      });
    },
);

/**
 * Callable: registra l'utente corrente come admin destinatario notifiche
 */
exports.registerAdminNotifications = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const uid = request.auth.uid;
      const email = request.auth.token.email || "";

      await db.collection("admin").doc("config").set({
        notifyUids: admin.firestore.FieldValue.arrayUnion(uid),
        [`adminEmails.${uid}`]: email,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      }, {merge: true});

      logger.info("registerAdminNotifications: registrato", {uid, email});
      return {ok: true, uid, email};
    },
);

/**
 * Callable: verifica se l'utente corrente è registrato per le notifiche admin
 */
exports.checkAdminNotifStatus = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const uid = request.auth.uid;
      const cfgSnap = await db.collection("admin").doc("config").get();
      const notifyUids = cfgSnap.exists ? (cfgSnap.data().notifyUids || []) : [];
      return {registered: notifyUids.includes(uid), uid};
    },
);

/**
 * Callable: rimuovi l'utente corrente dagli admin notifiche
 */
exports.unregisterAdminNotifications = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      if (!request.auth) throw new HttpsError("unauthenticated", "Login richiesto");
      const uid = request.auth.uid;

      await db.collection("admin").doc("config").set({
        notifyUids: admin.firestore.FieldValue.arrayRemove(uid),
      }, {merge: true});

      return {ok: true};
    },
);

/**
 * Mappa uid → Timestamp dell'ultima apertura. Al primo uso il documento non
 * esiste (o l'ha creato solo il trigger): lo si ricostruisce dai
 * `session_start` ancora in `analyticsEvents` e lo si scrive, così dalla volta
 * dopo costa una lettura sola.
 * @return {Promise<Object<string, admin.firestore.Timestamp>>}
 */
async function loadLastOpenByUid() {
  const db = admin.firestore();
  const ref = db.collection(LAST_OPEN_DOC.coll).doc(LAST_OPEN_DOC.id);
  const snap = await ref.get();
  if (snap.exists && snap.data().rebuiltAt) return snap.data().byUid || {};

  const events = await db.collection("analyticsEvents")
      .where("name", "==", "session_start").get();
  const byUid = {};
  const keepNewer = (uid, ts) => {
    if (typeof uid !== "string" || !uid) return;
    if (!ts || typeof ts.toMillis !== "function") return;
    if (!byUid[uid] || byUid[uid].toMillis() < ts.toMillis()) byUid[uid] = ts;
  };
  for (const doc of events.docs) keepNewer(doc.data().uid, doc.data().ts);
  // Il trigger può aver già scritto aperture più nuove: si tengono quelle.
  const current = (snap.exists && snap.data().byUid) || {};
  for (const [uid, ts] of Object.entries(current)) keepNewer(uid, ts);

  await ref.set({
    byUid,
    rebuiltAt: admin.firestore.FieldValue.serverTimestamp(),
  }, {merge: true});
  logger.info("lastOpen ricostruito", {
    events: events.size, users: Object.keys(byUid).length,
  });
  return byUid;
}

/**
 * Callable (admin only): restituisce uid + createdAt (ms) per tutti gli utenti Auth.
 * Usato dalla console per mostrare la data di prima registrazione.
 *
 * `lastActiveAt` è l'ultimo contatto dell'app con Auth, uguale per iOS, Android
 * e web: il più recente fra `lastSignInTime` (login esplicito, raro con la
 * sessione salvata) e `lastRefreshTime` (rinnovo del token, circa ogni ora
 * d'uso). Conta anche il lavoro in background — la posizione condivisa rinnova
 * il token senza che l'app venga aperta — quindi è «l'app è viva», non «l'ha
 * aperta». Resta comunque molto più vicino al vero di `users/{uid}.updatedAt`.
 *
 * `lastOpenAt` è invece l'ultima apertura vera dell'app iOS o Android
 * (`session_start`), tenuta dal trigger `analyticsLastOpen` in un solo
 * documento. Se il documento manca lo ricostruisce una volta dagli eventi
 * grezzi (90 giorni di TTL). Il web vi entra con `lastSeenAt` della sessione,
 * aggiornato a ogni caricamento della pagina.
 */
exports.getAuthUsersData = onCall(
    {region: "europe-west1", maxInstances: 20},
    async (request) => {
      const uid = request.auth?.uid;
      if (!uid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      if (!ADMIN_UIDS.includes(uid)) throw new HttpsError("permission-denied", "Non autorizzato.");

      const result = [];
      let pageToken;
      do {
        const listResult = await admin.auth().listUsers(1000, pageToken);
        for (const u of listResult.users) {
          const ms = (t) => (t ? new Date(t).getTime() || 0 : 0);
          const lastSignInAt = ms(u.metadata.lastSignInTime);
          result.push({
            uid: u.uid,
            createdAt: parseInt(u.metadata.creationTime ? new Date(u.metadata.creationTime).getTime() : 0, 10),
            lastSignInAt,
            lastActiveAt: Math.max(lastSignInAt, ms(u.metadata.lastRefreshTime)),
            email: u.email || "",
            displayName: u.displayName || "",
          });
        }
        pageToken = listResult.pageToken;
      } while (pageToken);

      let lastOpenByUid = {};
      try {
        lastOpenByUid = await loadLastOpenByUid();
      } catch (e) {
        // La colonna resta vuota, il resto della tabella no.
        logger.warn("getAuthUsersData: lastOpen non disponibile", {error: e.message});
      }
      for (const row of result) {
        const t = lastOpenByUid[row.uid];
        row.lastOpenAt = t && typeof t.toMillis === "function" ? t.toMillis() : 0;
      }

      // Chi usa la web app: `users/{uid}.platform` lo scrivono solo le app
      // mobili. La sessione web esiste dal 02/10/2026, chi l'ha usata solo
      // prima di quella data resta senza dispositivo. `lastSeenAt` si aggiorna
      // a ogni caricamento della pagina: è l'apertura del web, e conta in
      // `lastOpenAt` insieme a quella delle app.
      try {
        const sessions = await admin.firestore().collectionGroup("sessions")
            .where("platform", "==", "web").select("lastSeenAt").get();
        const webSeen = new Map();
        for (const d of sessions.docs) {
          const uid = d.ref.parent.parent.id;
          const at = d.get("lastSeenAt");
          const ms = at && typeof at.toMillis === "function" ? at.toMillis() : 0;
          webSeen.set(uid, Math.max(webSeen.get(uid) || 0, ms));
        }
        for (const row of result) {
          row.web = webSeen.has(row.uid);
          row.lastOpenAt = Math.max(row.lastOpenAt || 0, webSeen.get(row.uid) || 0);
        }
      } catch (e) {
        logger.warn("getAuthUsersData: sessioni web non disponibili", {error: e.message});
      }
      return {users: result};
    },
);

/**
 * Cosa ha fatto un utente, per la scheda della console: quante azioni per
 * sezione oggi, in 7 e in 30 giorni. Solo conteggi: gli eventi non contengono
 * titoli né contenuti. Legge i grezzi di quell'utente all'apertura della
 * scheda, una lettura per evento degli ultimi 30 giorni.
 */
exports.getUserActivity = onCall(
    {region: "europe-west1", maxInstances: 5},
    async (request) => {
      const caller = request.auth?.uid;
      if (!caller) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      if (!ADMIN_UIDS.includes(caller)) throw new HttpsError("permission-denied", "Non autorizzato.");
      const uid = String(request.data?.uid || "");
      if (!uid) throw new HttpsError("invalid-argument", "Utente mancante.");

      const DAY = 24 * 60 * 60 * 1000;
      const now = Date.now();
      const romeDay = (ms) => new Intl.DateTimeFormat("en-CA", {timeZone: "Europe/Rome"}).format(ms);
      const today = romeDay(now);
      const snap = await admin.firestore().collection("analyticsEvents")
          .where("uid", "==", uid)
          .where("ts", ">=", admin.firestore.Timestamp.fromMillis(now - 30 * DAY))
          .select("name", "feature", "ts", "props").get();

      const ACTIONS = {
        content_created: "created",
        content_updated: "updated",
        content_completed: "completed",
        content_retrieved: "retrieved",
        ai_interaction: "ai",
      };
      const rows = new Map();
      const add = (key, feature, action, ms, n) => {
        if (!rows.has(key)) rows.set(key, {feature, action, today: 0, d7: 0, d30: 0});
        const r = rows.get(key);
        r.d30 += n;
        if (now - ms < 7 * DAY) r.d7 += n;
        if (romeDay(ms) === today) r.today += n;
      };
      for (const doc of snap.docs) {
        const e = doc.data();
        const ms = e.ts?.toMillis?.() || 0;
        if (!ms) continue;
        if (e.name === "session_start") {
          add("session", "app", "opened", ms, 1);
        } else if (ACTIONS[e.name]) {
          // `content_retrieved` arriva a lotti: `count` sono le letture del lotto.
          const count = e.props?.count;
          const n = e.name === "content_retrieved" && typeof count === "number" && count > 0 ? count : 1;
          const feature = e.feature || "unknown";
          add(`${feature}:${ACTIONS[e.name]}`, feature, ACTIONS[e.name], ms, n);
        }
      }
      return {rows: [...rows.values()], events: snap.size};
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// BROADCAST — invio manuale di notifiche dalla console admin
//
// È l'unica funzione che spedisce una push scritta a mano a utenti che non
// hanno fatto nulla per riceverla. Tre vincoli di sicurezza, in ordine di
// importanza:
//
// 1) DRY RUN DI DEFAULT. `dryRun` deve essere disattivato esplicitamente. Una
//    push è irreversibile: non si "annulla" un messaggio già sul lock screen.
//    Il dry run risolve i destinatari e conta i token senza inviare nulla,
//    così l'anteprima in console è la stessa lista che partirà davvero.
//
// 2) TETTO MASSIMO. `MAX_BROADCAST_RECIPIENTS` blocca l'invio se il segmento
//    risolve più utenti del previsto. Serve contro l'errore di targeting, non
//    contro l'abuso: un `segment: "all"` digitato per sbaglio al posto di un
//    test su un uid è il modo realistico di bruciare la fiducia di tutta la
//    base utenti in un colpo solo.
//
// 3) AUDIT. Ogni invio reale scrive in `broadcasts/{id}` chi l'ha mandato, a
//    chi, con che testo e con che esito. Senza questo non c'è modo di sapere,
//    fra un mese, perché un utente ha ricevuto un certo messaggio.
//
// NOTA localizzazione: il testo è quello che l'admin scrive, in una sola
// lingua. Non passa dallo String Catalog. Per i nudge automatici (che invece
// vanno tradotti) servirà un'altra strada — qui si accetta perché il broadcast
// è un annuncio occasionale, scritto e riletto a mano.
// ─────────────────────────────────────────────────────────────────────────────

const MAX_BROADCAST_RECIPIENTS = 2000;
const MAX_EXPLICIT_UIDS = 100;

/**
 * Risolve il segmento in una lista di uid.
 *
 * `inactive` si basa sui rollup `metrics/{YYYY-MM-DD}`, che contengono gli uid
 * con almeno un'AZIONE DI VALORE in quel giorno. Chi ha aperto l'app senza fare
 * nulla NON compare lì: per questo targeting è "inattivo", ed è la definizione
 * giusta — è esattamente l'utente che non sta ricavando valore.
 *
 * @param {{uids: ?string[], segment: ?string, inactiveDays: ?number}} target
 * @return {Promise<{uids: string[], describe: string}>}
 */
async function resolveBroadcastTargets(target) {
  const db = admin.firestore();

  // Lista esplicita: vince su tutto. È la strada per i test.
  if (Array.isArray(target.uids) && target.uids.length > 0) {
    const uids = [...new Set(target.uids.filter((u) => typeof u === "string" && u))];
    if (uids.length > MAX_EXPLICIT_UIDS) {
      throw new HttpsError("invalid-argument",
          `Massimo ${MAX_EXPLICIT_UIDS} uid espliciti.`);
    }
    return {uids, describe: `${uids.length} uid espliciti`};
  }

  const segment = target.segment || "";
  const usersSnap = await db.collection("users").get();

  if (segment === "all") {
    return {uids: usersSnap.docs.map((d) => d.id), describe: "tutti gli utenti"};
  }

  if (segment === "ios" || segment === "android") {
    const uids = usersSnap.docs
        .filter((d) => d.get("platform") === segment)
        .map((d) => d.id);
    return {uids, describe: `piattaforma ${segment}`};
  }

  if (segment === "inactive") {
    const days = Math.min(Math.max(parseInt(target.inactiveDays || 14, 10), 1), 90);

    // Giorni da oggi all'indietro. Si legge un doc per giorno: a 90gg sono 90
    // letture, ordini di grandezza meno che riscansionare `analyticsEvents`.
    const ids = [];
    const today = new Date();
    for (let i = 0; i < days; i++) {
      const d = new Date(today);
      d.setDate(d.getDate() - i);
      ids.push(d.toISOString().slice(0, 10));
    }
    const refs = ids.map((id) => db.collection("metrics").doc(id));
    const snaps = await db.getAll(...refs);

    const active = new Set();
    for (const s of snaps) {
      if (!s.exists) continue;
      for (const u of (s.get("uids") || [])) active.add(u);
    }

    const uids = usersSnap.docs
        .map((d) => d.id)
        .filter((uid) => !active.has(uid));
    return {uids, describe: `inattivi da ${days} giorni`};
  }

  throw new HttpsError("invalid-argument",
      "Specificare `uids` oppure `segment` (all | inactive | ios | android).");
}

exports.sendBroadcast = onCall(
    {region: "europe-west1", maxInstances: 20, invoker: "public", timeoutSeconds: 540, memory: "512MiB"},
    async (request) => {
      const callerUid = request.auth?.uid;
      if (!callerUid) throw new HttpsError("unauthenticated", "Autenticazione richiesta.");
      if (!ADMIN_UIDS.includes(callerUid)) {
        throw new HttpsError("permission-denied", "Non autorizzato.");
      }

      const data = request.data || {};
      const title = (data.title || "").trim();
      const body = (data.body || "").trim();
      // Il default è il dry run: solo un `dryRun === false` esplicito spedisce.
      const dryRun = data.dryRun !== false;
      // Deroga all'interruttore generale, per la comunicazione indispensabile
      // (un problema di sicurezza, un servizio che chiude). Come il dry run, il
      // default è la scelta prudente: si scavalca un opt-out solo dicendolo.
      const bypassOptOut = data.bypassOptOut === true;

      if (!title || title.length > 80) {
        throw new HttpsError("invalid-argument", "Titolo richiesto (max 80 caratteri).");
      }
      if (!body || body.length > 300) {
        throw new HttpsError("invalid-argument", "Testo richiesto (max 300 caratteri).");
      }

      const {uids, describe} = await resolveBroadcastTargets(data);

      if (uids.length === 0) {
        return {dryRun, recipients: 0, tokens: 0, describe, sent: 0, failed: 0};
      }
      if (uids.length > MAX_BROADCAST_RECIPIENTS) {
        throw new HttpsError("failed-precondition",
            `Il segmento risolve ${uids.length} utenti, oltre il tetto di ` +
            `${MAX_BROADCAST_RECIPIENTS}. Restringi il target.`);
      }

      // Token per utente: servono separati per poter ripulire quelli morti
      // sull'utente giusto dopo l'invio.
      // Erano fino a 2000 query in SERIE: da sole potevano superare il
      // timeout della funzione prima ancora di spedire qualcosa.
      const tokensInfo = await getTokensForUsers(uids, null, {bypassOptOut});
      const tokensByUid = new Map();
      let tokenCount = 0;
      // Quanti di questi ricevono SOLO perché la deroga è attiva. Va riportato
      // in anteprima e scritto nell'audit: è il numero di persone a cui si sta
      // mandando una notifica che avevano chiesto di non ricevere.
      let optedOutCount = 0;
      for (const uid of uids) {
        const info = tokensInfo.get(uid);
        if (!info || info.tokens.length === 0) continue;
        tokensByUid.set(uid, info);
        tokenCount += info.tokens.length;
        if (info.optedOut) optedOutCount++;
      }

      if (dryRun) {
        logger.info("sendBroadcast: DRY RUN", {
          callerUid, describe, recipients: uids.length, tokens: tokenCount,
          bypassOptOut, optedOut: optedOutCount,
        });
        return {
          dryRun: true,
          describe,
          recipients: uids.length,
          reachable: tokensByUid.size,
          tokens: tokenCount,
          bypassOptOut,
          optedOut: optedOutCount,
          sent: 0,
          failed: 0,
        };
      }

      // L'id dell'audit si genera PRIMA dell'invio, così viaggia nel payload:
      // da una segnalazione utente ("mi è arrivato questo messaggio") si risale
      // alla riga di `broadcasts` che l'ha prodotto.
      const broadcastRef = admin.firestore().collection("broadcasts").doc();

      // `title` e `body` viaggiano ANCHE in `data`, non solo in `notification`.
      // Il client apre una view dedicata che mostra il testo per esteso, e
      // leggerlo da `aps.alert` è fragile: iOS lo tronca, lo localizza e ne
      // cambia la forma (stringa vs dizionario) a seconda del caso.
      const payloadData = {
        type: "broadcast",
        broadcastId: broadcastRef.id,
        title,
        body,
        broadcastAt: String(Date.now()),
      };

      let sent = 0;
      let failed = 0;

      for (const [uid, {tokens, refsByToken}] of tokensByUid.entries()) {
        try {
          const result = await admin.messaging().sendEachForMulticast({
            tokens,
            notification: {title, body},
            data: payloadData,
            webpush: webpushOptions(payloadData),
            apns: {payload: {aps: {sound: "default"}}},
            // `channelId` esplicito: senza, con app in background la notifica
            // finisce sul canale di fallback creato dall'SDK, che ha
            // importanza e suono diversi da quelli scelti nell'app. Il canale
            // esiste sempre — `KidBoxApplication.onCreate` lo crea all'avvio.
            android: {
              priority: "high",
              notification: {sound: "default", channelId: "family_updates_v2"},
            },
          });
          sent += result.successCount;
          failed += result.failureCount;
          if (result.failureCount > 0) {
            await pruneInvalidFcmTokens(uid, tokens, result.responses, refsByToken).catch(() => {});
          }
        } catch (err) {
          failed += tokens.length;
          logger.warn("sendBroadcast: invio fallito", {uid, err: String(err)});
        }
      }

      const audit = {
        title,
        body,
        describe,
        segment: data.segment || null,
        explicitUids: Array.isArray(data.uids) ? data.uids : null,
        recipients: uids.length,
        reachable: tokensByUid.size,
        tokens: tokenCount,
        bypassOptOut,
        optedOut: optedOutCount,
        sent,
        failed,
        sentBy: callerUid,
        sentByEmail: request.auth?.token?.email || "",
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      };
      await broadcastRef.set(audit).catch((err) => {
        logger.error("sendBroadcast: audit non scritto", {err: String(err)});
      });

      logger.info("sendBroadcast: inviato", {
        callerUid, describe, recipients: uids.length, sent, failed,
        bypassOptOut, optedOut: optedOutCount,
      });

      return {
        dryRun: false,
        describe,
        recipients: uids.length,
        reachable: tokensByUid.size,
        tokens: tokenCount,
        bypassOptOut,
        optedOut: optedOutCount,
        sent,
        failed,
      };
    },
);

// ─────────────────────────────────────────────────────────────────────────────
// ANALYTICS — utenti attivi (internal/analytics-active-users.md)
//
// Trigger separati da quelli di notifica qui sopra: un errore nell'analytics non
// deve poter impedire una notifica. Il require sta in fondo perché analytics.js
// usa `admin`, inizializzato a inizio file.
// ─────────────────────────────────────────────────────────────────────────────
Object.assign(exports, require("./analytics").triggers);
Object.assign(exports, deletedContent.triggers);

// Rollup notturni → metrics/{YYYY-MM-DD}, più la callable admin per ricalcoli
// manuali e backfill.
const analyticsRollup = require("./analyticsRollup");
exports.analyticsRollupDaily = analyticsRollup.analyticsRollupDaily;
exports.runAnalyticsRollup = analyticsRollup.runAnalyticsRollup;

// ─────────────────────────────────────────────────────────────────────────────
// ALEXA — lista della spesa a voce (functions/alexa.js)
//
// `alexaSkill` è l'unica function HTTP del progetto: la chiama Amazon, non un
// nostro client, quindi non passa da App Check. Al suo posto valgono la firma
// RSA della richiesta e il controllo dell'application id, entrambi in alexa.js.
// ─────────────────────────────────────────────────────────────────────────────
const alexa = require("./alexa");
exports.alexaSkill = alexa.alexaSkill;
exports.createAlexaPairingCode = alexa.createAlexaPairingCode;
exports.getAlexaLinkStatus = alexa.getAlexaLinkStatus;
exports.unlinkAlexa = alexa.unlinkAlexa;

// Contatore del traffico della landing, indipendente dal consenso GA4. Il
// perché in `landingTraffic.js`.
exports.landingPing = require("./landingTraffic").landingPing;

// Google Search e GA4 della landing per la console admin. Il perché in
// `landingStats.js`.
exports.getLandingStats = require("./landingStats").build({ADMIN_UIDS});
// Cassaforte v2: quanti utenti l'hanno (console › Cassaforte chiave). Solo conteggi.
exports.getKeyVaultStats = require("./keyVaultStats").makeGetKeyVaultStats(ADMIN_UIDS);
// Snapshot giornaliero di Search Console e GA4 su Firestore (reportSnapshots).
exports.reportSnapshotDaily = require("./reportSnapshots").reportSnapshotDaily;
// Play (crash, ANR, recensioni) e billing: stesso modulo, altro service account.
exports.reportSnapshotStoreDaily = require("./reportSnapshots").reportSnapshotStoreDaily;

// «Mi piace l'idea» della landing: un like per IP, IP mai salvato. Il perché in
// `landingLikes.js`.
exports.landingLike = require("./landingLikes").landingLike;
// Listino per la landing al rewrite /api/plans (lettura senza App Check lato pagina).
exports.landingPlans = require("./landingPlans").landingPlans;

// Calendari iscritti (feed ICS da URL): vedi calendarFeeds.js.
const calendarFeeds = require("./calendarFeeds");
exports.saveCalendarFeed = calendarFeeds.saveCalendarFeed;
exports.deleteCalendarFeed = calendarFeeds.deleteCalendarFeed;
exports.refreshCalendarFeeds = calendarFeeds.refreshCalendarFeeds;
exports.uploadCalendarFeedContent = calendarFeeds.uploadCalendarFeedContent;

// Calendario di KidBox in Google, Outlook e Apple (link iCal in uscita): vedi calendarExport.js.
const calendarExport = require("./calendarExport");
exports.calendarExportLink = calendarExport.calendarExportLink;
exports.calendarExportFeed = calendarExport.calendarExportFeed;

// Richieste («Chi prende Marco giovedì?»): domanda → primo «Io» → to-do.
// Disegno in internal/richieste-disegno.md. Gli helper delle push restano qui
// e il modulo li riceve, così token, lingua e pulizia hanno una sola copia.
const familyRequests = require("./familyRequests").build({
  getTokensForUsers,
  buildDataOnlyMessage,
  sendMulticastAndPrune,
  resolveMemberName,
  isActiveMember,
  notFamilyMemberReason: NOT_FAMILY_MEMBER,
  resolveFamilyPlanForQuotas,
  secureBlobFor,
  applySecurePush,
  chatDataOnlyConfig,
});
exports.respondToRequest = familyRequests.respondToRequest;
exports.requestPublic = familyRequests.requestPublic;
exports.onFamilyRequestCreated = familyRequests.onFamilyRequestCreated;
exports.onFamilyRequestUpdated = familyRequests.onFamilyRequestUpdated;
exports.expireFamilyRequests = familyRequests.expireFamilyRequests;
exports.nudgeFamilyRequests = familyRequests.nudgeFamilyRequests;
exports.delegateUnassignedTodos = familyRequests.delegateUnassignedTodos;

// Notizie per la famiglia (Pro e Max): edizioni condivise per paese e città,
// trovate da Claude con la ricerca web e pagate in messaggi AI. Disegno in
// internal/notizie.md; quota e piano arrivano da qui, così hanno una copia sola.
const news = require("./news").build({
  assertFamilyMember,
  resolveAIQuota,
  assertFreeBonusLeft,
  checkAndIncrementAIUsage,
  refundAIUsage,
});
exports.getFamilyNews = news.getFamilyNews;
exports.getNewsOffers = news.getNewsOffers;
exports.buildNewsEdition = news.buildNewsEdition;
exports.prepareNewsEditions = news.prepareNewsEditions;

// Farmacie di turno (Pro e Max): fonte ufficiale trovata dall'AI o indicata
// dall'utente, regola di lettura scritta una volta, turni riletti dal codice.
// Disegno in internal/farmacie-di-turno.md.
const pharmacies = require("./pharmacies").build({
  assertFamilyMember,
  resolveAIQuota,
  assertFreeBonusLeft,
  checkAndIncrementAIUsage,
  refundAIUsage,
});
exports.getPharmacies = pharmacies.getPharmacies;
exports.findPharmacySource = pharmacies.findPharmacySource;
exports.setPharmacySource = pharmacies.setPharmacySource;
exports.refreshPharmacyShifts = pharmacies.refreshPharmacyShifts;
