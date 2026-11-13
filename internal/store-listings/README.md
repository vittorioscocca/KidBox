# Testi delle schede store

Copia dei testi pubblicati su App Store Connect e Google Play, così le
descrizioni stanno sotto controllo di versione e si diffano. Limite: 4000
caratteri per descrizione (entrambi gli store), 80 per la breve di Play,
55 per la descrizione di un abbonamento su App Store.

| File | Dove | Stato (15/09/2026) |
|---|---|---|
| `appstore-ios-*.txt` | App Store, versione iOS | applicati alla 2.2.8 «Waiting for Review» |
| `appstore-mac-*.txt` | App Store, versione macOS | **da applicare alla prossima versione Mac**: 2.2.8 era in revisione e 2.2.4 live, entrambe bloccate |
| `play-*.txt` | Google Play, scheda per lingua | applicati (it-IT aggiornata; en-US, fr-FR, es-ES create) |

Le versioni Mac differiscono dalle iOS solo in coda (righe EULA/Privacy) e
per l'assenza della frase Alexa in italiano.

Descrizioni brevi Play (dal 29/09/2026: «insieme» al posto di «in un'unica
app», perché l'app vale quando entra il secondo familiare; niente prezzi né
promozioni come «gratis» o la prova Pro, che le regole di Play sui testi
della scheda non ammettono):
- `it-IT`: Organizza la famiglia insieme: agenda, spesa, salute, spese e documenti
- `en-US`: Organize your family together: shared calendar, shopping, health and documents
- `fr-FR`: Organisez la famille ensemble : agenda, courses, santé et documents partagés
- `es-ES`: Organiza la familia juntos: agenda, compra, salud, gastos y documentos

Prima: «KidBox: salute, agenda, spese e documenti della tua famiglia in un'unica
app.» (e traduzioni). Il commit dell'edit Play va fatto con un corpo vuoto
esplicito (`Content-Length: 0`): senza, la risposta arriva vuota e l'edit si
perde.

Per applicare via API: script usa-e-getta di questa sessione (`asc-apply.js`),
autenticazione come `scripts/appstore-daily-report.js` (chiave nel Portachiavi)
e, per Play, il service account `play-purchase-validator` impersonato con scope
`androidpublisher` (ha il permesso di gestire la scheda dal 15/09/2026).
Una descrizione si può modificare solo su una versione in «Prepare for
Submission» o «Waiting for Review»; le localizzazioni degli abbonamenti già
approvate (ACTIVE) non si toccano via API.

## Note «Novità» (whatsNew) per versione

Testi per versione in `appstore-whatsnew-<versione>.txt` (iOS) e
`appstore-mac-whatsnew-<versione>.txt` (Mac, che cumula quando una versione iOS
è saltata su Mac), più `play-whatsnew-<versione>.txt` per Google Play (limite
500 caratteri per lingua, formato `<it-IT>…</it-IT>` da incollare nella console).

Su App Store Connect si applicano con lo script riutilizzabile:

    node scripts/asc-whatsnew.js --platform IOS --version 2.3.1 \
         --file internal/store-listings/appstore-whatsnew-2.3.1.txt --apply

(senza `--apply` mostra attuale/nuovo e non scrive). Stessa autenticazione del
report giornaliero. Applicate il 20/09/2026 su iOS 2.3.1 e Mac 2.3.1, entrambe
in «Prepare for Submission».
Applicate il 30/09/2026 su iOS 2.3.7 e Mac 2.3.7 (Mac cumulata: note 2.3.7 in
testa, sotto quelle della 2.3.6 che su Mac non è uscita). Play 2.4.3 in
`play-whatsnew-2.4.3.txt`, da incollare nella console.
Applicate il 04/10/2026 su iOS 2.4.0 e Mac 2.4.0 (barra in basso, Notizie,
notizie salvate, assistente unico, carte di pagamento; sul Mac le Notizie
nella barra laterale e Touch ID al posto di Face ID). Play 2.4.7 in
`play-whatsnew-2.4.7.txt`, da incollare nella console.
Play 2.5.0 (77) in `play-whatsnew-2.5.0.txt`, da incollare nella console, 5 punti sotto i 500 caratteri per lingua: ricerca globale e nelle sezioni, link dell'assistente, scarpe da corsa (Health Connect), avviso dopo «Chiedi a…». Esclusa la riga sulla cura chiusa altrove, per stare nel limite: la modifica c'è nel codice.
Applicate il 21/10/2026 su iOS 2.4.2 e Mac 2.4.2 (in `PREPARE_FOR_SUBMISSION`, note
vuote prima): «Cerca in KidBox» dalla lente in Home e barre nelle sezioni (to-do,
calendario, spese, documenti), link dell'assistente alla voce citata, scarpe da
corsa nel Piano Fitness, avviso dopo «Chiedi a…», notifiche delle dosi annullate a
cura finita. Il Mac non ha la lente globale né le scarpe (Apple Salute); le
due frasi su cura finita e link dell'assistente sono scritte per Mac senza averle
provate su Mac. Play: nessuna nota 2.4.2 per questa versione in `play-whatsnew-2.4.2.txt`
(è di un'altra versione Android: non toccata).
Applicate il 05/10/2026 su iOS 2.4.1 e Mac 2.4.1 (tetto mensile dei messaggi
AI, contatore nella chat dell'assistente, avviso a mese finito, assistente più
efficiente). Play 2.4.8 in `play-whatsnew-2.4.8.txt` (versione più corta: il
francese lungo superava i 500 caratteri), da incollare nella console. Lo stesso
giorno le descrizioni dell'app (iOS, Mac, Play) hanno il tetto mensile tra
parentesi, «(100/mese)»: la frase lunga portava quattro schede oltre i 4.000
caratteri; nel Mac francese le etichette dei link sono accorciate.

**Testo promozionale App Store** (170 caratteri, 4 lingue) in
`appstore-promo.txt`. Si cambia senza revisione, ma **una versione nuova nasce
col testo vuoto**: va scritto sulla versione in vendita e anche su quella in
preparazione o in revisione. Il 07/10/2026 era vuoto ovunque (quello del 29/09
si era perso coi cambi di versione); riscritto su iOS 2.4.1, Mac 2.4.0 e Mac
2.4.1 (in revisione), con la prova che si attiva dall'app.

## Screenshot degli store (iOS, 6,9")

`screenshots/final/<it|en|es|fr>/01-home.png` … `05-assistant.png` (home con richiesta,
calendario, to-do, spese, assistente): 1320×2868, nello stile del set già in vendita
(sfondo arancione, titolo nero molto grande, telefono con isola disegnata). Le schermate grezze sono in `raw/`, la
composizione è `screenshots/compose.py` (didascalie nel dizionario in testa).
Come si rifanno: build di sviluppo nel simulatore iPhone 17 Pro Max con
`-KBDemoSeed -KBDemoReset -KBDemoLang <lingua> -KBDemoHero screenshots/famiglia.jpg
-AppleLanguages "(<lingua>)"`: famiglia inventata, nessun login, nessun dato vero.
Orologio 9:41 con `xcrun simctl status_bar … override`. Build ad-hoc firmata
(`CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=NO`), altrimenti manca l'App Group;
serve anche `Library/Application Support` nel container del gruppo. Regole di
Apple sulle immagini: niente prezzi, URL, altre piattaforme né riconoscimenti.
Per l'assistente serve `defaults write … kb_ai_is_enabled -bool true` nel simulatore.
**Non ancora caricati su App Store Connect.**

## Immagine «Intestazione e risultati di ricerca» (5244×2950)

`screenshots/header/<it|en|es|fr>/header.png`, generata da `screenshots/compose-header.py`
(titolo «KidBox, l'agente della tua famiglia», due telefoni inclinati, tutto vicino al
centro per la zona sicura). **Da caricare a mano**: in ASC → pagina prodotto → «Intestazione
e risultati di ricerca» → «Carica», una per lingua; Apple consiglia la stessa risorsa per
intestazione e ricerca. L'API non lo permette ancora per noi: la relazione `placements`
della localizzazione esiste (`appAssetLibraryPlacements`, tipi `PRODUCT_PAGE_HEADER_ASSET`
e `APP_STORE_SEARCH_RESULTS_ASSET`) ma non è documentata come caricare il file.

**Risultati di ricerca: la scheda ritaglia molto** (misurato il 06/11/2026 su uno screenshot dell'App Store
sul telefono). Della 5244×2950 si vede solo un 3:2 di circa x 1570–3670 e y 450–1850: centrato in
orizzontale ma **non** in verticale. Per questo `header/` (iPhone) e `header-duo/` sono un gruppo compatto
(titolo + dispositivi) fra x 1700 e 3550 intorno a y 1150, senza sottotitolo (nella scheda starebbe sotto i
7 pt). Prima, con il testo a x 560 e i dispositivi fino a 4850, la scheda tagliava «KidBox,» e il Duo aperto.
Dopo ogni modifica simulare il ritaglio (`crop((1573,450,3675,1854))`) prima di caricare.

**Intestazione della pagina prodotto** (diversa da quella della ricerca): `screenshots/header-pagina/<lingua>/header.png`.
L'anteprima di ASC ritaglia i lati e copre il fondo con la scheda dell'app, quindi testo e telefoni
stanno in un gruppo più piccolo verso il centro. Si caricano in «Intestazione»; in «Risultati della
ricerca» restano quelle di `header/` (a figura intera, che lì vanno bene).

## Descrizioni App Store (iOS e Mac)

Si generano da una sola struttura con `python3 internal/store-listings/genera-descrizioni.py`
(scrive `appstore-ios-<lingua>.txt` e `appstore-mac-<lingua>.txt`, max 4000 caratteri) e si
scrivono su App Store Connect con `node scripts/asc-descrizione.js --version X.Y.Z [--platform MAC_OS] --apply`
(solo su versioni in preparazione o in attesa di verifica, **non in revisione**). Riscritte il
22/10/2026: apertura sulla richiesta «Chi prende Marco giovedì?» e sull'agente di famiglia,
Notizie, ricerca, piano annuale e prova Pro; tolta la frase sugli antibiotici. Sul Mac mancano la
lente di ricerca e la scorciatoia fotocamera. **Non ancora applicate**: la 2.4.2 iOS era già
IN_REVIEW e il Mac pure; vanno sulla prossima versione. Da verificare per il Mac: i calendari del
telefono in sola lettura.

Il 23/10/2026 le descrizioni **iOS** hanno l'apertura «Altre app ricordano te. KidBox ricorda la
famiglia» e il blocco «Si accorge prima di te (Pro e Max)» sugli avvisi proattivi, più «avvisi
proattivi» nella riga del Pro. Il generatore ha ora le frasi `{{iOS||Mac}}`: sul Mac gli avvisi non
sono stati provati, quindi le descrizioni Mac restano identiche. Da applicare sulla **2.4.3**
(`PREPARE_FOR_SUBMISSION`): la 2.4.2 è già `READY_FOR_DISTRIBUTION` e non contiene gli avvisi.
Novità della 2.4.3 in `appstore-whatsnew-2.4.3.txt`.
Applicate il 23/10/2026 sulla iOS 2.4.3 (`PREPARE_FOR_SUBMISSION`): descrizione e Novità in quattro lingue, rilette dopo la scrittura. Mac non toccato.

Applicate il 13/11/2026 su **iOS 2.5.1 e Mac 2.5.1**, entrambe in
`PREPARE_FOR_SUBMISSION` e con le note vuote prima della scrittura; rilette
dopo (`già uguale` su tutte e quattro le lingue). La 2.5.0 era
`READY_FOR_DISTRIBUTION` su **entrambe** le piattaforme, quindi è uscita e il
Mac **non cumula**: le note coprono solo le modifiche dopo la 2.5.0.
Contenuto: vista Calendario delle cure, liste di Salute più pulite (ricerca che
si rivela, via il pulsante in fondo), modifica rapida dei to-do e scheda con le
icone, storico del piano fitness che resta e arriva all'assistente, Lavoro
nella barra laterale con il riquadro Fitness nella Home. Il widget è solo nelle
note iOS: il pulsante «aggiorna» è stato corretto e provato su iOS, non su Mac.
Esclusi di proposito: cifratura delle sezioni (dietro flag, accesa solo su una
famiglia di prova in Debug) e token di debug App Check (sviluppo).
**Play: nessuna nota 2.5.1 da questa release** — Android è avanti di suo
(`play-whatsnew-2.6.1.txt`), le versioni non si corrispondono.


Il 26/10/2026 sulla iOS 2.4.4 (`PREPARE_FOR_SUBMISSION`, build 157): blocco Documenti della
descrizione iOS riscritto sullo smistamento dal «+» dell'assistente (bolletta → Casa, referto →
visita, analisi → esame, ricetta → cura); per stare nei 4000 caratteri lo spagnolo e il francese
sono più corti. Mac invariato (`{{iOS||Mac}}`). Novità 2.4.4 con due punti nuovi in testa
(documenti, farmacie di turno). Descrizione e Novità applicate e rilette. Play: note in
`play-whatsnew-2.5.5.txt` da incollare; il numero di versione è provvisorio. Riscritte lo stesso
giorno col porting Android dello smistamento documenti (commit Android 87f151f): documenti in testa,
farmacie, storico fitness; la riga sugli avvisi è uscita per stare nei 500 caratteri. Landing e chat
del sito dicono ancora «presto su Android»: da cambiare quando la build è in vendita.

**2.4.9 (08/11/2026)**: note «Novità» applicate su iOS e Mac 2.4.9 (`PREPARE_FOR_SUBMISSION`, vuote prima):
widget, Handoff con le bozze, spesa per reparti, riga veloce, to-do per lista e «To-do completati»,
titolo «Spesa» non più «Expense» (solo EN/ES/FR). Il Mac senza widget. Descrizioni applicate sulla
stessa versione: blocco «Widget e Handoff» (Mac: solo «Handoff») e reparti nella spesa; per far
posto su iOS accorciati documenti e ricerca e tolta la riga sulla fotocamera dal Centro di Controllo.
Sul Mac c'era il testo **iOS** (lente, fotocamera, avvisi proattivi): ora c'è quello Mac del generatore.
