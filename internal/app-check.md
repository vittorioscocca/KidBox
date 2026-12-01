# App Check — stato, cancello e accensione

Stato al **20/09/2026**: l'enforcement è **spento ovunque**, e `enforceAppCheck`
non compare in nessuna function. Il codice nei client c'è da agosto; quello che
manca è la **condizione** per accenderlo.

**Il 20/09/2026 è caduto l'ostacolo principale**: Android non superava
l'attestazione per un'impronta SHA-256 mancante in Firebase, non per un difetto
dell'app (sezione «Risolto» più sotto). Da quel momento il cancello non dipende
più da una pubblicazione.

Misura del cancello, in qualunque momento:

    node scripts/appcheck-daily-report.js

## Dove siamo

Misurato il **20/09/2026 alle 12:00**, finestra 7 giorni, **prima** del fix:

| Servizio | Richieste | Valide | Non valide |
|---|---|---|---|
| Firestore | 129.296 | **13%** | 87% |
| Storage | 645 | 33% | 67% |
| Auth | 346 | 22% | 78% |

Tra le valide comparivano solo `ios` e `web`; Android in nessun servizio.

Alle **13:12**, un quarto d'ora dopo il fix, finestra di un'ora: Firestore al
**31%** di valide, Storage al 35%, e `android` presente tra le valide con 214
richieste e **zero** non valide. La quota continuerà a salire mano a mano che i
device Android rinnovano il token (TTL circa un'ora), **senza alcuna release**.

La lettura aggiornata si ottiene sempre dallo script; i numeri qui sopra sono un
segnaposto storico, non una fonte.

**Come si legge l'etichetta `security`** (è la sola che conta; `result` dice
solo se la richiesta è stata servita, e a enforcement spento è sempre `ALLOW`):

- `VALID` — token presente e accettato;
- `INVALID` — **token presente e rifiutato**: attestazione fallita. È il caso
  grave, perché con l'enforcement acceso queste richieste verrebbero negate;
- `MISSING_*` — nessun token (client vecchio, origine sconosciuta). Sono 475 su
  130.000: il problema non è che manchi il token, è che venga **respinto**.

Le richieste rifiutate hanno `app_id = UNKNOWN`, quindi la metrica non dice da
quale app arrivino. **L'indizio utile è l'opposto: quali piattaforme compaiono
tra le VALID** — le valide portano l'`app_id`, quindi basta una sola richiesta
valida per provare che una piattaforma attesta. È questa asimmetria che rende la
verifica rapida.

## Il cancello

Si accende **solo** quando, insieme:

1. le richieste valide su **Firestore ≥ 90%** per **7 giorni consecutivi**;
2. **tutte e tre le piattaforme** (ios, android, web) compaiono tra le VALID.

Lo script stampa il verdetto da sé. Non accendere «tanto per provare»: a
enforcement acceso una richiesta `INVALID` non è un avviso, è un'app che non
funziona. Il 13/08/2026 il traffico verificato era 0%.

## Risolto il 20/09/2026: l'impronta SHA-256 mancante

Android presentava un token e se lo vedeva rifiutare (`403 App attestation
failed` dal 30/08/2026). La catena vera, letta in `adb logcat` su una build
release installata da Play:

    requestIntegrityToken(… cloudProjectNumber=52613538008)
    Integrity key attestation record generated successfully
    requestIntegrityToken() finished for it.vittorioscocca.kidbox
    W StorageUtil: Error getting App Check token; using placeholder token
                   instead. Error: 403 body: App attestation failed.

Cioè: **Play Integrity produce il token regolarmente sul device**, ed è
**Firebase** a rifiutarlo. Poi l'SDK allega un **token segnaposto** — ed è da lì
che venivano le ~112.000 richieste `INVALID` al giorno con `app_id = UNKNOWN`.

**Causa:** lo SHA-256 della chiave di **App Signing** di Play non era fra le
impronte registrate nel progetto Firebase. Play Integrity include nel verdetto
il digest del certificato di firma; App Check lo confronta con le impronte
registrate e, non trovandolo, rifiuta.

**Come si è trovata** (ripetibile): estrarre il certificato dell'APK installato
da Play e confrontarlo con le impronte del progetto.

    adb shell pm path it.vittorioscocca.kidbox
    adb pull <base.apk> && apksigner verify --print-certs base.apk
    curl -H "Authorization: Bearer $(gcloud auth print-access-token)" \
         -H "x-goog-user-project: kidbox-42cd7" \
         "https://firebase.googleapis.com/v1beta1/projects/kidbox-42cd7/androidApps/<appId>/sha"

**La regola generale, che è il vero lascito di questa diagnosi:** App Check con
Play Integrity vuole lo **SHA-256 della chiave di App Signing** — non lo SHA-1,
e non la chiave di **upload**. È il motivo per cui la verifica «riga per riga»
dell'08/09/2026 non l'aveva visto: guardava lo SHA-1, che era ed è corretto.
Le impronte registrate erano cinque (tre SHA-1, due SHA-256) e nessuna delle due
SHA-256 era quella giusta.

**Conseguenza sulla pianificazione:** era una configurazione di progetto, non un
difetto dell'app. **Non serve pubblicare nulla**: ogni Android già installato
ricomincia ad attestare al rinnovo del token. Il cancello non dipende
dall'adozione di una release.

Verificato lo stesso giorno: log pulito su processo fresco (il nostro
`AppCheckTokenCache` impone 30 minuti di cooldown dopo un fallimento duro,
quindi la riprova va fatta dopo un force-stop, non aspettando), e `android` tra
le VALID nella metrica quindici minuti dopo.

## L'ordine di accensione (non negoziabile)

1. ✅ Codice nei client — fatto su iOS, Android, web app e console.
2. ✅ App registrate in console (Android → Play Integrity, iOS → App Attest).
3. ✅ App pubblicate.
4. **Osservare la quota di valide salire** mentre gli utenti aggiornano.
5. **Solo a cancello superato**: accendere l'enforcement **un prodotto per
   volta** dalla console Firebase, partendo da quello meno critico (Storage),
   guardando il report dopo ognuno; **per ultime** le Functions, con
   `enforceAppCheck: true` nel codice e un deploy.

**Rollback:** per i prodotti Firebase si spegne dalla console e ha effetto
subito. Per le Functions no: `enforceAppCheck` è nel codice, quindi tornare
indietro richiede un **redeploy** — motivo in più per farle per ultime.

## I due presidi che rendono l'accensione sopravvivibile

1. **`SyncCenter.verifyRevocation(familyId:)` su iOS.** Prima esisteva questa
   catena: `PERMISSION_DENIED` → `handleFamilyAccessLost` → `currentUserRevoked`
   → `FamilyLeaveService.leaveFamily` → **`.delete()` del documento membro su
   Firestore**. Con l'enforcement acceso, un utente con attestazione fallita
   sarebbe stato **rimosso davvero dalla famiglia**, con perdita di dati reale.
   Ora la revoca si verifica leggendo **dal server** `members/{uid}` (documento
   con regola propria, leggibile anche quando il resto della famiglia non lo è)
   e solo `.confirmed` autorizza il wipe: **assenza di prove non è prova**.
   ⚠️ E una lezione dentro la lezione: la prima stesura metteva un controllo sul
   token App Check *prima* della domanda vera, e così non arrivava mai a farla —
   una revoca autentica non veniva più riconosciuta. **Una sola domanda, niente
   cancelli davanti.**
2. **`KidBoxShareExtension` coperta** (08/09/2026): `ShareViewController`
   chiamava `FirebaseApp.configure()` senza installare App Check e scrive note
   su Firestore. Con l'enforcement acceso, condividere una nota dentro KidBox da
   un'altra app si sarebbe rotto. Da confermare che la release **in store**
   contenga la correzione prima di accendere.

## Cosa resta fuori da App Check, di proposito

L'endpoint Alexa (lo chiama Amazon, non un nostro client: al suo posto valgono
la firma e altri tre controlli), la landing degli inviti e la chat della landing
(pagine statiche senza login: lì il tetto è il budget e il rate limit). Non sono
buchi da tappare accendendo l'enforcement: non passerebbero comunque da lì.

## 23/09/2026 — la guarigione in corso, e la media che la nasconde

Report a 7 giorni: Firestore **40%**, Storage 52%, Auth (`identitytoolkit`)
**36%**. Letti così sembrano fermi. Letti **giorno per giorno** raccontano il
contrario — è la coda del fix SHA-256 del 20/09, che si propaga al ritmo con cui
i device rinnovano il token:

| | 19/09 | 20/09 | 21/09 | 22/09 | 23/09 |
|---|---|---|---|---|---|
| Firestore | 14% | 29% | 48% | 70% | **82%** |
| Auth | 16% | 30% | 42% | 57% | **100%** (17 req) |

**La regola che ne esce, valida oltre questo episodio:** la percentuale mostrata
in console è una **media della finestra**; dopo un fix resta bassa per giorni
mentre il dato di oggi è già sano. Prima di aprire un'indagine su una riga
bassa, guardare l'andamento giornaliero. E attenzione ai volumi: Auth fa decine
di richieste al giorno contro le decine di migliaia di Firestore, quindi la sua
percentuale è rumorosa e il 100% di oggi è su 17 richieste. **Il cancello resta
Firestore.** Verdetto dello script: ancora ⛔️, 0 giorni su 8 sopra soglia.

Tutte e tre le piattaforme compaiono tra le VALID (ios 23.639, android 23.583,
web 3.191): la seconda condizione del cancello è soddisfatta, manca solo la
prima. Le INVALID restano su `app_id = UNKNOWN`, come da asimmetria nota.

## 23/09/2026 — «Google Identity for iOS» (0%): catena diversa, lasciato fuori

La riga sotto **Other Google APIs** in console è `oauth2.googleapis.com`: le
chiamate dell'SDK **GoogleSignIn-iOS** (9.1.0 in SPM). **13 richieste in 7
giorni, tutte `MISSING_OUTDATED_CLIENT`** — nessun token, non un token
rifiutato. Non è un guasto e non è un errore di configurazione.

GoogleSignIn-iOS ha una catena App Check **sua, indipendente da Firebase**: il
provider installato in `AppCheckInstaller.swift` copre gli SDK Firebase e non lo
tocca. Verificato nel sorgente del checkout SPM: `GIDSignIn.m:822` allega il
token (come `client_assertion`, *limited use*, da `GIDAppCheck
appCheckUsingAppAttestProvider`) **solo se** è stato chiamato
`GIDSignIn.sharedInstance.configure(completion:)` — oppure
`configureDebugProvider(withAPIKey:completion:)` per debug/simulatore. Nel
progetto non viene mai chiamato: in `FirebaseGoogleAuthService.swift:53` si
imposta solo `.configuration`, che è il client ID e un'altra cosa.

**Deciso di NON accenderla**, per tre motivi in ordine di peso:

1. App Check protegge solo **in enforcement**; in monitoraggio quel token
   sposterebbe un numero in dashboard e basta.
2. **L'enforcement lì non potrà mai essere completo**: tutto il blocco è dentro
   `#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST`, quindi la build **Mac Catalyst
   resta scoperta per costruzione** e quella riga non raggiungerà il 90%.
3. `configure` mette una chiamata di rete (con loader a tempo) **dentro il
   login**, cioè nel funnel invito→primo membro. Non rompe nulla — se il token
   fallisce il flusso prosegue — ma è latenza dove non serve.

**Quando rimetterla in agenda:** se compare traffico anomalo sul client OAuth
Google (è quello il rischio che copre: usare il client ID per generare sign-in
da fuori l'app), oppure al momento di accendere l'enforcement, per decidere se
escluderla in modo definitivo.

⚠️ **All'accensione, escludere questa riga.** E se un giorno si facesse: la
chiamata va in `AppDelegate` accanto ad `AppCheckInstaller.install()`, doppio
ramo debug/produzione (in simulatore App Attest non esiste: serve il debug
provider con la web API key, da xcconfig e non nel sorgente), iOS 14+.

## 22/10/2026 — il calo al 34% sono i simulatori iOS, non gli utenti

Firestore giorno per giorno: 70% (20/10) → 55% (21/10) → **34%** (22/10, 32.903
richieste). Scomposto per ora e per piattaforma:

- le VALID **Android** restano dove erano (8–10 mila al giorno): Play Integrity
  sta bene, e il codice Android di App Check non cambia dal 19/09;
- le **INVALID** passano da 3–5 mila a 21.589 al giorno, e salgono **solo nelle
  ore delle sessioni di sviluppo iOS** (21/10 14–18, 22/10 10–18 e 20–22: gli
  orari dei commit su ricerca, demo per gli screenshot, Duo, iPad, chat). Di
  notte restano a 30–140 l'ora, come prima.

**Causa:** su iOS `AppCheckInstaller` usa `AppCheckDebugProviderFactory` in
DEBUG e nel Simulatore, e l'app iOS in Firebase ha **zero debug token
registrati** (Android ne ha due, gli Xiaomi). Ogni simulatore genera e conserva
un token suo (`GACAppCheckDebugToken` nelle preferenze dell'app): il 21–22/10 ne
erano attivi **sei diversi** (iPhone 17 Pro Max, iPhone 18 Pro, iPad Pro 11 e
13, KB Demo Duo, KB Demo iPad 13), tutti rifiutati → INVALID con `app_id =
UNKNOWN`. Lo stesso vale per un iPhone vero con una build lanciata da Xcode.

**Cosa NON è:** né le build in revisione (girano in Release, con App Attest) né
un guasto dei client in store. L'enforcement è `UNENFORCED` su tutti i servizi,
quindi nessun utente ne ha risentito.

**La lezione:** una giornata di lavoro sui simulatori iOS sposta il cancello di
decine di punti. Prima di leggere un calo, guardare se le INVALID seguono le
ore di sviluppo; e con l'enforcement acceso il Simulatore smetterebbe di
funzionare finché il suo token non è registrato (Firebase → App Check → app
iOS → Gestisci token di debug).

Resta aperto, ed è un'altra cosa: un fondo di 3–5 mila INVALID al giorno anche
nei giorni senza sviluppo iOS, che da solo tiene il cancello sotto il 90%.

## 10/11/2026 — il fondo non è il mio Simulatore, e non si sta chiudendo

Misura a 7 giorni: Firestore **71%** (432.840 richieste, 124.451 INVALID),
Storage 58%, Auth 74%, `oauth2` 0% (13 richieste, la riga esclusa per
costruzione). **Giorni sopra soglia: 0 su 8.** Tra le VALID compaiono tutte e
tre le piattaforme — android 212.890, ios 86.918, web 9.676 — quindi la
**seconda** condizione del cancello è soddisfatta e lo è da settembre: manca
solo la prima.

**Smentita la spiegazione comoda.** Il 22/10 il calo era stato attribuito ai
debug token dei simulatori iOS, e restava aperta la voce «un fondo di 3–5 mila
INVALID al giorno anche nei giorni senza sviluppo iOS». Bucketando le INVALID di
Firestore per **ora del giorno** su 7 giorni, quel fondo si vede ed è grande:

| | INVALID | per ora |
|---|---|---|
| 09–23 (ore di lavoro) | 95.156 | ~906 |
| 00–08 (notte) | 29.287 | ~465 |

Le ore di lavoro fanno il **doppio** delle INVALID della notte — i simulatori
esistono e si vedono (10:00 al 56%, 13:00 al 60%) — ma la **percentuale** resta
piatta tutto il giorno: **70–77% anche alle 3 di notte**. Se le INVALID fossero
solo le mie, di notte la quota sarebbe vicina al 100%. Non lo è: circa **4.200
INVALID per notte** arrivano da device di utenti veri. È quello il muro.

**L'attesa non sta funzionando.** Firestore era all'82% nel giorno del 23/09 e
al 70% il 20/10; oggi la mediana giornaliera è ~73%. In sette settimane il fondo
**non si è mosso**, e non si muoverà da sé: non è una coda da smaltire, è una
condizione in corso. Il cancello si apre solo trovando *che cosa* viene
rifiutato — non aspettando ancora.

**Prossimo passo, nell'ordine:** registrare i debug token dei simulatori iOS
(Firebase → App Check → app iOS → Gestisci token di debug). Serve comunque prima
dell'enforcement, altrimenti il Simulatore smette di funzionare; e togliendo il
rumore diurno rende il fondo misurabile pulito. Poi rimisurare: se la notte e il
giorno convergono sullo stesso valore, quel valore è il fondo vero da
diagnosticare.

**La riga «AI Logic» non ci riguarda.** La console annuncia che dal
**21/01/2027** App Check applicherà da sé le richieste di Firebase AI Logic.
KidBox non usa AI Logic: zero occorrenze di `FirebaseVertexAI`, `FirebaseAI`,
`vertexai` e `getAI(` in tutti e quattro i client — l'AI passa dai client alle
Cloud Functions e da lì a `api.anthropic.com`. Quella scadenza non tocca
l'applicazione.

**I due presidi, riverificati oggi.** `SyncCenter.verifyRevocation`
(`SyncCenter.swift:330`, nato il 10/09 in `8200ecb6`, quindi in store da un
pezzo: il repo è a 2.5.1/170) non ha più il pre-controllo sul token App Check —
è stato **tolto di proposito**, perché su Android mascherava le espulsioni vere;
se l'enforcement negasse tutto, è la lettura `source: .server` a fallire e a
tornare `.undetermined`, che non fa wipe. Gli altri due punti che emettono
`currentUserRevoked` (righe ~682 e ~823) partono da uno snapshot che *mostra* il
membro rimosso, e un rifiuto di App Check non produce snapshot ma
`PERMISSION_DENIED`: non sono raggiungibili da un'attestazione fallita.
`KidBox/KidBoxShareExtension/ShareViewController.swift:26` installa App Check
prima di `FirebaseApp.configure()`. Entrambi a posto.

### 10/11/2026 — i 5 token dei simulatori iOS sono registrati

Registrati dall'utente in console e verificati via API (`debugTokens` sull'app
iOS `1:52613538008:ios:932807334c01080b3df7ad`, prima **zero**, ora **cinque**):
`iPhone 17`, `iPhone 18 Pro`, `KB Demo 17 Pro 27.0`, `KB Demo iPad 13`,
`KB Demo Duo`. Estratti da `GACAppCheckDebugToken` nei plist dei container
(`~/Library/Developer/CoreSimulator/Devices/*/…/Preferences/it.vittorioscocca.KidBox.plist`).

⚠️ **Cambiano a ogni reinstallazione dell'app sul simulatore**: non è un lavoro
una volta per sempre. Se un calo diurno ricompare, la prima cosa da rifare è
questa estrazione e confrontarla con la lista registrata.

**Stato degli altri client:** Android ha 2 token (`Xiaomi Debug 2`,
`Xiaomi Debug Vittorio`), registrati a settembre e **mai verificati dopo**: se
il Xiaomi ha reinstallato la debug, sono scaduti e il device genera INVALID.
Da controllare col telefono collegato (`adb shell run-as` sulle SharedPreferences,
oppure il token stampato in logcat all'avvio). Web: 0 token, corretto — lì il
debug token sarebbe un bypass di progetto, vedi la nota sulla console admin.

**Letture API, per non ricercarle:** servono il token utente *e* l'header
`x-goog-user-project: kidbox-42cd7`, altrimenti la chiamata torna 403
`SERVICE_DISABLED` parlando di quota project — non è un permesso mancante.

    curl -sS -H "Authorization: Bearer $(gcloud auth print-access-token)" \
         -H "x-goog-user-project: kidbox-42cd7" \
      "https://firebaseappcheck.googleapis.com/v1/projects/kidbox-42cd7/apps/<APP_ID>/debugTokens"

**Prossima misura: dal 14/11**, per avere 3-4 giorni interi senza il rumore dei
simulatori. Se le ore di lavoro convergono sulla percentuale della notte
(~70-77%), quello è il fondo vero da diagnosticare e i simulatori erano solo
volume. Se invece sale tutto, il fondo era più piccolo di quanto stimato oggi.

### ⚠️ 10/11/2026 — i valori dei token di debug NON si leggono. Errore mio, da non ripetere

`debugTokens.list` restituisce `name`, `displayName`, `updateTime`, `etag` — **mai
il valore del token**: è write-only, si scrive alla creazione e non torna più
indietro.

**La trappola:** l'ultimo segmento di `name` è base64, e decodificandolo esce un
UUID perfettamente plausibile. **Non è il token.** È un identificatore casuale
della risorsa. Prova decisiva: ho creato un token con valore
`5440b28d-a117-4cb9-98e4-9807ed51f8ea` e la risorsa tornata decodifica in
`fbf4ffe2-c277-423a-b1f0-833ee432be10`.

Ci ho costruito sopra due verdetti sbagliati («il token registrato non
corrisponde al telefono», detto due volte) e un terzo non dimostrato («il
dialogo della console rigenera l'UUID quando lo apri»): tutti poggiavano su
quella decodifica, quindi **nessuno dei tre è sostenuto da prove**. Sono anche
stati cancellati due token di aprile/maggio sulla base dello stesso ragionamento
— plausibilmente scaduti davvero (l'app è stata reinstallata il 24/10), ma non
per il motivo che avevo dato.

**Come si verifica davvero**, in ordine di costo:

1. **Registrare il valore via API invece che dalla console**, così è noto per
   costruzione (`POST …/debugTokens` con `{"displayName":…, "token":…}`). È
   l'unico modo di *sapere* cosa c'è registrato.
2. **Leggere il segreto dal device** e confrontarlo con quello che si è scritto:
   su Android esce in logcat a ogni avvio
   (`DebugAppCheckProvider: Enter this debug secret …`), su iOS sta in
   `GACAppCheckDebugToken` nei plist del container del simulatore.
3. **La metrica**, ~25 minuti dopo una richiesta vera dal device: è l'unica
   prova end-to-end che il token sia accettato.

**Mai** dedurre lo stato di un token da un confronto di identificatori.

**Nota su Xiaomi/HyperOS:** `run-as <pkg>` legge ma **non scrive** — la cartella
dati risulta `Read-only file system` anche per l'uid dell'app. Allineare il
device al token della console scrivendo in `shared_prefs` non è praticabile lì;
va fatto il contrario, registrando via API il valore che il device ha già.

### ✅ 10/11/2026, 11:26 — il fondo era il Xiaomi. 98% in un'ora

Finestra di 1 ora dopo la registrazione del token del Xiaomi:

| | valore |
|---|---|
| Firestore | 2.616 richieste, **98% VALID** |
| INVALID | **42** |
| per app | android 1.106 · ios 1.090 · web 380, tutte VALID |

**Baseline della stessa fascia oraria** (media 7 giorni, bucket 11:00): **66%**,
con ~1.000 INVALID l'ora. Le INVALID sono scese del **~96%** togliendo di mezzo
**un solo telefono**.

**Conclusione: l'ipotesi del 10/11 mattina era sbagliata.** Avevo scritto che il
fondo notturno (~4.200 INVALID a notte, 70-77% anche alle 3) veniva da device di
utenti veri, perché i simulatori iOS di notte sono spenti. Il ragionamento
reggeva ma la premessa era incompleta: il Xiaomi è un telefono vero, acceso, con
listener, FCM e sync che girano **anche di notte** — ha la forma piatta sulle 24
ore che avevo attribuito agli utenti. Generava INVALID da ogni reinstallazione
della build debug successiva a maggio (i token registrati erano di aprile e
maggio).

**L'adozione reale tra gli utenti era già alta**: non erano loro a tenere chiuso
il cancello, ero io.

**Il cancello però NON è ancora superato**, e la finestra a 7 giorni dice ancora
**73%** perché contiene la settimana sporca. Servono **7 giorni consecutivi**
≥90%: il 10/11 è parziale (quasi tutto pre-fix), quindi il primo giorno pulito è
l'**11/11** e la serie si completa il **17/11**. Rimisurare il **18/11**.

Residuo da capire, ma non bloccante: **42 INVALID l'ora** (~1.000 al giorno,
~2%) di origine ignota. A quel livello non impedisce il 90%.

⚠️ **Lo script invitava ad accendere l'enforcement su un'ora di dati.** Con
`--hours` stampava «Cancello superato» perché `cancelloSuperato` guardava solo
la media della finestra e **non contava affatto i giorni consecutivi**.
Corretto (`fd94201c`): la modalità a ore è esclusa dal verdetto e la serie
consecutiva è calcolata e mostrata. Era esattamente il modo di accendere
l'enforcement su 2.616 richieste credendo di seguire la procedura.

## 11/11/2026 — la console admin non otteneva il token: mancava l'appId

Dalla console (`kidbox-42cd7.web.app`) lo scambio del token rispondeva **400 a
ogni tentativo**. Non era il dominio (la chiave «KidBox Web App Check» lo
autorizza già, insieme a `app.kidboxapp.com` e `kidbox-webapp.web.app`: si
legge con `gcloud recaptcha keys list --project kidbox-42cd7`). La
configurazione che la console salva nel browser ha solo `apiKey`, `projectId`
e `authDomain`: senza `appId` la richiesta andava a `apps/undefined`.
Corretto in `KidboxConsole/public/app.js` (`APP_CHECK_APP_ID`, l'appId della
web app): ora lo scambio risponde 200 e le richieste della console contano
come valide sotto l'app web. **Senza questo, l'enforcement avrebbe chiuso fuori
la console.** Da ricontrollare prima di accenderlo: Rete → `exchangeRecaptchaEnterpriseToken` = 200.

Stesso giorno, CSP sugli hosting di web app e console: App Check ha bisogno di
`www.google.com/recaptcha/`, `www.gstatic.com/recaptcha/` (script), di
`www.google.com` e `*.googleapis.com` (rete) e dell'iframe di `www.google.com`.
Se la quota di VALID del web scende dopo una modifica agli header, guardare lì.

## 12/11/2026 — token di debug fisso, per smettere di rincorrere i device

**Il problema.** Il provider di debug genera un UUID **per installazione** e lo
conserva. Ogni simulatore nuovo, ogni iPhone su cui si lancia da Xcode, ogni
emulatore e ogni cancellazione dati apre un buco che non si vede subito: si
scopre giorni dopo, come picco di `INVALID` in una metrica. Fra il 10 e il
12/11 è successo tre volte (il Xiaomi, poi i cinque simulatori, poi un iPhone
fisico con una build `Debug-iphoneos`).

**La soluzione.** Un solo token, registrato una volta su **entrambe** le app
(iOS e Android) come `DEV fisso [API]`, imposto dal codice a ogni avvio in
debug. Da lì in poi un device nuovo nasce già coperto.

Il valore **non sta nel repo**. Vive nel Portachiavi:

    security find-generic-password -a kidbox -s kidbox-appcheck-debug-token -w

**iOS.** `KidBox/KidBox/AppCheck.local.xcconfig` (in `.gitignore`) definisce
`APP_CHECK_DEBUG_TOKEN_LOCAL`. `Facebook.xcconfig` — che è la base
configuration del **progetto**, quindi vale per tutti i target, ShareExtension
compresa — lo include con `#include?` (opzionale: senza il file la build passa
lo stesso) e lo espone come `APP_CHECK_DEBUG_TOKEN`, **vuoto in Release**
perché un token di debug nel binario pubblicato sarebbe un bypass di App Check
per l'intero progetto. Arriva al runtime dalla chiave `KBAppCheckDebugToken` in
`Info.plist` (app ed estensione), e `AppCheckInstaller.applyFixedDebugTokenIfPresent()`
lo scrive in `UserDefaults` sotto **`GACAppCheckDebugToken`**, la chiave che
AppCheckCore legge davvero (`GACAppCheckDebugProvider.m`, `kDebugTokenUserDefaultsKey`).

Perché `UserDefaults` e non la variabile d'ambiente `AppCheckDebugToken` dello
schema, che pure avrebbe la priorità: la variabile vale **solo lanciando da
Xcode**. Un'app installata su un telefono e poi aperta dalla home — il caso che
ci è costato i picchi del 10/11 sera — non la vedrebbe.

**Android.** `APP_CHECK_DEBUG_TOKEN` in `local.properties` (già ignorato) →
`buildConfigField` **solo nel build type `debug`** → `AppCheckInstaller`
(variante debug) lo scrive nelle SharedPreferences
`com.google.firebase.appcheck.debug.store.<persistenceKey>`, chiave
`com.google.firebase.appcheck.debug.DEBUG_SECRET` (sorgente:
`StorageHelper.java` dell'SDK), **prima** di installare la factory e con
`commit()`, perché il provider legge alla prima richiesta di token.
`install()` ora prende un `Context`; la variante release ha la stessa firma e
lo ignora.

**Degrada in sicurezza** su entrambe: se il valore manca, si torna al
comportamento per device e la build passa lo stesso. Su Android viene loggato
un avviso che dice dove recuperarlo.

**Verificato end-to-end su entrambe** (12/11).

Android, Xiaomi: logcat `Token di debug App Check fisso applicato` →
`Enter this debug secret …: 09697FDF-…` (il token fisso, non più quello del
device) → `Successfully fetched AppCheck token`. SharedPreferences allineate.

iOS, simulatore iPhone 17: build riuscita, la chiave `KBAppCheckDebugToken`
risolta nell'Info.plist **dell'app e della ShareExtension** (prova che la
variabile a livello di progetto arriva anche all'estensione), e dopo un avvio
`GACAppCheckDebugToken` nelle preferenze del container è passata da
`1DE80649-…` (il token che quel simulatore si era generato) al token fisso.

**Da fare quando i device saranno passati al token fisso:** cancellare dalla
console i token per-device ormai inutili (i 5 `Sim … [API]` e
`Sim Xiaomi 2510DRA23E [API]`), lasciando solo `DEV fisso [API]`. Ogni token
registrato è un bypass in più: meno ce ne sono, meglio è.

### 12/11/2026 sera — l'iPhone di Antonella attesta, ma il fondo resta

Reinstallata la versione dell'App Store sul suo iPhone. Le VALID `ios` salgono
di ora in ora — 118 → 290 → **440** — ed è anche la **prima conferma che la
build di produzione supera davvero l'attestazione su un device reale**: finora
era solo un'assunzione, e il `403 App attestation failed` di agosto era su una
debug.

**Ma Firestore resta al 76%, con ~500 INVALID l'ora (~12.000 al giorno).** Non
era lei.

A questo punto **tutti i device di sviluppo noti sono puliti e verificati uno a
uno**: 5 simulatori iOS e il Xiaomi usano il token fisso, l'emulatore Android è
fermo da agosto, il Mac Catalyst non ha token. Restano due possibilità, e la
metrica non le distingue (le INVALID hanno `app_id = UNKNOWN`):

1. **Device di utenti veri** che non superano Play Integrity — il traffico è in
   larga parte Android, quindi è l'ipotesi col peso maggiore. Si verifica **da
   Play Console**, non da qui: le statistiche di Play Integrity dicono quante
   richieste falliscono il verdetto e perché (bootloader sbloccato, ROM non
   certificata, Play Services assenti o vecchi, APK non installato da Play).
2. **Un secondo iPhone fisico con una build debug.** In `iOS DeviceSupport`
   compaiono due device: `iPhone17,3` (ultimo 9/11) e `iPhone14,8` (27/10).
   Quello del 10/11 sera era di Antonella; l'altro va verificato.

**Da fare prima di dare la colpa agli utenti:** escludere il punto 2
(collegare l'altro iPhone, o controllare se ha una build di sviluppo
installata), poi aprire Play Console. Non cercare altro da Cloud Monitoring:
le etichette disponibili sono solo `app_id`, `result` e `security`, quindi di
qui la domanda «chi» non ha risposta.

## ⭐️ 12/11/2026 — la metrica che dice CHI fallisce (e gli utenti non c'entrano)

`verification_count` non distingue le piattaforme fra le rifiutate (`app_id =
UNKNOWN`). Ma esiste un'altra metrica che lo fa: **`serviceruntime.googleapis.com/api/request_count`
filtrata su `resource.labels.service="firebaseappcheck.googleapis.com"`**, che
conta gli **scambi di token** per metodo e codice di risposta — e il metodo dice
la piattaforma.

⚠️ `method` è un'etichetta della **risorsa**, non della metrica (le etichette
metrica sono solo `response_code`, `response_code_class`, `protocol`,
`grpc_status_code`). Raggruppare su `metric.labels.method` restituisce `?` per
tutto.

**7 giorni (5-12/11):**

| Metodo | 200 | rifiutate |
|---|---|---|
| `ExchangePlayIntegrityToken` (Android reale) | 2.636 | **16** (0,6%) |
| `ExchangeAppAttestAssertion` (iOS reale) | 172 | **0** |
| `ExchangeDebugToken` (sviluppo) | 33 | **1.348** (98%) |
| `ExchangeRecaptchaEnterpriseToken` (web) | 146 | **180 × 400** (55%) |

**Gli utenti veri non sono il problema: attestano al 99,4% su Android e al 100%
su iOS.** Il fondo che tiene chiuso il cancello è **traffico di sviluppo** più
il **web rotto**. Tre giorni di sospetti sugli utenti erano mal riposti, e
questa metrica lo avrebbe detto il primo giorno.

**Risolta anche la contraddizione vecchia di due mesi** fra la nota dell'08/09
(«scambio fallito → nessun token → MISSING») e quella del 22/10 («token di
debug non registrato → INVALID»). Vince la seconda, e il motivo si legge nel
logcat Android: `LocalRequestInterceptor: Error getting App Check token; using
placeholder token instead`. **Quando lo scambio fallisce il client non parte
senza token: ne allega uno segnaposto, che viene respinto.** Per questo poche
decine di scambi falliti bastano a produrre migliaia di richieste `INVALID`: un
solo client che fallisce lo scambio marchia come non valide *tutte* le sue
richieste finché non riesce a rinnovare.

**Due cose restano aperte:**

1. **Un client di sviluppo ancora scoperto:** 8 rifiuti `ExchangeDebugToken`
   nelle ultime 3 ore, con tutti i device noti ormai sul token fisso. Candidati
   non ancora esclusi: un secondo iPhone fisico con una build debug (in
   `iOS DeviceSupport` ci sono `iPhone17,3` e `iPhone14,8`), la build
   Mac Catalyst, e **la web app in locale** — che in `import.meta.env.DEV`
   imposta `FIREBASE_APPCHECK_DEBUG_TOKEN = true` e quindi passa anch'essa da
   `ExchangeDebugToken`, mentre l'app web ha **zero** token registrati.
2. **Il web fallisce più della metà degli scambi** (180 su 326, codice 400).
   Va capito **prima** dell'enforcement: con l'enforcement acceso quella quota
   di sessioni web smetterebbe di funzionare. Il 400 non è «attestazione
   rifiutata» ma richiesta malformata, quindi è un problema di
   configurazione/uso, non di punteggio reCAPTCHA.

### 13/11/2026 — i rifiuti quasi azzerati (ma NON c'era nessun giorno sopra soglia)

⚠️ **Correzione.** Avevo annunciato «90% il 13/11, primo giorno sopra soglia».
Falso: era la riga del **giorno in corso**, con 9.708 richieste contro le
~50.000 di una giornata intera — un quinto di giornata, per di più tutte ore
notturne. Due ore dopo era già **88%**, e i giorni sopra soglia erano **zero**.

**Lo script contribuiva all'errore**, contando il giorno in corso nella serie.
Corretto: il giorno corrente è escluso dal conteggio e marcato
`⏳ giorno in corso, non conta`. **Un giorno parziale non è un giorno.**

Andamento reale dei giorni **completi**: 76% (11/11) → 83% (12/11). In
miglioramento netto, ma il cancello non è ancora stato toccato nemmeno una
volta.

Rifiuti di scambio token, dopo il token fisso e i guard sui due client web:

| finestra | `ExchangeDebugToken` 403 | ritmo |
|---|---|---|
| prima dei fix | — | ~5,5/ora |
| ultime 36 ore | 56 | ~1,5/ora |
| ultime 12 ore | 4 | ~0,3/ora |
| ultime 4 ore | 1 | — |

Il web è rientrato: 1 solo 403 e 1 solo 400 in 36 ore (erano decine).

**Resta un residuo di circa un rifiuto ogni 3-4 ore**, da un client di sviluppo
non identificato — il ritmo lento suggerisce un'app in background che riprova
con backoff. Candidato principale non ancora escluso: il **secondo iPhone
fisico** con una build debug (`iPhone14,8` / `iPhone17,3` in
`iOS DeviceSupport`). Da verificare collegandolo.

⚠️ **Storage al 62% non va letto.** Sono **860 richieste in 7 giorni** (~120 al
giorno): una manciata di richieste muove la percentuale di dieci punti, ed è
per di più una media su una finestra che contiene ancora i giorni sporchi.
Il cancello si legge su Firestore, che ne fa ~50.000 al giorno. Vale il
corollario sui volumi già scritto sopra.

## ⭐️ 23/11/2026 — il fondo era il TTL di un'ora, non gli utenti e non noi

**Il 12% che non si chiudeva era il parametro più banale: `tokenTtl = 3600s`,
il default di Firebase, mai toccato su nessuna delle quattro app.**

Come ci si è arrivati, nell'ordine:

1. **Il cancello non si muoveva**: 88% di media, giorni fra 85% e 91%, mai 7 di
   fila. Non è mai stato raggiunto.
2. **Gli scambi rifiutati erano solo 51 in 7 giorni** (38 dei quali in una sola
   sessione di sviluppo, il 19/11 fra le 9 e le 14), contro **33.940** richieste
   Firestore INVALID. I conti non tornavano: non possono venire da lì.
3. **Un fallimento di RETE non compare fra gli scambi.** Il client non contatta
   il server, usa il segnaposto e la richiesta risulta INVALID: invisibile in
   `request_count`, visibile solo in `verification_count`. È la differenza fra
   «attestazione rifiutata» e «attestazione non tentata».
4. **Il pattern orario ha smentito i simulatori** (ipotesi dell'utente, e
   ragionevole): ore 09-19 **14.619** INVALID, ore 20-08 **19.342**. Le ore
   peggiori sono **23:00 (81%), 02:00 (81%), 01:00 (83%)**; le migliori
   **11:00 (95%), 15:00 (94%)**. È l'esatto contrario del profilo di sviluppo.
5. **I volumi di scambio dicevano che i device non rinnovano di continuo**:
   ~377 `ExchangePlayIntegrityToken` al giorno. Con TTL di un'ora un device
   attivo ne vorrebbe ~24: stanno rinnovando **su richiesta**, e ogni rinnovo è
   un'occasione di fallire — di notte, con la rete addormentata, la peggiore.

**Modifica applicata: `tokenTtl` da 3600s a 43200s (12 ore) su tutte e quattro
le configurazioni** (`appAttestConfig`, `deviceCheckConfig`,
`playIntegrityConfig`, `recaptchaEnterpriseConfig`), verificate rileggendole.
I rinnovi per device passano da ~24 a 2 al giorno: crollano le occasioni di
fallire. **Nessun deploy, nessuna release, reversibile all'istante.**

    curl -sS -X PATCH -H "Authorization: Bearer $(gcloud auth print-access-token)" \
      -H "x-goog-user-project: kidbox-42cd7" -H "Content-Type: application/json" \
      -d '{"tokenTtl":"43200s"}' \
      ".../projects/kidbox-42cd7/apps/<APP_ID>/<config>?updateMask=tokenTtl"

**Il compromesso, detto chiaro:** un token estratto da un dispositivo resta
spendibile 12 ore invece di una, e la revoca di un device ha effetto solo allo
scadere. Per il rischio che ci interessa — abuso scriptato di `askAI` — pesa
poco: serve comunque ri-attestare da un dispositivo vero due volte al giorno.

**Previsione falsificabile:** se la diagnosi è giusta, entro 24-48 ore le ore
notturne devono salire dal ~81-84% verso il 95% delle ore diurne, e la media
giornaliera sopra il 90%. **Se non succede, la causa è un'altra** e il passo
successivo è il client: rinnovo del token al ritorno in primo piano e al
ritorno della rete, su iOS e Android — che però costa una release su entrambe
e settimane di adozione, ed è giusto averlo tenuto come seconda mossa.

### Enforcement per famiglia su `askAI` (stesso giorno)

Deployato `functions/appCheckGate.js`: `askAI` nega la chiamata **solo** alle
famiglie elencate in `config/appCheck.enforcedFamilyIds`, le altre passano e
vengono soltanto loggate. Funziona con `enforceAppCheck: false` perché
`request.app` è già valorizzato solo quando l'attestazione è valida. Sta dopo
`assertFamilyMember` (familyId attendibile) e prima della quota (una chiamata
negata non scala messaggi). **Fail-open** se `config` non si legge.

Acceso su **Scocca Limato** (`7747FF89-BD7D-4474-8E9E-827C1F97ECE1`). Gli
interruttori di prodotto restano **spenti**: su Firestore negherebbero il sync
notturno alle famiglie vere.

## ✅ 30/11/2026 — la previsione sul TTL si è avverata. Era il TTL.

| | prima (17-23/11) | dopo (24-29/11) |
|---|---|---|
| Firestore giorno per giorno | 85 · 87 · 87 · 89 · 91 · 85 · 91 | **98 · 98 · 98 · 98 · 98 · 99** |
| INVALID in 7 giorni | 33.940 | **5.531** |
| Storage | 62-99% ballerino | **99%** |
| Auth | 97% su 62 richieste | 91% su 94 |

**Sei giorni consecutivi sopra soglia, ne servono sette.** Se il 30/11 regge,
la serie si completa e il cancello si apre da sé.

Due settimane spese a cercare *chi* sporcava i numeri, quando bastava chiedersi
*ogni quanto* i device devono ri-attestare. La diagnosi corretta è arrivata
solo dopo aver smesso di cercare un colpevole.

**Corretto anche il verdetto dello script**: con la media già sopra soglia
stampava «è al 98% di valide, serve ≥ 90%», una frase assurda che fa dubitare
dello strumento invece di spiegare. Ora distingue i due casi e dice che manca
la serie, non la percentuale.

### Il costo dell'enforcement sull'apertura dell'app, da mettere in conto

Oggi un token mancante **non costa nulla**: il client allega il segnaposto e la
richiesta passa. Con l'enforcement acceso quella stessa richiesta viene
**negata**, quindi all'avvio a freddo con token scaduto l'app deve completare
l'attestazione (Play Integrity o App Attest, round-trip vero) prima che la
prima lettura riesca.

Il TTL a 12 ore riduce la frequenza del caso — da ~24 occasioni al giorno a 2 —
ma non lo elimina: chi apre l'app una volta la mattina e una la sera ne incontra
circa una al giorno. Mitigazione già presente: entrambi i client leggono prima
dalla cache locale (Room / SwiftData + persistenza Firestore), quindi l'attesa
pesa sulla **freschezza**, non sulla comparsa dei contenuti. Da verificare sul
campo subito dopo aver acceso Storage, che è il prodotto meno critico.

Se l'attesa risultasse percepibile, le leve sono due: alzare ancora il TTL
(fino a 7 giorni) oppure anticipare il rinnovo nel client al ritorno in primo
piano, prima che parta il traffico.

## ✅ 01/12/2026 — serie completa, cancello aperto

Firestore giorno per giorno, 24-30/11: **98 · 98 · 98 · 98 · 98 · 99 · 98** —
sette giorni consecutivi sopra soglia (il 01/12 parziale, 97%, non conta).
Media 7 giorni 98% su 271.152 richieste, INVALID 5.287. Tutte e tre le
piattaforme fra le VALID: android 201.284, ios 48.763, web 16.078. Storage 99%
(229 richieste), Auth 92% (96 richieste: rumore). Il 30/11 ha fatto 64.068
richieste, il doppio del solito, e ha tenuto al 98%.

Presidi già riverificati (vedi sopra): a posto. **Niente acceso**: l'ordine
proposto all'utente è Storage → Firestore dopo qualche giorno → Authentication
→ Functions per ultime; la riga «Google Identity for iOS» va esclusa. Da fare
dopo Storage: prova dell'apertura a freddo dell'app.

### 01/12/2026 09:32 — Storage in ENFORCED

Acceso dall'utente in console; verificato via API
(`firebaseappcheck.googleapis.com/v1/projects/kidbox-42cd7/services`):
`firebasestorage.googleapis.com` → `ENFORCED`, `updateTime`
2026-12-01T08:32:02Z. Tutti gli altri servizi restano `UNENFORCED`. Da guardare:
`result=DENY` su Storage nel report dei prossimi giorni e l'apertura a freddo
provata dall'utente. Rollback: console → App Check → API → Storage → Non applicare.
