/**
 * «Condividi rapporto sulla pressione», in fondo alla scheda: l'anteprima
 * disegnata delle pagine, una frase e la riga che apre la scelta del periodo.
 * Tutto il riquadro è cliccabile.
 */
import { CATEGORY_COLORS } from "../../services/bloodPressureStats";

const ROWS = [
  [44, "normal"], [36, "elevated"], [48, "normal"], [40, "high"],
  [34, "normal"], [46, "elevated"], [38, "normal"], [42, "low"],
];

/** Una pagina del rapporto in miniatura: solo disegno, nessun dato. */
function Sheet({ transform }) {
  const bar = (x, y, width, height, opacity) => (
    <rect x={x} y={y} width={width} height={height} rx={height / 2} fill="#000" opacity={opacity} />
  );
  return (
    <g transform={transform}>
      <rect width="138" height="190" rx="3" fill="#fff" className="bp-thumb-sheet" />
      <rect width="138" height="26" fill="#f2efea" />
      {bar(10, 7, 34, 2.5, 0.35)}
      {bar(10, 13, 52, 4, 0.75)}
      {bar(10, 35, 76, 5, 0.8)}
      <path
        d="M14 53.3 C12.2 52.1 10.1 50.9 10.1 49.1 C10.1 46.4 13.3 46.1 14 48.3 C14.7 46.1 17.9 46.4 17.9 49.1 C17.9 50.9 15.8 52.1 14 53.3 Z"
        fill="#c62828"
      />
      {bar(22, 48, 24, 3.5, 0.55)}
      {ROWS.map(([width, category], i) => {
        const y = 62 + i * 14;
        return (
          <g key={i}>
            {bar(10, y, width, 2.5, 0.4)}
            {bar(92, y - 0.25, 22, 3, 0.65)}
            <circle cx="124" cy={y + 1.25} r="2" fill={CATEGORY_COLORS[category]} />
            <rect x="10" y={y + 7} width="118" height="0.5" fill="#000" opacity="0.08" />
          </g>
        );
      })}
    </g>
  );
}

export default function BloodPressureShareCard({ onShare, w }) {
  return (
    <>
      <h3 className="bp-heading">{w.share.title}</h3>
      <button type="button" className="bp-card bp-share" onClick={onShare}>
        <svg width="194" height="214" viewBox="0 0 194 214" aria-hidden="true">
          <Sheet transform="translate(44 15) rotate(5 69 95)" />
          <Sheet transform="translate(22 11)" />
        </svg>
        <span className="bp-share-text">{w.share.text}</span>
        <span className="bp-share-row">
          {w.share.row}
          <span aria-hidden="true">›</span>
        </span>
      </button>
    </>
  );
}
