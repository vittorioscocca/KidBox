# Accessi e deploy: dove sta cosa, come si entra

Punto di ingresso unico per chi lavora sul progetto (Claude compreso): per ogni
superficie, **con quale identità si entra, dove vive la credenziale, come si
usa e cosa Claude NON può fare**. **Nessun segreto in questo file né nel
repo.** Ci sono solo identificativi pubblici, nomi di voci del Portachiavi e
comandi. I segreti stanno nel Portachiavi macOS (account `kidbox`), in Secret
Manager, o si ottengono impersonando un service account.

Verificato il 07/11/2026 su questa macchina (login gcloud, tre voci del
Portachiavi, nove script di report in OK). Gli snapshot dei report su Firestore (funzioni, service account, permessi, come rifarli) sono in `report-snapshot.md`. Per le fonti dei report (GA4,
Search Console, Console, App Store, Play, Meta, Anthropic, billing, App
Check) il dettaglio e la tabella «fonte → script → identità → ritardo» sono
in `analytics-accessi.md`: qui c'è il resto e i rimandi.

## Identità di base

| Cosa | Valore |
|---|---|
| Progetto Firebase/GCP | `kidbox-42cd7` (numero 52613538008), regione delle funzioni `europe-west1` |
| Utente `gcloud` e `firebase` | `ing.vittorioscocca@gmail.com` (Owner). Controllo: `gcloud auth list`, `npx firebase-tools login:list` |
| `.firebaserc` della root | progetto di default `kidbox-42cd7` |
| Funzioni | Node 22, un solo codebase `default` in `functions/` |
| Il `firebase` globale non c'è | si usa sempre `npx firebase-tools …` |

Se `gcloud` o `firebase` chiedono di nuovo il login, **lo fa l'utente**
(`gcloud auth login`, `npx firebase-tools login`): Claude non inserisce
password né codici.

## Deploy, superficie per superficie

Il deploy e il commit di queste superfici sono di Claude (vedi `CLAUDE.md`).
Mai `firebase deploy` senza `--only`.

| Superficie | Cartella | Comando (dalla root salvo diversa indicazione) |
|---|---|---|
| Cloud Functions | `functions/` | `npx firebase-tools deploy --only functions:<nome> --project kidbox-42cd7` (anche più nomi, separati da virgola). Prima: `node --check`, `eslint`, `require('./index.js')`: procedura in `/deploy-functions` |
| Regole Firestore e indici | `firestore.rules`, `firestore.indexes.json` | `npx firebase-tools deploy --only firestore:rules` (o `firestore:indexes`). Procedura in `/rules-change` |
| Regole Storage | `storage.rules` (bucket `kidbox-42cd7-eu`) | `npx firebase-tools deploy --only storage --project kidbox-42cd7`. Suite e trappole in `/rules-change` |
| Landing | `KidboxLanding/` | da quella cartella: `npx firebase-tools deploy --only hosting:landing --project kidbox-42cd7`. Target `landing` → sito `kidbox-landing`. Dominio: kidboxapp.com |
| Web app | `KidboxWebApp/` | da quella cartella: `npm run build`, poi `npx firebase-tools deploy --only hosting:webapp --project kidbox-42cd7`. Target `webapp` → sito `kidbox-webapp`. Dominio: app.kidboxapp.com |
| Console admin | `KidboxConsole/` | da quella cartella: `npx firebase-tools deploy --only hosting --project kidbox-42cd7` (cartella `public`, nessun target nominato). Sito `kidbox-42cd7.web.app`. Dall'11/11/2026 gli script stanno in `public/app.js` e l'hosting manda una CSP: ogni testo scritto dagli utenti passa da `escH`, e dentro un `onclick` da `jsArg` |
| iOS, macOS | `KidBox/` | **Xcode Cloud**: un push su `main` fa partire la build. Il push lo dice l'utente. La pubblicazione sugli store è dell'utente. Team di sviluppo `5WA8KG2G2W`, bundle `it.vittorioscocca.KidBox` (+ 4 estensioni: AutoFill, ControlsExtension, NotificationService, ShareExtension) |
| Android | `KidBoxAndroid/` | **repo git separato** (`vittorioscocca/KidBoxAndroid`). Claude compila (`/porting-android`, JBR di Android Studio via `JAVA_HOME`) e committa; versione e pubblicazione sono dell'utente. Package `it.vittorioscocca.kidbox` |

Dopo un deploy delle funzioni: warning ed errori recenti con
`gcloud logging read … severity>=WARNING`, e job pianificati `ENABLED` (vedi
`/deploy-functions`).

## Cloud Functions: segreti e identità

**Secret Manager** (progetto `kidbox-42cd7`; nomi, mai valori):

| Segreto | Usato da | Note |
|---|---|---|
| `ANTHROPIC_API_KEY` | funzioni AI, chat della landing, Notizie | `defineSecret` in `functions/` |
| `GOOGLE_PLACES_API_KEY` | `searchTravelDestinations`, `searchTravelPlaces`, `getTravelPlaceDetails` | dal 01/12/2026 chiave **solo server** «Places server (Functions)», limitata a `places.googleapis.com`; mai nei client (versione 1 = la vecchia chiave condivisa con Android) |
| `ALEXA_SKILL_ID` | skill Alexa | `defineSecret` |
| ~~`GEMINI_API_KEY`~~ | **cancellato il 01/12/2026** insieme alla chiave «Gemini API Key» e all'API `generativelanguage` (disattivata) | nessun codice la usava da quando `analyzeLogs` è stata spenta; quella funzione aveva ancora il segreto collegato in produzione, staccato prima di cancellarlo |
| `GOOGLE_PLAY_SERVICE_ACCOUNT` | presente in Secret Manager; nel codice non trovo una `defineSecret` con questo nome | da verificare: la validazione ricevute Play usa il service account `play-purchase-validator` |

- Aggiornare un segreto: `npx firebase-tools functions:secrets:set NOME`
  (chiede il valore in modo interattivo, lo fa l'utente) e poi redeploy
  delle funzioni che lo usano.
- Leggerne i nomi: `gcloud secrets list --project kidbox-42cd7`.
- **Mai** stampare il valore di un segreto in chat o nei log.

**Service account del progetto** (verificati con `gcloud iam service-accounts list`):

| Service account | A cosa serve |
|---|---|
| `kidbox-42cd7@appspot.gserviceaccount.com` | identità di runtime di default delle funzioni |
| `firebase-adminsdk-fbsvc@kidbox-42cd7.iam.gserviceaccount.com` | Admin SDK di Firebase |
| `report-snapshotter@kidbox-42cd7.iam.gserviceaccount.com` | creato il 07/11/2026: esegue `reportSnapshotStoreDaily` (snapshot di Play e billing su Firestore). Ruoli: `datastore.user`, `bigquery.jobUser`, lettore del dataset `billing_export` (ACL del dataset, non IAM di progetto), `tokenCreator` su `play-purchase-validator`. Il service agent di Scheduler ha `tokenCreator` su di lui |
| `play-purchase-validator@kidbox-42cd7.iam.gserviceaccount.com` | validazione ricevute Play; lo si **impersona** (scope `androidpublisher`) per leggere e modificare abbonamenti e scheda Play |
| `ga4-reader@kidbox-42cd7.iam.gserviceaccount.com` | lettura di GA4 e Search Console (scope `analytics.readonly`, `webmasters.readonly`). Dal 07/11/2026 ha anche `roles/datastore.user` perché la funzione `reportSnapshotDaily` gira come lui e scrive su Firestore (`reportSnapshots`). Il service agent di Cloud Scheduler ha `roles/iam.serviceAccountTokenCreator` su di lui (concesso il 07/11/2026): senza, il job `reportSnapshotDaily` fallisce con codice 7 |
| `52613538008-compute@developer.gserviceaccount.com`, `ais-gemini-key-…` | di default o legati a una chiave Gemini; non usati dal lavoro quotidiano |

Per impersonare serve `roles/iam.serviceAccountTokenCreator` **sul service
account** (Owner non basta), già concesso all'utente:

    gcloud auth print-access-token --impersonate-service-account=<SA> --scopes=<scope>

Nessun file JSON di service account esiste né deve esistere.

## Firebase (app e configurazione)

- File di configurazione nel repo, **tracciati da git**: iOS
  `KidBox/KidBox/Support/Firebase/GoogleService-Info.plist`, Android
  `KidBoxAndroid/app/google-services.json`. Contengono identificativi
  pubblici delle app, non segreti.
- Chiavi Android locali: `KidBoxAndroid/local.properties` (non tracciato)
  con `MAPS_API_KEY`. Senza, la build Android si ferma con un messaggio chiaro.
  È la «Chiave API 4» della console Google Cloud e finisce **nell'APK**,
  quindi chiunque può estrarla: dal 01/12/2026 vale solo per
  `it.vittorioscocca.kidbox` con le tre SHA-1 registrate in Firebase (debug di
  questo Mac + le due firme di caricamento e Play) e solo per Maps SDK for
  Android. Fino a quel giorno era la stessa chiave del server, senza
  restrizioni d'app, e apriva Places, Routes e Geocoding a chi la estraeva.
  **Una firma nuova** (keystore nuovo, altro Mac) → mappe bianche finché la
  sua SHA-1 non si aggiunge alla chiave (`gcloud services api-keys update
  … --allowed-application=sha1_fingerprint=…,package_name=it.vittorioscocca.kidbox`,
  ripetendo anche le tre esistenti: il flag sostituisce l'elenco).
  Una funzione Android che volesse Places va fatta passare dal server, non
  aprendo Places su questa chiave.
- App Check attivo sui quattro client, enforcement spento (cancello in
  `/app-check`).
- Cancellazioni su Firestore: solo `scripts/firestore-delete-doc.js`
  (`CLAUDE.md`).
- Accesso ai dati per i controlli: token utente `gcloud` più header
  `x-goog-user-project: kidbox-42cd7`, REST di Firestore e Identity Toolkit.

## Apple

| Cosa | Dettaglio |
|---|---|
| Account | Apple Developer, team `5WA8KG2G2W` |
| App KidBox | ID App Store Connect `6761055375` (iPhone, iPad, Mac) |
| API App Store Connect | chiave «KidBox Report Admin», Key ID `5XN458397C`, Issuer `2deae1f9-70dc-49b6-b792-083e481811d3`, ruolo **Admin**. Il `.p8` sta nel Portachiavi, voce `asc-api-key` (base64): presente il 21/10/2026. Apple non la rida: se si perde si rigenera dal sito |
| Cosa può fare Claude via API | note «Novità» (`scripts/asc-whatsnew.js`), testo promozionale, abbonamenti e loro localizzazioni, lettura di report e stati. **Non** crea né invia in revisione le versioni, **non** pubblica |
| Gruppo abbonamenti | `kidbox_premium` 21994693 (mensili e annuali, vedi `/abbonamenti-store`) |
| Firma e distribuzione | Xcode Cloud; certificati e profili non sono accessibili a Claude |

## Google Play

| Cosa | Dettaglio |
|---|---|
| App | `it.vittorioscocca.kidbox` |
| Come si entra via API | impersonando `play-purchase-validator` (già collegato in Play Console), scope `androidpublisher`. **Può** leggere e modificare abbonamenti e scheda (anche en-US, testi lunghi e brevi). **Non può** creare release né pubblicare |
| Trappola | il commit di una modifica di scheda richiede `Content-Length: 0` esplicito, altrimenti la risposta è vuota e la modifica si perde senza errore. Salvare la scheda mentre una release è in revisione la aggiunge a quella revisione |
| Statistiche | **Il bucket `gs://pubsite_prod_rev_…/stats/` non viene più scritto dal 13/09/2026**: le installazioni arrivano da un export scaricato a mano in `internal/play-export/` (ultimo: 02/11/2026; procedura nel README lì). Crash e ANR (freschi) e recensioni dalla Play Developer Reporting API / Android Publisher API |
| Pubblicazione | l'utente, da Play Console o Android Studio. La chiave di firma/caricamento **non è nel repo né accessibile a Claude** |

## Google Ads (nuovo, 15-21/10/2026)

- Account `868-406-1522` («Vittorio Scocca»), aperto con
  `ing.vittorioscocca@gmail.com`. Collegato a GA4 il 15/10/2026.
- Conversione importata: `family_created` (KidBox Android), categoria
  «Registrazione», principale.
- **Claude non ha accesso diretto**: nessun token sviluppatore dell'API di
  Google Ads. Si lavora con gli screenshot dell'utente e si leggono spesa e
  clic dai dati di GA4. Budget, pause, pagamento e nuove campagne restano
  dell'utente.
- Nello stesso account c'è una campagna in pausa («Morgana Music Club») che
  non è di KidBox: non riattivarla.
- Campagna di KidBox: «KidBox Android Italia ott 2026», scommessa 10 del
  registro.

## Meta

Account pubblicitario `act_26185514281057282`, token di lettura nel
Portachiavi (`meta-ads-token`). Dettagli e come rigenerarlo in
`analytics-accessi.md`. Le campagne sono ferme dal 03/10/2026.

## GitHub e push

- Remoti HTTPS: `github.com/vittorioscocca/KidBox` e
  `github.com/vittorioscocca/KidBoxAndroid`.
- **Il push da qui non funziona**: nel Portachiavi manca la password internet
  di github.com che `git-credential-osxkeychain` cerca. La voce che l'utente
  indica come token è di SourceTree («SourceTree (Access Key) for
  github.com») e contiene un valore che GitHub rifiuta. Non cercare altre
  credenziali.
- Il push lo fa l'utente (SourceTree, Android Studio, o Terminale con un token
  personale la prima volta). Un push su `main` del repo principale avvia
  Xcode Cloud: solo quando l'utente lo dice.

## Strumenti collegati alla sessione

| Strumento | Account | Note |
|---|---|---|
| Gmail (connettore) | `passboxcontact@gmail.com` | leggere, creare bozze, inviare. **Inviare solo con l'ok esplicito dell'utente.** Le mail partono da questo indirizzo, diverso da quello di firma |
| Artifact (cruscotto) | account dell'utente | `https://claude.ai/artifact/UVf8RrK61zVSeu2Cj1GGzJ`: `read`, poi publish con `url`; mai `force` |
| Task pianificati | `~/.claude/scheduled-tasks/` | `kidbox-ga4-daily` (report, solo su richiesta: rimanda a `/report-giornaliero`), `kidbox-ticket-triage`, `kidbox-gc-in-policy`, `kidbox-promemoria-avviso-prova`, più verifiche e promemoria una tantum (`kidbox-verifica-scommessa-9`, `kidbox-ricontrollo-regressioni-0110`, `meta-spesa-per-paese-0211`, `promemoria-chiave-byteplus-0212`, `asl-report`) |

## Cosa Claude NON può fare

- Pubblicare su App Store o Google Play, creare release, scrivere la versione
  Android, firmare le app.
- Inserire credenziali, carte, password o codici di verifica.
- Creare account o accettare condizioni.
- Fare il push su GitHub da questa macchina.
- Entrare in Google Ads, nella console Amazon (Alexa), in Meta Business o in
  Play Console da sola: si guida l'utente con gli screenshot.

## Se qualcosa smette di funzionare

1. `gcloud auth list` e `npx firebase-tools login:list`: l'utente è
   ancora quello giusto?
2. Un 403 su un'API di Google con un service account: manca
   `serviceAccountTokenCreator` o l'API non è abilitata sul progetto.
3. Un 401 di App Store Connect è quasi sempre transitorio: riprovare con un
   token fresco prima di rigenerare la chiave (`/release-client`).
4. Il token Meta non risponde: vedi «Rigenerare» in `analytics-accessi.md`.
5. Macchina nuova: `gcloud auth login` e `firebase login` con l'utente Owner,
   rifare le tre voci del Portachiavi (`asc-api-key`, `meta-ads-token`,
   `anthropic-admin-key`), controllare `tokenCreator` sui due service account
   e `local.properties` di Android.
