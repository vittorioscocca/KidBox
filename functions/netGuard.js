/* eslint-disable max-len */
// ─────────────────────────────────────────────────────────────────────────────
// Guardia per le richieste che il server fa verso URL scelti dagli utenti
// (calendari iscritti, pagine delle farmacie): OWASP ASVS 1.3.6 (SSRF) e 13.2.4.
//
// Due difese, entrambe necessarie:
//   1. `isForbiddenIp`: niente loopback, reti private, link-local (dove vive il
//      metadata server di Google Cloud), CGNAT, multicast — anche quando
//      l'indirizzo IPv4 è nascosto dentro un IPv6 (::ffff:a9fe:a9fe, NAT64,
//      6to4). Prima del 30/11/2026 queste forme passavano: Node riscrive
//      `[::ffff:169.254.169.254]` in `::ffff:a9fe:a9fe` e il vecchio controllo
//      cercava il punto decimale.
//   2. `safeLookup`: lo stesso controllo al momento della CONNESSIONE, sugli
//      indirizzi che il socket usa davvero. Controllare il DNS prima e poi
//      lasciare che la libreria risolva di nuovo apre il DNS rebinding: un
//      dominio che alla prima risposta dà un IP pubblico e alla seconda
//      169.254.169.254.
//
// Contesto serverless: le funzioni non hanno un connettore VPC, quindi le reti
// private 10/8 ecc. non portano a niente di nostro; il bersaglio reale è il
// metadata server (169.254.169.254 / metadata.google.internal), che rilascia
// il token del service account. Non lo raggiungiamo comunque senza l'header
// `Metadata-Flavor: Google`, che non mandiamo mai: questa è la seconda cintura.
// ─────────────────────────────────────────────────────────────────────────────

const dns = require("node:dns");
const net = require("node:net");

/**
 * @param {string} ip IPv4 in notazione puntata
 * @return {boolean} true se l'indirizzo non è pubblico
 */
function isForbiddenIPv4(ip) {
  const [a, b, c] = ip.split(".").map(Number);
  return a === 0 || a === 10 || a === 127 ||
    (a === 100 && b >= 64 && b <= 127) || // CGNAT
    (a === 169 && b === 254) || // link-local, metadata
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168) ||
    (a === 192 && b === 0 && (c === 0 || c === 2)) || // IETF, TEST-NET-1
    (a === 198 && (b === 18 || b === 19)) ||
    (a === 198 && b === 51 && c === 100) ||
    (a === 203 && b === 0 && c === 113) ||
    a >= 224; // multicast e riservati
}

/**
 * IPv6 espanso in 8 gruppi da 16 bit, o null se non è un IPv6 valido.
 * @param {string} ip
 * @return {number[]|null}
 */
function ipv6Groups(ip) {
  let s = ip.toLowerCase().replace(/%.*$/, "");
  // Coda in notazione puntata (::ffff:1.2.3.4) → due gruppi esadecimali.
  const dotted = /(\d+\.\d+\.\d+\.\d+)$/.exec(s);
  if (dotted) {
    if (!net.isIPv4(dotted[1])) return null;
    const [a, b, c, d] = dotted[1].split(".").map(Number);
    s = s.slice(0, -dotted[1].length) + ((a << 8) | b).toString(16) + ":" + ((c << 8) | d).toString(16);
  }
  const halves = s.split("::");
  if (halves.length > 2) return null;
  const head = halves[0] ? halves[0].split(":") : [];
  const tail = halves.length === 2 && halves[1] ? halves[1].split(":") : [];
  const missing = 8 - head.length - tail.length;
  if (halves.length === 1 ? missing !== 0 : missing < 1) return null;
  const parts = [...head, ...Array(halves.length === 2 ? missing : 0).fill("0"), ...tail];
  const groups = parts.map((p) => (/^[0-9a-f]{1,4}$/.test(p) ? parseInt(p, 16) : NaN));
  return groups.some(Number.isNaN) ? null : groups;
}

/**
 * @param {number} hi gruppo alto
 * @param {number} lo gruppo basso
 * @return {string} IPv4 puntato
 */
function v4(hi, lo) {
  return [hi >> 8, hi & 255, lo >> 8, lo & 255].join(".");
}

/**
 * Vero per gli indirizzi che il server non deve mai contattare per conto di un
 * utente. Nel dubbio (formato non riconosciuto) vieta.
 * @param {string} ip indirizzo IPv4 o IPv6
 * @return {boolean} true se vietato
 */
function isForbiddenIp(ip) {
  const s = String(ip || "").replace(/^\[|\]$/g, "");
  if (net.isIPv4(s)) return isForbiddenIPv4(s);
  if (!net.isIPv6(s)) return true;
  const g = ipv6Groups(s);
  if (!g) return true;
  const zeroUpTo = (n) => g.slice(0, n).every((x) => x === 0);
  // ::  e  ::1
  if (zeroUpTo(7) && g[7] <= 1) return true;
  // IPv4-mapped ::ffff:a.b.c.d  e  IPv4-compatible ::a.b.c.d (deprecato)
  if (zeroUpTo(5) && g[5] === 0xffff) return isForbiddenIPv4(v4(g[6], g[7]));
  if (zeroUpTo(6)) return true;
  // NAT64 64:ff9b::/96 (ultimi 32 bit = IPv4) e 64:ff9b:1::/48 (locale): vietati in blocco.
  if (g[0] === 0x64 && g[1] === 0xff9b) return true;
  // 6to4 2002:AABB:CCDD::/48 → l'IPv4 sta nei gruppi 1-2.
  if (g[0] === 0x2002) return isForbiddenIPv4(v4(g[1], g[2]));
  // Teredo 2001:0::/32, documentazione 2001:db8::/32, discard 100::/64.
  if (g[0] === 0x2001 && (g[1] === 0 || g[1] === 0xdb8)) return true;
  if (g[0] === 0x100 && g[1] === 0 && g[2] === 0 && g[3] === 0) return true;
  // ULA fc00::/7, link-local fe80::/10, site-local fec0::/10, multicast ff00::/8.
  if ((g[0] & 0xfe00) === 0xfc00) return true;
  if ((g[0] & 0xffc0) === 0xfe80 || (g[0] & 0xffc0) === 0xfec0) return true;
  if ((g[0] & 0xff00) === 0xff00) return true;
  return false;
}

/**
 * Sostituto di `dns.lookup` da passare a `http(s).Agent({lookup})`: risolve e
 * rifiuta se anche un solo indirizzo è vietato. Gestisce sia la chiamata con
 * `all: true` (autoSelectFamily, Node ≥ 20) sia quella a indirizzo singolo.
 * @param {string} hostname
 * @param {object|number|function} options
 * @param {function} [callback]
 */
function safeLookup(hostname, options, callback) {
  if (typeof options === "function") {
    callback = options;
    options = {};
  } else if (typeof options === "number") {
    options = {family: options};
  }
  const host = String(hostname || "").toLowerCase();
  if (host === "localhost" || host.endsWith(".internal") || host.endsWith(".local")) {
    const err = new Error(`indirizzo vietato: ${host}`);
    err.code = "EFORBIDDENADDR";
    return process.nextTick(() => callback(err));
  }
  dns.lookup(hostname, {...options, all: true}, (err, addresses) => {
    if (err) return callback(err);
    const bad = addresses.find((a) => isForbiddenIp(a.address));
    if (!addresses.length || bad) {
      const e = new Error(`indirizzo vietato: ${hostname} → ${bad ? bad.address : "nessuno"}`);
      e.code = "EFORBIDDENADDR";
      return callback(e);
    }
    if (options.all) return callback(null, addresses);
    callback(null, addresses[0].address, addresses[0].family);
  });
}

module.exports = {isForbiddenIp, safeLookup};
