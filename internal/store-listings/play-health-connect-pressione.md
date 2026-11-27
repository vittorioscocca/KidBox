# Health Connect: pressione sanguigna (`READ_BLOOD_PRESSURE`)

Da fare in Play Console **prima di mandare in revisione** la prima build Android
che contiene il permesso (commit `33a5d1f`, 27/11/2026). La v47 era stata
respinta per un permesso che il revisore non riusciva a vedere usato.

## Cosa fa l'app

- Un solo permesso nuovo, in **sola lettura**: `android.permission.health.READ_BLOOD_PRESSURE`.
- Si chiede **solo** toccando «Sincronizza da Health Connect» nel foglio
  «Nuova misurazione» della scheda Pressione. Non è nel collegamento generale di
  Health Connect né nel Piano Fitness. Insieme chiede `READ_HEART_RATE` (già
  dichiarato) per il battito della stessa misura; senza, arrivano solo i valori.
- Il pulsante compare solo sul **proprio** profilo (i dati del telefono sono del
  titolare), anche nel piano Free e anche senza dati: ogni esito ha la sua frase.
- Privacy già aggiornata e online nelle quattro lingue (kidboxapp.com/privacy,
  sezione «Health Connect (Android)»).

## In Play Console

Nella dichiarazione dei permessi Health Connect (area «Contenuti dell'app»),
aggiungere **Blood pressure — Read** e aggiornare la motivazione di
**Heart rate — Read**.

### Blood pressure (read) — testo da incollare

> KidBox has a "Blood pressure" section where users keep a blood pressure diary
> for themselves and their family. When a user adds a new reading to their own
> profile, they can tap "Sync from Health Connect". Only then does KidBox ask for
> this permission and read the blood pressure records of the last 24 hours, so
> that values written by their blood pressure monitor don't have to be typed by
> hand. KidBox fills the form with the latest record (plus up to two taken in the
> previous 10 minutes) and saves it only if the user taps Save. The saved reading
> appears in the user's blood pressure chart, history, averages and PDF report
> for their doctor. KidBox never writes to Health Connect and never uses this data
> for advertising or profiling.

### Heart rate (read) — frase da aggiungere a quella esistente

> It is also used to add the pulse to a blood pressure reading imported from
> Health Connect (the heart rate sample closest to the time of the reading,
> within one minute).

## Video demo (lo registra l'utente)

1. Accedere, aprire **Salute** e scegliere **sé stessi** (non un figlio).
2. Aprire **Pressione**, poi **+** → **Inserisci misurazione**.
3. Mostrare il riquadro **«Sincronizza da Health Connect»** e toccarlo.
4. Concedere **Pressione sanguigna** (e battito) nella schermata di Health Connect.
5. Mostrare i valori che compaiono nel modulo, toccare **Salva**.
6. Mostrare la misurazione nel grafico e nello storico; aprire il **rapporto PDF**
   (icona di condivisione).

Per avere un dato da leggere serve un'app che scriva la pressione in Health
Connect (per esempio quella del misuratore), con una misura delle ultime 24 ore.

## Istruzioni per il revisore

> Sign in, open "Salute" (Health) and select your own profile. Open "Pressione"
> (Blood pressure), tap "+" and then "Inserisci misurazione" (Enter reading).
> The "Sync from Health Connect" button is at the top of the form. It requests
> the blood pressure permission and, if there are no records in the last 24 hours,
> says so on screen. The feature is available on the free plan.

Le etichette nell'app seguono la lingua del telefono: in inglese sono «Health»,
«Blood pressure», «Enter reading», «Sync from Health Connect».

## Da controllare nello stesso giro

- Modulo **Sicurezza dei dati**: le informazioni sanitarie devono risultare
  raccolte (non l'ho potuto verificare da qui).
- La pressione salvata **non** passa dalla cifratura con la chiave di famiglia
  (come su iOS e web): il «conservati cifrati» della privacy è la cifratura di
  Firebase a riposo.
