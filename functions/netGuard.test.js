/* eslint-disable max-len */
const test = require("node:test");
const assert = require("node:assert/strict");
const http = require("node:http");
const dns = require("node:dns");
const {isForbiddenIp, safeLookup} = require("./netGuard");

test("IPv4 interni vietati, pubblici ammessi", () => {
  for (const ip of ["127.0.0.1", "10.1.2.3", "169.254.169.254", "172.16.0.1", "192.168.1.1", "100.64.0.1", "0.0.0.0", "224.0.0.1"]) {
    assert.equal(isForbiddenIp(ip), true, ip);
  }
  for (const ip of ["8.8.8.8", "142.250.180.14", "172.32.0.1", "100.128.0.1"]) assert.equal(isForbiddenIp(ip), false, ip);
});

test("IPv4 nascosti negli IPv6 (la falla del 30/11/2026)", () => {
  for (const ip of ["::ffff:7f00:1", "::ffff:127.0.0.1", "::ffff:a9fe:a9fe", "::ffff:a00:5", "64:ff9b::a9fe:a9fe",
    "2002:7f00:1::", "2002:a9fe:a9fe::1", "::7f00:1", "::1", "::", "fe80::1", "fd00::1", "ff02::1", "2001::1", "2001:db8::1"]) {
    assert.equal(isForbiddenIp(ip), true, ip);
  }
  for (const ip of ["2a00:1450:4002:80b::200e", "2606:4700::1111", "::ffff:808:808", "2002:808:808::"]) {
    assert.equal(isForbiddenIp(ip), false, ip);
  }
});

test("formato sconosciuto: nel dubbio vieta", () => {
  for (const ip of ["", "boh", "1.2.3", "::ffff:999.1.1.1", null]) assert.equal(isForbiddenIp(ip), true, String(ip));
});

test("safeLookup rifiuta i nomi interni", async () => {
  for (const h of ["localhost", "metadata.google.internal", "stampante.local"]) {
    const err = await new Promise((r) => safeLookup(h, {all: true}, (e) => r(e)));
    assert.equal(err?.code, "EFORBIDDENADDR", h);
  }
});

test("DNS rebinding: pubblico al controllo, interno alla connessione → bloccato prima di connettersi", async (t) => {
  let hits = 0;
  const server = http.createServer((_, res) => {
    hits++; res.end("BEGIN:VCALENDAR\nEND:VCALENDAR");
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const port = server.address().port;
  const origLookup = dns.lookup;
  const origPromise = dns.promises.lookup;
  // Prima risposta (controllo preventivo): IP pubblico. Seconda (connessione): loopback.
  dns.promises.lookup = async () => [{address: "93.184.216.34", family: 4}];
  dns.lookup = (host, opts, cb) => cb(null, [{address: "127.0.0.1", family: 4}]);
  t.after(() => {
    dns.lookup = origLookup; dns.promises.lookup = origPromise; server.close();
  });
  const {download, ERR} = require("./pharmacies/fetch");
  await assert.rejects(download(`http://rebind.example:${port}/`), (e) => e.code === ERR.PRIVATE);
  const {_internal} = require("./calendarFeeds");
  assert.ok(_internal.isForbiddenIp("::ffff:a9fe:a9fe"));
  assert.equal(hits, 0, "il server interno non deve ricevere nulla");
});
