---
name: calendario
description: Calendario di KidBox — eventi e ricorrenze, promemoria degli eventi, calendari del telefono (EventKit / CalendarContract), calendari iscritti da link (feed ICS) e «Collega Google / Outlook». Usare quando si tocca il calendario su iOS, Android o web, quando l'utente dice «un evento compare tutti i giorni», «non vedo il mio Google Calendar», «il calendario della scuola non si aggiorna», «il promemoria dell'evento non suona», o prima di proporre un'integrazione con Google o Outlook.
---

## Quattro fonti di eventi, due regole diverse

| Fonte | Dove sta | Chi la vede | Si modifica? |
|---|---|---|---|
| Eventi KidBox | `families/{id}/calendarEvents` | la famiglia (visibilità per evento) | sì |
| Promemoria | to-do con `dueAt` in `families/{id}/todos` | la famiglia | sì, è un to-do |
| Calendari del telefono | EventKit (iOS) / CalendarContract (Android), mai su Firestore | solo chi ha quel telefono | no |
| Calendari iscritti | `families/{id}/calendarFeeds/{feedId}`, eventi **dentro** il documento | tutta la famiglia, anche web | no |

Le ultime due arrivano a schermo con lo stesso tipo (`DeviceCalendarEvent` su
iOS e Android, oggetti con `_feed` sul web): `feedId` valorizzato vuol dire
«iscritto». Da entrambe si esce solo con **«Copia in KidBox»**, che crea un
evento normale e indipendente. Un evento esterno già copiato non si disegna due
volte: il confronto è **per contenuto** (titolo normalizzato, minuto d'inizio,
tutto-il-giorno), così sparisce anche all'altro genitore che ha lo stesso evento
sul suo Google senza aver copiato niente.

File: iOS `Features/Calendar/` (`DeviceCalendarStore`, `CalendarFeedStore`,
`DeviceCalendarViews`, `KBEventOccurrence`); Android `data/devicecalendar`,
`data/calendarfeed`, `domain/calendar/EventRecurrence.kt`,
`ui/screens/calendar/DeviceCalendarUi.kt`; web `hooks/useCalendarFeeds.js`,
`calendarUtils.js`; server `functions/calendarFeeds.js`.

## Ricorrenze

- **Nessun client le espandeva fino al 26/09/2026.** Ora sì, con la stessa
  funzione sui tre client e gli stessi casi limite (test Android
  `EventRecurrenceTest`): ogni occorrenza è `inizio + n × passo` dall'inizio
  originale, mai dalla precedente (il 31 cade l'ultimo giorno dei mesi corti e
  torna al 31); orario da orologio attraverso l'ora legale; 29 febbraio → 28.
- **Le ripetizioni sono copie con lo stesso id della serie.** Servono a
  disegnare. Si modifica e si cancella **la serie** (`seriesOf` su Android,
  `occurrence.event` su iOS, `_series` sul web), mai la copia: si scriverebbero
  sulla serie le date di una ripetizione. Non esistono eccezioni per singola
  data: eliminare da una ripetizione chiede conferma e cancella tutto.
- **Si espande una finestra**, non la serie intera (non ha fine): l'anno del
  giorno guardato più qualche mese. La vista Anno calcola ogni anno quando la
  sua riga compare.
- **«Giornaliera» veniva letta come «dura tutta la giornata».** Quando le
  ricorrenze sono diventate visibili, 9 eventi su 189 (Pasqua, pranzi, un esame)
  sono comparsi ogni giorno. Corretti su Firestore con `updatedBy`
  «kidbox-maintenance» (`analytics.js` conta ogni update come attività di
  `updatedBy`); etichette ora «Non si ripete / Ogni giorno…». Se cambi le
  etichette, controlla con un audit che i valori salvati siano plausibili.

## Promemoria degli eventi

Sono del dispositivo che salva l'evento (vedi `/notifiche`). Su una serie si
arma la **prossima** ripetizione, non la prima (su una serie già iniziata non
suonava mai). iOS: le prossime 3 come notifiche singole, registro
`KBDeviceReminderLedger` (`calendarEvent:<id>`) e riarmo al rientro in app;
niente trigger `repeats`, seguono il calendario e non la serie. Android: una
sola, e il ricevitore arma la successiva quando suona (`rearmAfterFire`).

## Calendari del telefono

- **Sola lettura, niente server.** La sincronizzazione con Google, iCloud o
  Outlook la fa il sistema; KidBox rilegge su `EKEventStoreChanged` /
  `ContentObserver`. Le preferenze (interruttore, calendari nascosti — si
  salvano i nascosti, così un account nuovo compare da solo) sono del
  dispositivo.
- **Android, due trappole di `CalendarContract`:** gli eventi tutto-il-giorno
  sono a mezzanotte **UTC** (vanno riportati alla mezzanotte locale della stessa
  data) e la fine è **esclusa** (nelle mappe per giorno togliere un
  millisecondo). E su Xiaomi/MIUI i calendari locali hanno per nome una chiave
  (`calendar_displayname_local`, `account_name_local`): `readableName`.
- **Google e Outlook ci arrivano aggiungendo l'account al telefono.**
  «Collega un account»: Android apre `Settings.ACTION_ADD_ACCOUNT` per Google;
  Outlook non passa dagli account di sistema, lo sincronizza l'app Outlook
  (package dichiarato in `<queries>`, Play Store esplicito perché su Xiaomi
  `market://` apre la scelta con GetApps). iOS non può aprire la schermata
  degli account: si danno i passi e «Apri Impostazioni».

## Calendari iscritti (feed ICS)

- **Lo scrive solo il server.** Le rules escludono `calendarFeeds` dal write del
  wildcard: un client potrebbe iniettare eventi o puntare il refresh verso un
  indirizzo interno. `saveCalendarFeed` scarica subito il link (difese SSRF:
  DNS verso IP privati e metadata, redirect ricontrollati, 5 MB, 15 s),
  `refreshCalendarFeeds` ogni 6 ore con ETag, `deleteCalendarFeed`.
- **Le occorrenze le espande il server** con `ical.js` (RRULE, EXDATE,
  RECURRENCE-ID, fusi) e le salva nel documento: una lettura per feed.
  Tutto-il-giorno come `"YYYY-MM-DD"` (fine esclusa), orari in ms. Un `TZID`
  senza `VTIMEZONE` nel file va risolto con `Intl`, o una riunione delle 9 a New
  York finisce alle 9 italiane.
- **Google Calendar risponde 429 alle Cloud Functions** (non a Cloud Shell, non
  ai telefoni, con qualunque User-Agent). Ripiego: l'app scarica il `.ics` dal
  telefono e lo manda (`icsText` a `saveCalendarFeed`,
  `uploadCalendarFeedContent` per i refresh); all'apertura del calendario le app
  rinfrescano i feed con errore o più vecchi di 12 ore. Il web non può (CORS):
  per i link Google rimanda all'app. 429 e 5xx sono «riprova più tardi», non
  «link privato».
- **L'URL è leggibile da tutti i membri.** Per l'«indirizzo segreto» di Google
  vuol dire dare a tutta la famiglia la lettura di quel calendario: il dialogo
  lo dice.

## Gli eventi non hanno partecipanti

`calendarEvents` ha `childId` e `createdBy`, **non** chi partecipa. Quindi «chi è
libero alle 16?» non si calcola dagli eventi: attribuirli a chi li ha creati è
sbagliato (spesso un genitore inserisce gli impegni di tutti). Nel «Chiedi a…»
delle richieste (`/richieste`) gli eventi della fascia oraria si mostrano come
contesto non attribuito, e accanto ai membri solo i to-do **assegnati** a loro.
Aggiungere i partecipanti agli eventi è stato scartato il 01/10/2026: lavoro
sui tre client e valore zero finché nessuno li compila.

## Giorno e Settimana: leggibilità e filtro per categoria (23/11/2026)

- **Sette colonne su un telefono sono illeggibili** (45 punti: ogni titolo
  tagliato dopo cinque lettere). Sotto ~96 per colonna la Settimana mostra tre
  giorni e mezzo e scorre; iPad, Mac e web largo restano a sette. iOS: due
  `ScrollPosition` (la griglia riceve il dito, le righe sopra la seguono da
  `onScrollGeometryChange`); Android: un solo `ScrollState` condiviso da
  intestazione, «tutto il giorno», promemoria e griglia; web: un solo scroller
  con intestazione `sticky top` e colonna delle ore `sticky left`.
- **Il blocco minimo (34) è più alto di 15 minuti**: i minuti minimi entrano
  nell'impaginazione degli affiancati, altrimenti due eventi ravvicinati si
  coprono senza dividersi la larghezza. Altezza dell'ora: 64 Giorno, 60
  Settimana, uguale sui tre client.
- **Testo `.primary`, non il colore della categoria**: il giallo di «Bambini»
  su fondo giallo non si leggeva. Il colore sta nella barra e nel fondo tenue.
- **Il filtro per categoria parte con tutto acceso** e si salvano le capsule
  **spente** (`hiddenCategories`), non le scelte: vuoto = tutto. Oltre alle sei
  categorie c'è «Importati» (chiave `imported` nello stesso insieme): calendari
  del telefono e iscritti da link, sul web solo gli iscritti. Il promemoria non
  ha una categoria e il filtro non lo tocca.
- **Le scelte sono permanenti** (preferenza del dispositivo, come la vista):
  iOS `@AppStorage("kb.calendar.hiddenCategories")` e `…filterOpen`, Android
  `CalendarViewModePreference` via ViewModel, web `localStorage`
  (`kidbox:calendarHiddenCategories`, `…FilterOpen`). **Chiudere la riga non le
  azzera** (prima la chiusura riaccendeva tutto e non si ritrovava la scelta):
  con la riga chiusa il pulsante resta pieno finché c'è una capsula spenta.
- **Capsule su iOS (dal 30/11/2026, richiesta dell'utente): al massimo due
  righe, tre se lo spazio sotto la barra è alto almeno 750 punti** (Pro Max,
  iPad); se non bastano, `KBFlowLayout` allarga le righe il minimo e il blocco
  scorre di lato. Android (`FlowRow`) e web (`flex-wrap`) vanno a capo. Non
  tornare a una riga sola: nascondeva «Amministrazione» e «Tempo libero».
- **Le capsule scorrono solo in orizzontale.** Mai `.kbRefreshable` /
  `.refreshable` su un contenitore che le include (`ZStack`/`VStack` della
  schermata): lo scorrimento orizzontale riceve il suo `UIRefreshControl` e si
  trascina anche in verticale. Va sul contenuto sotto (`currentModeView`,
  `searchResults`), come la lista in Password e Documenti. Capsule **dentro** la
  pagina verticale che ha il refresh (Notizie, Spese) sono a posto: lo prende la
  pagina. Misurato su iOS il 30/11/2026.
- **Vista Mese su iOS: niente di rigido sotto la griglia.** Mese e capsule
  occupano quasi tutto lo schermo; un «Nessun evento» ad altezza fissa faceva
  traboccare la `VStack`, che SwiftUI centra: selettore e pulsante del filtro
  finivano sotto la barra e, col filtro aperto ricordato, non si usciva più.
  Il vuoto usa `ViewThatFits` sulle densità di `KBEmptyStateView` e
  `currentModeView` è ancorata in alto (`minHeight: 0`).
- Le liste per link e notifiche (`events`) restano intere: un evento aperto da una notifica deve comparire
  anche con la sua categoria spenta.
- **Pallini del Mese**: un pallino per categoria presente quel giorno, col suo
  colore, uno indaco per gli importati e uno grigio per i promemoria (iOS
  `KBDayMarkers`, Android in `CalendarMonthView`). Il grigio e l'indaco non sono
  blu perché il blu è già «Scuola».
- **Catalogo iOS**: `xcodebuild` riscrive `Localizable.xcstrings` (riordina e
  pota le voci non più usate): prima di committare si ripristina a HEAD e si
  reinseriscono come testo solo le voci nuove.
- **Verifica sul simulatore** (demo `-KBDemoSeed`): `-kb.calendar.viewMode
  day|week` sceglie la vista. Firmare ad-hoc **solo con l'App Group**: le
  entitlements complete sono ristrette e la firma fallisce («Code has restricted
  entitlements»). I tocchi sintetici non muovono il segmento Giorno/Settimana/
  Mese/Anno; capsule, pulsanti e swipe sì.

## Cosa non fare

- **OAuth con Google Calendar API o Microsoft Graph**: scartato due volte
  (17/09 e 26/09). Verifica Google dello scope calendari, token per utente,
  sync lato server — per un valore quasi uguale a «account sul telefono» +
  «link iCal». Riaprire solo se i dati mostrano che la gente si ferma lì.
- **Salvare le ripetizioni come eventi**: moltiplica i documenti e rompe la
  modifica della serie.

## Prima di dire «fatto»

- Le tre superfici: iOS, Android, web (il web non ha i calendari del telefono).
- Stringhe in quattro lingue (`/localizzazione`); le etichette della ricorrenza
  sono in `KBCalendarEvent.swift`, `calendar_recurrence_*`, `t.calendar.recurrences`.
- Sul telefono vero l'app gira (il simulatore iOS si ferma al login): installare
  la build di debug con `adb install -r -t` sopra quella di Studio tiene dati e
  login; mai sopra una build dello Store senza chiedere.
