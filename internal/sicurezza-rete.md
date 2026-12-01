# Sicurezza di rete: OWASP ASVS 5.0 e MASVS 2.1

Stato al 01/12/2026. Copre solo **rete e connessioni**. ASVS e MASVS sono
liste di requisiti per un audit, non protocolli: questa pagina dice, per ogni
requisito pertinente, se KidBox lo soddisfa, chi lo garantisce e con quale prova.

Fonti lette per questa pagina: ASVS 5.0.0 (capitoli V12, V3.3–3.7, V4.1/4.4,
V13.2, 1.3.6, 15.3.2) dal tag `v5.0.0` del repo OWASP/ASVS; MASVS 2.1.0
(`controls/MASVS-NETWORK-1.md`, `-2.md` dal repo OWASP/masvs); guida Android
«Security with network protocols» per il pinning.

## Come si adattano a KidBox

KidBox non ha un server suo. Ci sono:

| Pezzo | Chi gestisce TLS, certificati, rete |
|---|---|
| Firestore, Storage, Auth, FCM | Google (`*.googleapis.com`) |
| Cloud Functions v2 (Cloud Run) | Google per l'ingresso; **noi** per le richieste che le funzioni fanno in uscita |
| Landing, web app, console | Firebase Hosting (TLS e certificati Google); **noi** per gli header (`firebase.json`) |
| iOS, Android | **noi**: cosa accetta il client |

Quindi molti requisiti «del server» (versioni TLS, cifrari, certificati,
comunicazione interna fra servizi) sono **della piattaforma**: non si
configurano, si verificano. Il lavoro nostro sta in tre posti: gli header dei
siti, i client mobili, e le funzioni che scaricano URL scelti dagli utenti.

Non esistono WebSocket nostri (4.4.x): Firestore usa i suoi canali gRPC/HTTPS.
Non esistono cookie di sessione nostri (3.3.x): Firebase Auth tiene il token in
IndexedDB, non in cookie.

## Requisiti e stato

Legenda: ✅ soddisfatto · 🟦 garantito dalla piattaforma · ⚠️ residuo accettato · ⏳ da decidere

### V12 Comunicazione sicura

| Req. | Liv. | Stato | Prova |
|---|---|---|---|
| 12.1.1 solo TLS 1.2+ | L1 | ✅ Hosting · ⚠️ googleapis/Functions | Prova `openssl s_client` 30/11: `kidboxapp.com` e `app.` rifiutano TLS 1.0/1.1 («protocol version»); `firestore.googleapis.com` e `*.cloudfunctions.net` li accettano ancora. È il front end di Google, non configurabile. Mitigazione: **i nostri client non li negoziano mai** (ATS iOS vuole TLS 1.2+, Android moderno idem, browser idem) |
| 12.1.2 cifrari raccomandati | L2 | 🟦 | Google Front End; negoziazione osservata TLS 1.3 |
| 12.1.3 mTLS | L2 | n/a | non usiamo certificati client |
| 12.2.1 TLS verso l'esterno, niente fallback in chiaro | L1 | ✅ | http→https con 301 su Hosting, 302 su Functions (provato); client: vedi MASVS |
| 12.2.2 certificati pubblici | L1 | 🟦 | Google Trust Services |
| 12.3.1 TLS in ingresso e in uscita | L2 | ✅ con eccezione | Le funzioni chiamano Anthropic, Places, Google API solo in https. **Eccezione voluta**: calendari iscritti e pagine delle farmacie accettano anche `http://` perché sono contenuti pubblici scelti dall'utente (siti di scuole e ASL ancora in chiaro); il contenuto non è riservato e passa dal filtro SSRF |
| 12.3.2 i client TLS verificano il certificato | L2 | ✅ | Nessuna verifica disattivata in nessun client. Unica `rejectUnauthorized: false` in `functions/pharmacies/fetch.js`, solo per **leggere** l'indirizzo dell'intermedio mancante (AIA); il download vero verifica sempre la catena fino a una radice di sistema |
| 12.3.3–12.3.5 comunicazione interna | L2–L3 | 🟦 | Funzioni → Firestore/Storage via Admin SDK su TLS, autenticazione col service account (token a vita breve) |
| 12.1.4 OCSP, 12.1.5 ECH | L3 | 🟦 | fuori dal nostro controllo |

### V3 Sicurezza del frontend web (header)

Configurati in `KidboxLanding/`, `KidboxWebApp/`, `KidboxConsole/firebase.json`,
verificati dal vivo con `curl -D -` il 30/11.

| Req. | Liv. | Landing | Web app | Console |
|---|---|---|---|---|
| 3.4.1 HSTS ≥1 anno + includeSubDomains | L1/L2 | ✅ | ✅ | ✅ (web.app è già in preload) |
| 3.4.2 CORS su allowlist | L1 | ✅ | — | — |
| 3.4.3 CSP con object-src/base-uri 'none' | L2 | ✅ (dal 01/12) | ✅ | ✅ |
| 3.4.4 nosniff | L2 | ✅ | ✅ | ✅ |
| 3.4.5 Referrer-Policy | L2 | ✅ | ✅ | ✅ |
| 3.4.6 frame-ancestors | L2 | ✅ | ✅ | ✅ (`'none'`) |
| 3.4.7 report CSP | L3 | ⏳ | ⏳ | ⏳ |
| 3.4.8 COOP | L3 | ⏳ | ✅ | ✅ |
| 3.7.4 preload HSTS | L3 | ⏳ | ⏳ | 🟦 |

Note:
- **CORS** (`requestPublic`, `inviteLandingPing`, `landingPing`): fino al 30/11
  l'allowlist di produzione conteneva `http://localhost:5050`. Ora quell'origine
  esiste solo con `FUNCTIONS_EMULATOR=true`. Provato con una preflight: risponde
  `access-control-allow-origin` a `https://kidboxapp.com` e a localhost no.
  Le callable (`onCall`) non usano CORS da noi: le chiama l'SDK con il token.
- **CSP della landing** (dal 01/12/2026): `script-src 'self'` + l'hash
  sha256 di ciascuno dei 7 script inline distinti (uno, il selettore di tema, è
  su 464 pagine) + `www.googletagmanager.com` e `connect.facebook.net` per GA4 e
  Meta Pixel dopo il consenso. Niente `unsafe-inline`, `unsafe-eval`, handler
  `on*=` o URL `javascript:`. Gli hash li scrive `KidboxLanding/scripts/build_csp.py`
  (lanciato da `build_blog.py` e `build_tools.py`; `--check` prima di un
  deploy fatto a mano): se uno script inline cambia senza rigenerare, il
  browser lo blocca in silenzio. `connect-src`, `img-src` e `style-src` restano
  liberi di proposito (chat, Firestore della pagina d'invito, font e immagini
  di terzi): il requisito chiede la difesa contro l'esecuzione di script.
  Prova del 01/12 con l'emulatore Hosting: home IT/EN, guida, scarica, app,
  `/r`, `/join`, un articolo, gli strumenti senza violazioni, GA4 e Pixel
  caricati dopo «Accetta tutto», uno script iniettato bloccato; in produzione
  header presente e nessuna violazione su home e guida.
- **Permissions-Policy** (non è un requisito ASVS, ma chiude le API non usate):
  web app permette solo a sé fotocamera, microfono e posizione (chat, Posizione);
  landing e console le negano.
- **includeSubDomains**: i sottodomini noti (`www`, `app`) sono tutti su
  Firebase Hosting in https; la posta (MX su IONOS) non passa da HTTP. Se un
  giorno si aggiunge un sottodominio, deve nascere in https.
- **COOP** (dal 01/12/2026): `same-origin-allow-popups` su web app e console.
  Il login è a popup (`signInWithPopup` per Google, Apple, Facebook): con
  `same-origin` il popup perderebbe il collegamento con la pagina e il login
  resterebbe appeso; `same-origin-allow-popups` lo conserva (login Google e
  Apple provati a mano dall'utente il 01/12/2026: funzionano). Se un giorno il
  login si blocca dopo aver scelto l'account, è il primo sospetto: si toglie
  l'header da `firebase.json` e si ripubblica.
- **Preload HSTS**: non acceso di proposito, è quasi irreversibile (mesi per
  uscire dalla lista dei browser).

### Richieste in uscita dalle funzioni (SSRF, allowlist, redirect)

| Req. | Liv. | Stato |
|---|---|---|
| 1.3.6 SSRF: allowlist di protocolli, domini, porte | L2 | ✅ (con un'eccezione voluta) |
| 13.2.4 / 13.2.5 allowlist delle destinazioni | L2 | ✅ |
| 15.3.2 niente redirect non voluti | L2 | ✅ |
| 13.1.1 comunicazioni esterne documentate | L2 | ✅ (sotto) |

Destinazioni **fisse** (codice): `api.anthropic.com`, `places.googleapis.com`,
API Google (GA4, Search Console, Play, Billing, Monitoring), metadata server
per il token del service account (`reportSnapshots.js`, `landingStats.js`),
catena di certificati Alexa solo da `https://s3.amazonaws.com/echo.api/`
(`alexa.js` → `isValidCertChainUrl`).

Destinazioni **scelte dagli utenti**: calendari iscritti (`calendarFeeds.js`)
e pagine delle farmacie (`pharmacies/fetch.js`). Qui una allowlist di domini è
impossibile per costruzione: qualunque scuola o ASL ha il suo. Al suo posto,
in `functions/netGuard.js`:

1. solo `http`/`https`, niente credenziali nell'URL;
2. **denylist degli indirizzi**: loopback, reti private, link-local (il
   metadata server), CGNAT, multicast, e gli stessi nascosti negli IPv6
   (IPv4-mapped, NAT64, 6to4, Teredo). **Falla chiusa il 30/11/2026**: Node
   riscrive `[::ffff:169.254.169.254]` in `::ffff:a9fe:a9fe` e il vecchio
   controllo cercava il punto decimale, quindi lo lasciava passare;
3. **controllo alla connessione** (`safeLookup` come `lookup` dell'agente
   HTTP): prima si controllava il DNS e poi la libreria risolveva di nuovo, il
   che lasciava aperto il DNS rebinding. Ora il filtro guarda l'IP che il
   socket usa davvero;
4. redirect seguiti a mano e ricontrollati uno per uno (max 3); il recupero
   dell'intermedio TLS non segue redirect;
5. 5–8 MB e 15 secondi al massimo, tre tentativi con attesa.

Prova: `node --test functions/netGuard.test.js` (comprende un rebinding
simulato: il DNS risponde pubblico al controllo e loopback alla connessione, e
il server locale non riceve nulla). Prova dal vivo il 30/11: un calendario
Google e una pagina ministeriale si scaricano come prima, `[::ffff:169.254.169.254]`
risponde `private_address`.

Seconda cintura, propria del serverless: le funzioni non hanno connettore VPC
(le reti private non portano a niente di nostro) e il metadata server risponde
solo con l'header `Metadata-Flavor: Google`, che sui download degli utenti non
mandiamo mai.

**Firma delle richieste Alexa** (`alexa.js` → `loadSigningKey`, dal
01/12/2026): oltre a SAN, date e concatenamento firma per firma, la catena è
**ancorata alle radici di sistema** (`anchorChain` su `tls.rootCertificates`):
si risale dalla foglia e ci si ferma al primo anello firmato da una radice.
La catena di Amazon porta «Amazon Root CA 1» firmata da Starfield, non
autofirmata, quindi confrontare l'ultimo certificato con le radici avrebbe
rifiutato anche le richieste buone. Prova: `node --test functions/alexaCert.test.js`
(catena vera `echo-api-cert-12`, falso autofirmato con lo stesso SAN, intermedio
tolto, foglia scaduta). Prova dal vivo il 01/12 su un Echo: la catena
`echo-api-cert-EUAmazon-prod-…` si ancora ad Amazon Root CA 1 al livello 1 (riga
di log «catena certificati ancorata», una per URL ogni ora). Se un giorno la
skill risponde «problema con la risposta» e il log dice «non ancorata», Amazon ha
cambiato radice: si guarda quale prima di toccare il codice.

## MASVS 2.1 (iOS e Android)

**MASVS-NETWORK-1** — «l'app protegge tutto il traffico secondo le pratiche
correnti». ✅

- **iOS**: App Transport Security con i default, **nessuna eccezione** in
  nessun `Info.plist` né nel progetto (cercato `NSAppTransportSecurity`,
  `NSAllowsArbitraryLoads`, `NSExceptionDomains`: zero). Nessuna gestione
  manuale di `URLAuthenticationChallenge`/`SecTrust`. Gli ultimi tre link
  `http://maps.apple.com` (chat, viaggi) sono passati a https il 30/11; erano
  aperture dell'app Mappe, non traffico, ma un audit li segnala.
- **Android**: `targetSdk 36`, quindi in chiaro vietato e CA dell'utente non
  fidate già per default. Dal 30/11 lo dice anche
  `res/xml/network_security_config.xml` (`cleartextTrafficPermitted="false"`,
  solo CA di sistema), referenziato dal manifest: non cambia nulla a runtime,
  ma un audit lo legge e una libreria non lo riapre in silenzio. Nessun
  `X509TrustManager`, `HostnameVerifier` o `onReceivedSslError` su misura.
  Le WebView della guida partono da `https://kidboxapp.com/guide.html`; su
  Android i link della pagina si aprono nella stessa WebView (JavaScript acceso),
  sempre sotto le regole sopra: niente http. Restringerle al dominio della
  landing è un tema MASVS-PLATFORM, non di rete.
- Gli SDK Firebase gestiscono TLS da sé e verificano i certificati.

**MASVS-NETWORK-2** — «pinning per tutti gli endpoint sotto il controllo dello
sviluppatore». **Deciso di non farlo.**

- Gli endpoint non sono «sotto il nostro controllo»: sono Firestore, Storage,
  Auth e Functions di Google, che ruotano certificati e chiavi senza preavviso.
  Un pin sbagliato rende l'app un mattone finché non esce una release e gli
  utenti non aggiornano.
- La guida ufficiale Android dice che il pinning **non è raccomandato** per le
  app Android, proprio per questo motivo.
- MASVS-NETWORK-2 appartiene al profilo L2 (app ad alto rischio, es. bancarie).
  La protezione che conta per KidBox contro l'intercettazione è già altrove: i
  dati sensibili (documenti, note, password, chat, sezioni `secure`) sono
  **cifrati con la chiave di famiglia prima di lasciare il telefono** (skill
  `/cifratura`), quindi un'intercettazione TLS riuscita vedrebbe testo cifrato.
- Da riconsiderare solo se un giorno si avesse un dominio API nostro (es.
  `api.kidboxapp.com`) con chiavi gestite da noi.

## Cosa resta aperto, in ordine di valore

1. Preload HSTS di `kidboxapp.com` (3.7.4): solo quando si è sicuri che nessun
   sottodominio futuro nascerà in http.

Scartato il 01/12/2026: **endpoint di report CSP** (3.4.7). La rottura che
segnalerebbe (uno script inline cambiato senza rigenerare l'hash) la ferma già
`build_csp.py --check` prima del deploy; la landing non ha login né dati
dell'utente; e i report arrivano in gran parte dalle estensioni del browser,
cioè rumore, con in più una funzione pubblica senza autenticazione da tenere.

## Oltre la rete: altri controlli del 01/12/2026

Stessa logica: requisito, stato, prova. Il dettaglio operativo sta dove indicato.

| Tema | Stato | Dove |
|---|---|---|
| Chiavi Google nei client (MASVS-STORAGE/ASVS 13.3) | ✅ La chiave Maps nell'APK vale solo per `it.vittorioscocca.kidbox` + 3 SHA-1 e solo per Maps SDK Android; Places ha una chiave solo server (segreto v2). Prima era la stessa chiave, senza restrizioni d'app, e apriva Places/Routes a chi la estraeva dall'APK | `internal/accessi.md` |
| Dipendenze delle funzioni (ASVS 15.2) | ✅ zero vulnerabilità (anche negli strumenti di sviluppo) dal 01/12, con `firebase-admin` 14. La 14 non ha più `admin.firestore()`, `admin.messaging()` ecc.: il backend usa solo gli import modulari (`getFirestore`, `FieldValue`… da `firebase-admin/firestore`). Tolto `firebase-functions-test`, mai usato e fermo alla 13 | memoria «Dipendenze backend», `/deploy-functions` |
| Landing ed enforcement App Check su Firestore | ✅ la landing non chiama più Firestore dal browser: listino da `/api/plans` | `/app-check`, `internal/plans-source-of-truth.md` |
| Regola sulle password (ASVS 6.2.1, ≥ 8) | ⚠️ lasciata com'è per scelta: serve Identity Platform, irreversibile. Oggi vale il minimo di Firebase, 6 | — |
| Chiavi non usate | ✅ «Gemini API Key», segreto `GEMINI_API_KEY` e API `generativelanguage` cancellati/disattivata il 01/12. Il monitoraggio mostrava 81 tentativi in 30 giorni di chiamare Gemini con le chiavi Firebase pubbliche (browser, iOS, Android) e con quella Maps, tutti 403: qualcuno prova le chiavi estratte dai client, e le restrizioni per API reggono. Ogni chiave nuova nasce con le restrizioni per API | `internal/accessi.md` |
| Dati sensibili nei log (MASVS-STORAGE-2) | ✅ dal 01/12 (vedi sotto) | `KBLog.swift`, `KBLog.kt` |
| Schermate sensibili (MASVS-PLATFORM-3) | ✅ dal 01/12: Password, carte di pagamento e documenti del Wallet. iOS `.kbPrivacyCover()` copre la schermata nel multitasking e durante la registrazione dello schermo (gli screenshot su iOS non si possono impedire); Android `SecureWindow()` (`FLAG_SECURE`, con contatore: passando da una schermata protetta all'altra la vecchia non toglie il flag alla nuova) blocca screenshot, registrazione e anteprima nelle recenti. Una schermata sensibile nuova va aggiunta a mano | `KBPrivacyCover.swift`, `ui/components/SecureWindow.kt` |
| Chiave di famiglia sul telefono (MASVS-STORAGE-1) | ✅ iOS Portachiavi (sincronizzato iCloud, voluto); Android Keystore + EncryptedSharedPreferences, Block Store per il recupero | `/cifratura` |
| Domini autorizzati di Firebase Auth | ✅ dal 01/12 `localhost` non c'è più: restano `kidboxapp.com`, `app.kidboxapp.com` e i domini Firebase (`kidbox-42cd7.firebaseapp.com`, `kidbox-42cd7.web.app`, `kidbox-webapp.web.app`). Con `localhost` qualunque pagina aperta in locale poteva avviare il login Google/Apple/Facebook sul nostro progetto. Costo: dalla web app o dalla console avviate in locale quei tre accessi non funzionano più (email/password e gli emulatori sì); per provarli si usa `app.kidboxapp.com`, o si rimette `localhost` per il tempo della prova da Authentication → Impostazioni → Domini autorizzati | console Firebase |
| Backup | ✅ Android `allowBackup=false`; iOS: la cache dei documenti contiene solo testo cifrato, il decifrato va solo in file temporanei | `DocumentLocalCache.swift` |

**Log.** Il file di log dei client va nel backup e, a ogni crash, sale su
Firestore in `crash_reports` senza chiedere. Fino al 01/12/2026 conteneva
titoli di documenti (anche medici) e spese con gli importi, nomi di membri e
della famiglia, il testo condiviso verso KidBox, il **testo trascritto dei
vocali** (Android), il sito su cui l'autocompilazione apriva le password
(Android), URL di Storage col token e nomi di file scelti dall'utente: una
strada laterale che scavalcava la cifratura di famiglia. Ora:
- nessun titolo, nome, testo o importo nei messaggi; file e URL passano da
  `kbLogName` / `KBLog.fileKind` (iOS) e `KBLog.fileKind` / `KBLog.urlKind`
  (Android): estensione per i file, schema e host per gli URL;
- il livello debug in Release non va nel file (iOS) né da nessuna parte
  (Android).
Arriva agli utenti con le prossime build. I `crash_reports` già sul server
(10, tutti iOS, maggio–luglio 2026) contengono nomi di membri, URL col token e
nomi di file: cancellati il 01/12/2026 con `scripts/firestore-delete-doc.js`
(erano tutti dell'account interno). `cleanupResolvedCases` non tocca
`crash_reports` (lavora su `cases`): se tornassero log sensibili, la pulizia è
a mano.
