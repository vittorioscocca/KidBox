import { useEffect, useMemo, useRef, useState } from "react";
import { useFamily } from "../FamilyContext";
import { useAuth } from "../AuthContext";
import { useTranslation } from "../i18n/LocaleContext";
import {
  deleteVehicle,
  deleteVehicleEvent,
  eventTypeInfo,
  fuelInfo,
  garageFolderId,
  listenGarage,
  saveVehicle,
  saveVehicleDeadline,
  saveVehicleEvent,
  vehicleEventTag,
  vehicleTag,
} from "../services/vehicles";
import { fetchDocumentBlob, uploadDocument } from "../services/documents";
import { ensureFolder, listenTaggedDocuments } from "../services/attachments";
import { formatAmount } from "../expenseCategories";
import VehicleModal from "../components/VehicleModal";
import VehicleDeadlineModal from "../components/VehicleDeadlineModal";
import { isPastDay, vehicleDeadlines } from "../services/vehicleDeadlines";
import VehicleEventModal from "../components/VehicleEventModal";
import "./Garage.css";
import { useOpenParam } from "../hooks/useOpenParam";

export default function Garage() {
  const { currentFamilyId } = useFamily();
  const { user } = useAuth();
  const { t, locale } = useTranslation();
  const g = t.garage;
  const fileRef = useRef(null);

  const [vehicles, setVehicles] = useState([]);
  const [events, setEvents] = useState([]);
  const [attachments, setAttachments] = useState(new Map());
  const [error, setError] = useState(null);

  const [selectedId, setSelectedId] = useState(null);
  // Da un link dell'assistente: `?apri=<id>` apre la scheda.
  useOpenParam((id) => vehicles.find((x) => x.id === id), (x) => setSelectedId(x.id));
  const [editingVehicle, setEditingVehicle] = useState(null);
  const [editingEvent, setEditingEvent] = useState(null);
  const [editingDeadline, setEditingDeadline] = useState(null);
  const [pendingTag, setPendingTag] = useState(null);
  const [eventSearch, setEventSearch] = useState("");

  useEffect(() => {
    if (!currentFamilyId) return undefined;
    return listenGarage({
      familyId: currentFamilyId,
      onChange: ({ vehicles: v, events: e }) => {
        setVehicles(v);
        setEvents(e);
      },
      onError: (err) => setError(err.message),
    });
  }, [currentFamilyId]);

  useEffect(() => {
    if (!currentFamilyId) return undefined;
    return listenTaggedDocuments({
      familyId: currentFamilyId,
      prefixes: ["vehicle:", "vehicleEvent:"],
      onChange: setAttachments,
      onError: (err) => setError(err.message),
    });
  }, [currentFamilyId]);

  const now = Date.now();
  const selected = vehicles.find((v) => v.id === selectedId) || null;

  const eventsByVehicle = useMemo(() => {
    const map = new Map();
    for (const e of events) map.set(e.vehicleId, [...(map.get(e.vehicleId) || []), e]);
    return map;
  }, [events]);

  // Storico interventi del veicolo aperto: titolo, tipo, officina e note.
  const eventsShown = useMemo(() => {
    if (!selected) return [];
    const list = eventsByVehicle.get(selected.id) || [];
    const fold = (x) => String(x ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
    const q = fold(eventSearch.trim());
    if (!q) return list;
    return list.filter((ev) =>
      [ev.title, ev.notes, ev.garageName, eventTypeInfo(ev.eventTypeRaw).it, eventTypeInfo(ev.eventTypeRaw).en].some((f) => fold(f).includes(q))
    );
  }, [selected, eventsByVehicle, eventSearch]);

  const fmt = (millis) =>
    millis
      ? new Date(millis).toLocaleDateString(locale === "en" ? "en-US" : "it-IT", {
          day: "2-digit",
          month: "short",
          year: "numeric",
        })
      : null;

  const fmtDateTime = (millis) =>
    millis
      ? new Date(millis).toLocaleString(locale === "en" ? "en-US" : "it-IT", {
          day: "2-digit",
          month: "short",
          year: "numeric",
        })
      : null;

  const state = (millis) => {
    if (!millis) return null;
    // Per giorni: la scadenza di oggi non è ancora scaduta.
    if (isPastDay(millis, now)) return "expired";
    if (millis - now < 60 * 24 * 60 * 60 * 1000) return "soon";
    return null;
  };

  /** Le scadenze del veicolo, fisse e libere, alla prossima data. */
  const deadlines = (v) =>
    vehicleDeadlines(v, now).map((d) => ({
      ...d,
      label:
        d.kind === "custom"
          ? d.title || g.deadlineFallback
          : g[d.kind === "service" ? "nextService" : d.kind],
    }));

  const nextDeadline = (v) => deadlines(v)[0] || null;

  const repeatLabel = (rule) =>
    rule.every === 1
      ? { day: g.repeatDaily, week: g.repeatWeekly, month: g.repeatMonthly, year: g.repeatYearly }[rule.unit]
      : g.everyN[rule.unit](rule.every);

  const removeVehicle = async (id) => {
    if (!window.confirm(g.confirmDelete)) return;
    await deleteVehicle({ familyId: currentFamilyId, userId: user.uid, id });
    setSelectedId(null);
  };

  const removeEvent = async (event) => {
    if (!window.confirm(g.confirmDeleteEvent)) return;
    await deleteVehicleEvent({
      familyId: currentFamilyId,
      userId: user.uid,
      id: event.id,
      linkedExpenseId: event.linkedExpenseId,
    });
  };

  const pickAttachment = (tag) => {
    setPendingTag(tag);
    fileRef.current?.click();
  };

  const uploadAttachment = async (file) => {
    if (!file || !pendingTag) return;
    try {
      const id = await ensureFolder({
        familyId: currentFamilyId,
        userId: user.uid,
        id: garageFolderId(currentFamilyId),
        title: g.title,
      });
      await uploadDocument({
        familyId: currentFamilyId,
        userId: user.uid,
        file,
        categoryId: id,
        notes: pendingTag,
      });
    } catch (err) {
      setError(err.message);
    } finally {
      setPendingTag(null);
    }
  };

  const openAttachment = async (docData) => {
    try {
      const blob = await fetchDocumentBlob({
        familyId: currentFamilyId,
        userId: user.uid,
        document: docData,
      });
      window.open(URL.createObjectURL(blob), "_blank", "noopener");
    } catch (err) {
      setError(err.message);
    }
  };

  const attachmentList = (tag) => (
    <div className="an-attachments">
      {(attachments.get(tag) || []).map((d) => (
        <button key={d.id} className="an-attachment" onClick={() => openAttachment(d)}>
          📎 {d.title || d.fileName}
        </button>
      ))}
      <button className="an-attachment add" onClick={() => pickAttachment(tag)}>
        + {g.addAttachment}
      </button>
    </div>
  );

  return (
    <div className="gar-page">
      <header className="pw-header">
        <h1>{g.title}</h1>
        <div className="pw-toolbar">
          <button className="pw-btn-primary" onClick={() => setEditingVehicle({})}>
            + {g.addVehicle}
          </button>
        </div>
      </header>

      {error && <p className="error">{error}</p>}

      {vehicles.length === 0 ? (
        <p className="pw-empty">{g.empty}</p>
      ) : (
        <div className="gar-grid">
          {vehicles.map((v) => {
            const next = nextDeadline(v);
            const st = next ? state(next.date) : null;
            return (
              <button key={v.id} className="gar-card" onClick={() => setSelectedId(v.id)}>
                <span className="gar-top">
                  <span className="gar-name">🚗 {v.name}</span>
                  {v.licensePlate && <span className="gar-plate">{v.licensePlate}</span>}
                </span>
                <span className="gar-meta">
                  {[v.brand, v.model, v.year, v.fuelTypeRaw ? (locale === "en" ? fuelInfo(v.fuelTypeRaw).en : fuelInfo(v.fuelTypeRaw).it) : null]
                    .filter(Boolean)
                    .join(" · ")}
                </span>
                {next && (
                  <span className={"gar-due" + (st ? " " + st : "")}>
                    {next.label}: {fmt(next.date)}
                  </span>
                )}
              </button>
            );
          })}
        </div>
      )}

      <input
        ref={fileRef}
        type="file"
        hidden
        onChange={(e) => {
          const f = e.target.files?.[0];
          e.target.value = "";
          if (f) uploadAttachment(f);
        }}
      />

      {selected && (
        <div className="pw-detail-overlay" onClick={() => setSelectedId(null)}>
          <aside className="pw-detail" onClick={(e) => e.stopPropagation()}>
            <header>
              <h2>🚗 {selected.name}</h2>
              <button onClick={() => setSelectedId(null)}>✕</button>
            </header>

            <Row label={g.plate} value={selected.licensePlate} />
            <Row label={g.brand} value={[selected.brand, selected.model].filter(Boolean).join(" ")} />
            <Row label={g.year} value={selected.year ? String(selected.year) : null} />
            <Row
              label={g.fuel}
              value={
                selected.fuelTypeRaw
                  ? locale === "en"
                    ? fuelInfo(selected.fuelTypeRaw).en
                    : fuelInfo(selected.fuelTypeRaw).it
                  : null
              }
            />
            <Row label={g.color} value={selected.color} />
            <Row label={g.vin} value={selected.vin} />
            <Row label={g.currentKm} value={selected.currentKm != null ? `${selected.currentKm} km` : null} />

            <h3 className="an-section">
              {g.deadlines}
              <button
                className="an-add-event"
                onClick={() => setEditingDeadline({ vehicleId: selected.id, kind: "custom", customId: null, isEditing: false })}
              >
                + {g.newDeadline}
              </button>
            </h3>
            {deadlines(selected).length === 0 && <p className="pw-hint">{g.noDeadlines}</p>}
            {deadlines(selected).map((d) => {
              const st = state(d.date);
              return (
                <button
                  key={d.key}
                  type="button"
                  className="pw-detail-row gar-deadline"
                  onClick={() =>
                    setEditingDeadline({ vehicleId: selected.id, kind: d.kind, customId: d.customId, isEditing: true })
                  }
                >
                  <span className="pw-detail-label">{d.label}</span>
                  <span className={"pw-detail-value gar-due" + (st ? " " + st : "")}>
                    {fmt(d.date)}
                    {st === "expired" ? ` · ${g.expiredLabel}` : st === "soon" ? ` · ${g.expiringLabel}` : ""}
                    {d.repeat && <span className="gar-repeat">↻ {repeatLabel(d.repeat)}</span>}
                  </span>
                </button>
              );
            })}

            <Row label={g.lastService} value={fmt(selected.lastServiceDate)} />
            <Row label={g.notes} value={selected.notes} />

            <h3 className="an-section">{g.attachments}</h3>
            {attachmentList(vehicleTag(selected.id))}

            <h3 className="an-section">
              {g.events}
              <button className="an-add-event" onClick={() => setEditingEvent({ vehicleId: selected.id })}>
                + {g.addEvent}
              </button>
            </h3>

            {(eventsByVehicle.get(selected.id) || []).length > 0 && (
              <input
                className="kb-list-search"
                placeholder={g.searchPlaceholder}
                value={eventSearch}
                onChange={(e) => setEventSearch(e.target.value)}
              />
            )}
            {(eventsByVehicle.get(selected.id) || []).length === 0 ? (
              <p className="pw-hint">{g.noEvents}</p>
            ) : eventsShown.length === 0 ? (
              <p className="pw-hint">{g.searchNoResults}</p>
            ) : (
              <ul className="an-events">
                {eventsShown.map((ev) => {
                  const ty = eventTypeInfo(ev.eventTypeRaw);
                  return (
                    <li key={ev.id}>
                      <span className="an-event-dot" style={{ background: ty.color }} />
                      <span className="an-event-body">
                        <span className="an-event-title">
                          {ty.emoji} {ev.title}
                        </span>
                        <span className="an-event-meta">
                          {[
                            fmtDateTime(ev.date),
                            ev.km != null ? `${ev.km} km` : null,
                            ev.garageName,
                            ev.cost != null ? formatAmount(ev.cost, locale) : null,
                          ]
                            .filter(Boolean)
                            .join(" · ")}
                        </span>
                        {ev.notes && <span className="an-event-notes">{ev.notes}</span>}
                        {ev.linkedExpenseId && (
                          <span className="an-event-notes">💶 {g.linkedExpense}</span>
                        )}
                        {attachmentList(vehicleEventTag(ev.id))}
                      </span>
                      <span className="an-event-actions">
                        <button onClick={() => setEditingEvent(ev)}>{g.edit}</button>
                        <button className="pw-danger" onClick={() => removeEvent(ev)}>
                          {g.delete}
                        </button>
                      </span>
                    </li>
                  );
                })}
              </ul>
            )}

            <div className="pw-form-actions">
              <button className="pw-danger" onClick={() => removeVehicle(selected.id)}>
                {g.delete}
              </button>
              <button className="pw-btn-primary" onClick={() => setEditingVehicle(selected)}>
                {g.edit}
              </button>
            </div>
          </aside>
        </div>
      )}

      {editingVehicle && (
        <VehicleModal
          vehicle={editingVehicle}
          locale={locale}
          onSave={(vehicle) => saveVehicle({ familyId: currentFamilyId, userId: user.uid, vehicle })}
          onClose={() => setEditingVehicle(null)}
        />
      )}

      {editingDeadline && vehicles.some((v) => v.id === editingDeadline.vehicleId) && (
        <VehicleDeadlineModal
          vehicle={vehicles.find((v) => v.id === editingDeadline.vehicleId)}
          target={editingDeadline}
          onSave={(kind, values) =>
            saveVehicleDeadline({
              familyId: currentFamilyId,
              userId: user.uid,
              // Il veicolo di adesso, non quello di quando si è aperto il modulo.
              vehicle: vehicles.find((v) => v.id === editingDeadline.vehicleId),
              kind,
              customId: editingDeadline.customId,
              values,
            })
          }
          onClose={() => setEditingDeadline(null)}
        />
      )}

      {editingEvent && (
        <VehicleEventModal
          event={editingEvent}
          vehicleId={editingEvent.vehicleId}
          locale={locale}
          onSave={(event) => saveVehicleEvent({ familyId: currentFamilyId, userId: user.uid, event })}
          onClose={() => setEditingEvent(null)}
        />
      )}
    </div>
  );
}

/** Riga del pannello di dettaglio, fuori dal componente per non rimontarla. */
function Row({ label, value }) {
  if (!value) return null;
  return (
    <div className="pw-detail-row">
      <span className="pw-detail-label">{label}</span>
      <span className="pw-detail-value">{value}</span>
    </div>
  );
}
