/**
 * Cure — porting di `PediatricTreatmentsView` / `PediatricTreatmentEditView`.
 *
 * La griglia delle dosi replica la logica di `KBDoseLog`: un documento per
 * (cura, giorno, slot) con id deterministico, così la spunta messa qui è la
 * stessa che il telefono vede e viceversa.
 *
 * Il promemoria della cura resta una notifica locale del dispositivo: qui si
 * mostra il suo stato e lo si trasporta invariato, senza fingere di armarlo.
 */
import { useEffect, useMemo, useState } from "react";
import Modal from "../Modal";
import {
  DOSAGE_UNITS,
  deleteTreatment,
  doseLogId,
  isScheduledDoseDay,
  clearDose,
  saveTreatment,
  setDoseTaken,
  totalDoses,
  treatmentTag,
} from "../../services/health";
import {
  MAX_MONTHS,
  daysForMonths,
  durationLabel,
  endDateFor,
  wholeMonths,
} from "../../services/treatmentDuration";
import HealthAttachments from "./HealthAttachments";
import TreatmentsDayView from "./TreatmentsDayView";
import PeriodFilter, { emptyPeriod, inPeriod } from "./PeriodFilter";
import { frequencyLabel } from "../../services/healthContext";
import {
  Field,
  ModuleHeader,
  fmtDate,
  fromDateInput,
  localeTag,
  toDateInput,
} from "./shared";

const emptyTreatment = () => ({
  drugName: "",
  activeIngredient: "",
  dosageValue: "",
  dosageUnit: "ml",
  isLongTerm: false,
  durationDays: 5,
  startDate: Date.now(),
  endDate: null,
  dailyFrequency: 1,
  intervalBetweenDosesDays: 0,
  scheduleTimes: ["08:00"],
  isActive: true,
  notes: "",
  reminderEnabled: false,
});

export default function HealthTreatments({
  familyId,
  userId,
  subject,
  treatments,
  activeTreatments,
  doseLogs,
  attachments,
  h,
  locale,
  onError,
  onBack,
  openItemId = null,
  onItemOpened,
}) {
  const c = h.treatments;
  const [editing, setEditing] = useState(null);
  const [openId, setOpenId] = useState(null);
  // Da un link dell'assistente (`Salute`): la voce si apre appena è nella lista.
  useEffect(() => {
    if (!openItemId || !treatments.some((item) => item.id === openItemId)) return;
    setOpenId(openItemId);
    onItemOpened?.();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [openItemId, treatments]);
  const [showEnded, setShowEnded] = useState(false);
  const [period, setPeriod] = useState(emptyPeriod);
  const [search, setSearch] = useState("");
  // Lista | Calendario (vista a giorno con linea del tempo), come su iOS e Android.
  const [view, setView] = useState("list");

  const activeIds = useMemo(
    () => new Set(activeTreatments.map((t) => t.id)),
    [activeTreatments]
  );
  const q = search.trim().toLowerCase();
  const shown = treatments.filter((t) => {
    if (!showEnded && !activeIds.has(t.id)) return false;
    // Riferimento come su iOS: la più recente fra inizio e fine.
    if (!inPeriod(Math.max(t.startDate || 0, t.endDate || 0) || null, period)) return false;
    if (!q) return true;
    return [t.drugName, t.activeIngredient, t.notes]
      .filter(Boolean)
      .some((x) => x.toLowerCase().includes(q));
  });

  const takenFor = (treatmentId) =>
    doseLogs.filter((l) => l.treatmentId === treatmentId && l.taken).length;

  const remove = async (id) => {
    if (!window.confirm(c.confirmDelete)) return;
    try {
      await deleteTreatment({ familyId, userId, id });
      setOpenId(null);
    } catch (err) {
      onError(err);
    }
  };

  const toggleDose = async (treatment, dayNumber, slotIndex, taken) => {
    try {
      await setDoseTaken({
        familyId,
        userId,
        childId: subject.id,
        treatmentId: treatment.id,
        dayNumber,
        slotIndex,
        scheduledTime: treatment.scheduleTimes[slotIndex] || "",
        taken,
      });
    } catch (err) {
      onError(err);
    }
  };

  const takeDose = async (treatment, dayNumber, slotIndex, scheduledTime, takenAt) => {
    try {
      await setDoseTaken({
        familyId,
        userId,
        childId: subject.id,
        treatmentId: treatment.id,
        dayNumber,
        slotIndex,
        scheduledTime,
        taken: true,
        takenAt,
      });
    } catch (err) {
      onError(err);
    }
  };

  // «Saltata» = log con taken: false (come iOS).
  const skipDose = async (treatment, dayNumber, slotIndex, scheduledTime) => {
    try {
      await setDoseTaken({
        familyId,
        userId,
        childId: subject.id,
        treatmentId: treatment.id,
        dayNumber,
        slotIndex,
        scheduledTime,
        taken: false,
      });
    } catch (err) {
      onError(err);
    }
  };

  const undoDose = async (treatment, dayNumber, slotIndex) => {
    try {
      await clearDose({ familyId, userId, treatmentId: treatment.id, dayNumber, slotIndex });
    } catch (err) {
      onError(err);
    }
  };

  const calendarTreatments = treatments.filter((t) => !t.isDeleted);
  const showCalendar = view === "calendar" && calendarTreatments.length > 0;

  return (
    <div className="sa-page">
      <ModuleHeader title={c.title} onBack={onBack} backLabel={h.back}>
        {treatments.length > 0 && (
          <span className="td-toggle" role="group">
            <button
              className={view === "list" ? "on" : ""}
              title={c.day.viewList}
              aria-label={c.day.viewList}
              aria-pressed={view === "list"}
              onClick={() => setView("list")}
            >
              ☰
            </button>
            <button
              className={view === "calendar" ? "on" : ""}
              title={c.day.viewCalendar}
              aria-label={c.day.viewCalendar}
              aria-pressed={view === "calendar"}
              onClick={() => setView("calendar")}
            >
              ▦
            </button>
          </span>
        )}
        <button className="pw-btn-primary" onClick={() => setEditing(emptyTreatment())}>
          + {c.add}
        </button>
      </ModuleHeader>

      {showCalendar ? (
        <TreatmentsDayView
          treatments={calendarTreatments}
          doseLogs={doseLogs}
          c={c}
          locale={localeTag(locale)}
          onTake={takeDose}
          onSkip={skipDose}
          onUndo={undoDose}
          onOpen={(id) => {
            setView("list");
            setShowEnded(true);
            setOpenId(id);
          }}
        />
      ) : (
      <>
      <div className="sa-filters">
        <input
          className="sa-search"
          placeholder={c.searchPlaceholder}
          value={search}
          onChange={(e) => setSearch(e.target.value)}
        />
        <button
          className={"sa-chip" + (showEnded ? " on" : "")}
          style={showEnded ? { background: "var(--accent)" } : undefined}
          onClick={() => setShowEnded((x) => !x)}
        >
          {c.showEnded}
        </button>
      </div>
      <PeriodFilter value={period} onChange={setPeriod} h={h} tint="#9973D9" />

      {shown.length === 0 ? (
        <p className="pw-empty">{treatments.length === 0 ? c.empty : h.noResults}</p>
      ) : (
        <ul className="sa-list">
          {shown.map((t) => {
            const total = totalDoses(t);
            const taken = takenFor(t.id);
            const isOpen = openId === t.id;
            return (
              <li key={t.id} className="sa-item" style={{ flexDirection: "column" }}>
                <div style={{ display: "flex", gap: 12, width: "100%" }}>
                  <span
                    className="sa-item-dot"
                    style={{ background: activeIds.has(t.id) ? "#9973D9" : "var(--muted)" }}
                  />
                  <span className="sa-item-body">
                    <span className="sa-item-title">
                      {t.drugName}
                      {t.activeIngredient ? ` · ${t.activeIngredient}` : ""}
                    </span>
                    <span className="sa-item-meta">
                      {[
                        `${t.dosageValue} ${t.dosageUnit}`,
                        frequencyLabel(t, locale),
                        t.isLongTerm ? c.longTerm : durationLabel(t.durationDays, t.startDate, c),
                        `${c.from} ${fmtDate(t.startDate, locale)}`,
                      ].join(" · ")}
                    </span>
                    {total > 0 && (
                      <>
                        <span className="sa-item-meta">{c.progress(taken, total)}</span>
                        <span className="sa-progress">
                          <span
                            style={{ width: `${Math.min(100, (taken / total) * 100)}%` }}
                          />
                        </span>
                      </>
                    )}
                    {t.notes && <span className="sa-item-note">{t.notes}</span>}
                  </span>
                  <span className="sa-item-actions">
                    <button onClick={() => setOpenId(isOpen ? null : t.id)}>
                      {isOpen ? c.hideDoses : c.showDoses}
                    </button>
                    <button onClick={() => setEditing(t)}>{h.edit}</button>
                    <button className="pw-danger" onClick={() => remove(t.id)}>
                      {h.delete}
                    </button>
                  </span>
                </div>

                {isOpen && (
                  <>
                    <DoseGrid
                      treatment={t}
                      doseLogs={doseLogs}
                      c={c}
                      locale={locale}
                      onToggle={toggleDose}
                    />
                    <HealthAttachments
                      familyId={familyId}
                      userId={userId}
                      childId={subject.id}
                      tag={treatmentTag(t.id)}
                      attachments={attachments}
                      h={h}
                      onError={onError}
                    />
                  </>
                )}
              </li>
            );
          })}
        </ul>
      )}
      </>
      )}

      {editing && (
        <TreatmentModal
          treatment={editing}
          h={h}
          onClose={() => setEditing(null)}
          onSave={async (draft) => {
            try {
              await saveTreatment({ familyId, userId, childId: subject.id, treatment: draft });
              setEditing(null);
            } catch (err) {
              onError(err);
            }
          }}
        />
      )}
    </div>
  );
}

/**
 * Calendario delle dosi. Le cure a lungo termine non hanno una fine, quindi non
 * hanno una griglia: si mostrano i 14 giorni a partire dall'inizio, come fa il
 * telefono, per non generare righe all'infinito.
 */
function DoseGrid({ treatment, doseLogs, c, locale, onToggle }) {
  const days = treatment.isLongTerm ? 14 : Math.max(1, treatment.durationDays);
  const slots = treatment.intervalBetweenDosesDays > 0 ? 1 : treatment.dailyFrequency;

  const logById = useMemo(() => {
    const map = new Map();
    for (const l of doseLogs) map.set(l.id, l);
    return map;
  }, [doseLogs]);

  const rows = [];
  for (let day = 1; day <= days; day += 1) {
    if (!isScheduledDoseDay(treatment, day - 1)) continue;
    const date = new Date(treatment.startDate);
    date.setDate(date.getDate() + (day - 1));
    rows.push({ day, date: date.getTime() });
  }

  return (
    <div className="sa-doses">
      {rows.map(({ day, date }) => (
        <div key={day} className="sa-dose-day">
          <span className="sa-dose-label">{fmtDate(date, locale)}</span>
          <span className="sa-dose-slots">
            {Array.from({ length: slots }, (_, slotIndex) => {
              const log = logById.get(doseLogId(treatment.id, day, slotIndex));
              const taken = Boolean(log?.taken);
              return (
                <button
                  key={slotIndex}
                  className={"sa-dose" + (taken ? " taken" : "")}
                  onClick={() => onToggle(treatment, day, slotIndex, !taken)}
                >
                  {treatment.scheduleTimes[slotIndex] || c.dose(slotIndex + 1)}
                </button>
              );
            })}
          </span>
        </div>
      ))}
    </div>
  );
}

function TreatmentModal({ treatment, h, onSave, onClose }) {
  const c = h.treatments;
  const [draft, setDraft] = useState({
    ...emptyTreatment(),
    ...treatment,
    activeIngredient: treatment.activeIngredient ?? "",
    notes: treatment.notes ?? "",
    dosageValue: treatment.dosageValue ?? "",
    scheduleTimes: treatment.scheduleTimes?.length
      ? treatment.scheduleTimes
      : ["08:00"],
  });
  const [saving, setSaving] = useState(false);
  const set = (patch) => setDraft((d) => ({ ...d, ...patch }));

  // La durata si scrive in giorni o in mesi: i due valori restano separati, così
  // cambiare unità non tocca quello già impostato. Mesi interi si riaprono in mesi.
  const [savedMonths] = useState(() => wholeMonths(draft.durationDays, draft.startDate));
  const [inMonths, setInMonths] = useState(savedMonths != null);
  const [months, setMonths] = useState(savedMonths ?? 1);
  // Il tetto vale solo in salita: una cura più lunga non si accorcia da sola.
  const monthCap = Math.max(MAX_MONTHS, savedMonths ?? 0);
  const asCount = (value) => Math.max(1, Math.floor(Number(value) || 1));
  const monthCount = Math.min(asCount(months), monthCap);
  const [openedAt] = useState(() => Date.now());
  const start = draft.startDate || openedAt;
  const durationDays = inMonths ? daysForMonths(monthCount, start) : asCount(draft.durationDays);

  /**
   * Cambiando il numero di dosi al giorno la lista degli orari deve seguirlo:
   * altrimenti restano slot senza orario, e la griglia mostra «Dose 3» al posto
   * dell'ora.
   */
  const setFrequency = (value) => {
    const freq = Math.max(1, Math.min(8, Number(value) || 1));
    const times = [...draft.scheduleTimes];
    while (times.length < freq) times.push("08:00");
    set({ dailyFrequency: freq, scheduleTimes: times.slice(0, freq) });
  };

  const submit = async () => {
    setSaving(true);
    await onSave({
      ...draft,
      startDate: start,
      durationDays,
      // La fine segue sempre la durata, come sui telefoni: è da `endDate` che
      // una cura passa fra le terminate.
      endDate: draft.isLongTerm ? null : endDateFor(durationDays, start),
      dosageValue: Number(String(draft.dosageValue).replace(",", ".")) || 0,
    });
    setSaving(false);
  };

  return (
    <Modal onClose={onClose}>
      <div className="modal-header">
        <button className="modal-text-btn" onClick={onClose}>
          {h.cancel}
        </button>
        <strong>{draft.id ? c.editTitle : c.add}</strong>
        <button
          className="modal-save-btn"
          disabled={saving || !draft.drugName.trim()}
          onClick={submit}
        >
          {h.save}
        </button>
      </div>

      <Field label={c.drugName}>
        <input value={draft.drugName} onChange={(e) => set({ drugName: e.target.value })} />
      </Field>
      <Field label={c.activeIngredient}>
        <input
          value={draft.activeIngredient}
          onChange={(e) => set({ activeIngredient: e.target.value })}
        />
      </Field>

      <div className="sa-grid-2">
        <Field label={c.dosage}>
          <input
            inputMode="decimal"
            value={draft.dosageValue}
            onChange={(e) => set({ dosageValue: e.target.value })}
          />
        </Field>
        <Field label={c.unit}>
          <select
            value={draft.dosageUnit}
            onChange={(e) => set({ dosageUnit: e.target.value })}
          >
            {DOSAGE_UNITS.map((u) => (
              <option key={u} value={u}>
                {u}
              </option>
            ))}
          </select>
        </Field>
        <Field label={c.startDate}>
          <input
            type="date"
            value={toDateInput(draft.startDate)}
            onChange={(e) => set({ startDate: fromDateInput(e.target.value) })}
          />
        </Field>
        {!draft.isLongTerm && (
          <Field label={c.endDate}>
            <input type="date" value={toDateInput(endDateFor(durationDays, start))} disabled />
          </Field>
        )}
      </div>

      <label className="sa-inline-check">
        <input
          type="checkbox"
          checked={draft.isLongTerm}
          onChange={(e) => set({ isLongTerm: e.target.checked })}
        />
        {c.longTerm}
      </label>

      {!draft.isLongTerm && (
        <>
          <div
            className="sa-filters"
            role="group"
            aria-label={c.duration}
            style={{ marginTop: 10, marginBottom: 8 }}
          >
            {[false, true].map((value) => (
              <button
                key={String(value)}
                type="button"
                className={"sa-chip" + (inMonths === value ? " on" : "")}
                style={inMonths === value ? { background: "var(--accent)" } : undefined}
                aria-pressed={inMonths === value}
                onClick={() => setInMonths(value)}
              >
                {value ? c.unitMonths : c.unitDays}
              </button>
            ))}
          </div>
          <Field label={inMonths ? c.durationMonths : c.durationDays}>
            {/* Mentre si scrive il campo può restare vuoto: rimettere subito «1»
                trasformerebbe un «2» digitato dopo in «12». */}
            <input
              type="number"
              min="1"
              max={inMonths ? monthCap : undefined}
              value={inMonths ? months : draft.durationDays}
              onChange={(e) =>
                inMonths ? setMonths(e.target.value) : set({ durationDays: e.target.value })
              }
              onBlur={() =>
                inMonths ? setMonths(monthCount) : set({ durationDays })
              }
            />
          </Field>
        </>
      )}

      <div className="sa-grid-2">
        <Field label={c.dailyFrequency}>
          <input
            type="number"
            min="1"
            max="8"
            value={draft.dailyFrequency}
            onChange={(e) => setFrequency(e.target.value)}
          />
        </Field>
        <Field label={c.intervalDays}>
          <input
            type="number"
            min="0"
            value={draft.intervalBetweenDosesDays}
            onChange={(e) =>
              set({ intervalBetweenDosesDays: Math.max(0, Number(e.target.value) || 0) })
            }
          />
        </Field>
      </div>
      <p className="pw-hint">{c.intervalHint}</p>

      <p className="modal-label">{c.scheduleTimes}</p>
      <div className="sa-filters">
        {draft.scheduleTimes.map((time, i) => (
          <input
            key={i}
            type="time"
            className="sa-search"
            style={{ maxWidth: 120 }}
            value={time}
            onChange={(e) =>
              set({
                scheduleTimes: draft.scheduleTimes.map((x, j) =>
                  j === i ? e.target.value : x
                ),
              })
            }
          />
        ))}
      </div>

      <label className="sa-inline-check">
        <input
          type="checkbox"
          checked={draft.isActive}
          onChange={(e) => set({ isActive: e.target.checked })}
        />
        {c.active}
      </label>
      <label className="sa-inline-check">
        <input
          type="checkbox"
          checked={draft.reminderEnabled}
          onChange={(e) => set({ reminderEnabled: e.target.checked })}
        />
        {c.reminder}
      </label>
      <p className="pw-hint">{h.remindersOnPhone}</p>

      <Field label={c.notes}>
        <textarea value={draft.notes} onChange={(e) => set({ notes: e.target.value })} />
      </Field>
    </Modal>
  );
}
