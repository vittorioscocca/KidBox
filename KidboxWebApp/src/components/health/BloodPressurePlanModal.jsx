/**
 * Programma di misurazione, porting di `BloodPressurePlanView`: per quanto
 * tempo, quante letture per sessione (2 o 3, su cui si calcola la media) e a che
 * ore ricordarlo. Dal browser i promemoria non partono, e il form lo dice.
 */
import { useState } from "react";
import Modal from "../Modal";
import {
  BP_DEFAULT_REMINDERS, BP_MAX_REMINDERS, BP_PLAN_DURATIONS, minutesFromTime,
  nextSuggestedMinutes, timeString,
} from "../../services/bloodPressureStats";

let timeKey = 0;
const row = (minutes) => ({ key: ++timeKey, value: timeString(minutes) });

export default function BloodPressurePlanModal({ plan, formatDate, onSave, onEnd, onClose, h }) {
  const w = h.bp;
  const f = w.planForm;
  const [duration, setDuration] = useState(plan?.durationRaw ?? "week");
  const [readingsPerSession, setReadingsPerSession] = useState(plan?.readingsPerSession ?? 3);
  const [reminderOn, setReminderOn] = useState(plan ? plan.reminderOn : true);
  const [times, setTimes] = useState(() => {
    const saved = [...(plan?.reminderMinutes ?? [])].sort((a, b) => a - b);
    return (saved.length ? saved : BP_DEFAULT_REMINDERS).map(row);
  });
  const [saving, setSaving] = useState(false);

  const minutes = [...new Set(times.map((t) => minutesFromTime(t.value)).filter((m) => m != null))]
    .sort((a, b) => a - b);
  const canSave = !saving && (!reminderOn || minutes.length > 0);

  const submit = async () => {
    setSaving(true);
    const ok = await onSave({ duration, readingsPerSession, reminderOn, reminderMinutes: minutes });
    if (!ok) setSaving(false);
  };

  return (
    <Modal onClose={onClose}>
      <div className="modal-header">
        <button className="modal-text-btn" onClick={onClose}>{h.cancel}</button>
        <strong>{plan ? f.title : f.newTitle}</strong>
        <button className="modal-save-btn" disabled={!canSave} onClick={submit}>{h.save}</button>
      </div>

      {plan ? (
        <div className="bp-card">
          <div className="bp-summary-row"><span>{f.duration}</span><strong>{f.durations[plan.durationRaw]}</strong></div>
          {plan.endDate != null && (
            <div className="bp-summary-row"><span>{f.until}</span><strong>{formatDate(plan.endDate - 1)}</strong></div>
          )}
          <p className="bp-note">{f.durationLocked}</p>
        </div>
      ) : (
        <label className="sa-field">
          {f.duration}
          <select value={duration} onChange={(e) => setDuration(e.target.value)}>
            {BP_PLAN_DURATIONS.map((d) => <option key={d} value={d}>{f.durations[d]}</option>)}
          </select>
        </label>
      )}

      <div className="bp-segment-block">
        <strong>{f.perSession}</strong>
        <div className="bp-segment" role="group" aria-label={f.perSession}>
          {[2, 3].map((n) => (
            <button
              key={n} type="button" className={readingsPerSession === n ? "on" : ""}
              aria-pressed={readingsPerSession === n} onClick={() => setReadingsPerSession(n)}
            >
              {n}
            </button>
          ))}
        </div>
        <p className="bp-note">{f.perSessionNote}</p>
      </div>

      <label className="sa-inline-check">
        <input type="checkbox" checked={reminderOn} onChange={(e) => setReminderOn(e.target.checked)} />
        {f.reminders}
      </label>

      {reminderOn && (
        <>
          {times.map((time, index) => (
            <div key={time.key} className="bp-time-row">
              <span>{f.time(index + 1)}</span>
              <input
                type="time" value={time.value} aria-label={f.time(index + 1)}
                onChange={(e) =>
                  setTimes(times.map((t) => (t.key === time.key ? { ...t, value: e.target.value } : t)))
                }
              />
              {times.length > 1 && (
                <button
                  type="button" className="bp-link bp-danger" aria-label={f.removeTime}
                  onClick={() => setTimes(times.filter((t) => t.key !== time.key))}
                >
                  ✕
                </button>
              )}
            </div>
          ))}
          {times.length < BP_MAX_REMINDERS && (
            <button
              type="button" className="bp-link"
              onClick={() => setTimes([...times, row(nextSuggestedMinutes(minutes))])}
            >
              + {f.addTime}
            </button>
          )}
          <p className="bp-note">{f.remindersWebNote}</p>
        </>
      )}

      {plan && (
        <button
          type="button" className="modal-delete-btn"
          onClick={() => { if (window.confirm(f.confirmEnd)) onEnd(); }}
        >
          {f.end}
        </button>
      )}
    </Modal>
  );
}
