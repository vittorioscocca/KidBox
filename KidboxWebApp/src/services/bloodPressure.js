/**
 * Pressione sanguigna su Firestore, porting di `BloodPressureRemoteStore` e
 * `BloodPressureRepository`.
 *
 *   families/{fid}/bloodPressureEntries/{id}  una misurazione = letture + media
 *   families/{fid}/bloodPressurePlans/{id}    programma di misurazione
 *
 * `childId` è il soggetto (figlio o adulto), come in tutta Salute. I documenti
 * sono in chiaro: la pressione è fuori dalla cifratura delle sezioni su tutti
 * i client, e le rules sono quelle generiche delle sottocollezioni.
 *
 * Il web non arma promemoria: `reminderOn` e `reminderMinutes` sono dati del
 * programma, che il telefono usa quando il programma viene salvato lì.
 */
import {
  collection,
  deleteField,
  doc,
  getDocs,
  onSnapshot,
  query,
  serverTimestamp,
  setDoc,
  Timestamp,
  where,
  writeBatch,
} from "firebase/firestore";
import { db } from "../firebase";
import { averageReadings, decodeReadings, encodeReadings, planEndDate, startOfDay } from "./bloodPressureStats";

const entriesCol = (familyId) => collection(db, "families", familyId, "bloodPressureEntries");
const plansCol = (familyId) => collection(db, "families", familyId, "bloodPressurePlans");

const millis = (ts) => (ts?.toMillis ? ts.toMillis() : typeof ts === "number" ? ts : null);
const intOrNull = (v) => (Number.isFinite(v) ? Math.round(v) : null);

const newId = () =>
  typeof crypto !== "undefined" && crypto.randomUUID
    ? crypto.randomUUID().toUpperCase()
    : `${Date.now()}-${Math.random().toString(16).slice(2)}`;

/* ── Lettura ─────────────────────────────────────────────────────────────── */

function readEntry(snap) {
  const d = snap.data({ serverTimestamps: "estimate" });
  return {
    id: snap.id,
    childId: d.childId || "",
    measuredAt: millis(d.measuredAt) ?? Date.now(),
    readings: decodeReadings(d.readingsJSON),
    avgSystolic: intOrNull(d.avgSystolic) ?? 0,
    avgDiastolic: intOrNull(d.avgDiastolic) ?? 0,
    avgPulse: intOrNull(d.avgPulse),
    notes: d.notes || null,
    planId: d.planId || null,
    isDeleted: Boolean(d.isDeleted),
  };
}

function readPlan(snap) {
  const d = snap.data({ serverTimestamps: "estimate" });
  return {
    id: snap.id,
    childId: d.childId || "",
    durationRaw: d.durationRaw || "week",
    startDate: millis(d.startDate) ?? Date.now(),
    endDate: millis(d.endDate),
    readingsPerSession: intOrNull(d.readingsPerSession) ?? 3,
    reminderMinutes: Array.isArray(d.reminderMinutes) ? d.reminderMinutes.filter(Number.isFinite) : [],
    reminderOn: Boolean(d.reminderOn),
    isActive: d.isActive !== false,
    isDeleted: Boolean(d.isDeleted),
    updatedAt: millis(d.updatedAt) ?? 0,
  };
}

function listenFor({ ref, childId, read, sort, onChange, onError }) {
  return onSnapshot(
    query(ref, where("childId", "==", childId)),
    (snap) => onChange(snap.docs.map(read).filter((r) => !r.isDeleted).sort(sort)),
    (err) => onError?.(err)
  );
}

/** Misurazioni del soggetto, dalla più recente. */
export function listenBloodPressureEntries({ familyId, childId, onChange, onError }) {
  return listenFor({
    ref: entriesCol(familyId), childId, read: readEntry,
    sort: (a, b) => b.measuredAt - a.measuredAt, onChange, onError,
  });
}

export function listenBloodPressurePlans({ familyId, childId, onChange, onError }) {
  return listenFor({
    ref: plansCol(familyId), childId, read: readPlan,
    sort: (a, b) => b.updatedAt - a.updatedAt, onChange, onError,
  });
}

/** Tutta la pressione della famiglia, per le schede salute dell'assistente. */
export async function loadFamilyBloodPressure(familyId) {
  const read = async (ref, reader) => {
    try {
      const snap = await getDocs(ref);
      return snap.docs.map(reader).filter((r) => !r.isDeleted);
    } catch {
      return [];
    }
  };
  const [entries, plans] = await Promise.all([
    read(entriesCol(familyId), readEntry),
    read(plansCol(familyId), readPlan),
  ]);
  return { entries, plans };
}

/* ── Misurazioni ─────────────────────────────────────────────────────────── */

/** Crea (senza `id`) o aggiorna una misurazione: le medie si ricalcolano sempre. */
export async function saveBloodPressureEntry({
  familyId, userId, childId, id = null, measuredAt, readings, notes, planId = null,
}) {
  const average = averageReadings(readings);
  if (!average) return null;
  const entryId = id || newId();
  const note = (notes || "").trim();
  const data = {
    familyId,
    childId,
    measuredAt: Timestamp.fromMillis(measuredAt),
    readingsJSON: encodeReadings(readings),
    avgSystolic: average.systolic,
    avgDiastolic: average.diastolic,
    avgPulse: average.pulse ?? deleteField(),
    notes: note || deleteField(),
    isDeleted: false,
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  };
  if (!id) {
    data.createdAt = serverTimestamp();
    data.createdBy = userId;
    if (planId) data.planId = planId;
  }
  await setDoc(doc(entriesCol(familyId), entryId), data, { merge: true });
  return entryId;
}

export async function deleteBloodPressureEntry({ familyId, userId, id }) {
  await setDoc(
    doc(entriesCol(familyId), id),
    { isDeleted: true, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
}

/* ── Programmi ───────────────────────────────────────────────────────────── */

const closedPlan = (userId) => ({ isActive: false, updatedBy: userId, updatedAt: serverTimestamp() });

/**
 * Crea un programma e chiude quelli ancora attivi della stessa persona: ne vale
 * uno solo alla volta. Tutto in un batch, perché non restino due attivi.
 */
export async function createBloodPressurePlan({
  familyId, userId, childId, duration, readingsPerSession, reminderMinutes, reminderOn, openPlans = [],
}) {
  const batch = writeBatch(db);
  for (const old of openPlans.filter((p) => p.isActive)) {
    batch.set(doc(plansCol(familyId), old.id), closedPlan(userId), { merge: true });
  }
  const start = startOfDay(Date.now());
  const end = planEndDate(duration, start);
  const id = newId();
  batch.set(doc(plansCol(familyId), id), {
    familyId,
    childId,
    durationRaw: duration,
    startDate: Timestamp.fromMillis(start),
    ...(end != null ? { endDate: Timestamp.fromMillis(end) } : {}),
    readingsPerSession,
    reminderMinutes,
    reminderOn,
    isActive: true,
    isDeleted: false,
    createdBy: userId,
    createdAt: serverTimestamp(),
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  });
  await batch.commit();
  return id;
}

/** Orari, letture per sessione e promemoria. La durata non si cambia. */
export async function updateBloodPressurePlan({
  familyId, userId, id, readingsPerSession, reminderMinutes, reminderOn,
}) {
  await setDoc(
    doc(plansCol(familyId), id),
    { readingsPerSession, reminderMinutes, reminderOn, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
}

/** Chiude il programma: resta nello storico come non attivo. */
export async function endBloodPressurePlan({ familyId, userId, id }) {
  await setDoc(doc(plansCol(familyId), id), closedPlan(userId), { merge: true });
}
