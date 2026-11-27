/**
 * Pressione — porting di `BloodPressureView` e `BloodPressureBucketListView`:
 * grafico per settimana, mese o anno, programma di misurazione, medie, valori
 * più alti e storico. Rispetto a iOS manca la lettura da Apple Salute, che il
 * browser non espone.
 */
import { useState } from "react";
import Modal from "../Modal";
import { ModuleHeader, localeTag } from "./shared";
import BloodPressureChart from "./BloodPressureChart";
import BloodPressureEntryModal from "./BloodPressureEntryModal";
import BloodPressureSession from "./BloodPressureSession";
import BloodPressurePlanModal from "./BloodPressurePlanModal";
import BloodPressureReportModal from "./BloodPressureReportModal";
import BloodPressureShareCard from "./BloodPressureShareCard";
import {
  createBloodPressurePlan, deleteBloodPressureEntry, endBloodPressurePlan,
  saveBloodPressureEntry, updateBloodPressurePlan,
} from "../../services/bloodPressure";
import {
  CATEGORY_COLORS, buckets as bucketsOf, categoryOf, entriesIn, isPlanRunning,
  periodInterval, periodTitle, sessionsToday, summary as summaryOf, timeString,
} from "../../services/bloodPressureStats";
import "./BloodPressure.css";

export default function HealthBloodPressure({
  familyId, userId, subject, bpEntries, bpPlans, h, locale, onError, onBack,
}) {
  const w = h.bp;
  const tag = localeTag(locale);
  const [period, setPeriod] = useState("week");
  const [offset, setOffset] = useState(0);
  const [selectedBucket, setSelectedBucket] = useState(null);
  const [bucketList, setBucketList] = useState(null); // { title, start, end }
  const [sheet, setSheet] = useState(null); // { type, entry?, plan? }
  // L'elenco parte chiuso: la scheda mostra grafico e medie, le misurazioni si aprono a richiesta.
  const [historyOpen, setHistoryOpen] = useState(false);

  /** Le fasce di colore sono quelle degli adulti: sui figli il grafico resta neutro. */
  const colorsByCategory = subject.kind !== "child";
  const activePlan = bpPlans.find((p) => isPlanRunning(p)) || null;

  const interval = periodInterval(period, offset, tag);
  const periodEntries = entriesIn(bpEntries, interval);
  const chartBuckets = bucketsOf(period, interval, periodEntries, tag);
  const summary = summaryOf(periodEntries);

  const formatDate = (ms) =>
    new Date(ms).toLocaleDateString(tag, { day: "numeric", month: "short", year: "numeric" });
  const formatDateTime = (ms) =>
    new Date(ms).toLocaleString(tag, {
      day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit",
    });

  const changePeriod = (next) => {
    setPeriod(next);
    setOffset(0);
    setSelectedBucket(null);
  };
  const move = (delta) => {
    setOffset((value) => value + delta);
    setSelectedBucket(null);
  };

  /** Le scritture non aspettano il server: offline restano in coda nell'SDK. */
  const run = (promise) => promise.catch(onError);

  const saveEntry = (id, draft) => {
    run(saveBloodPressureEntry({ familyId, userId, childId: subject.id, id, ...draft }));
    return true;
  };

  const savePlan = (plan, draft) => {
    run(
      plan
        ? updateBloodPressurePlan({ familyId, userId, id: plan.id, ...draft })
        : createBloodPressurePlan({ familyId, userId, childId: subject.id, openPlans: bpPlans, ...draft })
    );
    setSheet(null);
    return true;
  };

  const dotColor = (entry) =>
    colorsByCategory ? CATEGORY_COLORS[categoryOf(entry.avgSystolic, entry.avgDiastolic)] : "var(--accent)";

  const renderRow = (entry) => (
    <li key={entry.id}>
      <button
        type="button" className="bp-history-row"
        onClick={() => { setBucketList(null); setSheet({ type: "entry", entry }); }}
      >
        <span className="bp-dot" style={{ background: dotColor(entry) }} />
        <span className="bp-history-body">
          <strong>{entry.avgSystolic}/{entry.avgDiastolic}</strong>
          <span>{formatDateTime(entry.measuredAt)}</span>
          {entry.notes && <em>{entry.notes}</em>}
        </span>
        <span className="bp-history-side">
          {entry.avgPulse != null && <span>♥ {entry.avgPulse}</span>}
          {entry.readings.length > 1 && <span>{w.averageOf(entry.readings.length)}</span>}
        </span>
        <span aria-hidden="true">›</span>
      </button>
    </li>
  );

  const verdict = summary ? categoryOf(summary.avgSystolic, summary.avgDiastolic) : null;
  const listed = bucketList ? entriesIn(bpEntries, bucketList) : [];

  return (
    <div className="sa-page bp-page">
      <ModuleHeader title={w.title} onBack={onBack} backLabel={h.back}>
        <button className="pw-btn-primary" onClick={() => setSheet({ type: "entry", entry: null })}>
          + {w.insert}
        </button>
      </ModuleHeader>

      <div className="bp-segment" role="group" aria-label={w.periodAria}>
        {["week", "month", "year"].map((value) => (
          <button
            key={value} type="button" className={period === value ? "on" : ""}
            aria-pressed={period === value} onClick={() => changePeriod(value)}
          >
            {w.periods[value]}
          </button>
        ))}
      </div>

      <div className="bp-navigator">
        <button type="button" onClick={() => move(-1)} aria-label={w.prevPeriod}>‹</button>
        <strong>{periodTitle(period, interval, tag)}</strong>
        <button type="button" onClick={() => move(1)} disabled={offset >= 0} aria-label={w.nextPeriod}>›</button>
      </div>

      <div className="bp-chart-block">
        <BloodPressureChart
          buckets={chartBuckets}
          colorsByCategory={colorsByCategory}
          selectedId={selectedBucket}
          onSelect={setSelectedBucket}
          onOpen={(b) => setBucketList({ title: b.listTitle, ...b.interval })}
          w={w}
        />
        {periodEntries.length === 0 && (
          <span className="bp-chart-empty">{bpEntries.length === 0 ? w.noneYet : w.noneInPeriod}</span>
        )}
      </div>

      {activePlan ? (
        <section className="bp-card">
          <div className="bp-card-head">
            <strong>{w.planCard.active}</strong>
            <button className="bp-link" onClick={() => setSheet({ type: "plan", plan: activePlan })}>
              {w.planCard.edit}
            </button>
          </div>
          <p className="bp-plan-meta">
            {w.planCard.perSession(activePlan.readingsPerSession)}
            {activePlan.reminderOn && activePlan.reminderMinutes.length > 0 &&
              ` · ${[...activePlan.reminderMinutes].sort((a, b) => a - b).map(timeString).join(", ")}`}
            <br />
            {activePlan.endDate != null
              ? w.planCard.until(formatDate(activePlan.endDate - 1))
              : w.planCard.noEnd}
            {activePlan.reminderOn && activePlan.reminderMinutes.length > 0 && (
              <>
                <br />
                <span
                  className={
                    sessionsToday(activePlan, bpEntries) >= activePlan.reminderMinutes.length
                      ? "bp-done" : ""
                  }
                >
                  {w.planCard.today(sessionsToday(activePlan, bpEntries), activePlan.reminderMinutes.length)}
                </span>
              </>
            )}
          </p>
          <button className="bp-primary" onClick={() => setSheet({ type: "session" })}>
            ▶ {w.planCard.start}
          </button>
        </section>
      ) : (
        <section className="bp-card bp-plan-empty">
          <strong>{w.planCard.emptyTitle}</strong>
          <p>{w.planCard.emptyText}</p>
          <div className="bp-plan-actions">
            <button className="bp-primary" onClick={() => setSheet({ type: "session" })}>
              {w.planCard.measureNow}
            </button>
            <button className="bp-soft-btn" onClick={() => setSheet({ type: "plan", plan: null })}>
              {w.createProgram}
            </button>
          </div>
        </section>
      )}

      {summary && (
        <>
          <section className="bp-card">
            <div className="bp-stats">
              <div><span>{w.avgSystolic}</span><strong>{summary.avgSystolic}<small>mmHg</small></strong></div>
              <div><span>{w.avgDiastolic}</span><strong>{summary.avgDiastolic}<small>mmHg</small></strong></div>
              {summary.avgPulse != null && (
                <div><span>{w.pulse}</span><strong>{summary.avgPulse}<small>bpm</small></strong></div>
              )}
            </div>
            {colorsByCategory && (
              <div
                className="bp-verdict"
                style={{ background: `color-mix(in srgb, ${CATEGORY_COLORS[verdict]} 14%, transparent)` }}
              >
                <span className="bp-dot" style={{ background: CATEGORY_COLORS[verdict] }} />
                <span>
                  <strong style={{ color: CATEGORY_COLORS[verdict] }}>{w.categories[verdict]}</strong>
                  {w.verdicts[verdict]}
                </span>
              </div>
            )}
          </section>

          <h3 className="bp-heading">{w.highest}</h3>
          <section className="bp-card">
            {[
              [w.maxSystolic, summary.maxSystolic],
              [w.maxDiastolic, summary.maxDiastolic],
              [w.minSystolic, summary.minSystolic],
            ].map(([title, entry]) => (
              <button
                key={title} type="button" className="bp-highest-row"
                onClick={() => setSheet({ type: "entry", entry })}
              >
                <span>{title}</span>
                <strong>{entry.avgSystolic}/{entry.avgDiastolic} mmHg ›</strong>
              </button>
            ))}
          </section>
        </>
      )}

      {periodEntries.length > 0 && (
        <>
          <h3 className="bp-heading">{w.readingsTitle}</h3>
          <div className="bp-card bp-collapsible">
            <button
              type="button" className="bp-history-toggle" aria-expanded={historyOpen}
              onClick={() => setHistoryOpen((open) => !open)}
            >
              {historyOpen ? w.hideReadings : w.showReadings(periodEntries.length)}
              <span className={"bp-chevron" + (historyOpen ? " open" : "")} aria-hidden="true">⌄</span>
            </button>
            {historyOpen && <ul className="bp-history">{periodEntries.map(renderRow)}</ul>}
          </div>
        </>
      )}

      {/* Vale per tutte le misurazioni, non solo per il periodo a schermo: il
          rapporto chiede il suo. */}
      {bpEntries.length > 0 && (
        <BloodPressureShareCard w={w} onShare={() => setSheet({ type: "report" })} />
      )}

      <p className="bp-note bp-disclaimer">{w.disclaimer}</p>

      {bucketList && (
        <Modal onClose={() => setBucketList(null)}>
          <div className="modal-header">
            <button className="modal-text-btn" onClick={() => setBucketList(null)}>{w.close}</button>
            <strong>{bucketList.title}</strong>
            <span style={{ width: 48 }} />
          </div>
          {listed.length === 0
            ? <p className="pw-empty">{w.noneInPeriod}</p>
            : <ul className="bp-history">{listed.map(renderRow)}</ul>}
        </Modal>
      )}

      {sheet?.type === "entry" && (
        <BloodPressureEntryModal
          entry={sheet.entry}
          lastEntry={bpEntries[0] || null}
          h={h}
          onClose={() => setSheet(null)}
          onSave={(draft) => {
            saveEntry(sheet.entry?.id ?? null, draft);
            setSheet(null);
          }}
          onDelete={() => {
            run(deleteBloodPressureEntry({ familyId, userId, id: sheet.entry.id }));
            setSheet(null);
          }}
        />
      )}
      {sheet?.type === "session" && (
        <BloodPressureSession
          subjectName={subject.name}
          plan={activePlan}
          colorsByCategory={colorsByCategory}
          lastEntry={bpEntries[0] || null}
          h={h}
          onClose={() => setSheet(null)}
          onSave={async (draft) => {
            saveEntry(null, draft);
            setSheet(null);
            return true;
          }}
        />
      )}
      {sheet?.type === "plan" && (
        <BloodPressurePlanModal
          plan={sheet.plan}
          formatDate={formatDate}
          h={h}
          onClose={() => setSheet(null)}
          onSave={async (draft) => savePlan(sheet.plan, draft)}
          onEnd={() => {
            run(endBloodPressurePlan({ familyId, userId, id: sheet.plan.id }));
            setSheet(null);
          }}
        />
      )}
      {sheet?.type === "report" && (
        <BloodPressureReportModal
          subject={subject}
          colorsByCategory={colorsByCategory}
          entries={bpEntries}
          h={h}
          locale={locale}
          onClose={() => setSheet(null)}
        />
      )}
    </div>
  );
}
