import { useEffect, useMemo, useRef, useState } from "react";
import { useFamily } from "../FamilyContext";
import { useAuth } from "../AuthContext";
import { useFamilyMembers } from "../hooks/useFamilyMembers";
import { useTranslation } from "../i18n/LocaleContext";
import {
  deleteGeofence,
  listenGeofences,
  listenSharedLocations,
  saveGeofence,
  startSharing,
  stopSharing,
  updateCoordinates,
} from "../services/location";
import FamilyMap from "../components/FamilyMap";
import BatteryBadge from "../components/BatteryBadge";
import Modal from "../components/Modal";
import "./Posizione.css";
import { localeTag } from "../i18n/catalog";

const DURATIONS = [1, 2, 4, 8];

/**
 * Oltre mezz'ora senza aggiornamenti (due battiti da 15 minuti persi) quel
 * dispositivo ha smesso di inviare: la posizione dice «era qui», non «è qui».
 * Stessa soglia di iOS e Android.
 */
const LOCATION_STALE_AFTER_MS = 30 * 60 * 1000;
const HEARTBEAT_MS = 15 * 60 * 1000;

function isLocationStale(lastUpdateAt, now) {
  return lastUpdateAt != null && now - lastUpdateAt.getTime() > LOCATION_STALE_AFTER_MS;
}

function freshnessLabel(t, lastUpdateAt, now) {
  if (!lastUpdateAt) return null;
  const minutes = Math.max(0, Math.floor((now - lastUpdateAt.getTime()) / 60000));
  if (minutes < 2) return t.location.updatedNow;
  if (minutes < 120) return t.location.updatedMinutes(minutes);
  if (minutes < 48 * 60) return t.location.updatedHours(Math.floor(minutes / 60));
  return t.location.updatedDays(Math.floor(minutes / (24 * 60)));
}

export default function Posizione() {
  const { currentFamilyId } = useFamily();
  const { user } = useAuth();
  const { t, locale } = useTranslation();

  const [people, setPeople] = useState([]);
  const [zones, setZones] = useState([]);
  const [sharing, setSharing] = useState(false);
  const [mode, setMode] = useState("realtime");
  const [duration, setDuration] = useState(2);
  // Destinatari: vuoto = tutta la famiglia.
  const [recipients, setRecipients] = useState([]);
  const members = useFamilyMembers(currentFamilyId);
  const otherMembers = members.filter((m) => m.id !== user?.uid);
  const toggleRecipient = (id) =>
    setRecipients((r) => (r.includes(id) ? r.filter((x) => x !== id) : [...r, id]));
  const [error, setError] = useState(null);
  const [focus, setFocus] = useState(null);
  const [zoneDraft, setZoneDraft] = useState(null);
  const [placingZone, setPlacingZone] = useState(false);
  const [selfPosition, setSelfPosition] = useState(null);
  const [layer, setLayer] = useState(
    () => localStorage.getItem("kidbox:mapLayer") || "map"
  );
  const watchRef = useRef(null);
  const lastPosRef = useRef(null);
  const heartbeatRef = useRef(null);
  // «X minuti fa» deve invecchiare anche senza dati nuovi.
  const [now, setNow] = useState(() => Date.now());

  useEffect(() => {
    const id = setInterval(() => setNow(Date.now()), 30000);
    return () => clearInterval(id);
  }, []);

  useEffect(() => {
    if (!currentFamilyId) return undefined;
    return listenSharedLocations({
      familyId: currentFamilyId,
      onChange: setPeople,
      onError: (err) => setError(err.message),
    });
  }, [currentFamilyId]);

  useEffect(() => {
    if (!currentFamilyId) return undefined;
    return listenGeofences({
      familyId: currentFamilyId,
      onChange: setZones,
      onError: (err) => setError(err.message),
    });
  }, [currentFamilyId]);

  /**
   * La condivisione dal browser vive quanto la scheda: alla chiusura il watch
   * si interrompe e nessuno aggiornerebbe più le coordinate. Meglio dichiarare
   * esplicitamente lo stop, così gli altri non vedono una posizione ferma
   * scambiandola per attuale.
   */
  useEffect(() => {
    const onUnload = () => {
      clearInterval(heartbeatRef.current);
      heartbeatRef.current = null;
      if (watchRef.current != null) {
        navigator.geolocation.clearWatch(watchRef.current);
        stopSharing({ familyId: currentFamilyId, uid: user.uid });
      }
    };
    window.addEventListener("pagehide", onUnload);
    return () => {
      window.removeEventListener("pagehide", onUnload);
      onUnload();
    };
  }, [currentFamilyId, user]);

  const beginSharing = async () => {
    setError(null);
    if (!navigator.geolocation) {
      setError(t.location.permissionDenied);
      return;
    }
    const expiresAt =
      mode === "temporary" ? new Date(Date.now() + duration * 3600e3) : null;

    try {
      await startSharing({
        familyId: currentFamilyId,
        uid: user.uid,
        name: user.displayName || user.email || "",
        mode,
        expiresAt,
        sharedWith: recipients,
      });
    } catch (err) {
      setError(err.message);
      return;
    }

    watchRef.current = navigator.geolocation.watchPosition(
      (pos) => {
        setSelfPosition({
          lat: pos.coords.latitude,
          lon: pos.coords.longitude,
          accuracy: pos.coords.accuracy,
        });
        const coords = {
          familyId: currentFamilyId,
          uid: user.uid,
          lat: pos.coords.latitude,
          lon: pos.coords.longitude,
          accuracy: pos.coords.accuracy,
        };
        lastPosRef.current = coords;
        updateCoordinates(coords);
      },
      (err) => {
        setError(
          err.code === err.PERMISSION_DENIED
            ? t.location.permissionDenied
            : err.message
        );
        endSharing();
      },
      { enableHighAccuracy: true, maximumAge: 10000, timeout: 20000 }
    );
    // Da fermi il browser non richiama watchPosition: come le app, una
    // scrittura ogni 15 minuti dice agli altri che la scheda è ancora aperta.
    clearInterval(heartbeatRef.current);
    heartbeatRef.current = setInterval(() => {
      if (lastPosRef.current) updateCoordinates(lastPosRef.current);
    }, HEARTBEAT_MS);
    setSharing(true);
  };

  const endSharing = async () => {
    clearInterval(heartbeatRef.current);
    heartbeatRef.current = null;
    if (watchRef.current != null) {
      navigator.geolocation.clearWatch(watchRef.current);
      watchRef.current = null;
    }
    setSharing(false);
    try {
      await stopSharing({ familyId: currentFamilyId, uid: user.uid });
    } catch (err) {
      setError(err.message);
    }
  };

  /** Solo per inquadrare la mappa: non scrive nulla su Firestore. */
  const centerOnMe = () => {
    if (!navigator.geolocation) {
      setError(t.location.permissionDenied);
      return;
    }
    navigator.geolocation.getCurrentPosition(
      (pos) => {
        const here = {
          lat: pos.coords.latitude,
          lon: pos.coords.longitude,
          accuracy: pos.coords.accuracy,
        };
        setSelfPosition(here);
        setFocus({ ...here, zoom: 16 });
      },
      (err) =>
        setError(
          err.code === err.PERMISSION_DENIED
            ? t.location.permissionDenied
            : err.message
        ),
      { enableHighAccuracy: true, timeout: 15000 }
    );
  };

  const onMapClick = (lat, lon) => {
    if (!placingZone) return;
    setPlacingZone(false);
    setZoneDraft({ latitude: lat, longitude: lon, radius: 150, name: "", emoji: "📍" });
  };

  // La mappa ridisegna tutti i segnaposto a ogni nuovo array: si ricalcola
  // solo quando cambiano i dati o qualcuno passa da «attuale» a «vecchia»,
  // non a ogni scatto dell'orologio.
  const staleKey = people.map((p) => (isLocationStale(p.lastUpdateAt, now) ? "1" : "0")).join("");
  const mapPeople = useMemo(
    () => people.map((p, i) => ({ ...p, stale: staleKey[i] === "1" })),
    [people, staleKey]
  );

  const timeLabel = (date) =>
    date
      ? new Intl.DateTimeFormat(localeTag(locale), {
          hour: "2-digit",
          minute: "2-digit",
        }).format(date)
      : "";

  return (
    <div className="location-page">
      <div className="overview-header">
        <h1>{t.location.title}</h1>
      </div>

      <p className="location-note">{t.location.webLimit}</p>
      {error && <p className="error">{error}</p>}

      <div className="location-layout">
        <div className="map-wrap">
          {placingZone && <div className="map-hint">{t.location.pickOnMap}</div>}
          <div className="map-layer-toggle">
            {["map", "satellite"].map((l) => (
              <button
                key={l}
                className={layer === l ? "active" : ""}
                onClick={() => {
                  localStorage.setItem("kidbox:mapLayer", l);
                  setLayer(l);
                }}
              >
                {l === "map" ? t.location.layerMap : t.location.layerSatellite}
              </button>
            ))}
          </div>
          <button className="map-center-btn" onClick={centerOnMe} title={t.location.centerMe}>
            ◎
          </button>
          <FamilyMap
            people={mapPeople}
            zones={zones}
            onMapClick={onMapClick}
            focus={focus}
            selfPosition={selfPosition}
            layer={layer}
          />
        </div>

        <aside className="location-side">
          <div className="share-card">
            {sharing ? (
              <>
                <strong className="share-on">● {t.location.sharing}</strong>
                <button className="docs-btn" onClick={endSharing}>
                  {t.location.shareOff}
                </button>
              </>
            ) : (
              <>
                <div className="seg-control">
                  {["realtime", "temporary"].map((m) => (
                    <button
                      key={m}
                      className={"seg-btn" + (mode === m ? " active" : "")}
                      onClick={() => setMode(m)}
                    >
                      {t.location[m]}
                    </button>
                  ))}
                </div>
                {mode === "temporary" && (
                  <div className="duration-row">
                    {DURATIONS.map((h) => (
                      <button
                        key={h}
                        className={"cat-chip" + (duration === h ? " active" : "")}
                        onClick={() => setDuration(h)}
                      >
                        {t.location.hours(h)}
                      </button>
                    ))}
                  </div>
                )}
                <div className="duration-row" role="group" aria-label={t.location.shareWith}>
                  <button
                    className={"cat-chip" + (recipients.length === 0 ? " active" : "")}
                    onClick={() => setRecipients([])}
                  >
                    {t.location.allFamily}
                  </button>
                  {otherMembers.map((m) => (
                    <button
                      key={m.id}
                      className={"cat-chip" + (recipients.includes(m.id) ? " active" : "")}
                      onClick={() => toggleRecipient(m.id)}
                    >
                      {(m.displayName || m.email || "").trim() || t.shell.userFallback}
                    </button>
                  ))}
                </div>
                <button className="docs-btn primary" onClick={beginSharing}>
                  ▶ {t.location.shareOn}
                </button>
              </>
            )}
          </div>

          <h3 className="docs-section">{t.location.members}</h3>
          {people.length === 0 ? (
            <div className="side-empty">
              <strong>{t.location.nobody}</strong>
              <p>{t.location.nobodyHint}</p>
            </div>
          ) : (
            <ul className="people-list">
              {people.map((p) => {
                const stale = isLocationStale(p.lastUpdateAt, now);
                const freshness = freshnessLabel(t, p.lastUpdateAt, now);
                return (
                <li key={p.id} className={stale ? "stale" : undefined}>
                  <button
                    onClick={() =>
                      setFocus({ lat: p.latitude, lon: p.longitude, zoom: 16 })
                    }
                  >
                    <span className="person-dot">
                      {(p.name || "?").charAt(0).toUpperCase()}
                      {p.avatarURL && (
                        <img src={p.avatarURL} alt="" onError={(e) => e.currentTarget.remove()} />
                      )}
                    </span>
                    <span className="person-info">
                      <span className="person-name">
                        {p.name || "—"}
                        <BatteryBadge level={p.batteryLevel} isCharging={p.isCharging} />
                      </span>
                      <span className="person-meta">
                        {p.mode === "temporary" && p.expiresAt
                          ? t.location.until(timeLabel(p.expiresAt))
                          : t.location.realtime}
                        {freshness && (
                          <>
                            {" · "}
                            <span className="person-freshness">{freshness}</span>
                          </>
                        )}
                      </span>
                    </span>
                  </button>
                </li>
                );
              })}
            </ul>
          )}

          <div className="zones-head">
            <h3 className="docs-section">{t.location.zones}</h3>
            <button
              className="lists-add"
              onClick={() => setPlacingZone(true)}
              title={t.location.newZone}
            >
              +
            </button>
          </div>
          <ul className="zones-list">
            {zones.map((z) => (
              <li key={z.id}>
                <button
                  className="zone-main"
                  onClick={() =>
                    setFocus({ lat: z.latitude, lon: z.longitude, zoom: 15 })
                  }
                >
                  <span>{z.emoji ?? "📍"}</span>
                  <span className="zone-name">{z.name}</span>
                  <span className="zone-radius">{Math.round(z.radius ?? 0)} m</span>
                </button>
                <button className="zone-edit" onClick={() => setZoneDraft(z)}>
                  ✎
                </button>
              </li>
            ))}
            {zones.length === 0 && <p className="side-empty-inline">—</p>}
          </ul>
        </aside>
      </div>

      {zoneDraft && (
        <ZoneModal
          zone={zoneDraft}
          onCancel={() => setZoneDraft(null)}
          onSave={async (values) => {
            await saveGeofence({
              familyId: currentFamilyId,
              uid: user.uid,
              geofence: { ...zoneDraft, ...values },
            });
            setZoneDraft(null);
          }}
          onDelete={
            zoneDraft.id
              ? async () => {
                  if (!window.confirm(t.location.deleteZoneConfirm)) return;
                  try {
                    await deleteGeofence({
                      familyId: currentFamilyId,
                      geofenceId: zoneDraft.id,
                    });
                    setZoneDraft(null);
                  } catch (err) {
                    setError(err.message);
                  }
                }
              : null
          }
        />
      )}
    </div>
  );
}

function ZoneModal({ zone, onCancel, onSave, onDelete }) {
  const { t } = useTranslation();
  const [name, setName] = useState(zone.name ?? "");
  const [emoji, setEmoji] = useState(zone.emoji ?? "📍");
  const [radius, setRadius] = useState(zone.radius ?? 150);
  const [onArrive, setOnArrive] = useState(zone.notifyOnArrive ?? true);
  const [onLeave, setOnLeave] = useState(zone.notifyOnLeave ?? false);

  return (
    <Modal onClose={onCancel}>
      <div className="modal-header">
        <button className="modal-text-btn" onClick={onCancel}>
          {t.location.cancel}
        </button>
        <button
          className="modal-save-btn"
          disabled={!name.trim()}
          onClick={() =>
            onSave({
              name: name.trim(),
              emoji,
              radius: Number(radius),
              notifyOnArrive: onArrive,
              notifyOnLeave: onLeave,
            })
          }
        >
          {t.location.save}
        </button>
      </div>
      <div className="modal-title">
        {zone.id ? t.location.editZone : t.location.newZone}
      </div>

      <div className="zone-name-row">
        <input
          className="modal-field emoji-field"
          value={emoji}
          maxLength={2}
          onChange={(e) => setEmoji(e.target.value)}
        />
        <input
          className="modal-field"
          placeholder={t.location.zoneName}
          value={name}
          autoFocus
          onChange={(e) => setName(e.target.value)}
        />
      </div>

      <div className="modal-label">
        {t.location.radius}: {radius} m
      </div>
      <input
        type="range"
        min="50"
        max="2000"
        step="25"
        value={radius}
        onChange={(e) => setRadius(Number(e.target.value))}
        className="radius-slider"
      />

      <div className="modal-section">
        <div className="modal-row clickable" onClick={() => setOnArrive((v) => !v)}>
          <span>{t.location.onArrive}</span>
          <span className={`modal-check ${onArrive ? "on" : "off"}`}>✓</span>
        </div>
        <div className="modal-row clickable" onClick={() => setOnLeave((v) => !v)}>
          <span>{t.location.onLeave}</span>
          <span className={`modal-check ${onLeave ? "on" : "off"}`}>✓</span>
        </div>
      </div>

      {onDelete && (
        <button className="modal-delete-btn" onClick={onDelete}>
          {t.location.deleteZone}
        </button>
      )}
    </Modal>
  );
}
