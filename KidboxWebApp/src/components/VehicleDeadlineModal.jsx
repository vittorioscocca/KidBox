import { useState } from "react";
import Modal from "./Modal";
import { useTranslation } from "../i18n/LocaleContext";
import { ALLOWED_OFFSETS, DEFAULT_OFFSETS } from "../services/vehicles";
import {
  decodeRepeat,
  FIXED_FIELDS,
  FIXED_KINDS,
  parseRepeat,
  REPEAT_UNITS,
} from "../services/vehicleDeadlines";

// Data locale, non UTC: `toISOString` sposterebbe di un giorno le ore serali.
const toDateInput = (millis) => {
  const d = new Date(millis);
  const two = (n) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())}`;
};
/** A mezzogiorno, come su Android: il fuso non cambia il giorno. */
const fromDateInput = (value) => {
  const [y, m, d] = value.split("-").map(Number);
  return new Date(y, m - 1, d, 12).getTime();
};

const PRESETS = { daily: "day", weekly: "week", monthly: "month", yearly: "year" };
const choiceOf = (rule) => {
  if (!rule) return "never";
  if (rule.every !== 1) return "custom";
  return Object.keys(PRESETS).find((k) => PRESETS[k] === rule.unit);
};

/** I valori con cui si apre il modulo per quel tipo di scadenza. */
function initialValues(vehicle, kind, custom) {
  let anchor = null;
  let offsets = DEFAULT_OFFSETS;
  let rule = null;
  if (custom) {
    anchor = custom.date;
    offsets = custom.reminderOffsets;
    rule = parseRepeat(custom.repeatUnit, custom.repeatEvery);
  } else if (kind !== "custom" && vehicle[FIXED_FIELDS[kind]]) {
    anchor = vehicle[FIXED_FIELDS[kind]];
    offsets = vehicle.reminderOffsets[kind] || DEFAULT_OFFSETS;
    rule = decodeRepeat(vehicle.deadlineRepeats?.[kind]);
  }
  return {
    anchor,
    date: toDateInput(anchor || Date.now()),
    offsets,
    choice: choiceOf(rule),
    every: String(rule?.every || 2),
    unit: rule?.unit || "month",
  };
}

/**
 * Scadenza di un veicolo: una delle quattro fisse o una col nome libero, con
 * preavvisi e ripetizione. `target`: `{ kind, customId, isEditing }`.
 * `onSave(kind, values | null)`: null elimina.
 */
export default function VehicleDeadlineModal({ vehicle, target, onSave, onClose }) {
  const { t } = useTranslation();
  const g = t.garage;
  const [custom] = useState(() => (vehicle.customDeadlines || []).find((c) => c.id === target.customId) || null);
  const [kind, setKind] = useState(target.kind);
  const [name, setName] = useState(custom?.title || "");
  const [form, setForm] = useState(() => initialValues(vehicle, target.kind, custom));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState(null);
  const set = (patch) => setForm((f) => ({ ...f, ...patch }));

  const kindLabel = (k) => (k === "custom" ? g.deadlineOther : g[k === "service" ? "nextService" : k]);
  const choiceLabels = {
    never: g.repeatNever,
    daily: g.repeatDaily,
    weekly: g.repeatWeekly,
    monthly: g.repeatMonthly,
    yearly: g.repeatYearly,
    custom: g.repeatCustom,
  };

  const run = async (values) => {
    setSaving(true);
    try {
      await onSave(kind, values);
      onClose();
    } catch (err) {
      setError(err.message);
      setSaving(false);
    }
  };

  const submit = (e) => {
    e.preventDefault();
    if (!form.date) return;
    // Nome che non si apre (manca la chiave): la data si può cambiare lo stesso.
    if (kind === "custom" && !name.trim() && !custom?.titleEnc) return;
    const repeat =
      form.choice === "custom"
        ? parseRepeat(form.unit, Number(form.every))
        : parseRepeat(PRESETS[form.choice], 1);
    // Data non toccata: resta l'istante salvato, ora compresa.
    const unchanged = form.anchor && toDateInput(form.anchor) === form.date;
    run({
      title: name,
      date: unchanged ? form.anchor : fromDateInput(form.date),
      reminderOffsets: [...form.offsets].sort((a, b) => a - b),
      repeat,
    });
  };

  const overwrites = !target.isEditing && kind !== "custom" && Boolean(vehicle[FIXED_FIELDS[kind]]);

  return (
    <Modal onClose={onClose}>
      <form className="pw-form" onSubmit={submit}>
        <h2>{target.isEditing ? g.editDeadline : g.newDeadline}</h2>

        {target.isEditing ? (
          kind !== "custom" && <p>{kindLabel(kind)}</p>
        ) : (
          <label>
            {g.eventType}
            <select
              value={kind}
              onChange={(e) => {
                setKind(e.target.value);
                setForm(initialValues(vehicle, e.target.value, null));
              }}
            >
              {[...FIXED_KINDS, "custom"].map((k) => (
                <option key={k} value={k}>{kindLabel(k)}</option>
              ))}
            </select>
          </label>
        )}

        {kind === "custom" && (
          <label>
            {g.deadlineName}
            <input
              value={name}
              onChange={(e) => setName(e.target.value)}
              autoFocus={!target.isEditing}
              required={!custom?.titleEnc}
            />
          </label>
        )}

        <label>
          {g.deadlineDate}
          <input type="date" value={form.date} onChange={(e) => set({ date: e.target.value })} required />
        </label>

        <label>
          {g.repeat}
          <select value={form.choice} onChange={(e) => set({ choice: e.target.value })}>
            {Object.entries(choiceLabels).map(([value, label]) => (
              <option key={value} value={value}>{label}</option>
            ))}
          </select>
        </label>

        {form.choice === "custom" && (
          <div className="wl-two">
            <label>
              {g.repeatEvery}
              <input
                type="number"
                min="1"
                max="999"
                step="1"
                value={form.every}
                onChange={(e) => set({ every: e.target.value })}
                required
              />
            </label>
            <label>
              {g.repeatUnit}
              <select value={form.unit} onChange={(e) => set({ unit: e.target.value })}>
                {REPEAT_UNITS.map((u) => (
                  <option key={u} value={u}>{g.units[u]}</option>
                ))}
              </select>
            </label>
          </div>
        )}

        <div className="gar-offsets">
          <div className="gar-offset-row">
            <span className="gar-offset-label">{g.reminderOffsets}</span>
            <div className="pw-chips">
              {ALLOWED_OFFSETS.map((n) => (
                <button
                  type="button"
                  key={n}
                  className={"pw-chip" + (form.offsets.includes(n) ? " selected" : "")}
                  onClick={() =>
                    set({
                      offsets: form.offsets.includes(n)
                        ? form.offsets.filter((v) => v !== n)
                        : [...form.offsets, n],
                    })
                  }
                >
                  {n === 0 ? g.offsetSameDay : g.offsetDays(n)}
                </button>
              ))}
            </div>
          </div>
        </div>

        <p className="pw-hint">{g.deadlinePhoneHint}</p>
        {overwrites && <p className="pw-hint">{g.deadlineOverwrites}</p>}
        {error && <p className="error">{error}</p>}

        <div className="pw-form-actions">
          {target.isEditing && (
            <button
              type="button"
              className="pw-danger"
              disabled={saving}
              onClick={() => {
                if (window.confirm(g.confirmDeleteDeadline)) run(null);
              }}
            >
              {g.delete}
            </button>
          )}
          <button type="button" onClick={onClose}>{g.cancel}</button>
          <button type="submit" className="pw-btn-primary" disabled={saving}>{g.save}</button>
        </div>
      </form>
    </Modal>
  );
}
