/**
 * Misurazione guidata, porting di `BloodPressureSessionView`:
 *   riposo da seduti (5 min) → lettura 1 → pausa (1 min) → lettura 2 → …
 *   → riepilogo con la media → salvataggio.
 *
 * I timer si basano su una data di fine, non su un contatore: reggono la scheda
 * in secondo piano. A fine timer il browser suona (e, se le notifiche sono già
 * permesse e la pagina è nascosta, ne mostra una). Il campo sulle condizioni
 * della misura si vede in tutte le fasi e diventa la nota della misurazione.
 */
import { useCallback, useEffect, useRef, useState } from "react";
import BloodPressureReadingInputs from "./BloodPressureReadingInputs";
import {
  BP_PROTOCOL, CATEGORY_COLORS, averageReadings, categoryOf, isValidReading,
} from "../../services/bloodPressureStats";

const clock = (ms) => {
  const seconds = Math.ceil(Math.max(0, ms) / 1000);
  return `${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
};

/** Tre bip brevi: il contesto audio va creato dentro un clic (quello di «Inizia»). */
function beep(context) {
  if (!context) return;
  context.resume?.();
  [0, 0.35, 0.7].forEach((offset) => {
    const oscillator = context.createOscillator();
    const gain = context.createGain();
    const at = context.currentTime + offset;
    oscillator.frequency.value = 880;
    gain.gain.setValueAtTime(0.0001, at);
    gain.gain.exponentialRampToValueAtTime(0.25, at + 0.02);
    gain.gain.exponentialRampToValueAtTime(0.0001, at + 0.25);
    oscillator.connect(gain).connect(context.destination);
    oscillator.start(at);
    oscillator.stop(at + 0.27);
  });
}

function Ring({ fraction, label }) {
  const radius = 106;
  const length = 2 * Math.PI * radius;
  // Conto alla rovescia: l'anello parte pieno e si svuota in senso orario, col
  // capo fisso in alto (è la coda ad avanzare).
  return (
    <div className="bp-ring">
      <svg viewBox="0 0 240 240" aria-hidden="true">
        <circle cx="120" cy="120" r={radius} className="bp-ring-track" />
        {fraction > 0 && (
          <circle
            cx="120" cy="120" r={radius} className="bp-ring-value"
            strokeDasharray={`${length * fraction} ${length}`}
            strokeDashoffset={-length * (1 - fraction)}
            transform="rotate(-90 120 120)"
          />
        )}
      </svg>
      <span role="timer">{label}</span>
    </div>
  );
}

export default function BloodPressureSession({
  subjectName, plan, colorsByCategory, lastEntry, onSave, onClose, h,
}) {
  const w = h.bp;
  const s = w.session;
  const [phase, setPhase] = useState("intro"); // intro | rest | reading | gap | summary
  const [total, setTotal] = useState(() => Math.min(Math.max(plan?.readingsPerSession ?? 3, 1), 3));
  const [readings, setReadings] = useState([]);
  const [draft, setDraft] = useState(() => ({
    systolic: lastEntry?.avgSystolic ?? 120,
    diastolic: lastEntry?.avgDiastolic ?? 80,
    pulse: lastEntry?.avgPulse ?? null,
  }));
  const [notes, setNotes] = useState("");
  const [endsAt, setEndsAt] = useState(null);
  const [duration, setDuration] = useState(1);
  const [now, setNow] = useState(() => Date.now());
  const [confirmClose, setConfirmClose] = useState(false);
  const [saving, setSaving] = useState(false);
  const firstReadingAt = useRef(null);
  const audio = useRef(null);

  const running = phase === "rest" || phase === "gap";
  const remaining = endsAt ? Math.max(0, endsAt - now) : 0;

  const startTimer = (seconds) => {
    const at = Date.now();
    setNow(at);
    setDuration(seconds * 1000);
    setEndsAt(at + seconds * 1000);
  };

  const finishTimer = useCallback(
    (withSound) => {
      setEndsAt(null);
      setPhase("reading");
      if (!withSound) return;
      beep(audio.current);
      navigator.vibrate?.([200, 100, 200]);
      if (document.hidden && window.Notification?.permission === "granted") {
        const [title, body] =
          phase === "rest" ? [s.restOverTitle, s.restOverBody] : [s.gapOverTitle, s.gapOverBody];
        try {
          new window.Notification(title, { body });
        } catch {
          /* su Android la notifica dalla pagina non è permessa: resta il bip */
        }
      }
    },
    [phase, s]
  );

  // Un solo `setTimeout` per la fine (i browser non lo rallentano in secondo
  // piano quanto una catena), più un intervallo per ridisegnare l'orologio.
  useEffect(() => {
    if (!running || !endsAt) return undefined;
    let done = false;
    const end = () => {
      if (done) return;
      done = true;
      finishTimer(true);
    };
    const timeout = setTimeout(end, Math.max(0, endsAt - Date.now()));
    const tick = setInterval(() => {
      const at = Date.now();
      setNow(at);
      if (at >= endsAt) end();
    }, 500);
    return () => {
      clearTimeout(timeout);
      clearInterval(tick);
    };
  }, [running, endsAt, finishTimer]);

  // Schermo acceso durante la procedura, dove il browser lo permette.
  const active = phase === "rest" || phase === "reading" || phase === "gap";
  useEffect(() => {
    if (!active || !navigator.wakeLock) return undefined;
    let lock = null;
    let stopped = false;
    const request = async () => {
      if (document.hidden) return;
      try {
        const next = await navigator.wakeLock.request("screen");
        if (stopped) next.release();
        else lock = next;
      } catch {
        /* batteria scarica o permesso negato: si va avanti lo stesso */
      }
    };
    request();
    document.addEventListener("visibilitychange", request);
    return () => {
      stopped = true;
      document.removeEventListener("visibilitychange", request);
      lock?.release().catch(() => {});
    };
  }, [active]);

  // Chiudere o ricaricare la pagina a metà perderebbe le letture fatte.
  useEffect(() => {
    if (phase === "intro") return undefined;
    const warn = (event) => {
      event.preventDefault();
      event.returnValue = "";
    };
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [phase]);

  useEffect(() => () => { audio.current?.close?.().catch(() => {}); }, []);

  const start = () => {
    const Context = window.AudioContext || window.webkitAudioContext;
    if (Context && !audio.current) audio.current = new Context();
    audio.current?.resume?.();
    startTimer(BP_PROTOCOL.restSeconds);
    setPhase("rest");
  };

  const confirmReading = () => {
    const next = [...readings, { ...draft }];
    setReadings(next);
    if (!firstReadingAt.current) firstReadingAt.current = Date.now();
    if (next.length >= total) {
      setPhase("summary");
    } else {
      startTimer(BP_PROTOCOL.gapSeconds);
      setPhase("gap");
    }
  };

  const save = async () => {
    if (!readings.length) return onClose();
    setSaving(true);
    const ok = await onSave({
      measuredAt: firstReadingAt.current ?? Date.now(),
      readings,
      notes,
      planId: plan?.id ?? null,
    });
    if (!ok) setSaving(false);
    return undefined;
  };

  const requestClose = () => (phase === "intro" ? onClose() : setConfirmClose(true));

  const conditions = (
    <label className="sa-field bp-conditions">
      <strong>{s.conditions}</strong>
      <textarea
        value={notes} placeholder={s.conditionsPlaceholder}
        onChange={(e) => setNotes(e.target.value)}
      />
    </label>
  );

  const dots = (
    <div className="bp-dots" aria-hidden="true">
      {Array.from({ length: total }, (_, i) => (
        <span key={i} className={i < readings.length ? "on" : ""} />
      ))}
    </div>
  );

  const average = averageReadings(readings);
  const category = average ? categoryOf(average.systolic, average.diastolic) : null;

  return (
    <div className="modal-overlay">
      <div className="modal-panel bp-session" role="dialog" aria-modal="true" aria-label={s.title}>
        <div className="modal-header">
          <button className="modal-icon-btn" onClick={requestClose} aria-label={w.close}>✕</button>
          <strong>{s.title}</strong>
          <span style={{ width: 34 }} />
        </div>

        {confirmClose && (
          <div className="bp-confirm" role="alertdialog" aria-label={s.closeTitle}>
            <strong>{s.closeTitle}</strong>
            {readings.length > 0 && (
              <button className="bp-primary" disabled={saving} onClick={save}>{s.saveDone}</button>
            )}
            <button className="modal-delete-btn" onClick={onClose}>{s.exitWithoutSaving}</button>
            <button className="bp-soft-btn" onClick={() => setConfirmClose(false)}>{s.keepGoing}</button>
          </div>
        )}

        {phase === "intro" && (
          <>
            <div className="bp-session-head">
              <h3>{s.guided}</h3>
              <p>{subjectName}</p>
            </div>
            <ol className="bp-steps">
              {s.steps.map((step) => <li key={step}>{step}</li>)}
            </ol>
            <div className="bp-segment-block">
              <strong>{s.howMany}</strong>
              <div className="bp-segment" role="group" aria-label={s.howMany}>
                {[1, 2, 3].map((n) => (
                  <button
                    key={n} type="button" className={total === n ? "on" : ""}
                    aria-pressed={total === n} onClick={() => setTotal(n)}
                  >
                    {n}
                  </button>
                ))}
              </div>
            </div>
            {conditions}
            <button className="bp-primary" onClick={start}>{s.start}</button>
            <p className="bp-note">{s.keepOpen}</p>
          </>
        )}

        {running && (
          <>
            <div className="bp-session-head">
              <h3>{phase === "rest" ? s.rest : s.gap}</h3>
            </div>
            <Ring fraction={Math.min(1, remaining / duration)} label={clock(remaining)} />
            <p className="bp-session-message">
              {phase === "rest" ? s.restMessage : s.gapMessage(readings.length + 1, total)}
            </p>
            {dots}
            <button className="bp-link" onClick={() => finishTimer(false)}>
              {phase === "rest" ? s.skipRest : s.skipGap}
            </button>
          </>
        )}

        {phase === "reading" && (
          <>
            <div className="bp-session-head">
              <h3>{s.readingOf(readings.length + 1, total)}</h3>
              <p>{s.readingHint}</p>
            </div>
            {dots}
            <div className="bp-card">
              <BloodPressureReadingInputs reading={draft} onChange={setDraft} w={w.entry} />
            </div>
            {!isValidReading(draft) && <p className="bp-error">{w.entry.invalid}</p>}
            <button className="bp-primary" disabled={!isValidReading(draft)} onClick={confirmReading}>
              {readings.length + 1 < total ? s.confirmContinue : s.confirm}
            </button>
          </>
        )}

        {phase === "summary" && average && (
          <>
            <div className="bp-session-head"><h3>{s.completed}</h3></div>
            <div className="bp-card bp-result">
              <span>{readings.length > 1 ? s.averageValue : s.value}</span>
              <strong>{average.systolic}/{average.diastolic}</strong>
              <span>mmHg</span>
              {average.pulse != null && <span>♥ {average.pulse}</span>}
              {colorsByCategory && (
                <em style={{ background: `color-mix(in srgb, ${CATEGORY_COLORS[category]} 22%, transparent)` }}>
                  {w.categories[category]}
                </em>
              )}
            </div>
            {readings.length > 1 && (
              <div className="bp-card">
                {readings.map((r, i) => (
                  <div key={i} className="bp-summary-row">
                    <span>{w.entry.reading(i + 1)}</span>
                    <strong>{r.systolic}/{r.diastolic}{r.pulse != null ? ` · ${r.pulse}` : ""}</strong>
                  </div>
                ))}
              </div>
            )}
          </>
        )}

        {/* Un'istanza sola fuori dalle fasi di mezzo: se il timer finisce mentre
            si scrive, il campo non perde il fuoco. */}
        {phase !== "intro" && conditions}

        {phase === "summary" && (
          <button className="bp-primary" disabled={saving} onClick={save}>{s.save}</button>
        )}
      </div>
    </div>
  );
}
