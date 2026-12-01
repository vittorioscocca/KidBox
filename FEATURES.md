# KidBox — mappa funzionale

> **A cosa serve questo file.** Rispondere a «KidBox questa cosa la fa? e dove?»
> senza aprire il codice. È volutamente **ad alto livello**: niente firme di
> funzione, niente numeri di riga, niente struttura dei package — per quelli ci
> sono gli `ARCHITECTURE.md` di ogni progetto, che restano l'autorità tecnica.
>
> Il [README.md](README.md) racconta perché KidBox esiste e com'è fatto; qui
> c'è cosa fa.

---

## 1. Le superfici

| Progetto | Cos'è | Chi lo pubblica |
|---|---|---|
| `KidBox/` | App iOS (SwiftUI, SwiftData) — il client di riferimento | l'utente |
| `KidBoxAndroid/` | App Android (Compose, Room) — porting a parità di funzioni | l'utente |
| `KidboxWebApp/` | Web app React su `app.kidboxapp.com` | Claude |
| `functions/` | Backend Firebase (92 function, `europe-west1`) | Claude |
| `KidboxConsole/` | Console admin (piani, broadcast, casi, analytics) | Claude |
| `KidboxLanding/` | Sito vetrina `kidboxapp.com` + pagine legali | Claude |

Le tre app condividono **lo stesso schema Firestore**: `families/{familyId}/…`.
Nessun client ha un modello dati suo. Quando una funzione «manca» su Android o
sul web, mancano la UI e la sincronizzazione, non i dati.

---

## 2. Le cinque regole trasversali

Spiegano la maggior parte delle domande su «dove va a finire questa cosa».

**1. Un allegato è un documento.** Le schede che accettano allegati (visita,
esame, cura, veicolo, intervento auto, voce di casa, scadenza di casa, animale,
evento animale) non hanno uno storage proprio: caricano un documento in
**Documenti** e lo marcano con un tag nelle note (`vehicleEvent:{id}`,
`visit:{id}`, `housePayment:{id}`…). Lo stesso file si vede da entrambe le
parti, e cancellarlo da una lo toglie da tutte.

**2. Un importo diventa una spesa.** Una scheda con un costo — intervento auto,
scadenza di casa, visita, esame — genera da sé la voce in **Spese famiglia** e
ne conserva l'id. Regola unica, uguale su iOS e Android: importo > 0 la crea,
importo modificato la aggiorna, importo tolto la fa sparire. Non si scrive
l'importo due volte.

**3. Quasi tutto è cifrato con la chiave di famiglia.** Documenti, note,
password, wallet, chat e foto/video viaggiano cifrati: il backend vede byte, non
contenuti. Conseguenza pratica: le notifiche non possono mostrare l'anteprima di
ciò che è cifrato, e nessuna Cloud Function può leggere quei campi.

**4. Il piano non è un flag.** L'accesso alle funzioni a pagamento sta su tre
presidi (client, rules, server) e la fonte di verità dei piani è `config/plans`,
modificabile dalla console admin — `plans.json` è solo il fallback.

**5. La famiglia attiva vive su `users/{uid}.activeFamilyId`.** Un utente può
appartenere a più famiglie; tutte le letture partono da lì.

---

## 3. Mappa funzionale

Legenda piano: **F** = incluso nel Free · **€** = richiede Pro o Max.

### Nucleo familiare
| Funzione | Cosa fa | Piano |
|---|---|---|
| Famiglia e profili | Un profilo per membro e per figlio; più famiglie per utente, una attiva | F |
| Account | Accesso Apple, Google, Facebook o email+password; email non verificata rifiutata ovunque; «Password dimenticata» e, dal profilo, «Cambia password» solo per gli account email (iOS e Android) | F |
| Inviti | Link di invito + QR affiancato; la chiave di famiglia viaggia avvolta nell'invito | F |
| Permessi | Impostazioni → Permessi (iOS e Android dal 01/12/2026; non sul web): riepilogo dei permessi di sistema (notifiche, sveglie, posizione, fotocamera, foto, microfono, calendari, contatti, Salute/Health Connect) con lo stato sul dispositivo. «Consenti» apre il popup di sistema finché si può; revocare o riattivare passa sempre dalle impostazioni di sistema (nessuna app può farlo da sé). Su Android le foto non hanno permesso (selettore di sistema); su iOS Salute non rivela cosa è concesso. `Features/Settings/Permissions/`, `ui/screens/settings/PermissionsSettingsScreen.kt` | F |
| Onboarding | Wizard di creazione famiglia: nome e famiglia, invito, e (dal 31/10/2026, iOS e Android) **primo contenuto** — un impegno, la spesa o un documento — prima della Home (scommessa 13); checklist «Per iniziare» in Home | F |
| Abbonamento | Free / Pro / Max, per famiglia, mensile o annuale (`….yearly`, stesso gruppo su App Store); acquisto da App Store o Play, ricevute validate lato server. Messaggi AI: Free 5 una tantum; Pro 30 al giorno e **100 al mese**, Max 100 al giorno e **200 al mese** per famiglia (tetto mensile dal 05/10/2026, `aiMonthlyLimit` nel listino); utilizzo del mese in «Assistente AI» e contatore nella chat dell'assistente; le famiglie fermate dal tetto finiscono in `ai_caps/{mese}` | — |
| Prova Pro | Ogni famiglia nuova parte in Pro per 14 giorni senza carta, una volta per persona (`trials/{uid}`, solo server); AI con tetto suo (50 in tutto, `period: "trial"`) e in più il tetto mensile del Pro sullo stesso contatore del mese; job orario di scadenza con push; interruttore `config/trial.enabled` | `functions/proTrial.js` |

### Organizzazione
| Funzione | Cosa fa | Piano |
|---|---|---|
| Calendario | Eventi di famiglia e **promemoria** (to-do con scadenza); viste Giorno, Settimana, Mese e Anno, ricordate fra un'apertura e l'altra. **Filtro per categoria** a capsule, più «Importati», con le scelte ricordate: su iOS (dal 30/11/2026) le capsule stanno su **due righe, tre dove lo schermo è alto** (Pro Max, iPad), e se non bastano il blocco scorre di lato; su Android e web vanno a capo. **Giorno e Settimana leggibili (dal 23/11/2026):** testo a contrasto pieno (il colore della categoria sta nella barra e nel fondo), blocchi più alti (64 nel Giorno, 60 nella Settimana; minimo 34), nel Mese **un pallino colorato per categoria** sotto ogni giorno (indaco per gli importati, grigio per i promemoria; iOS e Android, il web elenca già gli eventi nella cella), orario e luogo quando c'è spazio; la Settimana **scorre in orizzontale** (circa tre giorni e mezzo, con intestazione, «tutto il giorno» e promemoria che seguono la griglia) quando sette colonne starebbero sotto ~96 punti (telefono in verticale), su iPad, Mac e web largo restano sette colonne. Eventi **ricorrenti** (ogni giorno/settimana/mese/anno) mostrati in ogni ripetizione. **Calendari del telefono** in sola lettura, solo per chi li guarda (iOS e Android, non web), con «Collega Google / Outlook» guidato. **Calendari iscritti da link** (ICS di scuola, squadra, festività, Google, Outlook) per tutta la famiglia su tutti e tre i client. Da entrambi: «Copia in KidBox». Nel verso opposto, **KidBox in Google, Outlook e Apple**: link iCal personale (`kidboxapp.com/cal/…`, `functions/calendarExport.js`) con gli eventi che quella persona vede, sola lettura, rigenerabile; Google lo rilegge ogni 12-24 ore. Web, iOS e Android | F |
| To-do | Liste e cose da fare **di famiglia**, assegnabili, con promemoria; quelli **urgenti** suonano come una sveglia | F |
| Lista della spesa | Condivisa in tempo reale, con «aggiunto da … e quando»; dettabile ad Alexa | F |
| Richieste («Chiedi a…») | Dall'editor del to-do si chiede a uno o più membri, o a chi non ha l'app con un link (`kidboxapp.com/r`); il primo «Ci penso io» fa nascere il to-do assegnato. iOS, Android e web app. Disegno in `internal/richieste-disegno.md` | F |
| Note | Note condivise, cifrate | F |
| Spese | Voci per categoria, più quelle che nascono da sole dalle altre schede | F |
| Wallet | Biglietti e documenti d'identità con lettura AI dei campi, carte fedeltà con codice a barre, carte di pagamento («Pagamento»: numero, intestatario, scadenza, IBAN, PIN, foto fronte/retro) inserite solo a mano, tutte cifrate e mai lette dall'AI; numero e PIN visibili solo dopo Face ID/impronta (sul web a richiesta, si rinascondono in 30 s); niente CVV | F (la lettura AI consuma i messaggi del piano: sul Free i 5 una tantum) |
| Documenti | Cartelle e categorie, file cifrati, allegati di tutte le altre schede | F |
| Password | Credenziali di famiglia o personali, cifrate, con AutoFill e audit di sicurezza; codici OTP (TOTP, 6 cifre ogni 30 s) per la verifica in due passaggi, da QR o chiave `otpauth://`, nel campo cifrato `otpConfigCipherB64` (iOS, Android, web; su iPhone li compila anche l'AutoFill) | F |
| Foto e video | Album condivisi, cifrati | F |
| Chat | Chat di famiglia cifrata end-to-end, con vocali e galleria media | F |

### Salute
| Funzione | Cosa fa | Piano |
|---|---|---|
| Visite, esami, vaccini, cure | Storico clinico per ogni membro, con referti allegati | F |
| Cure: durata in giorni o in mesi | Una cura a termine si scrive in **Giorni** o in **Mesi** (fino a 24), oltre a «Cura a lungo termine»; la stessa scelta in «Estendi cura». I mesi sono mesi di calendario dalla data d'inizio e **non sono un campo nuovo**: si salva sempre `durationDays` (2 mesi dal 30/11 = 61 giorni) e i mesi si riconoscono da lì, quindi anche una durata in giorni che copre esattamente mesi interi si legge in mesi. «Duplica» tiene i mesi dalla nuova data. iOS `KBTreatmentDuration`, Android `TreatmentDuration`, web `treatmentDuration.js` (dal 30/11/2026). Sul web «Fine» non si scrive più a mano: segue la durata, come sui telefoni | F |
| Cure: Calendario per giorno | Accanto al titolo di Cure un selettore Lista \| Calendario: il Calendario mostra un giorno alla volta con le ore a sinistra e le dosi di **tutte** le cure come card piccole sull'ora giusta (colore per cura, più dosi nella stessa ora si impilano), linea rossa dell'ora attuale, preso con orario / saltato / annulla come nella scheda cura; si cambia giorno scorrendo in orizzontale (o con le frecce). Nessun pulsante sui giorni futuri. In Lista, la barra di ricerca parte nascosta sotto il titolo e si rivela tirando giù (solo iOS: `KBSearchBarHiddenUntilPulled`); su iOS e Android il pulsante grande «nuova voce» in fondo alle liste Salute non c'è più (resta il +). iOS `TreatmentsCalendarView` + `TreatmentDoseActions`, Android `TreatmentsDayCalendar`, web `TreatmentsDayView.jsx` (dal 10/11/2026) | F |
| Cartella clinica | Documento riepilogativo da mostrare al medico | F |
| Pressione sanguigna | Riquadro «Pressione» in Salute (iOS dal 19/11/2026; web e Android dal 27/11/2026): grafico a capsule sistolica/diastolica per settimana, mese, anno (colori per fascia solo sugli adulti), media e valori più alti del periodo, storico. Una misurazione è **una o più letture ravvicinate con la loro media** (`readingsJSON` + `avgSystolic/avgDiastolic/avgPulse`). **Programma** di misurazione (1 settimana, 1 mese, 1 anno, 2 anni, per sempre; 2 o 3 letture per sessione; orari dei promemoria) e **sessione guidata**: 5 min di riposo da seduti → lettura → 1 min di pausa → lettura …, i timer sono date di fine (reggono lo schermo bloccato) con notifica locale a fine timer, e l'anello è un conto alla rovescia: parte pieno e si svuota in senso antiorario (il vuoto si apre in cima verso sinistra; dal 30/11/2026, iOS, Android e web); a fine sessione si salva la media. **Condizioni della misura** (27/11/2026): dalla schermata iniziale e per tutta la sessione (riposo, letture, pausa, riepilogo) c'è il campo «In che condizioni stai misurando?» (caffè, sforzo, pasto…); finisce in `notes`, e la nota si legge anche nello storico, nella lista del giorno/mese, nel PDF e nel contesto AI. Promemoria locali del dispositivo (`bp_reminder` apre la sessione; programmi corti a data esatta, lunghi ripetuti giornalieri e spenti a fine programma da `BloodPressureReminderService.sweep`). **Apple Salute** (solo se la persona misurata è il titolare del telefono): solo nell'inserimento manuale (tolto dalla sessione guidata il 21/11/2026): «Sincronizza da Apple Salute» prende l'ultima misura delle 24 ore con quelle dei 10 minuti prima (max 3) e la scarta se già salvata. Dati in `families/{fid}/bloodPressureEntries` e `bloodPressurePlans` (rules generiche delle sottocollezioni; **non cifrati**, fuori da `SectionCrypto`). Nello storico l'elenco delle misurazioni parte **chiuso** («Mostra le misurazioni (N)»), su iOS, web e Android. **Rapporto PDF** (27/11/2026): in fondo alla scheda, dopo le misurazioni, il riquadro «Condividi rapporto sulla pressione» (anteprima disegnata, frase e riga; nessun pulsante in barra) apre la scelta del periodo (1, 3, 6 mesi, anno, tutto, date a mano) e l'anteprima da cui inviare o stampare: media, fasce con percentuali (solo adulti), battito, estremi e **tutte le misurazioni con giorno e ora**, letture singole e note (`BloodPressureReport*.swift`; il disegno non dipende da SwiftData, si prova sul Mac come Catalyst); **anche su Android** con gli stessi testi: PDF A4 con `PdfDocument` in `data/health/bloodpressure/BloodPressureReportPdf.kt`, e dal 01/12/2026 l'anteprima in app come su iOS (pagine disegnate con `PdfRenderer`, `BloodPressureReportPreview.kt`) da cui si condivide con FileProvider o si stampa con `PrintManager`; il file resta nella cache fino al rapporto successivo o al logout, perché l'app che lo riceve può leggerlo dopo). Codice in `Features/Health/BloodPressure/`. **Importazione automatica** (iOS da Apple Salute, Android da Health Connect, dal 27/11/2026): aprendo la scheda del **proprio** profilo, al ritorno in app e alla chiusura di un foglio, le misure degli **ultimi 30 giorni** che il diario non ha vengono salvate (le vede la famiglia); interruttore nel riquadro, acceso di default. La regola è pura e gemella (`BloodPressureHealthImport`, testata): sedute = misure entro 10 minuti dalla prima; si salta ciò che il diario ha già (stessa ora ±2 min, o stessi valori entro un'ora, per le sedute guidate e gli inserimenti a mano); una misurazione eliminata non ritorna (id `AH-`/`HC-` dalla prima misura + controllo sul server comprese le cancellate + registro locale delle misure viste); le misure arrivate dopo si aggiungono alla stessa misurazione. Senza rete non si scrive. Non conta come azione dell'utente in Analytics. **Web** (`components/health/HealthBloodPressure.jsx`, `BloodPressure*.jsx`, `services/bloodPressure*.js`, testi in `i18n/bloodPressure.js`): stessa scheda con campi numerici al posto delle rotelle, PDF con `pdf-lib` (le emoji nelle note si tolgono: il font standard non le scrive), contesto per l'assistente; **dal browser non partono promemoria** (il programma si salva, e per le sveglie va salvato dal telefono) e il timer suona solo con la pagina aperta; niente Apple Salute. **Android** (`ui/screens/health/bloodpressure/`, `domain/health/BloodPressureStats.kt` con i test, Room 56): stessa scheda; promemoria urgenti come sveglie con le prossime 12 occorrenze, rinnovate a ogni rientro in app e dopo ogni suono, armate solo sul telefono che salva il programma (`BloodPressureReminderScheduler`, push_type `bp_reminder`); notifica di fine timer solo con l'app in secondo piano; **«Sincronizza da Health Connect»** nell'inserimento manuale (ultima misura delle 24 ore + quelle dei 10 minuti prima, max 3). **Importazione automatica** (vedi sotto), permesso `READ_BLOOD_PRESSURE` chiesto solo dalla scheda: la prima volta da sé, poi dal pulsante del riquadro. Dichiarazione Play: `internal/store-listings/play-health-connect-pressione.md` | F |
| Apple Health / Health Connect | Passi, battito, pressione, SpO₂, calorie attive, allenamenti, distanza | F |
| Piano Alimentare | Menù settimanale AI da età, peso, obiettivi, referti, allergie | € |
| Piano Fitness | Allenamenti AI, calendario, promemoria, sedute chiuse da Health, storico e report settimanale; a fine mese consuntivo e «mese successivo» generato sui risultati (storico in `previousCycles`; il web lo conserva ma non genera ancora la continuazione); impostazioni delle sessioni (ingranaggio in «Sessioni») con le scarpe da corsa: marca, acquisto, km massimi, foto, km rimasti dal registro delle corse (`users/{uid}/fitnessShoes`; iOS e Android, non sul web) | € |
| Farmacie di turno | Fonte ufficiale (Federfarma, Ordine, ASL, Comune) trovata dall'AI o indicata a mano dalla famiglia, regola di lettura scritta una volta e turni riletti dal codice; Lombardia e Torino incluse; riquadro in Salute e scorciatoia in Home; iOS e Android (non sul web). Disegno in `internal/farmacie-di-turno.md` | € |
| Analisi mensile | Pattern sulla storia sanitaria dei figli, ad app chiusa | € |
| Chiedi all'AI | Su iPhone, iPad e Android il cerchio al centro della **barra in basso**, aperto da una schermata di Salute (persona, visite, singola visita, esami, singolo esame), apre l'**assistente di famiglia** già centrato lì, con etichetta che si può togliere e domande a tema (dal 03/10/2026 al posto dei pulsanti AI; sul Mac e sul web restano i pulsanti); le vecchie chat Salute separate non si aprono più (dal 02/10/2026) | € (5 messaggi una tantum sul Free) |

### Casa, veicoli, animali
| Funzione | Cosa fa | Piano |
|---|---|---|
| Casa | Elettrodomestici e beni (garanzia, manutenzione) + **scadenze e pagamenti** (bollette, tasse, contratti) | F |
| Veicoli | Schede auto con scadenze **bollo, assicurazione, revisione, prossimo tagliando** e interventi con costo e ricevuta. Dal 26/11/2026, su **iOS e Android** il «+» della scheda chiede **Nuovo intervento | Nuova scadenza**: la scadenza è una delle quattro fisse oppure **Altra**, col nome libero (bombola GPL, permesso ZTL…), con gli stessi preavvisi. Ogni scadenza può **ripetersi** (ogni giorno, settimana, mese, anno, o personalizzata «ogni N»): la data salvata resta la partenza e la prossima si calcola (`deadlineRepeats` per le fisse, `repeatUnit`/`repeatEvery` per le libere); senza ripetizione l'avviso non torna, anche su Android. La ripetizione si sceglie solo dal form della scadenza, non da quello del veicolo. Toccando una scadenza la si modifica o elimina. Le libere stanno in `customDeadlines` sul documento veicolo (nome cifrato in `titleEnc`). Sul **web** (dal 26/11/2026) stesse scadenze e ripetizioni, dalla sezione «Scadenze» della scheda con «+ Nuova scadenza»; la web non ha promemoria locali: gli avvisi arrivano dai telefoni | F |
| Animali | Profili, eventi veterinari, allegati | F |

### Fuori casa
| Funzione | Cosa fa | Piano |
|---|---|---|
| Posizione | Condivisione posizione di famiglia, geofence, condivisioni temporanee | F |
| Viaggi | Itinerari AI giorno per giorno, locali Google, mappa, «Storia e territorio», con foto, spese, to-do e note del viaggio | € |

### Voce e AI
| Funzione | Cosa fa | Piano |
|---|---|---|
| Alexa | Spesa e to-do dettati agli Echo; **solo `it-IT`** | F |
| Assistente di famiglia | **Un solo assistente** (cerchio al centro della barra in basso su iPhone, iPad e Android; pulsante flottante del web; sul Mac la voce della barra laterale e i pulsanti di Salute) con la memoria di tutta l'app: un quaderno di schede markdown costruito sul dispositivo a ogni domanda (calendario con le ricorrenze, to-do, spesa, note, spese, salute di figli e adulti con i referti letti, documenti col testo OCR, wallet senza numeri, casa, veicoli, animali, viaggi, chat). Mai password, numeri dei documenti d'identità, posizione. Se la memoria supera un messaggio vale la preferenza «Memoria dell'assistente» (chiedi / massima accuratezza / contesto ridotto); sul Free, e quando i messaggi rimasti non bastano, parte sempre il ridotto. Crea eventi, to-do, note, voci della lista della spesa, promemoria salute e richieste («chi prende Marco?»); le **spese** non le crea: le propone Document Intelligence. Quando cita una voce o la si cerca («trovami la bolletta della luce») la scrive come **link** (`[titolo](apri:tipo)`): un tocco apre la spesa, il documento, la nota, l'evento, la visita… (iOS, Android e web dal 21/10/2026; `AgentLinks`, sul web `agentLinks.js` + `?apri=<id>` nelle pagine). Disegno in `internal/assistente-unico.md` | € (5 messaggi una tantum sul Free) |
| Cerca in KidBox | Lente accanto alla lampadina nella barra in alto della Home su iPhone, iPad e Android (dal 21/10/2026; non sul web né sul Mac), che apre un foglio con capsule per sezione (una o più; nessuna = tutto; una capsula a campo vuoto elenca le voci recenti della sezione): cerca sul telefono, senza AI e senza costo, in titoli e testi di spese, documenti (anche il testo letto, mai quello dei documenti d'identità), note, calendario, to-do, visite, esami, cure, wallet, casa, veicoli, animali, viaggi e lista della spesa; risultati per sezione (cerca anche persona, data e importo della riga sotto il titolo), un tocco chiude il foglio e apre la voce con la stessa destinazione dei link dell'assistente. In fondo «Chiedi all'assistente» porta la frase nel campo della chat, senza mandarla. Dati dal quaderno dell'assistente (stesse esclusioni). `KBSearchIndex` / `SearchIndex.kt`; eventi GA4 `search_result_opened`, `search_ask_assistant` | — |
| Ricerca nelle liste | Barra di ricerca dentro ogni sezione, oltre alla ricerca globale: **to-do** (titolo, note, a chi è assegnato), **calendario** (titolo, note, luogo; promemoria; le ricorrenze una volta sola, alla prossima data; dal 23/11/2026 le **capsule delle sei categorie** dell'evento, ognuna col suo pallino colorato, filtrano i risultati **e** le viste Giorno, Settimana, Mese e Anno: si aprono dal pulsante accanto ai segmenti di vista (o dalla lente), sono **tutte accese di default** e si spengono e riaccendono a piacere; oltre alle sei categorie c'è la capsula **«Importati»** (eventi dei calendari del telefono e iscritti da link; sul web solo gli iscritti); le scelte sono una preferenza del dispositivo e **restano** anche chiudendo la riga e l'app, e con la riga chiusa il pulsante del filtro resta pieno finché una capsula è spenta; la riga è ferma (le capsule vanno a capo, niente scorrimento); i promemoria non hanno una categoria e il filtro non li tocca; iOS, Android e web), **spese** (titolo, note, categoria, importo; su tutto lo storico, ignora il periodo), **documenti** (titolo, nome file, testo letto, mai quello dei documenti d'identità; su tutta la famiglia, non solo la cartella aperta), **storico interventi** del garage (web; su iOS e Android c'era già), **Salute** (visite, esami, cure, vaccini, storico: c'era già). iOS e Android dal 21/10/2026, web dal 21/10/2026 per calendario, spese e garage (to-do, documenti e Salute avevano già la ricerca) | — |
| Document Intelligence | L'AI legge un documento, capisce cos'è e lo smista nella sezione giusta: **bolletta** → Casa · Scadenze e pagamenti (la spesa nasce dal pagamento), **referto** → visita con medico, diagnosi e indicazioni, **analisi** → esame coi valori letti, **ricetta** → una cura per farmaco, scontrino → spesa; il file si allega alla scheda principale (se nessuna lo prende, finisce in Documenti). Persona fra figli **e adulti**. Scheda di conferma correggibile (titolo, importo, data, persona). Due ingressi su iOS: import di un file in Documenti (opt-in in Impostazioni AI) e il **«+» nella chat dell'assistente** (scansione, foto, file, documenti già in KidBox tranne quelli d'identità; sempre attivo, dal 26/10/2026). Android: dal 26/10/2026 dal «+» dell'assistente (`data/docintel/`, scanner ML Kit; dal 05/11/2026 anche i documenti già in KidBox, tranne quelli d'identità), dal 28/10/2026 anche dopo il caricamento di un file in Documenti (stesso opt-in di iOS, «Smista automaticamente i documenti» nelle Impostazioni AI; vale anche per foto e fotocamera); web non ancora. 1 messaggio AI per pagina letta, max 3 pagine. `Features/Documents/DocumentIntelligence/` | € |
| AI sul telefono (iOS, prototipo) | Solo iOS e solo in Debug (`kb_docintel_ondevice`), spento in Release. Risponde il modello di Apple Intelligence: senza rete per tutti, con la rete secondo il piano; Pro e Max con la rete usano Claude. **Documenti** (`shouldReadDocumentOnDevice`): il Free parte sempre dal telefono, anche col bonus intatto, e dalla scheda «Letto sul telefono» può premere **Rileggi con Claude** finché ha messaggi; bollette, scontrini, analisi e referti, gli altri tipi vanno a Claude. **Assistente** (`shouldUseDevice`, `OnDeviceAssistant`): il Free usa Claude per i 5 messaggi e il telefono dopo; solo letture, non esegue azioni, non scala messaggi, entra una parte del quaderno (5.000 caratteri scelti sulla domanda). A bonus finito l'assistente si riapre (`canOpenAssistant`) solo dove il modello è disponibile; Viaggi, Notizie, Farmacie, piani e cartella clinica restano bloccati. |
| Lavoro | Riquadro in Home, **iOS, Android e web, Pro e Max** (iOS dal 30/10/2026; sul Mac e sull'iPad con la barra laterale è una voce della barra, tra Garage e Viaggi, dal 10/11/2026). Una scheda per adulto (membro con account) con le buste paga e i contratti: l'AI (purpose `workDoc`, 1 messaggio per pagina letta, max 3) estrae una volta i valori — lordo, netto, imposte, contributi, TFR, ferie, permessi, scadenza e RAL del contratto — che l'utente corregge prima di salvare. Il file originale è un `KBDocument` privato (cartella «Lavoro», tag `work:{uid}`). **Privata di default**, condivisibile con altri adulti scelti: la impongono le rules (`workProfiles/{uid}`, `workRecords`; lettura per `visibilityMemberIds`), non la cifratura (stessa chiave di famiglia). L'assistente legge `lavoro.md` del quaderno (solo schede visibili a chi chiede) e risponde a ferie, permessi, tasse, scadenza; niente consulenza. Chip di domande dentro la scheda. **Foglio ferie** (PDF o foto con le date): il foglio si salva sempre in Lavoro e **per ogni periodo l'utente sceglie** («Aggiungi al calendario», acceso di default) se farne un evento «giornata intera» nel calendario, visibile a tutta la famiglia (titolo «Ferie - Nome»); da «Modifica» nel dettaglio di un documento si correggono i valori e, per il foglio ferie, si cambiano le date o si **revoca dal calendario** un periodo (l'evento si sposta, si crea o si toglie); eliminando il documento se ne vanno anche gli eventi. **Ogni documento resta consultabile** in Lavoro col file originale (anche per chi riceve la scheda in condivisione: il file ne segue la visibilità). **Dal foglio di condivisione** (mail, WhatsApp, altre app) c'è la destinazione «Lavoro» per PDF e foto; qualunque sorgente (condivisione, fotocamera, libreria, file, Documenti di KidBox) lascia il documento in attesa nella scheda, e la lettura parte solo con «Leggi il documento». Sul Free il file condiviso si scarta con un avviso. **Android** (`ui/screens/work/`, `data/work/`, Room 52) e **web** (`/lavoro`, `pages/Work.jsx`, `services/work.js`) dal 31/10/2026, stesso schema e stesso JSON dei valori; l'Android ha anche la destinazione «Lavoro» nel foglio di condivisione, il web no (non ha un foglio di condivisione) e carica i documenti da «Scegli un file». Su tutte le superfici lo stesso `lavoro.md` nel quaderno dell'assistente. Non c'è ancora: link `apri:lavoro`, ricerca, domande precompilate dalla scheda sul web, riquadro in Home sul web, lettura dal «+» dell'assistente (lì resta il comportamento di sempre). `Features/Work/`, disegno in `internal/lavoro.md` | € |
| Notizie | Scheda della barra in basso (iOS, Android; sul Mac voce della barra laterale; non sul web): ogni giorno fino a 10 notizie trovate da Claude con la ricerca web — bonus, economia, scuola, salute, crescita, società, tempo libero — dal paese alla regione al comune, più eventi entro ~60 km (col «+» che li mette nel calendario KidBox), ognuna con la sua fonte; su richiesta offerte su misura da bollette e spesa. Col segnalibro una notizia si salva in «Notizie salvate» (dell'account, non della famiglia: `users/{uid}/savedNews`), dove si riapre e si elimina. Accese da un membro, le vedono tutti quelli della famiglia (accensione, città, lingua e offerte sono della famiglia; gli argomenti di ciascuno), in Impostazioni → Notizie. Edizioni condivise per zona, **pagate in messaggi AI** (al massimo 6 per edizione). Disegno in `internal/notizie.md` | € |
| Mente proattiva | Briefing mattutino, recap settimanale, analisi mensile | € |
| Chat della landing | «Chiedi a KidBox» su kidboxapp.com: risponde sul prodotto a chi non ha l'app. Risposte scritte nel browser, cache, poi Haiku; tetto 1 $/giorno; base di conoscenza in `functions/landingChat/knowledge.md` | — |

### Estensioni iOS
Fuori dall'app, e facili da dimenticare perché non stanno in `Features/`:
AutoFill password, estensione di condivisione, Widget, Controls (Control Center
e schermata di blocco) e Notification Service — quest'ultimo serve a decifrare
il contenuto delle notifiche sul dispositivo.

---

## 4. Trappole note

Cose che sembrano esserci e non ci sono, o che funzionano diversamente da come
verrebbe da pensare. Ognuna è costata almeno una volta.

- **Fra gli interventi auto non esiste il tipo «bollo».** Ci sono tagliando,
  filtro olio, filtro GPL, pasticche, riparazione, gomme, revisione, altro. Il
  bollo è una *scadenza* della scheda veicolo, oppure una tassa in Casa.
- **Alexa è italiano-only.** Il gate è la lingua **effettiva dell'app**, non
  quella del telefono; `en` con regione IT resta italiano. Vale anche per
  landing, note di rilascio e descrizione store.
- **La lista della spesa di Amazon non è scrivibile.** Dal luglio 2024 le List
  Skills sono chiuse: serve il nome di invocazione («Alexa, chiedi a mio box…»).
- **I to-do sono di famiglia, non del figlio.** `childId` si scrive ancora ma
  non filtra più le letture.
- **I promemoria dei to-do sono locali al dispositivo** (alarm), tranne quelli
  serviti dallo scheduler ogni 5 minuti. Il sync non arma nessun alarm.
  Vale anche per gli **urgenti**: un promemoria creato dal web o da un altro
  telefono non fa suonare la sveglia qui.
- **«Urgente» non è un colore: è la sveglia.** Un promemoria (to-do o evento)
  segnato urgente suona anche in silenzioso e in full immersion — AlarmKit su
  iOS, `setAlarmClock` + notifica a schermo intero su Android. Dal browser non
  suona niente: la sveglia è del telefono.
- **Il promemoria di un evento non è mai esistito fino al 22/09/2026**:
  l'interruttore scriveva `reminderMinutes` e nessun client lo leggeva. Ora lo
  arma il dispositivo che salva l'evento; su una serie arma la **prossima**
  ripetizione e si riarma da solo (iOS al rientro in app, Android quando suona).
- **Le ricorrenze non si vedevano fino al 26/09/2026**: `recurrenceRaw` si
  salvava e nessun client lo espandeva. Quando hanno cominciato a vedersi, 9
  eventi su 189 sono comparsi *ogni giorno*: «Giornaliera» era stata letta come
  «dura tutta la giornata». Dati corretti, etichette ora «Ogni giorno…». Le
  serie non hanno eccezioni: si modificano e si cancellano tutte insieme.
- **Calendari del telefono ≠ calendari iscritti.** I primi li vede solo chi ha
  quel telefono e non escono dal dispositivo; i secondi li vede tutta la
  famiglia, anche sul web. Google e Outlook entrano nei primi aggiungendo
  l'account al telefono (niente OAuth), nei secondi col link iCal.
- **Google Calendar respinge le Cloud Functions** (429): i link Google li
  scarica il telefono e li manda al server. Dal web non si possono aggiungere.
- **Le notifiche si congelano nella lingua della schedulazione**: su iOS non
  c'è un hook alla consegna.
- **La posizione è divisa in due**: `locations/{uid}` è lo stato, le coordinate
  live stanno in `live/current`.
- **La condivisione della posizione non vive nella schermata Posizione.** Su
  iOS sta in `LocationSharingService` (singleton, ripresa a ogni avvio), su
  Android nel foreground service con lo stato in `LocationSharingStateStore`:
  il ViewModel della mappa legge e basta. Appartiene al dispositivo che l'ha
  avviata. Su Android il servizio riscrive la posizione ogni 15 minuti anche
  da fermo, e se tace il server lo risveglia con una push silenziosa
  (`resumeStaleLocationSharing`).
- **Condivisione a tutta la famiglia o ad alcuni** (iOS e Android, 28/10/2026):
  `locations/{uid}.sharedWith` è l'elenco degli uid destinatari; assente o
  vuoto = tutta la famiglia (anche i documenti vecchi). Il filtro è **nel
  client** (chi non è nell'elenco scarta il documento) e nella push
  `notifyLocationSharingChanged`; le rules NON lo impongono, perché una
  `list` non filtra e romperebbe le versioni già installate. Anche la web
  app lo scrive e lo rispetta (selettore a chip nella scheda Posizione).
- **La riga «Distanza» del Piano Fitness è dichiarata a Google Play**: deve
  restare visibile anche a zero, altrimenti `READ_DISTANCE` diventa
  indimostrabile. Nel Piano Alimentare invece non deve comparire.

---

## 5. Backend, in breve

- **92 function**, tutte in `europe-west1`. Tre sole HTTP: `alexaSkill`,
  `inviteLandingPing` (contatore anonimo della pagina d'invito `/join`, il
  passaggio del funnel che GA4 non vede perché parte solo dopo il consenso) e
  `landingChat` (la chat «Chiedi a KidBox» della landing, dietro il rewrite
  `/api/chat`); le altre sono callable o trigger Firestore.
- **AI**: una sola callable `askAI` con un `purpose` per funzione
  (`clinicalRecord`, `mealPlan`, `fitnessPlan`, `fitnessAdjust`,
  `fitnessCopilot`, …). Due modelli: Sonnet per il ragionamento, Haiku dove
  basta. Il consumo si conta in «messaggi», contatore condiviso dalla famiglia.
- **Notizie**: fuori da `askAI`, in `functions/news/` — `getFamilyNews`,
  `getNewsOffers`, il trigger `buildNewsEdition` (le edizioni si generano in
  coda) e `prepareNewsEditions` alle 05:30. Sonnet 5.5 con la ricerca web.
- **Scheduler**: posizioni temporanee scadute e promemoria to-do ogni 5 minuti,
  push di ripresa della condivisione Android ogni 30 minuti, biglietti in
  scadenza ogni ora, calendari iscritti ogni 6 ore, allineamento piani e
  garbage collection di notte.
- **Notifiche**: un trigger per tipo (documento, chat, foto, visita, evento,
  spesa, to-do assegnato, spesa, articolo spesa, nota, biglietto, carta fedeltà).
- **App Check** su tutti e quattro i client; enforcement ancora spento finché
  l'adozione non è alta.

---

## 6. Tenerlo vivo

Questo file invecchia come il README se nessuno lo tocca. La regola minima:
**quando una funzione nasce, muore o cambia piano, si aggiorna la riga qui** —
non serve altro. I dettagli tecnici continuano a stare negli `ARCHITECTURE.md`,
e le trappole della sezione 4 si aggiungono solo dopo che una cosa è costata
davvero tempo: un elenco di ipotesi non serve a nessuno.
