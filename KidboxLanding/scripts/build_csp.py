#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Aggiorna la `script-src` della Content-Security-Policy della landing
(header su `**` in `firebase.json`) con gli hash degli script inline.

    python3 scripts/build_csp.py           # riscrive firebase.json se serve
    python3 scripts/build_csp.py --check   # esce con 1 se è da rigenerare

Lo lanciano anche `build_blog.py` e `build_tools.py` alla fine. Una pagina
scritta o corretta a mano con uno script inline nuovo o cambiato (anche di uno
spazio) va seguita da questo script PRIMA del deploy, altrimenti il browser
blocca quello script in silenzio: nessun errore visibile, solo una console
piena di «Refused to execute inline script».

Regole della policy (ASVS 5.0, 3.4.3):
- script esterni solo dal sito stesso, più GA4 e Meta Pixel che
  `assets/consent.js` (e `join.html`) caricano dopo il consenso;
- script inline solo quelli con l'hash in elenco; niente `unsafe-inline`,
  niente `unsafe-eval`;
- gli handler negli attributi (`onclick=`) e gli URL `javascript:` non sono
  ammessi: se ne compare uno, lo script si ferma e va riscritto con
  `addEventListener`.
Non contano i blocchi `application/ld+json` / `application/json`: sono dati.
"""
import base64
import hashlib
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PUBLIC = ROOT / "public"
FIREBASE_JSON = ROOT / "firebase.json"

# Il resto della policy: se cambia, cambia qui.
EXTERNAL = ["https://www.googletagmanager.com", "https://connect.facebook.net"]
BASE = "object-src 'none'; base-uri 'none'; frame-ancestors 'self'; upgrade-insecure-requests"

SCRIPT_RE = re.compile(r"<script\b([^>]*)>(.*?)</script\s*>", re.S | re.I)
HANDLER_RE = re.compile(r"<[a-zA-Z][^>]*\son[a-z]+\s*=", re.S)
JS_URL_RE = re.compile(r"""(href|src|action)\s*=\s*["']\s*javascript:""", re.I)
CSP_LINE_RE = re.compile(r'("key": "Content-Security-Policy",\s*"value": )"[^"]*"')


def inline_hashes():
    hashes, problems = {}, []
    for page in sorted(PUBLIC.rglob("*.html")):
        text = page.read_text(encoding="utf-8")
        rel = page.relative_to(PUBLIC)
        for attrs, body in SCRIPT_RE.findall(text):
            if re.search(r"\ssrc\s*=", attrs) or re.search(r"type\s*=\s*[\"']application/(ld\+)?json", attrs, re.I):
                continue
            # Il browser calcola l'hash sul testo dello script in UTF-8, così com'è.
            digest = base64.b64encode(hashlib.sha256(body.encode("utf-8")).digest()).decode()
            hashes.setdefault(digest, str(rel))
        if HANDLER_RE.search(SCRIPT_RE.sub("", text)):
            problems.append(f"{rel}: handler on*= in un attributo")
        if JS_URL_RE.search(text):
            problems.append(f"{rel}: URL javascript:")
    return hashes, problems


def policy(hashes):
    srcs = ["'self'"] + [f"'sha256-{h}'" for h in sorted(hashes)] + EXTERNAL
    return f"script-src {' '.join(srcs)}; {BASE}"


def main(check=False):
    hashes, problems = inline_hashes()
    if problems:
        raise SystemExit("CSP: la policy li bloccherebbe, vanno riscritti:\n  " + "\n  ".join(problems))
    wanted = policy(hashes)
    raw = FIREBASE_JSON.read_text(encoding="utf-8")
    found = CSP_LINE_RE.findall(raw)
    if len(found) != 1:
        raise SystemExit(f"CSP: attesa una sola Content-Security-Policy in firebase.json, trovate {len(found)}")
    new = CSP_LINE_RE.sub(lambda m: m.group(1) + json.dumps(wanted), raw)
    json.loads(new)  # deve restare JSON valido
    if new == raw:
        print(f"CSP: aggiornata ({len(hashes)} script inline)")
        return 0
    if check:
        print("CSP: firebase.json non corrisponde agli script inline; lancia python3 scripts/build_csp.py")
        return 1
    FIREBASE_JSON.write_text(new, encoding="utf-8")
    print(f"CSP: firebase.json riscritto ({len(hashes)} script inline)")
    return 0


if __name__ == "__main__":
    sys.exit(main(check="--check" in sys.argv[1:]))
