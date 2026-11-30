/**
 * Garage: veicoli e interventi, allineato a `VehicleRemoteStore` e
 * `VehicleEventRemoteStore` su iOS.
 *
 * Nome, targa, note e simili possono stare in `secure` (`sectionCrypto.js`);
 * il resto in chiaro. Eliminazione con `isDeleted: true`.
 *
 * Gli interventi hanno un `linkedExpenseId`: se c'è un costo, alimentano le
 * Spese di famiglia nella categoria «automobile», con la regola condivisa in
 * `linkedExpense.js` (la stessa di scontrini e scadenze di casa).
 *
 * Le scadenze libere stanno in `customDeadlines` (nome cifrato in `titleEnc`),
 * la ripetizione delle quattro fisse in `deadlineRepeats`.
 *
 * Gli allegati sono documenti marcati `vehicle:{id}` e `vehicleEvent:{id}`.
 */
import {
  collection,
  doc,
  query,
  serverTimestamp,
  setDoc,
  Timestamp,
  where,
  writeBatch,
} from "firebase/firestore";
import { db } from "../firebase";
import { deleteLinkedExpense, syncLinkedExpense } from "./linkedExpense";
import { contentCreated } from "./analytics";
import { listenSecure, sealForWrite, sectionKey, sectionWriteKey } from "./sectionCrypto";
import { openCustomDeadlines, sealCustomDeadlines } from "./vehicleDeadlineCrypto";
import { encodeRepeat, FIXED_FIELDS, FIXED_KINDS } from "./vehicleDeadlines";

const vehiclesCol = (familyId) => collection(db, "families", familyId, "vehicles");
const eventsCol = (familyId) => collection(db, "families", familyId, "vehicleEvents");

/* ── Carburanti e tipi di intervento ─────────────────────────────────────── */

export const FUELS = [
  { raw: "benzina", it: "Benzina", en: "Petrol", fr: "Essence", es: "Gasolina" },
  { raw: "diesel", it: "Diesel", en: "Diesel", fr: "Diesel", es: "Diésel" },
  { raw: "elettrica", it: "Elettrica", en: "Electric", fr: "Électrique", es: "Eléctrica" },
  { raw: "ibrida", it: "Ibrida", en: "Hybrid", fr: "Hybride", es: "Híbrida" },
  { raw: "gpl", it: "GPL", en: "LPG", fr: "GPL", es: "GLP" },
];

export const EVENT_TYPES = [
  { raw: "service", it: "Tagliando", en: "Service", fr: "Révision", es: "Revisión", emoji: "🔧", color: "#2E86FF" },
  { raw: "oil_filter", it: "Filtro olio", en: "Oil filter", fr: "Filtre à huile", es: "Filtro de aceite", emoji: "🛢", color: "#B4661E" },
  { raw: "gpl_filter", it: "Filtro GPL", en: "LPG filter", fr: "Filtre GPL", es: "Filtro de GLP", emoji: "⛽️", color: "#27AE60" },
  { raw: "brake_pads", it: "Pasticche freni", en: "Brake pads", fr: "Plaquettes de frein", es: "Pastillas de freno", emoji: "🛑", color: "#D32F2F" },
  { raw: "repair", it: "Riparazione", en: "Repair", fr: "Réparation", es: "Reparación", emoji: "🔩", color: "#8E44AD" },
  { raw: "tire", it: "Cambio gomme", en: "Tyre change", fr: "Changement de pneus", es: "Cambio de neumáticos", emoji: "🛞", color: "#455A64" },
  { raw: "revision", it: "Revisione", en: "Inspection", fr: "Contrôle technique", es: "Inspección técnica", emoji: "📋", color: "#00838F" },
  { raw: "other", it: "Altro", en: "Other", fr: "Autre", es: "Otro", emoji: "🚗", color: "#5E5CE6" },
];

export const fuelInfo = (raw) => FUELS.find((f) => f.raw === raw) || FUELS[0];
export const eventTypeInfo = (raw) =>
  EVENT_TYPES.find((t) => t.raw === raw) || EVENT_TYPES[EVENT_TYPES.length - 1];

/**
 * Preavvisi dei promemoria, in giorni. Valori ammessi e default sono quelli di
 * `VehicleReminderOffsets`: cambiarli qui li renderebbe incoerenti col telefono.
 */
export const ALLOWED_OFFSETS = [0, 2, 7];
export const DEFAULT_OFFSETS = [0, 7];
export const OFFSET_KEYS = ["insurance", "revision", "tax", "service"];

export const defaultOffsets = () =>
  Object.fromEntries(OFFSET_KEYS.map((k) => [k, [...DEFAULT_OFFSETS]]));

export const vehicleTag = (id) => `vehicle:${id}`;
export const vehicleEventTag = (id) => `vehicleEvent:${id}`;
// `gar-root-`, non `garage-root-`: è l'id che usa iOS, e sbagliarlo creerebbe
// una seconda cartella Garage accanto a quella già esistente.
export const garageFolderId = (familyId) => `gar-root-${familyId}`;

/* ── Lettura ─────────────────────────────────────────────────────────────── */

const millis = (ts) => (ts?.toMillis ? ts.toMillis() : null);

function readVehicle(snap) {
  const d = snap.data();
  const offsets = d.reminderOffsets || {};
  return {
    id: snap.id,
    name: d.name || "",
    licensePlate: d.licensePlate || null,
    brand: d.brand || null,
    model: d.model || null,
    year: typeof d.year === "number" ? d.year : null,
    fuelTypeRaw: d.fuelTypeRaw || null,
    color: d.color || null,
    vin: d.vin || null,
    insuranceExpiryDate: millis(d.insuranceExpiryDate),
    revisionExpiryDate: millis(d.revisionExpiryDate),
    taxExpiryDate: millis(d.taxExpiryDate),
    lastServiceDate: millis(d.lastServiceDate),
    nextServiceDate: millis(d.nextServiceDate),
    currentKm: typeof d.currentKm === "number" ? d.currentKm : null,
    notes: d.notes || null,
    photoURL: d.photoURL || null,
    // Null = campo assente: non si riscrive.
    customDeadlines: Array.isArray(d.customDeadlines) ? d.customDeadlines : null,
    deadlineRepeats: d.deadlineRepeats || null,
    reminderEnabled: Boolean(d.reminderEnabled),
    reminderOffsets: Object.fromEntries(
      OFFSET_KEYS.map((k) => [k, Array.isArray(offsets[k]) ? offsets[k] : [...DEFAULT_OFFSETS]])
    ),
    updatedAt: millis(d.updatedAt),
  };
}

function readEvent(snap) {
  const d = snap.data();
  return {
    id: snap.id,
    vehicleId: d.vehicleId || "",
    title: d.title || "",
    eventTypeRaw: d.eventTypeRaw || "other",
    date: millis(d.date),
    km: typeof d.km === "number" ? d.km : null,
    cost: typeof d.cost === "number" ? d.cost : null,
    linkedExpenseId: d.linkedExpenseId || null,
    garageName: d.garageName || null,
    notes: d.notes || null,
    updatedAt: millis(d.updatedAt),
  };
}

export function listenGarage({ familyId, onChange, onError }) {
  let vehicles = null;
  let events = null;
  let vehicleSeq = 0;
  let stopped = false;
  const emit = () => {
    if (vehicles === null || events === null) return;
    onChange({ vehicles, events });
  };

  const stopVehicles = listenSecure(
    query(vehiclesCol(familyId), where("isDeleted", "==", false)),
    "vehicles",
    familyId,
    async (docs) => {
      const mine = ++vehicleSeq;
      // I nomi delle scadenze libere si decifrano a parte (non stanno in `secure`).
      const list = await openCustomDeadlines(docs.map(readVehicle), () => sectionKey(familyId));
      // Uno snapshot più nuovo, o lo stop, superano questo.
      if (stopped || mine !== vehicleSeq) return;
      vehicles = list.sort((a, b) => a.name.localeCompare(b.name));
      emit();
    },
    (err) => onError?.(err)
  );

  const stopEvents = listenSecure(
    query(eventsCol(familyId), where("isDeleted", "==", false)),
    "vehicleEvents",
    familyId,
    (docs) => {
      events = docs.map(readEvent).sort((a, b) => (b.date || 0) - (a.date || 0));
      emit();
    },
    (err) => onError?.(err)
  );

  return () => {
    stopped = true;
    stopVehicles();
    stopEvents();
  };
}

/* ── Scrittura ───────────────────────────────────────────────────────────── */

const tsOrNull = (v) => (v ? Timestamp.fromMillis(v) : null);

export async function saveVehicle({ familyId, userId, vehicle }) {
  const id = vehicle.id || crypto.randomUUID();
  const isNew = !vehicle.id;
  const data = {
    name: vehicle.name || "",
    licensePlate: vehicle.licensePlate || null,
    brand: vehicle.brand || null,
    model: vehicle.model || null,
    year: vehicle.year ?? null,
    fuelTypeRaw: vehicle.fuelTypeRaw || null,
    color: vehicle.color || null,
    vin: vehicle.vin || null,
    insuranceExpiryDate: tsOrNull(vehicle.insuranceExpiryDate),
    revisionExpiryDate: tsOrNull(vehicle.revisionExpiryDate),
    taxExpiryDate: tsOrNull(vehicle.taxExpiryDate),
    lastServiceDate: tsOrNull(vehicle.lastServiceDate),
    nextServiceDate: tsOrNull(vehicle.nextServiceDate),
    currentKm: vehicle.currentKm ?? null,
    notes: vehicle.notes || null,
    photoURL: vehicle.photoURL || null,
    reminderEnabled: Boolean(vehicle.reminderEnabled),
    reminderOffsets: vehicle.reminderOffsets || defaultOffsets(),
    isDeleted: false,
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  };
  if (!vehicle.id) {
    data.createdAt = serverTimestamp();
    data.createdBy = userId;
  }
  // Solo se il chiamante le passa: assenti = restano come sono sul server.
  if (vehicle.deadlineRepeats) data.deadlineRepeats = vehicle.deadlineRepeats;

  const ref = doc(vehiclesCol(familyId), id);
  const sealed = await sealForWrite("vehicles", data, await sectionWriteKey(familyId), ref);
  await setDoc(ref, sealed, { merge: true });
  // Solo alla creazione: `content_created` misura cosa nasce, non quante
  // volte lo si ritocca. Stesso tipo che usano iOS e Android.
  if (isNew) contentCreated("home_vehicles");

  return id;
}

/** La mappa con tutte e quattro le chiavi ("" = non si ripete): in merge
 *  Firestore fonde le mappe, e una chiave tolta resterebbe com'era. */
export function withRepeat(repeats, kind, rule) {
  const map = Object.fromEntries(FIXED_KINDS.map((k) => [k, repeats?.[k] || ""]));
  map[kind] = encodeRepeat(rule);
  return map;
}

/**
 * Crea, modifica o elimina (`values` null) una scadenza. Scrive solo i campi
 * delle scadenze: nome, targa e il resto, anche cifrato, non si toccano.
 * `values`: `{ title, date, reminderOffsets, repeat }`.
 */
export async function saveVehicleDeadline({ familyId, userId, vehicle, kind, customId, values }) {
  const patch = {};
  const after = { ...vehicle };

  if (kind === "custom") {
    const current = vehicle.customDeadlines || [];
    const previous = current.find((c) => c.id === customId);
    const others = current.filter((c) => c.id !== customId);
    if (values) {
      const title = values.title.trim();
      others.push({
        id: previous?.id || crypto.randomUUID().toUpperCase(),
        title,
        // Nome illeggibile lasciato vuoto: si tiene il cifrato di prima.
        titleEnc: title ? null : previous?.titleEnc || null,
        date: values.date,
        reminderOffsets: values.reminderOffsets,
        repeatUnit: values.repeat?.unit || null,
        repeatEvery: values.repeat?.every || null,
      });
    }
    after.customDeadlines = others;
    patch.customDeadlines = await sealCustomDeadlines(others, await sectionKey(familyId));
  } else {
    const field = FIXED_FIELDS[kind];
    after[field] = values ? values.date : null;
    patch[field] = tsOrNull(after[field]);
    if (values) {
      patch.reminderOffsets = { ...vehicle.reminderOffsets, [kind]: values.reminderOffsets };
    }
    if (values?.repeat || vehicle.deadlineRepeats) {
      patch.deadlineRepeats = withRepeat(vehicle.deadlineRepeats, kind, values?.repeat || null);
    }
  }

  patch.reminderEnabled =
    FIXED_KINDS.some((k) => after[FIXED_FIELDS[k]]) || (after.customDeadlines || []).length > 0;
  patch.updatedBy = userId;
  patch.updatedAt = serverTimestamp();
  await setDoc(doc(vehiclesCol(familyId), vehicle.id), patch, { merge: true });
}

export async function deleteVehicle({ familyId, userId, id }) {
  await setDoc(
    doc(vehiclesCol(familyId), id),
    { isDeleted: true, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
}

/** Officina, chilometri e note finiscono nelle note della spesa, come `notesFor`. */
function expenseNotesFor(event) {
  return (
    [event.garageName, event.km != null ? `${event.km} km` : null, event.notes]
      .map((v) => (v == null ? "" : String(v).trim()))
      .filter(Boolean)
      .join(" · ") || null
  );
}

export async function saveVehicleEvent({ familyId, userId, event }) {
  const id = event.id || crypto.randomUUID();
  const isNew = !event.id;
  const familyKey = await sectionWriteKey(familyId);
  const batch = writeBatch(db);

  const linkedExpenseId = await syncLinkedExpense({
    batch,
    familyId,
    userId,
    linkedExpenseId: event.linkedExpenseId,
    amount: event.cost,
    title: event.title,
    fallbackTitle: "Intervento auto",
    date: event.date || Date.now(),
    notes: expenseNotesFor(event),
    categorySlug: "automobile",
  });

  const data = {
    vehicleId: event.vehicleId,
    title: event.title || "",
    eventTypeRaw: event.eventTypeRaw || "other",
    date: tsOrNull(event.date) || serverTimestamp(),
    km: event.km ?? null,
    cost: event.cost ?? null,
    linkedExpenseId,
    garageName: event.garageName || null,
    notes: event.notes || null,
    isDeleted: false,
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  };
  if (!event.id) {
    data.createdAt = serverTimestamp();
    data.createdBy = userId;
  }

  const ref = doc(eventsCol(familyId), id);
  batch.set(ref, await sealForWrite("vehicleEvents", data, familyKey, ref), { merge: true });
  await batch.commit();
  // Solo alla creazione: `content_created` misura cosa nasce, non quante
  // volte lo si ritocca. Stesso tipo che usano iOS e Android.
  if (isNew) contentCreated("home_vehicles");

  return id;
}

/** Elimina l'intervento e la spesa collegata: sono lo stesso fatto. */
export async function deleteVehicleEvent({ familyId, userId, id, linkedExpenseId }) {
  const batch = writeBatch(db);
  deleteLinkedExpense({ batch, familyId, userId, linkedExpenseId });
  batch.set(
    doc(eventsCol(familyId), id),
    { isDeleted: true, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
  await batch.commit();
}
