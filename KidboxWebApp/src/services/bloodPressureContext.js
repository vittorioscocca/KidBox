/**
 * Righe di contesto sulla pressione per l'assistente (scheda
 * `salute-<nome>.md`), porting di `BloodPressureAIContext.swift`.
 *
 * Il testo è per il modello, in italiano come il resto del contesto Salute: non
 * passa dalle traduzioni.
 */
import {
  BP_PROTOCOL, categoryOf, isPlanRunning, sessionsToday, timeString,
} from "./bloodPressureStats.js";

const DAY_MS = 24 * 3600 * 1000;

const CATEGORY_LABELS = { low: "bassa", normal: "nella norma", elevated: "elevata", high: "alta" };

const date = (ms) =>
  new Date(ms).toLocaleDateString("it-IT", { day: "numeric", month: "short", year: "numeric" });
const dateTime = (ms) =>
  new Date(ms).toLocaleString("it-IT", {
    day: "numeric", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit",
  });

const within = (list, days, end) =>
  list.filter((e) => e.measuredAt >= end - days * DAY_MS && e.measuredAt <= end);

function average(list) {
  if (!list.length) return null;
  const mean = (key) => Math.round(list.reduce((a, e) => a + e[key], 0) / list.length);
  return { sys: mean("avgSystolic"), dia: mean("avgDiastolic") };
}

/** Ultimi 30 giorni contro i 30 precedenti, solo se in entrambi ci sono almeno due misurazioni. */
function trendLine(list, now) {
  const current = within(list, 30, now);
  const previous = within(list, 30, now - 30 * DAY_MS);
  if (current.length < 2 || previous.length < 2) return null;
  const a = average(current);
  const b = average(previous);
  const delta = (v) => (v === 0 ? "invariata" : v > 0 ? `+${v}` : String(v));
  return `Andamento (ultimi 30 giorni rispetto ai 30 precedenti): sistolica ${delta(a.sys - b.sys)} mmHg, diastolica ${delta(a.dia - b.dia)} mmHg`;
}

/**
 * @param {object} args
 * @param {Array}   args.entries    misurazioni della persona
 * @param {object}  [args.plan]     programma attivo, se c'è
 * @param {boolean} args.isAdult    `false` per i figli: le soglie sono diverse
 * @param {number}  [args.maxRecent] quante misurazioni recenti elencare
 */
export function bloodPressureLines({ entries = [], plan = null, isAdult, now = Date.now(), maxRecent = 15 }) {
  const live = entries.filter((e) => !e.isDeleted).sort((a, b) => b.measuredAt - a.measuredAt);
  const activePlan = plan && isPlanRunning(plan, now) ? plan : null;
  if (!live.length && !activePlan) return [];

  const out = [`\n--- PRESSIONE SANGUIGNA (${live.length} misurazioni) ---`];
  const last = live[0];
  if (last) {
    let line = `Ultima misurazione: ${dateTime(last.measuredAt)} — ${last.avgSystolic}/${last.avgDiastolic} mmHg`;
    if (last.avgPulse != null) line += `, battito ${last.avgPulse}`;
    if (last.readings.length > 1) line += ` (media di ${last.readings.length} letture)`;
    out.push(line);

    // Medie su finestre mobili.
    const averages = [7, 30, 90].flatMap((days) => {
      const list = within(live, days, now);
      const avg = average(list);
      return avg ? [`ultimi ${days} giorni: ${avg.sys}/${avg.dia} (${list.length} misurazioni)`] : [];
    });
    if (averages.length) out.push(`Medie: ${averages.join("; ")}`);

    // Estremi e andamento sugli ultimi 90 giorni.
    const recent = within(live, 90, now);
    if (recent.length > 1) {
      const high = recent.reduce((best, e) => (e.avgSystolic > best.avgSystolic ? e : best));
      const low = recent.reduce((best, e) => (e.avgSystolic < best.avgSystolic ? e : best));
      out.push(`Ultimi 90 giorni — più alta: ${high.avgSystolic}/${high.avgDiastolic} (${date(high.measuredAt)}); più bassa: ${low.avgSystolic}/${low.avgDiastolic} (${date(low.measuredAt)})`);
    }
    const trend = trendLine(live, now);
    if (trend) out.push(trend);

    if (isAdult) {
      const avg = average(within(live, 30, now)) || average([last]);
      out.push(`Fascia indicativa della media recente (adulti, solo orientativa): ${CATEGORY_LABELS[categoryOf(avg.sys, avg.dia)]}`);
    } else {
      out.push("Nota: è un minore, le soglie degli adulti non valgono; non giudicare i valori con quelle e rimanda al pediatra.");
    }
  }

  if (activePlan) {
    let line = `Programma di misurazione attivo: ${activePlan.readingsPerSession} letture per sessione`;
    if (activePlan.reminderOn && activePlan.reminderMinutes.length) {
      line += `, promemoria alle ${[...activePlan.reminderMinutes].sort((a, b) => a - b).map(timeString).join(", ")}`;
    }
    line += activePlan.endDate != null ? `, fino al ${date(activePlan.endDate - 1)}` : ", senza scadenza";
    line += `; sessioni di oggi: ${sessionsToday(activePlan, live, now)}`;
    out.push(line);
    out.push(`Protocollo: ${BP_PROTOCOL.restSeconds / 60} minuti di riposo da seduti, poi le letture a ${BP_PROTOCOL.gapSeconds / 60} minuto l'una dall'altra; si salva la media.`);
  }

  if (live.length) {
    out.push("Misurazioni recenti:");
    for (const e of live.slice(0, maxRecent)) {
      let line = `• ${dateTime(e.measuredAt)} — ${e.avgSystolic}/${e.avgDiastolic} mmHg`;
      if (e.avgPulse != null) line += `, battito ${e.avgPulse}`;
      if (e.readings.length > 1) {
        line += ` [media di ${e.readings.length}: ${e.readings.map((r) => `${r.systolic}/${r.diastolic}`).join(", ")}]`;
      }
      if (e.notes) line += ` — ${e.notes.length > 80 ? `${e.notes.slice(0, 80)}…` : e.notes}`;
      out.push(line);
    }
    if (live.length > maxRecent) out.push(`(altre ${live.length - maxRecent} misurazioni più vecchie non elencate)`);
  }
  return out;
}
