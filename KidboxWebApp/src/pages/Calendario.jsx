import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import {
  collection,
  doc,
  query,
  serverTimestamp,
  setDoc,
  where,
} from "firebase/firestore";
import { db } from "../firebase";
import { useFamily } from "../FamilyContext";
import { useAuth } from "../AuthContext";
import { useCalendarFeeds } from "../hooks/useCalendarFeeds";
import CalendarFeedsModal from "../components/CalendarFeedsModal";
import CalendarExportModal from "../components/CalendarExportModal";
import FeedEventModal from "../components/FeedEventModal";
import { useTranslation } from "../i18n/LocaleContext";
import EventEditModal from "../components/EventEditModal";
import ReminderEditModal from "../components/ReminderEditModal";
import { useTodos } from "../hooks/useTodos";
import { useTodoLists } from "../hooks/useTodoLists";
import { useChildren } from "../hooks/useChildren";
import {
  CATEGORIES,
  HOUR_HEIGHT_DAY,
  HOUR_HEIGHT_WEEK,
  addDays,
  calendarDays,
  categoryInfo,
  dayKey,
  dayTitle,
  daysWithEvents,
  eventOccursOnDay,
  expandEvents,
  occurrenceWindow,
  firstWeekday,
  isEventVisibleTo,
  isSameDay,
  layoutOverlaps,
  monthAbbrev,
  monthTitle,
  startOfDay,
  timeLabel,
  weekDays,
  weekdayInitials,
  weekdayName,
} from "../calendarUtils";
import "./Calendario.css";
import { useOpenParam } from "../hooks/useOpenParam";
import { listenSecure } from "../services/sectionCrypto";
import { localeTag } from "../i18n/catalog";

const VIEWS = ["day", "week", "month", "year"];
/**
 * La vista scelta sopravvive alla chiusura del browser: chi lavora a settimana
 * non deve rimetterla ogni volta. È una preferenza del dispositivo, come
 * `@AppStorage` su iOS e SharedPreferences su Android.
 */
const VIEW_STORAGE_KEY = "kidbox:calendarView";
/** Il filtro per categoria è una preferenza del dispositivo, come la vista: le categorie spente
 *  e la riga delle capsule aperta sopravvivono alla chiusura della riga e della pagina. */
const HIDDEN_CATS_STORAGE_KEY = "kidbox:calendarHiddenCategories";
const FILTER_OPEN_STORAGE_KEY = "kidbox:calendarFilterOpen";
/** Oltre alle sei categorie, la capsula «Importati»: gli eventi dei calendari iscritti da link. */
const IMPORTED_KEY = "imported";
const IMPORTED_COLOR = "#5E5CE6";

function readHiddenCategories() {
  try {
    const stored = JSON.parse(localStorage.getItem(HIDDEN_CATS_STORAGE_KEY) || "[]");
    return Array.isArray(stored)
      ? stored.filter((v) => v === IMPORTED_KEY || CATEGORIES.some((c) => c.value === v))
      : [];
  } catch {
    return [];
  }
}

function readFilterOpen() {
  try {
    return localStorage.getItem(FILTER_OPEN_STORAGE_KEY) === "1";
  } catch {
    return false;
  }
}
const HOURS = Array.from({ length: 24 }, (_, h) => h);

/* ── Griglia oraria condivisa da Giorno e Settimana ─────────────────────
   Leggibilità: il Giorno è una colonna sola, larga, con blocchi alti. La
   Settimana scorre in orizzontale quando sette colonne starebbero più strette
   di `--col-min` (Calendario.css): tutta la griglia è un solo scroller, con
   intestazione e colonna delle ore appiccicate, così ogni riga si muove
   insieme. A 80 px per colonna ogni titolo finiva tagliato dopo otto lettere. */

function HourGutter({ hourHeight }) {
  return (
    <div className="hour-gutter">
      {HOURS.map((h) => (
        <div key={h} className="hour-label" style={{ height: hourHeight }}>
          <span>{String(h).padStart(2, "0")}:00</span>
        </div>
      ))}
    </div>
  );
}

/** Colore di un evento: la categoria per quelli KidBox, il feed per quelli iscritti. */
function eventColor(e) {
  return e._feed?.colorHex ?? categoryInfo(e.categoryRaw).color;
}

/** Righe di titolo che entrano in un blocco alto `height`: un blocco non mostra mai mezza riga. */
function titleLines(height, { compact, tall, showLocation }) {
  const titlePx = compact ? 12 : 15;
  const timePx = compact ? 10 : 12;
  const reserved = 6 + (tall ? timePx * 1.35 + 2 : 0) + (showLocation ? 12 * 1.35 + 2 : 0);
  return Math.max(1, Math.min(compact ? 4 : 3, Math.floor((height - reserved) / (titlePx * 1.3))));
}

function DayColumn({ day, events, hourHeight, compact, onSelectEvent, onCreateAt }) {
  const { locale } = useTranslation();
  const timed = events.filter((e) => !e.isAllDay && eventOccursOnDay(e, day));
  const laid = layoutOverlaps(timed, day, hourHeight);
  const isToday = compact && isSameDay(day, new Date());

  return (
    <div
      className={"day-column" + (isToday ? " today" : "")}
      style={{ height: hourHeight * 24 }}
      onDoubleClick={(e) => {
        const y = e.clientY - e.currentTarget.getBoundingClientRect().top;
        const hour = Math.max(0, Math.min(23, Math.floor(y / hourHeight)));
        const at = startOfDay(day);
        at.setHours(hour);
        onCreateAt(at);
      }}
    >
      {HOURS.map((h) => (
        <div key={h} className="hour-line" style={{ height: hourHeight }} />
      ))}

      {laid.map(({ event, box, column, columns }) => {
        const color = eventColor(event);
        const width = 100 / (columns || 1);
        const start = event.startDate?.toDate?.();
        const end = event.endDate?.toDate?.();
        const tall = box.height >= 44;
        const location = event.location?.trim();
        const showLocation = !compact && tall && box.height >= 84 && Boolean(location);
        const lines = titleLines(box.height, { compact, tall, showLocation });
        return (
          <button
            key={event.id}
            className="timed-event"
            style={{
              top: box.top,
              height: box.height,
              left: `calc(${column * width}% + 2px)`,
              width: `calc(${width}% - 4px)`,
              // Quelli dei calendari iscritti sono pieni solo a metà: si
              // distinguono senza leggere l'etichetta.
              background: `color-mix(in srgb, ${color} ${event._feed ? 14 : 28}%, transparent)`,
              borderLeftColor: color,
              "--lines": lines,
            }}
            onClick={(e) => {
              e.stopPropagation();
              onSelectEvent(event);
            }}
          >
            <span className="timed-head">
              <span className="timed-title">{event.title}</span>
              {/* Blocco basso del Giorno: l'ora sta sulla stessa riga. */}
              {!tall && !compact && start && (
                <span className="timed-time inline">{timeLabel(start, locale)}</span>
              )}
            </span>
            {tall && start && (
              <span className="timed-time">
                {compact
                  ? timeLabel(start, locale)
                  : `${timeLabel(start, locale)}${end ? ` – ${timeLabel(end, locale)}` : ""}`}
              </span>
            )}
            {showLocation && <span className="timed-place">{location}</span>}
          </button>
        );
      })}
    </div>
  );
}

function AllDayRow({ days, events, onSelectEvent, label }) {
  return (
    <div className="allday-row">
      <div className="allday-label">{label}</div>
      <div className="allday-cells" style={{ "--cols": days.length }}>
        {days.map((day) => (
          <div key={day.toISOString()} className="allday-cell">
            {events
              .filter((e) => e.isAllDay && eventOccursOnDay(e, day))
              .map((e) => {
                const color = eventColor(e);
                return (
                  <button
                    key={e.id}
                    className="allday-chip"
                    style={
                      e._feed
                        ? { background: `color-mix(in srgb, ${color} 18%, transparent)`, color }
                        : { background: color }
                    }
                    onClick={() => onSelectEvent(e)}
                  >
                    {e.title}
                  </button>
                );
              })}
          </div>
        ))}
      </div>
    </div>
  );
}

function TimeGridView({
  days,
  focusDay,
  events,
  remindersOn,
  onSelectEvent,
  onSelectReminder,
  onCreateAt,
  allDayLabel,
  reminderLabel,
  showHeader,
}) {
  const { locale } = useTranslation();
  const scrollRef = useRef(null);
  const today = new Date();
  const compact = days.length > 1;
  const hourHeight = compact ? HOUR_HEIGHT_WEEK : HOUR_HEIGHT_DAY;

  // Apre la vista sull'orario utile, non a mezzanotte. Otto pixel in meno: l'etichetta
  // dell'ora sta sopra la sua riga e finirebbe sotto l'intestazione appiccicata.
  useEffect(() => {
    if (scrollRef.current) scrollRef.current.scrollTop = hourHeight * 7 - 8;
  }, [hourHeight]);

  // La Settimana che scorre parte dal giorno scelto (e dal precedente, per dare
  // contesto); se le colonne stanno tutte in vista non c'è niente da scorrere.
  const firstDay = days[0]?.getTime();
  useEffect(() => {
    const el = scrollRef.current;
    const col = el?.querySelector(".day-column");
    if (!el || !col || !compact) return;
    const idx = Math.max(days.findIndex((d) => isSameDay(d, focusDay)), 0);
    el.scrollLeft = Math.max(idx - 1, 0) * col.offsetWidth;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [firstDay, compact]);

  return (
    <div className={"timegrid " + (compact ? "is-week" : "is-day")} ref={scrollRef}>
      <div className="timegrid-inner" style={{ "--cols": days.length }}>
        <div className="timegrid-top">
          {showHeader && (
            <div className="timegrid-head">
              <div className="head-spacer" />
              <div className="head-days" style={{ "--cols": days.length }}>
                {days.map((d) => (
                  <div key={d.toISOString()} className="head-day">
                    <span className="head-dow">{weekdayName(d, locale, "short")}</span>
                    <span className={"head-num" + (isSameDay(d, today) ? " today" : "")}>
                      {d.getDate()}
                    </span>
                  </div>
                ))}
              </div>
            </div>
          )}

          <AllDayRow
            days={days}
            events={events}
            onSelectEvent={onSelectEvent}
            label={allDayLabel}
          />

          {/* I promemoria stanno in una riga propria sopra la griglia, come in
              Calendario di Apple: hanno un istante, non una durata, e disegnarli
              come blocchi li farebbe sembrare appuntamenti di un'ora. */}
          {days.some((d) => remindersOn(d).length > 0) && (
            <div className="allday-row">
              <div className="allday-label">{reminderLabel}</div>
              <div className="allday-cells" style={{ "--cols": days.length }}>
                {days.map((day) => (
                  <div key={day.toISOString()} className="allday-cell">
                    {remindersOn(day).map((todo) => (
                      <button
                        key={todo.id}
                        className={"reminder-chip" + (todo.isDone ? " done" : "")}
                        onClick={() => onSelectReminder(todo)}
                      >
                        {todo.title}
                      </button>
                    ))}
                  </div>
                ))}
              </div>
            </div>
          )}
        </div>

        <div className="timegrid-body">
          <HourGutter hourHeight={hourHeight} />
          <div className="day-columns" style={{ "--cols": days.length }}>
            {days.map((d) => (
              <DayColumn
                key={d.toISOString()}
                day={d}
                events={events}
                hourHeight={hourHeight}
                compact={compact}
                onSelectEvent={onSelectEvent}
                onCreateAt={onCreateAt}
              />
            ))}
          </div>
        </div>
      </div>
    </div>
  );
}

/* ── Vista Mese: eventi elencati dentro la cella ──────────────────────── */

/** Dieci anni prima e dopo oggi: la vista Anno serve per i salti più lunghi. */
const MONTH_PAGES_EACH_SIDE = 120;
/** Mese come indice `anno × 12 + mese`, una pagina della vista Mese. */
const monthIndex = (d) => d.getFullYear() * 12 + d.getMonth();
const monthDate = (i) => new Date(Math.floor(i / 12), i % 12, 1);
/** Altezza esatta di una pagina: `clientHeight` arrotonda, e su 120 pagine
    mezzo pixel diventa un mese fuori posto. */
const pageHeight = (el) => el.getBoundingClientRect().height;

function MonthPage({ index, events, remindersOn, selectedDate, onSelectDay, onSelectEvent, onSelectReminder, onCreateAt, locale, weekStart }) {
  const first = monthDate(index);
  const cells = calendarDays(first.getFullYear(), first.getMonth(), weekStart);
  const today = new Date();
  const weeks = Array.from({ length: 6 }, (_, r) => cells.slice(r * 7, r * 7 + 7));

  return weeks.map((week, r) => (
    // Una riga sottile sopra ogni settimana che ha giorni del mese.
    <div key={r} className={"mv-week" + (week.some(Boolean) ? " has-days" : "")}>
      {week.map((d, i) => {
        if (!d) return <div key={i} className="mv-cell out" />;
        const dayEvents = events
          .filter((e) => eventOccursOnDay(e, d))
          .sort((a, b) => (a.startDate?.toMillis?.() ?? 0) - (b.startDate?.toMillis?.() ?? 0));
        return (
          <div
            key={i}
            className={"mv-cell" + (isSameDay(d, selectedDate) ? " selected" : "")}
            onClick={() => onSelectDay(d)}
            // Doppio click sulla cella: nuovo evento in quel giorno, come il
            // doppio click sulla colonna oraria nelle viste giorno/settimana.
            onDoubleClick={() => onCreateAt(d)}
          >
            <div className="mv-daynum-row">
              <span className={"mv-daynum" + (isSameDay(d, today) ? " today" : "")}>
                {d.getDate()}
              </span>
            </div>
            <div className="mv-events">
              {dayEvents.slice(0, 4).map((e) => {
                const color = eventColor(e);
                const start = e.startDate?.toDate?.();
                return (
                  <button
                    key={e.id}
                    className="mv-event"
                    onClick={(ev) => {
                      ev.stopPropagation();
                      onSelectEvent(e);
                    }}
                    onDoubleClick={(ev) => ev.stopPropagation()}
                  >
                    <span className="mv-dot" style={{ background: color }} />
                    <span className="mv-title">{e.title}</span>
                    {!e.isAllDay && start && (
                      <span className="mv-time">{timeLabel(start, locale)}</span>
                    )}
                  </button>
                );
              })}
              {remindersOn(d).slice(0, 3).map((todo) => (
                <button
                  key={todo.id}
                  className={"mv-event mv-reminder" + (todo.isDone ? " done" : "")}
                  onClick={(ev) => {
                    ev.stopPropagation();
                    onSelectReminder(todo);
                  }}
                  onDoubleClick={(ev) => ev.stopPropagation()}
                >
                  <span className="mv-dot mv-dot-reminder" />
                  <span className="mv-title">{todo.title}</span>
                </button>
              ))}
              {dayEvents.length > 4 && (
                <span className="mv-more">+{dayEvents.length - 4}</span>
              )}
            </div>
          </div>
        );
      })}
    </div>
  ));
}

/**
 * I mesi uno sotto l'altro, una pagina per mese: si scorre in su e in giù per
 * cambiare mese, come `MonthDetailView` su iOS. Il titolo segue la pagina
 * mentre scorre (`onVisibleMonthChange`); a pagina ferma `onSettleMonth`
 * sceglie un giorno del nuovo mese. Un `anchor` cambiato da fuori (Oggi, vista
 * Anno, link dell'assistente) porta la griglia al suo mese.
 */
function MonthView({ anchor, onVisibleMonthChange, onSettleMonth, locale, weekStart, ...pageProps }) {
  const initials = weekdayInitials(locale, weekStart);
  const firstIndex = useMemo(() => monthIndex(new Date()) - MONTH_PAGES_EACH_SIDE, []);
  const pageCount = MONTH_PAGES_EACH_SIDE * 2 + 1;
  const anchorIndex = monthIndex(anchor);
  const scrollerRef = useRef(null);
  const visibleRef = useRef(anchorIndex);
  const [visible, setVisible] = useState(anchorIndex);
  const settleTimer = useRef(null);

  // Già sul mese giusto dal primo frame; a ogni ridimensionamento la pagina
  // guardata resta quella (le pagine sono alte quanto lo spazio disponibile).
  useLayoutEffect(() => {
    const el = scrollerRef.current;
    if (!el) return undefined;
    const pin = () => {
      el.scrollTop = (visibleRef.current - firstIndex) * pageHeight(el);
    };
    pin();
    const ro = new ResizeObserver(pin);
    ro.observe(el);
    return () => {
      ro.disconnect();
      clearTimeout(settleTimer.current);
    };
  }, [firstIndex]);

  useEffect(() => {
    const el = scrollerRef.current;
    const target = anchorIndex - firstIndex;
    if (!el || anchorIndex === visibleRef.current || target < 0 || target >= pageCount) return;
    const far = Math.abs(anchorIndex - visibleRef.current) > 2;
    visibleRef.current = anchorIndex;
    setVisible(anchorIndex);
    el.scrollTo({ top: target * pageHeight(el), behavior: far ? "auto" : "smooth" });
  }, [anchorIndex, firstIndex, pageCount]);

  const onScroll = (e) => {
    const el = e.currentTarget;
    const h = pageHeight(el);
    if (!h) return;
    const index = firstIndex + Math.round(el.scrollTop / h);
    if (index !== visibleRef.current) {
      visibleRef.current = index;
      setVisible(index);
      onVisibleMonthChange(monthDate(index));
    }
    // Durante lo scorrimento no, o il giorno scelto cambierebbe a ogni mese
    // attraversato.
    clearTimeout(settleTimer.current);
    settleTimer.current = setTimeout(() => onSettleMonth(visibleRef.current), 160);
  };

  return (
    <div className="month-view">
      <div className="month-view-head">
        {initials.map((w, i) => (
          <span key={i}>{w}</span>
        ))}
      </div>
      <div className="mv-scroller" ref={scrollerRef} onScroll={onScroll}>
        {Array.from({ length: pageCount }, (_, p) => {
          const index = firstIndex + p;
          // Si disegnano solo la pagina guardata e le vicine: le altre sono
          // segnaposto alti uguali, così lo scorrimento resta a pagine.
          return (
            <div key={index} className="mv-page">
              {Math.abs(index - visible) <= 1 && (
                <MonthPage index={index} locale={locale} weekStart={weekStart} {...pageProps} />
              )}
            </div>
          );
        })}
      </div>
    </div>
  );
}

/* ── Vista Anno ───────────────────────────────────────────────────────── */

function YearView({ year, marked, onSelectMonth, locale, weekStart }) {
  const initials = weekdayInitials(locale, weekStart);
  const today = new Date();

  return (
    <div className="year-view">
      {Array.from({ length: 12 }, (_, m) => (
        <button key={m} className="yv-month" onClick={() => onSelectMonth(m)}>
          <div className="yv-title">{monthAbbrev(m, locale)}</div>
          <div className="yv-head">
            {initials.map((w, i) => (
              <span key={i}>{w}</span>
            ))}
          </div>
          <div className="yv-grid">
            {calendarDays(year, m, weekStart).map((d, i) => (
              <span
                key={i}
                className={
                  "yv-day" +
                  (d ? "" : " empty") +
                  (d && isSameDay(d, today) ? " today" : "") +
                  (d && marked.has(dayKey(d)) ? " has-event" : "")
                }
              >
                {d ? d.getDate() : ""}
              </span>
            ))}
          </div>
        </button>
      ))}
    </div>
  );
}

/**
 * La barra `Evento | Promemoria` in cima al modale di creazione, come in
 * Calendario di Apple. Le due schede non condividono nulla se non questa
 * barra: un evento sta in `calendarEvents`, un promemoria è un to-do.
 */
function KindSelector({ kind, onChange, t }) {
  return (
    <div className="kind-selector">
      <button
        type="button"
        className={"kind-btn" + (kind === "event" ? " active" : "")}
        onClick={() => onChange("event")}
      >
        {t.calendar.kindEvent}
      </button>
      <button
        type="button"
        className={"kind-btn" + (kind === "reminder" ? " active" : "")}
        onClick={() => onChange("reminder")}
      >
        {t.calendar.kindReminder}
      </button>
    </div>
  );
}

/* ── Pagina ───────────────────────────────────────────────────────────── */

export default function Calendario() {
  const { currentFamilyId } = useFamily();
  const { user } = useAuth();
  const { t, locale } = useTranslation();

  const [view, setView] = useState(() => {
    const stored = localStorage.getItem(VIEW_STORAGE_KEY);
    return VIEWS.includes(stored) ? stored : "month";
  });
  const changeView = (next) => {
    setView(next);
    localStorage.setItem(VIEW_STORAGE_KEY, next);
  };
  const [anchor, setAnchor] = useState(() => new Date());
  const [selectedDate, setSelectedDate] = useState(() => new Date());
  const [events, setEvents] = useState([]);
  // Calendari iscritti da link: sul web l'unico modo di vedere scuola,
  // squadra o festività accanto agli eventi di famiglia.
  const { feeds, events: feedEvents } = useCalendarFeeds(currentFamilyId);
  const [showFeeds, setShowFeeds] = useState(false);
  const [showExport, setShowExport] = useState(false);
  const [openedFeedEvent, setOpenedFeedEvent] = useState(null);
  const [copyPrefill, setCopyPrefill] = useState(null);
  const [error, setError] = useState(null);
  const [showAdd, setShowAdd] = useState(false);
  const [addDate, setAddDate] = useState(null);
  const [editingEvent, setEditingEvent] = useState(null);
  const [editingReminder, setEditingReminder] = useState(null);
  const [calSearch, setCalSearch] = useState("");
  // La ricerca si apre dalla lente in alto a destra, come in Calendario di
  // Apple, invece di occupare sempre una riga sotto la barra.
  const [searchOpen, setSearchOpen] = useState(false);
  // Le categorie **spente** nelle capsule (le stesse del form dell'evento): di
  // default nessuna, cioè tutte accese. Quelle spente non si disegnano né si
  // cercano nelle viste Giorno, Settimana, Mese e Anno. I promemoria e i
  // calendari iscritti («Importati») hanno una capsula tutta loro. Restano
  // in memoria (localStorage) anche chiudendo la riga delle capsule e la pagina;
  // con la riga chiusa il pulsante resta attivo finché c'è una categoria spenta.
  const [hiddenCategories, setHiddenCategories] = useState(readHiddenCategories);
  // Riga delle capsule aperta dal pulsante accanto alla lente.
  const [filterOpen, setFilterOpen] = useState(readFilterOpen);
  useEffect(() => {
    try {
      localStorage.setItem(HIDDEN_CATS_STORAGE_KEY, JSON.stringify(hiddenCategories));
    } catch {
      /* memoria piena o bloccata: il filtro funziona, solo non si ricorda */
    }
  }, [hiddenCategories]);
  useEffect(() => {
    try {
      localStorage.setItem(FILTER_OPEN_STORAGE_KEY, filterOpen ? "1" : "0");
    } catch {
      /* come sopra */
    }
  }, [filterOpen]);
  const filterActive = hiddenCategories.length > 0;
  const showsCategoryFilter = searchOpen || filterOpen;
  const toggleCategory = (value) =>
    setHiddenCategories((cur) => (cur.includes(value) ? cur.filter((v) => v !== value) : [...cur, value]));
  // Aprire o chiudere la riga non tocca le scelte.
  const toggleCategoryFilter = () => setFilterOpen((open) => !open);
  const closeSearch = () => {
    setCalSearch("");
    setSearchOpen(false);
  };
  // Da un link dell'assistente: `/calendario?apri=<id>` porta al giorno e apre l'evento.
  useOpenParam(
    (id) => events.find((e) => e.id === id),
    (e) => {
      const start = e.startDate?.toDate?.();
      if (start) {
        setAnchor(start);
        setSelectedDate(start);
      }
      setEditingEvent(e);
    }
  );
  /** Quale delle due schede è aperta quando si crea qualcosa di nuovo. */
  const [newItemKind, setNewItemKind] = useState("event");

  // I promemoria del calendario **sono** to-do con una scadenza: stessa
  // collezione, stesse liste, stessa visibilità. Il calendario è solo
  // un'altra porta d'ingresso agli stessi elementi.
  const children = useChildren(currentFamilyId);
  const { todos } = useTodos(currentFamilyId, user?.uid);
  const todoLists = useTodoLists(currentFamilyId);
  const reminders = useMemo(
    () => todos.filter((todo) => Boolean(todo.dueAt)),
    [todos]
  );
  const remindersByDay = useMemo(() => {
    const map = new Map();
    reminders.forEach((todo) => {
      const due = todo.dueAt?.toDate?.();
      if (!due) return;
      const key = dayKey(due);
      if (!map.has(key)) map.set(key, []);
      map.get(key).push(todo);
    });
    return map;
  }, [reminders]);
  const remindersOn = (day) =>
    (remindersByDay.get(dayKey(day)) ?? []).sort(
      (a, b) => (a.dueAt?.toMillis?.() ?? 0) - (b.dueAt?.toMillis?.() ?? 0)
    );

  useEffect(() => {
    if (!currentFamilyId) return undefined;
    const q = query(
      collection(db, "families", currentFamilyId, "calendarEvents"),
      where("isDeleted", "==", false)
    );
    // Come il predicato `isVisible(to:)` di CalendarView su iOS: gli eventi
    // «Solo io» o «Membri selezionati» di un altro membro non si mostrano.
    // Titolo, note e luogo possono stare in `secure`: arrivano già risolti
    // (e riaperti, se la famiglia ha un link iCal attivo).
    const uid = user?.uid;
    return listenSecure(
      q,
      "calendarEvents",
      currentFamilyId,
      (docs) =>
        setEvents(
          docs
            .map((d) => ({ id: d.id, ...d.data() }))
            .filter((e) => isEventVisibleTo(e, uid))
        ),
      (err) => setError(err.message)
    );
  }, [currentFamilyId, user?.uid]);

  const weekStart = firstWeekday(locale);
  // Le serie si espandono nelle ripetizioni attorno alle date guardate: una
  // serie senza fine non si può espandere tutta. Si disegnano le copie, si
  // modifica la serie (`_series`).
  // Quello che si disegna e si cerca passa dalle categorie accese; `events`
  // resta intero per i link dell'assistente, che devono trovare l'evento anche
  // con la sua categoria spenta.
  const visibleEvents = useMemo(
    () =>
      filterActive
        ? events.filter((e) => !hiddenCategories.includes(categoryInfo(e.categoryRaw).value))
        : events,
    [events, hiddenCategories, filterActive]
  );
  // «Importati» spenti: nemmeno i calendari iscritti da link.
  const visibleFeedEvents = useMemo(
    () => (hiddenCategories.includes(IMPORTED_KEY) ? [] : feedEvents),
    [feedEvents, hiddenCategories]
  );
  const displayEvents = useMemo(() => {
    const [from, to] = occurrenceWindow(anchor, selectedDate);
    const own = expandEvents(visibleEvents, from, to);
    // Quelli già copiati in KidBox non si disegnano due volte: vince la copia.
    const key = (e) =>
      `${(e.title || "").trim().toLowerCase()}|${Math.round((e.startDate?.toMillis?.() ?? 0) / 60000)}|${Boolean(e.isAllDay)}`;
    const copied = new Set(own.map(key));
    return [...own, ...visibleFeedEvents.filter((e) => !copied.has(key(e)))];
  }, [visibleEvents, visibleFeedEvents, anchor, selectedDate]);
  const anchorYear = anchor.getFullYear();
  const marked = useMemo(
    () =>
      daysWithEvents([
        ...expandEvents(visibleEvents, new Date(anchorYear, 0, 1), new Date(anchorYear + 1, 0, 1)),
        ...visibleFeedEvents,
      ]),
    [visibleEvents, visibleFeedEvents, anchorYear]
  );
  // Titolo, note e luogo degli eventi; titolo e note dei promemoria. Le serie
  // compaiono una volta sola, alla prossima data. Eventi e promemoria arrivano
  // già filtrati per categoria (con un filtro acceso non ci sono promemoria).
  const calQuery = calSearch.trim();
  const searchResults = useMemo(() => {
    if (!calQuery) return null;
    const fold = (x) => String(x ?? "").normalize("NFD").replace(/[\u0300-\u036f]/g, "").toLowerCase();
    const q = fold(calQuery);
    const now = Date.now();
    const window = [new Date(now), new Date(now + 400 * 86400000)];
    const foundEvents = visibleEvents
      .filter((e) => [e.title, e.notes, e.location].some((f) => fold(f).includes(q)))
      .map((e) => {
        const next = e.recurrenceRaw && e.recurrenceRaw !== "none" ? expandEvents([e], ...window)[0] : null;
        return { event: e, millis: (next ?? e).startDate?.toMillis?.() ?? 0 };
      });
    return {
      upcoming: foundEvents.filter((x) => x.millis >= now).sort((a, b) => a.millis - b.millis),
      past: foundEvents.filter((x) => x.millis < now).sort((a, b) => b.millis - a.millis),
      reminders: reminders.filter((todo) => [todo.title, todo.notes].some((f) => fold(f).includes(q))),
    };
  }, [calQuery, visibleEvents, reminders]);

  const fmtResultDate = (millis) =>
    new Intl.DateTimeFormat(localeTag(locale), {
      weekday: "short",
      day: "numeric",
      month: "short",
      year: "numeric",
    }).format(new Date(millis));

  const openEvent = (e) => {
    if (e?._feed) setOpenedFeedEvent(e);
    else setEditingEvent(e?._series ?? e);
  };

  const shift = (delta) => {
    setAnchor((prev) => {
      if (view === "day") return addDays(prev, delta);
      if (view === "week") return addDays(prev, delta * 7);
      if (view === "month") return new Date(prev.getFullYear(), prev.getMonth() + delta, 1);
      return new Date(prev.getFullYear() + delta, prev.getMonth(), 1);
    });
  };

  const goToday = () => {
    const now = new Date();
    setAnchor(now);
    setSelectedDate(now);
  };

  // Vista Mese a pagina ferma: oggi se è il mese corrente, altrimenti il primo.
  const onSettleMonth = (index) => {
    if (monthIndex(selectedDate) === index) return;
    setSelectedDate(index === monthIndex(new Date()) ? new Date() : monthDate(index));
  };
  const awayFromToday = monthIndex(anchor) !== monthIndex(new Date());

  const openCreate = (date) => {
    setAddDate(date ?? selectedDate);
    setNewItemKind("event");
    setShowAdd(true);
  };

  const closeAdd = () => {
    setShowAdd(false);
    setAddDate(null);
    setEditingEvent(null);
    setCopyPrefill(null);
    setNewItemKind("event");
  };

  const deleteEvent = async (ev) => {
    try {
      await setDoc(
        doc(db, "families", currentFamilyId, "calendarEvents", ev.id),
        { isDeleted: true, updatedAt: serverTimestamp(), updatedBy: user.uid },
        { merge: true }
      );
    } catch (err) {
      setError(err.message);
    }
  };

  const heading = () => {
    if (view === "day") {
      const { dayMonth, year } = dayTitle(anchor, locale);
      return (
        <>
          <strong>{dayMonth}</strong> <span className="dim">{year}</span>
        </>
      );
    }
    if (view === "year") return <strong>{anchor.getFullYear()}</strong>;
    const title = monthTitle(anchor, locale);
    const [m, y] = title.split(" ");
    return (
      <>
        <strong>{m}</strong> <span className="dim">{y}</span>
      </>
    );
  };

  return (
    <div className="cal-page">
      <div className="cal-toolbar">
        <button className="cal-add" onClick={() => openCreate()} title={t.calendar.newEvent}>
          +
        </button>
        <button className="cal-feeds-btn" onClick={() => setShowFeeds(true)} title={t.calendar.feeds.title}>
          🔗 {t.calendar.feeds.title}
        </button>
        <button className="cal-feeds-btn" onClick={() => setShowExport(true)} title={t.calendar.export.title}>
          ↗ {t.calendar.export.button}
        </button>
        <div className="seg-control">
          {VIEWS.map((v) => (
            <button
              key={v}
              className={"seg-btn" + (view === v ? " active" : "")}
              onClick={() => changeView(v)}
            >
              {t.calendar[v]}
            </button>
          ))}
        </div>
        {/* In vista Mese i mesi si scorrono: niente frecce, e «Oggi» sta
            accanto al titolo. */}
        {view !== "month" && (
          <div className="cal-nav">
            <button onClick={() => shift(-1)}>‹</button>
            <button className="today-btn" onClick={goToday}>
              {t.calendar.todayBtn}
            </button>
            <button onClick={() => shift(1)}>›</button>
          </div>
        )}
        <button
          className={"cal-add cal-search-btn" + (filterActive ? " active" : "")}
          onClick={toggleCategoryFilter}
          title={t.calendar.filterByCategory}
          aria-label={t.calendar.filterByCategory}
          aria-pressed={filterActive}
        >
          <svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true">
            <path
              d="M4 6h16M7 12h10M10 18h4"
              fill="none"
              stroke="currentColor"
              strokeWidth="2.2"
              strokeLinecap="round"
            />
          </svg>
        </button>
        <button
          className={"cal-add cal-search-btn" + (searchOpen ? " active" : "")}
          onClick={() => (searchOpen ? closeSearch() : setSearchOpen(true))}
          title={t.calendar.searchOpen}
          aria-label={t.calendar.searchOpen}
        >
          <svg viewBox="0 0 24 24" width="16" height="16" aria-hidden="true">
            <circle cx="10.5" cy="10.5" r="6.5" fill="none" stroke="currentColor" strokeWidth="2.2" />
            <line x1="15.5" y1="15.5" x2="20.5" y2="20.5" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round" />
          </svg>
        </button>
      </div>

      {searchOpen && (
        <div className="cal-search-row">
          <input
            className="kb-list-search"
            placeholder={t.calendar.searchPlaceholder}
            value={calSearch}
            autoFocus
            onChange={(e) => setCalSearch(e.target.value)}
            onKeyDown={(e) => e.key === "Escape" && closeSearch()}
          />
          <button className="cal-search-cancel" onClick={closeSearch}>
            {t.calendar.searchCancel}
          </button>
        </div>
      )}

      {/* Una capsula per categoria, col suo pallino colorato: tutte accese di
          default, un click la spegne o la riaccende. La riga è ferma e le sei
          capsule vanno a capo. La condividono ricerca e viste: finché una
          categoria è spenta resta qui. */}
      {showsCategoryFilter && (
        <div className="cal-search-cats">
          {[
            ...CATEGORIES.map((c) => ({ key: c.value, label: t.calendar.categories[c.value], color: c.color })),
            { key: IMPORTED_KEY, label: t.calendar.filterImported, color: IMPORTED_COLOR },
          ].map((item) => {
            const on = !hiddenCategories.includes(item.key);
            return (
              <button
                key={item.key}
                className={"cat-chip" + (on ? " active" : " off")}
                style={on ? { borderColor: item.color, background: `${item.color}33` } : null}
                aria-pressed={on}
                onClick={() => toggleCategory(item.key)}
              >
                <span
                  className="cat-dot"
                  style={on ? { background: item.color, borderColor: item.color } : { borderColor: item.color }}
                />
                {item.label}
              </button>
            );
          })}
        </div>
      )}

      <div className="cal-heading">
        <div>
          {heading()}
          {view === "day" && (
            <div className="cal-subheading">{weekdayName(anchor, locale)}</div>
          )}
        </div>
        {view === "month" && awayFromToday && !searchResults && (
          <button className="cal-feeds-btn cal-heading-today" onClick={goToday}>
            {t.calendar.todayBtn}
          </button>
        )}
      </div>

      {error && <p className="error">{error}</p>}

      {searchResults ? (
        searchResults.upcoming.length + searchResults.past.length + searchResults.reminders.length === 0 ? (
          <p className="pw-hint">{t.calendar.searchNoResults}</p>
        ) : (
          <ul className="cal-search-results">
            {[...searchResults.upcoming, ...searchResults.past].map(({ event, millis }) => (
              <li key={event.id}>
                <button onClick={() => setEditingEvent(event)}>
                  <span className="cal-search-title">{event.title}</span>
                  <span className="cal-search-meta">
                    {[fmtResultDate(millis), event.location].filter(Boolean).join(" · ")}
                  </span>
                </button>
              </li>
            ))}
            {searchResults.reminders.map((todo) => (
              <li key={"rem-" + todo.id}>
                <button onClick={() => setEditingReminder(todo)}>
                  <span className="cal-search-title">{todo.title}</span>
                  <span className="cal-search-meta">
                    {todo.dueAt?.toMillis ? fmtResultDate(todo.dueAt.toMillis()) : ""}
                  </span>
                </button>
              </li>
            ))}
          </ul>
        )
      ) : (
        <>
      {view === "day" && (
        <TimeGridView
          days={[anchor]}
          focusDay={anchor}
          events={displayEvents}
          remindersOn={remindersOn}
          onSelectEvent={openEvent}
          onSelectReminder={setEditingReminder}
          onCreateAt={openCreate}
          allDayLabel={t.calendar.allDayShort}
          reminderLabel={t.calendar.remindersSection}
          showHeader={false}
        />
      )}

      {view === "week" && (
        <TimeGridView
          days={weekDays(anchor, weekStart)}
          focusDay={selectedDate}
          events={displayEvents}
          remindersOn={remindersOn}
          onSelectEvent={openEvent}
          onSelectReminder={setEditingReminder}
          onCreateAt={openCreate}
          allDayLabel={t.calendar.allDayShort}
          reminderLabel={t.calendar.remindersSection}
          showHeader
        />
      )}

      {view === "month" && (
        <MonthView
          anchor={anchor}
          onVisibleMonthChange={setAnchor}
          onSettleMonth={onSettleMonth}
          events={displayEvents}
          remindersOn={remindersOn}
          selectedDate={selectedDate}
          onSelectDay={setSelectedDate}
          onSelectEvent={openEvent}
          onSelectReminder={setEditingReminder}
          onCreateAt={(d) => {
            setSelectedDate(d);
            openCreate(d);
          }}
          locale={locale}
          weekStart={weekStart}
        />
      )}

      {view === "year" && (
        <YearView
          year={anchor.getFullYear()}
          marked={marked}
          onSelectMonth={(m) => {
            const d = new Date(anchor.getFullYear(), m, 1);
            setAnchor(d);
            setSelectedDate(d);
            changeView("month");
          }}
          locale={locale}
          weekStart={weekStart}
        />
      )}

        </>
      )}

      {(showAdd || editingEvent) && !editingReminder && (
        <>
          {showAdd && newItemKind === "reminder" ? (
            <ReminderEditModal
              familyId={currentFamilyId}
              childId={children[0]?.id ?? ""}
              initialDate={addDate ?? selectedDate}
              lists={todoLists}
              kindSelector={<KindSelector kind={newItemKind} onChange={setNewItemKind} t={t} />}
              onClose={closeAdd}
            />
          ) : (
            <EventEditModal
              familyId={currentFamilyId}
              initialDate={addDate ?? selectedDate}
              event={editingEvent}
              prefill={editingEvent ? null : copyPrefill}
              onDelete={editingEvent ? () => deleteEvent(editingEvent) : null}
              kindSelector={
                showAdd && !editingEvent ? (
                  <KindSelector kind={newItemKind} onChange={setNewItemKind} t={t} />
                ) : null
              }
              onClose={closeAdd}
            />
          )}
        </>
      )}

      {showExport && (
        <CalendarExportModal familyId={currentFamilyId} onClose={() => setShowExport(false)} />
      )}
      {showFeeds && (
        <CalendarFeedsModal
          familyId={currentFamilyId}
          feeds={feeds}
          onClose={() => setShowFeeds(false)}
        />
      )}

      {openedFeedEvent && (
        <FeedEventModal
          event={openedFeedEvent}
          onClose={() => setOpenedFeedEvent(null)}
          onCopy={() => {
            const ev = openedFeedEvent;
            // Fine inclusa per il modulo: un tutto-il-giorno resta sul suo giorno.
            setCopyPrefill({
              title: ev.title,
              notes: ev.notes,
              location: ev.location,
              start: ev.startDate.toMillis(),
              end: ev.endDate.toMillis(),
              isAllDay: ev.isAllDay,
            });
            setOpenedFeedEvent(null);
            setAddDate(ev.startDate.toDate());
            setNewItemKind("event");
            setShowAdd(true);
          }}
        />
      )}

      {editingReminder && (
        <ReminderEditModal
          familyId={currentFamilyId}
          childId={editingReminder.childId ?? children[0]?.id ?? ""}
          initialDate={editingReminder.dueAt?.toDate?.() ?? selectedDate}
          todo={editingReminder}
          lists={todoLists}
          onClose={() => setEditingReminder(null)}
        />
      )}
    </div>
  );
}
