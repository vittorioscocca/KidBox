/**
 * Grafico a «capsule», porting di `BloodPressureChart.swift`: per ogni giorno (o
 * mese) la sistolica in alto, la diastolica in basso, unite da un filo. Un solo
 * valore = un anello. In SVG, misurato sulla larghezza vera del contenitore.
 */
import { useEffect, useRef, useState } from "react";
import { CATEGORY_COLORS, categoryOf, chartRange } from "../../services/bloodPressureStats";

const PLOT_HEIGHT = 250;
/** Spazio sopra la riga più alta, dove sta il tooltip. */
const TOP_INSET = 76;
const AXIS_WIDTH = 48;
const CAPSULE = 9;
const TOOLTIP_WIDTH = 232;
const LABELS_HEIGHT = 22;

export default function BloodPressureChart({
  buckets, colorsByCategory, selectedId, onSelect, onOpen, w,
}) {
  const box = useRef(null);
  const [width, setWidth] = useState(0);

  useEffect(() => {
    const node = box.current;
    if (!node) return undefined;
    const observer = new ResizeObserver(([entry]) => setWidth(entry.contentRect.width));
    observer.observe(node);
    setWidth(node.clientWidth);
    return () => observer.disconnect();
  }, []);

  const { top, bottom } = chartRange(buckets);
  const ticks = [];
  for (let value = bottom; value <= top; value += 20) ticks.push(value);

  const y = (value) => TOP_INSET + PLOT_HEIGHT * (1 - (value - bottom) / (top - bottom));
  const plotWidth = Math.max(0, width - AXIS_WIDTH);
  const step = plotWidth / Math.max(buckets.length, 1);
  const centerX = (b) => step * (b.id + 0.5);
  const colorOf = (b) =>
    colorsByCategory ? CATEGORY_COLORS[categoryOf(b.sysMax, b.diaMax)] : "var(--accent)";

  const selected = buckets.find((b) => b.id === selectedId && !b.isEmpty) || null;

  /** Il tocco sceglie il punto più vicino che ha dati. */
  const handleClick = (event) => {
    const x = event.clientX - event.currentTarget.getBoundingClientRect().left;
    if (x > plotWidth) return onSelect(null);
    let nearest = null;
    for (const b of buckets) {
      if (b.isEmpty) continue;
      if (!nearest || Math.abs(centerX(b) - x) < Math.abs(centerX(nearest) - x)) nearest = b;
    }
    if (!nearest || Math.abs(centerX(nearest) - x) > Math.max(step * 0.75, 16)) return onSelect(null);
    return onSelect(selectedId === nearest.id ? null : nearest.id);
  };

  return (
    <div className="bp-chart" ref={box}>
      {width > 0 && (
        <svg
          width={width}
          height={TOP_INSET + PLOT_HEIGHT + LABELS_HEIGHT}
          onClick={handleClick}
          role="img"
          aria-label={w.chartAria}
        >
          {ticks.map((tick) => (
            <g key={tick}>
              <line x1="0" x2={width} y1={y(tick)} y2={y(tick)} className="bp-gridline" />
              <rect
                x={width - AXIS_WIDTH + 10} y={y(tick) - 9} width="36" height="18" rx="9"
                className="bp-tick-pill"
              />
              <text x={width - AXIS_WIDTH + 28} y={y(tick) + 4} textAnchor="middle" className="bp-tick">
                {tick}
              </text>
            </g>
          ))}

          {selected && (
            <line
              x1={centerX(selected)} x2={centerX(selected)}
              y1={TOP_INSET - 6} y2={TOP_INSET + PLOT_HEIGHT + 2}
              className="bp-selection-line"
            />
          )}

          {buckets.filter((b) => !b.isEmpty).map((b) => {
            const x = centerX(b);
            const color = colorOf(b);
            const isSelected = b.id === selectedId;
            return (
              <g key={b.id}>
                <line
                  x1={x} x2={x} y1={y(b.sysMin)} y2={y(b.diaMax)}
                  style={{ stroke: color }} strokeWidth={isSelected ? 2.4 : 1.6}
                />
                {[[b.sysMax, b.sysMin], [b.diaMax, b.diaMin]].map(([high, low], i) => {
                  const mid = (y(high) + y(low)) / 2;
                  const height = Math.max(CAPSULE, y(low) - y(high) + CAPSULE);
                  return (
                    <rect
                      key={i}
                      x={x - CAPSULE / 2} y={mid - height / 2}
                      width={CAPSULE} height={height} rx={CAPSULE / 2}
                      style={{ stroke: color, fill: isSelected ? color : "var(--bg)" }}
                      strokeWidth="2.4"
                    />
                  );
                })}
              </g>
            );
          })}

          {buckets.map((b) =>
            b.axisLabel ? (
              <text
                key={b.id} x={centerX(b)} y={TOP_INSET + PLOT_HEIGHT + 16}
                textAnchor="middle" className="bp-axis-label"
              >
                {b.axisLabel}
              </text>
            ) : null
          )}
        </svg>
      )}

      {selected && width > 0 && (
        <button
          type="button"
          className="bp-tooltip"
          style={{
            width: TOOLTIP_WIDTH,
            left: Math.min(
              Math.max(centerX(selected) - TOOLTIP_WIDTH / 2, 0),
              Math.max(width - TOOLTIP_WIDTH, 0)
            ),
          }}
          onClick={() => onOpen(selected)}
        >
          <span className="bp-tooltip-body">
            <span className="bp-tooltip-title">
              {w.tooltip(selected.tooltipTitle, selected.entries.length)}
            </span>
            <span>{w.avgSystolic} <strong>{selected.avgSystolic} mmHg</strong></span>
            <span>{w.avgDiastolic} <strong>{selected.avgDiastolic} mmHg</strong></span>
          </span>
          <span aria-hidden="true">›</span>
        </button>
      )}
    </div>
  );
}
