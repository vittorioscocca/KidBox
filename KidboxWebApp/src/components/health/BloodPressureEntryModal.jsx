/**
 * Inserimento e modifica di una misurazione, porting di
 * `BloodPressureEntryEditView`: una o più letture ravvicinate, data e ora, note.
 * La media si aggiorna mentre si compila.
 */
import { useState } from "react";
import Modal from "../Modal";
import BloodPressureReadingInputs from "./BloodPressureReadingInputs";
import { averageReadings, isValidReading } from "../../services/bloodPressureStats";

const pad = (n) => String(n).padStart(2, "0");

/** `yyyy-MM-ddTHH:mm` in ora locale, come lo vuole `<input type="datetime-local">`. */
const toLocalInput = (ms) => {
  const d = new Date(ms);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
};

let rowKey = 0;
const withKey = (reading) => ({ ...reading, key: ++rowKey });

export default function BloodPressureEntryModal({ entry, lastEntry, onSave, onDelete, onClose, h }) {
  const w = h.bp;
  // Come punto di partenza, l'ultima misurazione di questa persona.
  const [rows, setRows] = useState(() => {
    if (entry?.readings.length) return entry.readings.map(withKey);
    const base = entry || lastEntry;
    return [
      withKey({
        systolic: base?.avgSystolic ?? 120,
        diastolic: base?.avgDiastolic ?? 80,
        pulse: base?.avgPulse ?? null,
      }),
    ];
  });
  const [when, setWhen] = useState(() => toLocalInput(entry?.measuredAt ?? Date.now()));
  const [notes, setNotes] = useState(entry?.notes ?? "");

  const valid = rows.every(isValidReading);
  const average = valid && rows.length > 1 ? averageReadings(rows) : null;

  const save = () => {
    // Il campo ha il minuto: se non è stato toccato si tiene l'ora esatta di prima.
    const untouched = entry && when === toLocalInput(entry.measuredAt);
    const parsed = new Date(when).getTime();
    const measuredAt = untouched ? entry.measuredAt : Number.isFinite(parsed) ? parsed : Date.now();
    onSave({
      measuredAt: Math.min(measuredAt, Date.now() + 60_000),
      readings: rows.map(({ systolic, diastolic, pulse }) => ({ systolic, diastolic, pulse })),
      notes,
    });
  };

  return (
    <Modal onClose={onClose}>
      <div className="modal-header">
        <button className="modal-text-btn" onClick={onClose}>{h.cancel}</button>
        <strong>{entry ? w.entry.title : w.entry.newTitle}</strong>
        <button className="modal-save-btn" disabled={!valid} onClick={save}>{h.save}</button>
      </div>

      {rows.map((row, index) => (
        <div key={row.key} className="bp-card">
          <div className="bp-card-head">
            <strong>{w.entry.reading(index + 1)}</strong>
            {rows.length > 1 && (
              <button
                type="button" className="bp-link bp-danger"
                onClick={() => setRows(rows.filter((r) => r.key !== row.key))}
              >
                {w.entry.removeReading}
              </button>
            )}
          </div>
          <BloodPressureReadingInputs
            reading={row}
            w={w.entry}
            onChange={(next) => setRows(rows.map((r) => (r.key === row.key ? next : r)))}
          />
        </div>
      ))}

      <button
        type="button" className="bp-soft-btn"
        onClick={() => setRows([...rows, withKey({ ...rows[rows.length - 1] })])}
      >
        + {w.entry.addClose}
      </button>

      {!valid && <p className="bp-error">{w.entry.invalid}</p>}

      {average && (
        <div className="bp-average">
          <span>{w.averageOfReadings(rows.length)}</span>
          <strong>{average.systolic}/{average.diastolic} mmHg</strong>
          {average.pulse != null && <span>{w.pulse}: {average.pulse}</span>}
        </div>
      )}

      <label className="sa-field">
        {w.entry.date}
        <input
          type="datetime-local" value={when} max={toLocalInput(Date.now())}
          onChange={(e) => setWhen(e.target.value)}
        />
      </label>
      <label className="sa-field">
        {w.entry.notes}
        <textarea value={notes} onChange={(e) => setNotes(e.target.value)} />
      </label>

      {entry && (
        <button
          type="button" className="modal-delete-btn"
          onClick={() => { if (window.confirm(w.entry.confirmRemove)) onDelete(); }}
        >
          {w.entry.remove}
        </button>
      )}
    </Modal>
  );
}
