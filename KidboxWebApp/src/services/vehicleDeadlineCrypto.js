/**
 * Nome delle scadenze libere: cifrato in `titleEnc` ogni volta che c'è la
 * chiave di famiglia, indipendentemente dall'interruttore delle sezioni;
 * `title` in chiaro solo senza chiave. Come su iOS e Android.
 */
import { decryptString, encryptString } from "./noteCrypto";

const millis = (v) => (v?.toMillis ? v.toMillis() : typeof v === "number" ? v : null);

/** Una voce di `customDeadlines` letta da Firestore, o null se è monca. */
async function openOne(raw, familyKey) {
  const date = millis(raw?.date);
  if (!raw?.id || !date) return null;
  let title = raw.title || "";
  let titleEnc = null;
  if (!title && raw.titleEnc) {
    try {
      if (!familyKey) throw new Error("chiave assente");
      title = await decryptString(raw.titleEnc, familyKey);
    } catch {
      // Si conserva per riscriverlo com'era.
      titleEnc = raw.titleEnc;
    }
  }
  return {
    id: raw.id,
    title,
    titleEnc,
    date,
    reminderOffsets: Array.isArray(raw.reminderOffsets) ? raw.reminderOffsets : [0, 7],
    repeatUnit: raw.repeatUnit || null,
    repeatEvery: raw.repeatEvery || null,
  };
}

/** Veicoli con `customDeadlines` aperte. La chiave si chiede solo se serve. */
export async function openCustomDeadlines(vehicles, loadKey) {
  if (!vehicles.some((v) => v.customDeadlines?.some((c) => c.titleEnc))) {
    return Promise.all(vehicles.map((v) => openList(v, null)));
  }
  const familyKey = await loadKey();
  return Promise.all(vehicles.map((v) => openList(v, familyKey)));
}

async function openList(vehicle, familyKey) {
  if (!vehicle.customDeadlines) return vehicle;
  const opened = await Promise.all(vehicle.customDeadlines.map((c) => openOne(c, familyKey)));
  return { ...vehicle, customDeadlines: opened.filter(Boolean) };
}

/** La forma da scrivere. `toDate` costruisce il Timestamp (iniettato nei test). */
export async function sealCustomDeadlines(list, familyKey, toDate = (ms) => new Date(ms)) {
  return Promise.all(
    list.map(async (c) => {
      const out = { id: c.id, date: toDate(c.date), reminderOffsets: c.reminderOffsets };
      if (c.repeatUnit && c.repeatEvery) {
        out.repeatUnit = c.repeatUnit;
        out.repeatEvery = c.repeatEvery;
      }
      if (!c.title) {
        if (c.titleEnc) out.titleEnc = c.titleEnc;
      } else if (familyKey) {
        out.titleEnc = await encryptString(c.title, familyKey);
      } else {
        out.title = c.title;
      }
      return out;
    })
  );
}
