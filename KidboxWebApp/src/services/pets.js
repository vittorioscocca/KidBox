/**
 * Animali domestici, allineato a `PetRemoteStore` e `PetEventRemoteStore`.
 *
 * Nome, razza, note e simili possono stare in `secure` (`sectionCrypto.js`),
 * con lo stesso formato e la stessa tabella dei client nativi; il resto in chiaro.
 * L'eliminazione è `isDeleted: true`, come per Wallet.
 *
 * Gli allegati non hanno una collezione propria: sono documenti di famiglia
 * marcati nel campo `notes` con `pet:{id}` per la scheda dell'animale e
 * `petEvent:{id}` per il singolo evento, dentro la cartella «Animali»
 * (id deterministico `pets-root-{familyId}`).
 */
import {
  collection,
  doc,
  query,
  serverTimestamp,
  setDoc,
  Timestamp,
  where,
} from "firebase/firestore";
import { db } from "../firebase";
import { contentCreated } from "./analytics";
import { listenSecure, sealForWrite, sectionWriteKey } from "./sectionCrypto";

const petsCol = (familyId) => collection(db, "families", familyId, "pets");
const eventsCol = (familyId) => collection(db, "families", familyId, "petEvents");

/* ── Specie e tipi di evento, come sui client nativi ─────────────────────── */

export const SPECIES = [
  { raw: "cane", it: "Cane", en: "Dog", fr: "Chien", es: "Perro", emoji: "🐕" },
  { raw: "gatto", it: "Gatto", en: "Cat", fr: "Chat", es: "Gato", emoji: "🐈" },
  { raw: "coniglio", it: "Coniglio", en: "Rabbit", fr: "Lapin", es: "Conejo", emoji: "🐇" },
  { raw: "criceto", it: "Criceto", en: "Hamster", fr: "Hamster", es: "Hámster", emoji: "🐹" },
  { raw: "uccello", it: "Uccello", en: "Bird", fr: "Oiseau", es: "Pájaro", emoji: "🐦" },
  { raw: "altro", it: "Altro", en: "Other", fr: "Autre", es: "Otro", emoji: "🐾" },
];

export const speciesInfo = (raw) =>
  SPECIES.find((s) => s.raw === (raw || "").toLowerCase()) || SPECIES[SPECIES.length - 1];

export const EVENT_TYPES = [
  { raw: "vaccine", it: "Vaccino", en: "Vaccine", fr: "Vaccin", es: "Vacuna", emoji: "💉", color: "#2E86FF" },
  { raw: "vet_visit", it: "Visita veterinaria", en: "Vet visit", fr: "Visite vétérinaire", es: "Visita veterinaria", emoji: "🩺", color: "#27AE60" },
  { raw: "medication", it: "Farmaco", en: "Medication", fr: "Médicament", es: "Medicamento", emoji: "💊", color: "#8E44AD" },
  { raw: "grooming", it: "Toelettatura", en: "Grooming", fr: "Toilettage", es: "Peluquería", emoji: "✂️", color: "#E0509A" },
  { raw: "other", it: "Altro", en: "Other", fr: "Autre", es: "Otro", emoji: "📅", color: "#5E5CE6" },
];

export const eventTypeInfo = (raw) =>
  EVENT_TYPES.find((t) => t.raw === raw) || EVENT_TYPES[EVENT_TYPES.length - 1];

/* ── Tag degli allegati ──────────────────────────────────────────────────── */

export const petTag = (petId) => `pet:${petId}`;
export const petEventTag = (eventId) => `petEvent:${eventId}`;
export const petsFolderId = (familyId) => `pets-root-${familyId}`;

/* ── Lettura ─────────────────────────────────────────────────────────────── */

const millis = (ts) => (ts?.toMillis ? ts.toMillis() : null);

function readPet(snap) {
  const d = snap.data();
  return {
    id: snap.id,
    name: d.name || "",
    species: d.species || "altro",
    breed: d.breed || null,
    birthDate: millis(d.birthDate),
    color: d.color || null,
    chipCode: d.chipCode || null,
    notes: d.notes || null,
    photoURL: d.photoURL || null,
    createdAt: millis(d.createdAt),
    updatedAt: millis(d.updatedAt),
  };
}

function readEvent(snap) {
  const d = snap.data();
  return {
    id: snap.id,
    petId: d.petId || "",
    title: d.title || "",
    eventTypeRaw: d.eventTypeRaw || "other",
    date: millis(d.date),
    nextDueDate: millis(d.nextDueDate),
    notes: d.notes || null,
    vetName: d.vetName || null,
    cost: typeof d.cost === "number" ? d.cost : null,
    reminderEnabled: Boolean(d.reminderEnabled),
    updatedAt: millis(d.updatedAt),
  };
}

/** Ascolta animali ed eventi. Restituisce la funzione per smettere. */
export function listenPets({ familyId, onChange, onError }) {
  let pets = null;
  let events = null;

  const emit = () => {
    if (pets === null || events === null) return;
    onChange({ pets, events });
  };

  const stopPets = listenSecure(
    query(petsCol(familyId), where("isDeleted", "==", false)),
    "pets",
    familyId,
    (docs) => {
      pets = docs.map(readPet).sort((a, b) => a.name.localeCompare(b.name));
      emit();
    },
    (err) => onError?.(err)
  );

  const stopEvents = listenSecure(
    query(eventsCol(familyId), where("isDeleted", "==", false)),
    "petEvents",
    familyId,
    (docs) => {
      events = docs.map(readEvent).sort((a, b) => (b.date || 0) - (a.date || 0));
      emit();
    },
    (err) => onError?.(err)
  );

  return () => {
    stopPets();
    stopEvents();
  };
}

/* ── Scrittura ───────────────────────────────────────────────────────────── */

const tsOrNull = (v) => (v ? Timestamp.fromMillis(v) : null);

export async function savePet({ familyId, userId, pet }) {
  const id = pet.id || crypto.randomUUID();
  const isNew = !pet.id;
  const data = {
    name: pet.name || "",
    species: pet.species || "altro",
    breed: pet.breed || null,
    birthDate: tsOrNull(pet.birthDate),
    color: pet.color || null,
    chipCode: pet.chipCode || null,
    notes: pet.notes || null,
    photoURL: pet.photoURL || null,
    isDeleted: false,
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  };
  if (!pet.id) {
    data.createdAt = serverTimestamp();
    data.createdBy = userId;
  }
  const ref = doc(petsCol(familyId), id);
  const sealed = await sealForWrite("pets", data, await sectionWriteKey(familyId), ref);
  await setDoc(ref, sealed, { merge: true });
  // Solo alla creazione: `content_created` misura cosa nasce, non quante
  // volte lo si ritocca. Stesso tipo che usano iOS e Android.
  if (isNew) contentCreated("pets");

  return id;
}

export async function deletePet({ familyId, userId, id }) {
  await setDoc(
    doc(petsCol(familyId), id),
    { isDeleted: true, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
}

export async function saveEvent({ familyId, userId, event }) {
  const id = event.id || crypto.randomUUID();
  const isNew = !event.id;
  const data = {
    petId: event.petId,
    title: event.title || "",
    eventTypeRaw: event.eventTypeRaw || "other",
    date: tsOrNull(event.date) || serverTimestamp(),
    nextDueDate: tsOrNull(event.nextDueDate),
    notes: event.notes || null,
    vetName: event.vetName || null,
    cost: typeof event.cost === "number" ? event.cost : null,
    reminderEnabled: Boolean(event.reminderEnabled),
    isDeleted: false,
    updatedBy: userId,
    updatedAt: serverTimestamp(),
  };
  if (!event.id) {
    data.createdAt = serverTimestamp();
    data.createdBy = userId;
  }
  const ref = doc(eventsCol(familyId), id);
  const sealed = await sealForWrite("petEvents", data, await sectionWriteKey(familyId), ref);
  await setDoc(ref, sealed, { merge: true });
  // Solo alla creazione: `content_created` misura cosa nasce, non quante
  // volte lo si ritocca. Stesso tipo che usano iOS e Android.
  if (isNew) contentCreated("pets");

  return id;
}

export async function deleteEvent({ familyId, userId, id }) {
  await setDoc(
    doc(eventsCol(familyId), id),
    { isDeleted: true, updatedBy: userId, updatedAt: serverTimestamp() },
    { merge: true }
  );
}

