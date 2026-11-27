/**
 * Sistolica, diastolica e frequenza di una lettura. Sul telefono sono rotelle;
 * qui sono campi numerici con i tasti − e +, che si possono anche digitare.
 *
 * Il valore resta quello digitato (anche vuoto o fuori scala) finché non si
 * conferma: correggerlo mentre si scrive impedirebbe di battere «120».
 */
import { BP_RANGES } from "../../services/bloodPressureStats";

function NumberField({ label, unit, value, range, fallback, onChange, w }) {
  const bump = (delta) => {
    const base = Number.isInteger(value) ? value + delta : fallback;
    onChange(Math.min(range.max, Math.max(range.min, base)));
  };
  return (
    <div className="bp-number">
      <span className="bp-number-label">{label}</span>
      <span className="bp-number-row">
        <button type="button" onClick={() => bump(-1)} aria-label={`${w.less}: ${label}`}>−</button>
        <input
          type="number"
          inputMode="numeric"
          min={range.min}
          max={range.max}
          value={value ?? ""}
          placeholder="—"
          aria-label={label}
          onFocus={(e) => e.target.select()}
          onChange={(e) =>
            onChange(e.target.value === "" ? null : Math.round(Number(e.target.value)))
          }
        />
        <button type="button" onClick={() => bump(1)} aria-label={`${w.more}: ${label}`}>+</button>
      </span>
      <span className="bp-number-unit">{unit}</span>
    </div>
  );
}

export default function BloodPressureReadingInputs({ reading, onChange, w }) {
  return (
    <div className="bp-reading-inputs">
      <NumberField
        label={w.systolic} unit="mmHg" value={reading.systolic} range={BP_RANGES.systolic}
        fallback={120} w={w} onChange={(systolic) => onChange({ ...reading, systolic })}
      />
      <NumberField
        label={w.diastolic} unit="mmHg" value={reading.diastolic} range={BP_RANGES.diastolic}
        fallback={80} w={w} onChange={(diastolic) => onChange({ ...reading, diastolic })}
      />
      <NumberField
        label={w.heartRate} unit="bpm" value={reading.pulse} range={BP_RANGES.pulse}
        fallback={70} w={w} onChange={(pulse) => onChange({ ...reading, pulse })}
      />
    </div>
  );
}
