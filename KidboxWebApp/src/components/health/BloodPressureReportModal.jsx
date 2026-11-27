/**
 * «Esporta rapporto», porting di `BloodPressureReportView`: si sceglie il
 * periodo, si crea il PDF e lo si apre, scarica o condivide. Sono dati
 * sanitari: la copia in memoria si butta quando il foglio si chiude.
 */
import { useEffect, useMemo, useState } from "react";
import Modal from "../Modal";
import { createBloodPressureReport } from "../../services/bloodPressureReport";
import { BP_REPORT_RANGES, reportInterval } from "../../services/bloodPressureStats";
import { fromDateInput, localeTag, toDateInput } from "./shared";

export default function BloodPressureReportModal({
  subject, colorsByCategory, entries, onClose, h, locale,
}) {
  const w = h.bp;
  const [range, setRange] = useState("threeMonths");
  const [customFrom, setCustomFrom] = useState(() => Date.now() - 30 * 24 * 3600 * 1000);
  const [customTo, setCustomTo] = useState(() => Date.now());
  const [file, setFile] = useState(null); // { url, blob, name }
  const [working, setWorking] = useState(false);
  const [failed, setFailed] = useState(false);

  const interval = useMemo(
    () => reportInterval(range, customFrom, customTo),
    [range, customFrom, customTo]
  );
  /** Le misurazioni che finiranno nel rapporto, dalla più recente. */
  const selected = useMemo(
    () =>
      entries
        .filter((e) => !interval || (e.measuredAt >= interval.start && e.measuredAt < interval.end))
        .sort((a, b) => b.measuredAt - a.measuredAt),
    [entries, interval]
  );

  /** Cambiato il periodo, il PDF di prima non vale più. */
  const choose = (setter) => (value) => {
    setFile(null);
    setter(value);
  };
  useEffect(() => () => { if (file) URL.revokeObjectURL(file.url); }, [file]);

  const create = async () => {
    setWorking(true);
    setFailed(false);
    try {
      const age = subject.birthDate
        ? Math.floor((Date.now() - subject.birthDate) / (365.25 * 24 * 3600 * 1000))
        : null;
      const bytes = await createBloodPressureReport({
        w,
        tag: localeTag(locale),
        input: {
          subjectName: subject.name,
          age,
          // Con un periodo scelto la testata riporta quello, non il primo e l'ultimo valore.
          from: interval?.start ?? selected[selected.length - 1].measuredAt,
          to: interval ? interval.end - 1 : selected[0].measuredAt,
          showsCategories: colorsByCategory,
          rows: selected.map((e) => ({
            date: e.measuredAt,
            systolic: e.avgSystolic,
            diastolic: e.avgDiastolic,
            pulse: e.avgPulse,
            readings: e.readings,
            notes: e.notes,
          })),
        },
      });
      // Il nome con cui il medico riceve il file: «Pressione Mario Rossi 2026-11-27.pdf».
      const name = `${[w.report.fileName, subject.name, toDateInput(Date.now())]
        .filter(Boolean)
        .join(" ")
        .replace(/[/\\:]/g, "-")}.pdf`;
      const blob = new Blob([bytes], { type: "application/pdf" });
      setFile({ url: URL.createObjectURL(blob), blob, name });
    } catch (err) {
      console.error("rapporto pressione", err);
      setFailed(true);
    } finally {
      setWorking(false);
    }
  };

  const shareable = file ? new File([file.blob], file.name, { type: "application/pdf" }) : null;
  const canShare = Boolean(shareable && navigator.canShare?.({ files: [shareable] }));

  return (
    <Modal onClose={onClose}>
      <div className="modal-header">
        <button className="modal-text-btn" onClick={onClose}>{w.close}</button>
        <strong>{w.report.title}</strong>
        <span style={{ width: 48 }} />
      </div>

      <p className="modal-label">{w.report.period}</p>
      <div className="modal-section">
        {BP_REPORT_RANGES.map((value) => (
          <button
            key={value} type="button" className="modal-option"
            aria-pressed={range === value} onClick={() => choose(setRange)(value)}
          >
            {w.report.ranges[value]}
            {range === value && <span aria-hidden="true">✓</span>}
          </button>
        ))}
      </div>

      {range === "custom" && (
        <div className="sa-grid-2">
          <label className="sa-field">
            {w.report.from}
            <input
              type="date" value={toDateInput(customFrom)} max={toDateInput(Date.now())}
              onChange={(e) => choose(setCustomFrom)(fromDateInput(e.target.value) ?? customFrom)}
            />
          </label>
          <label className="sa-field">
            {w.report.to}
            <input
              type="date" value={toDateInput(customTo)} max={toDateInput(Date.now())}
              onChange={(e) => choose(setCustomTo)(fromDateInput(e.target.value) ?? customTo)}
            />
          </label>
        </div>
      )}

      <p className="bp-note">
        {selected.length ? w.report.count(selected.length) : w.noneInPeriod}
      </p>

      {file ? (
        <div className="bp-file-actions">
          <a className="bp-primary" href={file.url} target="_blank" rel="noreferrer">{w.report.open}</a>
          <a className="bp-soft-btn" href={file.url} download={file.name}>{w.report.download}</a>
          {canShare && (
            <button
              type="button" className="bp-soft-btn"
              onClick={() => navigator.share({ files: [shareable], title: file.name }).catch(() => {})}
            >
              {w.report.share}
            </button>
          )}
        </div>
      ) : (
        <button className="bp-primary" disabled={!selected.length || working} onClick={create}>
          {w.report.create}
        </button>
      )}

      {failed && <p className="bp-error">{w.report.failed}</p>}
      <p className="bp-note">{w.report.explain}</p>
    </Modal>
  );
}
