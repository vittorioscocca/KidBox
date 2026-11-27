# Health Connect: pressione sanguigna (`READ_BLOOD_PRESSURE`)

Da fare in Play Console **prima di mandare in revisione** la prima build Android
che contiene il permesso (commit `33a5d1f` e `4726815`, 27/11/2026). La v47 era stata
respinta per un permesso che il revisore non riusciva a vedere usato.

## Cosa fa l'app

- Un solo permesso nuovo, in **sola lettura**: `android.permission.health.READ_BLOOD_PRESSURE`.
- **Importazione automatica** quando si apre la scheda Pressione del **proprio**
  profilo (e tornando nell'app mentre è aperta): le misure degli ultimi 30 giorni
  che il diario non ha vengono salvate. Le vede anche la famiglia. Solo in primo
  piano: niente lettura in background.
- Il permesso si chiede **solo** da quella scheda: la prima volta compare da sé,
  poi resta il pulsante «Consenti l'accesso» nel riquadro. Non è nel
  collegamento generale di Health Connect né nel Piano Fitness. Insieme chiede
  `READ_HEART_RATE` (già dichiarato) per il battito.
- Nel riquadro c'è un **interruttore** per spegnere l'importazione. Una misura
  eliminata non viene reimportata.
- Resta anche il pulsante «Sincronizza da Health Connect» nel foglio «Nuova
  misurazione». Il riquadro si vede anche nel piano Free e senza dati.
- Privacy aggiornata e online nelle quattro lingue (kidboxapp.com/privacy,
  sezioni «Health Connect (Android)» e «Apple Salute (iOS)»).

## In Play Console

Nella dichiarazione dei permessi Health Connect (area «Contenuti dell'app»),
aggiungere **Blood pressure — Read** e aggiornare la motivazione di
**Heart rate — Read**.

### Blood pressure (read) — testo da incollare

> KidBox has a "Blood pressure" section where users keep a blood pressure diary.
> When a user opens this section on their own profile, KidBox reads the blood
> pressure records of the last 30 days and adds to the diary those that are not
> there yet, so that values written by their blood pressure monitor don't have to
> be typed by hand. The saved readings appear in the user's blood pressure chart,
> history, averages and PDF report for their doctor, and are visible to the
> members of the user's family group, like readings entered by hand. The screen
> says so and has a switch to turn the import off; deleted readings are not
> imported again. The permission is requested only from this section. Reading
> happens only while the app is in the foreground. KidBox never writes to Health
> Connect and never uses this data for advertising or profiling.

### Heart rate (read) — frase da aggiungere a quella esistente

> It is also used to add the pulse to a blood pressure reading imported from
> Health Connect (the heart rate sample closest to the time of the reading,
> within one minute).

## Video demo (lo registra l'utente)

1. Preparare nell'app del misuratore una misura recente, scritta in Health Connect.
2. In KidBox aprire **Salute**, scegliere **sé stessi** (non un figlio) e aprire
   **Pressione**.
3. Concedere **Pressione sanguigna** (e battito) nella schermata di Health
   Connect, che compare da sé la prima volta.
4. Mostrare il riquadro **«Importa da Health Connect»** con «Misurazioni
   importate», poi la misura nel grafico e nello storico.
5. Mostrare l'**interruttore** del riquadro e il **rapporto PDF** (icona di
   condivisione).

## Istruzioni per il revisore

> Sign in, open "Salute" (Health) and select your own profile, then open
> "Pressione" (Blood pressure). The first time, Health Connect asks for the blood
> pressure permission. The "Import from Health Connect" card on that screen shows
> what happened: readings of the last 30 days are imported, or it says that there
> are none. The feature is available on the free plan.

Le etichette nell'app seguono la lingua del telefono: in inglese sono «Health»,
«Blood pressure», «Import from Health Connect».

## Da controllare nello stesso giro

- Modulo **Sicurezza dei dati**: le informazioni sanitarie devono risultare
  raccolte (non l'ho potuto verificare da qui).
- La pressione salvata **non** passa dalla cifratura con la chiave di famiglia
  (come su iOS e web): il «conservati cifrati» della privacy è la cifratura di
  Firebase a riposo.
