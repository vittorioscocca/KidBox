"use strict";
// Ancoraggio della catena di certificati di Alexa (anchorChain in alexa.js).
//   node --test functions/alexaCert.test.js
//
// `echo-api-cert-12.pem` è una catena vera, scaricata il 01/12/2026 da
// https://s3.amazonaws.com/echo.api/echo-api-cert-12.pem (foglia scaduta a
// dicembre 2023: i test fissano `now` dentro la sua validità).
// Ordine: echo-api.amazon.com ← Amazon RSA 2048 M01 ← Amazon Root CA 1
// (firmata da Starfield, non autofirmata) ← Starfield Services Root G2.
// `falso-autofirmato.pem` è un certificato con lo stesso SAN fatto da chiunque.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const tls = require("node:tls");
const {X509Certificate} = require("node:crypto");
const {anchorChain} = require("./alexa").__testables;

const dir = path.join(__dirname, "test-fixtures", "alexa");
const load = (f) => fs.readFileSync(path.join(dir, f), "utf8")
    .match(/-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/g)
    .map((b) => new X509Certificate(b));

const amazon = load("echo-api-cert-12.pem");
const falso = load("falso-autofirmato.pem");
const roots = tls.rootCertificates.map((p) => new X509Certificate(p));
const now = Date.parse(amazon[0].validFrom) + 24 * 3600 * 1000;

test("catena vera di Amazon: ancorata ad Amazon Root CA 1", () => {
  const a = anchorChain(amazon, roots, now);
  assert.equal(a.depth, 1);
  assert.equal(a.root, "CN=Amazon Root CA 1");
});

test("un certificato autofirmato con il SAN giusto è rifiutato", () => {
  assert.throws(() => anchorChain(falso, roots, Date.now()), /non ancorata/);
});

test("senza radici di sistema non si ancora nulla", () => {
  assert.throws(() => anchorChain(amazon, [], now), /non ancorata/);
});

test("intermedio tolto: la catena è interrotta", () => {
  assert.throws(() => anchorChain([amazon[0], amazon[3]], roots, now),
      /interrotta al livello 0/);
});

test("foglia scaduta: rifiutata", () => {
  const dopo = Date.parse(amazon[0].validTo) + 1000;
  assert.throws(() => anchorChain(amazon, roots, dopo),
      /fuori validità al livello 0/);
});
