---
name: landing-blog
description: Scrivere o modificare articoli del blog della landing KidBox, rigenerare pagine, footer e sitemap, e pubblicare. Usare quando l'utente chiede un articolo nuovo, una categoria, di correggere un testo del blog, o quando si tocca una pagina statica della landing che entra in sitemap e footer.
---

Il blog sta su `kidboxapp.com`, **116 pagine per lingua** in IT ed EN più le
traduzioni ES/FR, in 9 categorie. La struttura è ricalcata su un concorrente
(gethomsy.com) **solo nell'impianto**: i testi sono originali, scritti attorno
alle funzioni vere di KidBox. **I testi altrui non si copiano, nemmeno
cambiando i nomi.** L'elenco dei titoli da cui pescare è esaurito: quello che
resta lì sono varianti di temi già scritti, confronti nominali, coinquilini e
ricette — scartati di proposito.

## Dove vivono i pezzi

| Cosa | Dove |
|---|---|
| Categorie + articoli «Casa e faccende» + assemblaggio | `KidboxLanding/tools/blog_data.py` |
| Le altre categorie | `tools/blog_<categoria>.py` |
| Traduzioni ES/FR | `tools/blog_es_<n>.py`, `blog_fr_<n>.py`, unite da `tools/blog_i18n.py` |
| Slug EN/ES/FR di articoli e categorie | `tools/blog_slugs.py` (obbligatorio per ogni lingua tradotta: il generatore si ferma se manca) |
| Generatore | `scripts/build_blog.py` → `public/blog/`, `public/en/blog/`, `es/blog/`, `fr/blog/` |
| Footer-mappa, sitemap, 301 | `scripts/build_footer.py`, `scripts/build_sitemap.py`, `scripts/build_redirects.py` → blocco `redirects` di `firebase.json` |

`blog_i18n.py` raccoglie da solo tutti i `blog_<lingua>_<n>.py`: per un lotto
nuovo basta creare il file.

## Un articolo nuovo

1. Aggiungi il dizionario nel modulo della categoria, **IT ed EN insieme**, con
   `related` e `tools` che puntino a slug **esistenti** (il generatore controlla
   slug duplicati e link rotti, ma solo se li lanci).
   Lo slug italiano è l'**identità** dell'articolo: `related`, `tools`, le chiavi
   delle traduzioni e i link nei body (`/en/blog/<slug-italiano>`) usano sempre
   quello, in ogni lingua. L'URL della pagina EN/ES/FR è invece lo slug tradotto
   in `tools/blog_slugs.py`: aggiungilo lì (ASCII, breve, la parola chiave del
   titolo), il generatore riscrive i link da sé. Dal 21/09/2026 le traduzioni
   non usano più lo slug italiano: quei vecchi URL vivono come 301 generati in
   `firebase.json`. **Se rinomini uno slug già online**, metti il vecchio in
   `blog_slugs.OLD` o la pagina indicizzata muore.
2. `python3 scripts/build_blog.py` dalla cartella `KidboxLanding/`.
3. `python3 scripts/build_csp.py --check` (lo lanciano già i due generatori, ma
   non le modifiche a mano), poi
   `firebase deploy --only hosting:landing --project kidbox-42cd7` e commit per
   path, `firebase.json` compreso.

**CSP con gli hash (dal 01/12/2026).** La `script-src` in `firebase.json`
elenca l'hash di ogni script inline delle pagine: uno script inline nuovo o
cambiato anche di uno spazio, senza `scripts/build_csp.py`, viene **bloccato in
silenzio** in produzione (la pagina si vede, ma non fa niente: tema, invito,
richiesta `/r`, redirect di lingua). Vietati gli `onclick=` e gli URL
`javascript:` (lo script si ferma se ne trova). Uno script esterno nuovo va
servito da `/assets/` o aggiunto a `EXTERNAL` in `build_csp.py`.

Se tocchi `index.html` / `index-en.html`, **rilancia entrambi i generatori**
(`build_tools.py` e `build_blog.py`): nav e footer li riscrivono loro.
Per una pagina statica nuova: aggiungila a mano in `STATIC` di
`build_sitemap.py` (base italiana, le varianti `-en/-es/-fr` le trova da sola) e
in `STATIC_BASES` di `tools/site_langs.py`. `lastmod` viene dal **git log dei
sorgenti**, non dall'mtime.

## Le regole editoriali (da `FEATURES.md`, non negoziabili)

- Niente «faccende» come modulo: sono to-do assegnabili più le scadenze di Casa.
- Alexa **solo in italiano**; Piano Alimentare, assistente AI e viaggi sono a
  pagamento; documenti, note, password e chat sono cifrati con la chiave di
  famiglia.
- **I prezzi non si scrivono mai** in un articolo: si linka `#prezzi`.
- Nei confronti **nessuna app concorrente per nome**, né affermazioni sui loro
  piani.
- Nessun piano ha un limite di membri (verificato il 15/09/2026: `plans.json`
  ha solo spazio e messaggi AI). Mai scrivere «gratis per due persone» o
  simili; per i piani si linka `#prezzi`.
- Note e liste sono visibili a **tutti** i membri, figli con account compresi:
  attenzione agli articoli su sorprese e regali.

## Funzioni da non inventare (errori già fatti traducendo)

La ricorrenza esiste **solo** negli eventi del calendario, non nelle cose da
fare. Non esistono: widget o scorciatoia dalla schermata di blocco per la spesa,
suggerimenti dei prodotti già comprati, storico interventi sui beni di Casa,
diario delle poppate, ricettario, storico della posizione.
Document Intelligence propone solo: spesa, evento, to-do, nota, intervento
veicolo, visita medica, vaccino, promemoria salute, rinomina documento.
La posizione è continua o temporanea 2/3/8 ore, con zone e raggio regolabile
(default 200 m). «Salva messaggio come to-do/evento/spesa/nota» **esiste solo su
iOS**.
L'assistente in chat crea eventi, to-do, note, lista della spesa, promemoria
salute e richieste («chi prende Marco?»), **non spese**, e le esegue senza
mostrarle prima (le spese le propone Document Intelligence da un documento
importato). Corretto sulla landing il 01/10/2026. Dal 02/10/2026 l'assistente è **uno solo**:
il «Consulente di Salute» non esiste più come agente (i pulsanti AI di Salute aprono
l'Assistente di Famiglia centrato sulla persona) e gli agenti sono **sei**, non sette.
Quando una frase descrive una funzione, verificala nel codice o in
`FEATURES.md` prima di scriverla in quattro lingue.

## Le regole italiane invecchiano

Negli articoli su auto, documenti e salute ci sono regole di legge (revisione
4+2, RC senza tacito rinnovo, validità dei documenti dei minori 3/5 anni,
dichiarazione di accompagno sotto i 14, seggiolino e antiabbandono sotto i 4,
detrazione delle spese sanitarie con pagamento tracciabile). Se cambia la legge
vanno riallineate — e nelle traduzioni **si adattano al paese, non si
traducono**.

## Due trappole del generatore

- Un'etichetta come `**Prima:**` seguita **subito** da una riga `> …` finisce
  nello stesso blocco e il `>` esce come testo: serve una riga vuota prima della
  citazione.
- Nel footer **niente `<nav>`**: il CSS globale `nav{position:sticky…}` della
  barra in alto lo stravolge. Il footer è generato, **mai editarlo a mano**.

## Le card dei piani e `plans.js`

- Le card dei piani delle quattro home le disegna `assets/plans.js` due volte: al build (`node scripts/render-landing-plans.js`, solo IT ed EN; ES e FR da `translate_html.py build`) e **nel browser**, rileggendo `config/plans`. Quindi il testo nelle card lo decide lo script, non l'HTML.
- **Dopo ogni modifica a `plans.js` alzare la versione nell'URL** (`/assets/plans.js?v=N` in `index.html` e `index-en.html`, poi rigenerare ES/FR). La cache è di 5 minuti, e con la versione vecchia lo script ridisegna le card vecchie sopra quelle nuove: il 29/09/2026 sembrava che la modifica non fosse uscita.
- **Testi da far vedere** (annuale, prova Pro): colore del marchio (`var(--accent2)`) e grassetto. Il `.psub` grigio passa inosservato. Stili in linea nelle righe generate, così non si tocca il CSS di ogni pagina.
- La prova Pro e dove altro vive il suo testo: `/prova-pro`.
- Verifica dal vivo nel browser (non solo `curl`): leggere il contenuto di `.plan` dopo 2-3 secondi, quando lo script ha già ridisegnato.

## SEO e consenso

- `kidboxapp.com` è verificato in Search Console con un TXT
  `google-site-verification=…` su IONOS: **non rimuoverlo**, e non usare la
  verifica automatica IONOS (voleva cancellare l'MX della posta).
- hreflang e sitemap coprono **solo le traduzioni esistenti**; un indice blog
  vuoto in una lingua va in `noindex` e fuori da sitemap e hreflang.
- **Dopo un articolo o una pagina nuova**: la sitemap la rigenera
  `build_blog.py` (controllare che contenga l'URL in tutte le lingue con gli
  hreflang). Google la rilegge da solo; per accelerare servono «Invia di nuovo
  la sitemap» e «Richiedi indicizzazione» in Search Console, che **fa
  l'utente**: il service account `ga4-reader` è «Limitata» con scope
  `webmasters.readonly`. Con lui si può solo leggere lo stato
  (`sitemaps` → `lastDownloaded`, URL Inspection → «sconosciuto a Google»).
- **Mai rimettere `fbq` o `gtag` inline in una pagina**: Pixel e GA4 partono
  solo da `/assets/consent.js`, dopo il consenso, con finalità separate. Le
  pagine nuove includono quel file (i generatori lo fanno da soli), che porta
  anche il contatore di traffico della landing.
