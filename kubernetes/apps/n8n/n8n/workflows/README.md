# n8n workflows

Source copies of workflows that run on the n8n instance. Flux does not apply
them: n8n keeps workflows and credentials in its Postgres database. Import
or update one by hand from inside the pod:

```sh
kubectl -n n8n cp paperless-classify.json <pod>:/tmp/wf.json -c app
kubectl -n n8n exec <pod> -c app -- n8n import:workflow --input=/tmp/wf.json --projectId=<owner project>
kubectl -n n8n exec <pod> -c app -- n8n publish:workflow --id=PplClassify00001
```

Credentials are referenced by fixed ids and created separately
(`n8n import:credentials`), never committed.

## paperless-classify.json

Classifies Paperless documents with an LLM and writes the result back.

- Triggers: `POST /webhook/paperless-classify` (Paperless workflow
  "Document added", body `{"document_id": N, "mode": "new"}`, answers at
  once because Paperless gives up after 5 s) and
  `POST /webhook/paperless-classify-dry` (same chain, writes nothing,
  answers with the proposal). Both need the `X-Webhook-Token` header.
- "Dokument laden" retries for 15 s: Paperless can send the webhook about a
  second before it commits the new document, and the API answers 404 until then.
- Vocabulary (document types, tags, correspondents) is read live from
  Paperless on every run, so the workflow holds no personal data. The LLM
  answers in a strict JSON schema whose enums are that vocabulary.
- Model: `anthropic/claude-haiku-5.5` on OpenRouter, restricted to
  zero-data-retention providers (`provider.zdr`).
- Bank statement exports and the depot CSV reach the LLM as their head only
  (account, period); bookings and positions are cut out before the request.
- The Code node "Prüfen & planen" validates the answer: correspondent by exact
  name, then a conservative fuzzy match, else it creates a new one. It
  rebuilds the full `custom_fields` list, because a PATCH replaces it.
  "Steuer" mirrors the Steuerjahr field. The LLM sets a Steuerjahr only for
  real tax receipts: `steuerbeleg` is `ausgabe` (paid deductible expense),
  `einnahme` (proof of taxable income), `nachweis` (certificate that goes
  with the return, e.g. donation receipts) or `kein`. Letters, invitations,
  minutes, budgets, contracts, monthly payslips, certificates of attendance
  and tax assessments are `kein`. Low confidence, a fuzzy or new
  correspondent, or no topic tag add the tag `KI-prüfen`.
- `mode: backfill` only fills gaps: titles that are not
  `A - B - C`, a missing type or the type "Dokument", and documents tagged
  KI-prüfen. It never overwrites custom fields and clears the inbox tag "Neu".
- `mode: datev` only fills an empty "DATEV-Kategorie" (select field, one
  option per folder of DATEV "Meine Steuern" plus "Nicht steuerrelevant") on
  documents that already have a Steuerjahr. New documents get it with the
  rest of the classification.
- `mode: steuer` only re-decides whether a document is a tax receipt. A
  receipt keeps its Steuerjahr (or gets one) and gets the DATEV-Kategorie
  decided now; anything else loses both and the tag "Steuer". Nothing else
  changes. Use it after a rule change, on the dry path first: dropping a
  Steuerjahr also moves the file (storage path) and removes it from the
  DATEV mirror of datev-ablage.
- The Code node "Input" holds which `Objekt: …` tags are rented out and which
  are lived in (`objekte`); it is empty here, fill it in before importing.
  The LLM gets the lists, and "Prüfen & planen" corrects its two typical
  mix-ups: a lived-in object's statement filed under Vermietungen (it
  belongs to Handwerker- und haushaltsnahe Dienstleistungen) and a rented
  object's paper left in Unsortiert.
  `objekte.erkennung` maps each object tag to regex patterns (address, unit,
  account and file numbers, the name of the owners' association) and a hint
  for the LLM. When exactly one object matches the text of a property
  document, that tag wins over the LLM's choice. Leave the owner's own postal
  address out of the patterns: it is the recipient on almost every letter,
  and a lived-in object with the same street name gets mixed up with it.
  `objekte.steuer_hinweise` is free text with personal tax facts (which
  costs are work-related, for example); the prompt puts it ahead of the
  general receipt rules.
- Credentials: `PaperlessApi0001` (header auth, token of the Paperless user
  `n8n`, group "Standard User"), `PaperlessHook001` (webhook header
  secret, also stored in the Paperless workflow) and `OpenRouterN8n001`
  (key injected by `CREDENTIALS_OVERWRITE_DATA`, which only fills EMPTY
  fields: import this credential with `"apiKey": ""`, a placeholder blocks it).

## mail-triage.json

Watches the household inboxes, files receipts and documents in Paperless and
puts deadlines and appointments into the mailbox owner's calendar.

- Triggers: one IMAP trigger per inbox (Mailu, `INBOX`, IDLE). Version 2.2
  with "track last message id" only reads mail that arrives after
  activation, never the backlog, and leaves every mail unread and unflagged
  (`postProcessAction: nothing`, search `ALL`). The last seen UID is the
  dedupe. `POST /webhook/mail-triage-dry` takes one mail as JSON
  (`dry_run: true`, same fields as the Code node "Mail vorbereiten" emits)
  and answers with the plan without writing anything; it needs the
  `X-Webhook-Token` header.
- The Code nodes "Postfach 1"/"Postfach 2" hold the per-inbox settings
  (display name, CalDAV collection URL, the household's own addresses).
  They are placeholders here (`__POSTFACH_1__` and so on); fill them in
  before importing. Mail from the household's own addresses is skipped.
- `ohne_ki` in the same nodes lists addresses whose mail must never reach the
  LLM (the blog's public contact addresses; its privacy policy promises it).
  "Mail vorbereiten" drops such mail before any request. It looks at To, Cc and
  the delivery headers. Limit: n8n keeps only one `Received` line per mail, so an
  address that is only in Bcc is usually not recognised (tested 2026-12-29).
- Keep `staticData` when importing (it holds the last seen UID per inbox).
  Without it, the workflow processes all mail of the current day again.
- One LLM call per mail (`anthropic/claude-haiku-5.5`, ZDR providers only)
  decides: does it belong in Paperless (as attachment or as the mail text
  itself), and does the recipient have to act or attend on a date?
- Paperless: chosen attachments (PDF, images, Office) are uploaded as they
  are; a receipt that only exists as mail text is rendered by Gotenberg
  (`/forms/chromium/convert/html`). Uploads are named `n8n-mail-*`; a
  Paperless workflow "n8n: Mail-Uploads freigeben" (consumption, source API
  upload, that filename) grants the group "Standard User" view and change,
  since the uploader `n8n` owns them. "Document added" then runs
  paperless-classify on them like on any other document.
- Calendar: one VEVENT per deadline (all-day, alarm the day before at 9:00)
  or appointment (timed, alarm one day before), written with
  `PUT` + `If-None-Match: *` into the owner's Radicale calendar. The UID
  derives from the Message-ID, so a replay never duplicates an event.
  Radicale takes up to ~30 s on a large calendar collection; the PUT
  timeout is 5 minutes.
- Credentials: `ImapPhilipp00001`/`ImapAnna00000001` (IMAP) and
  `DavPhilipp000001`/`DavAnna000000001` (HTTP basic auth for CalDAV) hold a
  Mailu app token per inbox, created for n8n alone and limited to the pod
  network (`10.42.0.0/16`); revoke it in Mailu to cut n8n off.

## datev-ablage.json

Copies the tax documents from Paperless into Nextcloud, one folder tree per
tax year that mirrors DATEV "Meine Steuern", so the files can be uploaded
there folder by folder: `Steuer/<Jahr>/<DATEV-Ordner>/<Titel> [<id>].pdf`,
rented objects under `Vermietungen/<Objekt>`, "Weitere Einnahmen: X" under
`Weitere Einnahmen/X`.

- Triggers: nightly at 03:15 (current and previous tax year) and
  `POST /webhook/datev-ablage` (`X-Webhook-Token` header) with an optional
  body `{"jahre": [2025], "dry_run": true, "neu": true}`. `dry_run` only
  answers with what would change; `neu` uploads everything again.
- Source: Paperless documents by the custom fields Steuerjahr and
  DATEV-Kategorie (filled by paperless-classify). No category yet means
  `Unsortiert`; "Nicht steuerrelevant" is not filed.
- A manifest per year (`Steuer/<Jahr>/.n8n-ablage.json`) lists the files
  the workflow placed. It uploads new and changed documents (Paperless
  `modified`), deletes its own copies whose document moved, was renamed or
  lost its Steuerjahr (into the Nextcloud trash), and never touches files
  that are not in the manifest. The manifest is written last, so a failed
  run is simply repeated the next night.
- The Code node "Konfiguration" holds the Nextcloud user id and the folder
  name per `Objekt: …` tag (DATEV's object name may differ from the tag);
  placeholders here, fill them in before importing.
- Folders are created and PDFs uploaded with the Nextcloud node: the HTTP
  Request node has no `MKCOL`, and its binary PUT of a PDF held in the
  database binary mode hangs until the timeout. Deletes and the manifest
  are plain WebDAV through the in-cluster Service.
  Nextcloud accepts the Service host name because `overwritehost` is set.
- Successful executions are not saved (`saveDataSuccessExecution: none`):
  with `N8N_DEFAULT_BINARY_DATA_MODE: database` every copied PDF would
  otherwise land in Postgres for two weeks.
- Credentials: `NcDatevBasic0001` (HTTP basic auth) and `NcDatevApi000001`
  (Nextcloud API, `webDavUrl` = `…/remote.php/dav/files/<user id>`) hold
  the same Nextcloud app password "n8n DATEV-Ablage"; revoke it under
  Settings → Security to cut n8n off.

## nk-abrechnung.json

Drafts the yearly utility cost statement (Betriebskostenabrechnung) for each
rented flat as soon as the documents of the year are in Paperless, and puts
a reminder in the calendar. It never sends anything to a tenant: the
landlord reviews the draft, builds the PDF on the Mac and sends it.

- Triggers: nightly at 05:00 (previous year, from `ab_jahr` on) and
  `POST /webhook/nk-abrechnung` (`X-Webhook-Token` header) with an optional
  body `{"jahr": 2025, "objekt": "<key>", "dry_run": true, "neu": true,
  "ohne_termin": true}`. `dry_run` only answers with the figures (and the
  letter text); `neu` rebuilds a finished year; `ohne_termin` skips the
  calendar entry, for tests on past years.
- Candidates per object (its `Objekt: …` tag): Nebenkostenabrechnung
  documents created from July of the year to the end of the next year, and
  the newest Grundsteuer/Grundbesitzabgaben notices, which often stay valid
  for several years. The landlord's own letters are excluded. The LLM
  (OpenRouter, ZDR) reads each one into a fixed schema: kind, year, the
  tenant-allocable amount per unit, the landlord's CO2 share and the
  Grundsteuer per Kassenzeichen.
- Complete means: a Hausgeldabrechnung of the year for every unit, the
  separate heating statement where the object has one, and a Grundsteuer
  notice for the year or earlier (an older one adds a warning). Until then
  `<ordner>/.n8n-nk-<Jahr>.json` records what is missing; the LLM only runs
  again when the candidate documents change.
- Result: costs = allocable amounts − landlord CO2 share (§ 5
  CO2KostAufG) + Grundsteuer, against the advance payments month by month
  from the configured history. If they are off by more than 10 %, the
  letter proposes new ones (cost / 12, rounded to 5 €, § 560 (4) BGB) from
  the first of the month after next.
- Output in Nextcloud `<ordner>/<Jahr>/`: `LaTeX-Quelle/` (copied from
  `<ordner>/Vorlage/`, which holds the letter class options and the sender,
  plus the generated `main.tex` and `content/letter-content.lco`),
  `Anlagen/` (the source PDFs from Paperless) and `Rechenweg.md` (every
  figure with its document and line). Then an all-day reminder for the next
  day in the calendar (`If-None-Match: *`, so it is created once), and the
  state file last.
- The Code node "Konfiguration" holds everything personal: objects, units
  and how documents name them, Kassenzeichen, advance payment history,
  tenant address and form of address, signers, the calendar collection.
  Placeholders here; fill them in before importing.
- Credentials: Paperless and OpenRouter as in paperless-classify, the
  Nextcloud ones of datev-ablage, and the CalDAV one of mail-triage.

## immo-bericht.json

Replaces the property spreadsheet: keeps the figures of each rented flat in
n8n data tables, values the flats from the official reference values and
writes a PDF report with returns, cash flow, tax effect and charts.

- Triggers: nightly at 05:30 (a new PDF on the 1st of the month or when
  a table changed) and
  `POST /webhook/immo-bericht` (`X-Webhook-Token` header) with an optional
  body `{"neu": true, "jahre": [2024], "bericht": false}`. `neu` re-reads
  every year that was not entered by hand, `jahre` only those years.
- Data tables, created on the first run: `immo_objekte` (purchase, costs,
  area, building data, rent history, loans, units and how the documents
  name them, the reference value zone), `immo_steuer` (taxable income per
  year), `immo_jahre` (rent, non-allocable Hausgeld, reserve, interest,
  repayment, balance per object and year) and `immo_markt` (reference value,
  coefficients and price index per zone and reference date), plus
  `immo_mietspiegel` and `immo_mieterhoehung` (see below). The seed in
  the Code node "Konfiguration" fills the first two once; after that the
  tables are the source and can be edited in the n8n UI. A row in
  `immo_jahre` with `manuell = true` is never overwritten.
- Years: from the purchase to last year. The LLM (OpenRouter, ZDR) reads the
  object's Nebenkostenabrechnung documents (Hausgeld statements: total,
  allocable and non-allocable cost share and reserve per unit) and the
  lender's Kontoauszug documents (interest, repayment, special repayment,
  balance). A split that does not add up is flagged; a total mistaken for
  the non-allocable part is repaired; a statement that gives only the total
  is split with the unit's share from another year. A missing loan
  statement is derived from the neighbouring years. An incomplete year is
  read again only when its candidate documents change.
- Value: the Immobilienrichtwert (BORIS.NRW WMS, layer `irw_eigentumswohnungen`,
  GetFeatureInfo at the zone's public reference point, so no object address
  leaves the cluster) times the object's coefficients over the reference
  object's. On a new reference date the LLM reads the coefficient tables
  and the price index from the committee's "Örtliche Fachinformationen" PDF;
  implausible tables keep the previous set with a warning. Earlier year-end
  values are indexed back with that price index.
- Letting to relatives (`immo_mietspiegel`, one row per object and rent
  index date with `angehoerige = true`): the warm rent paid (net cold rent
  without the parking space + allocable costs from the Hausgeld statement +
  Grundsteuer) against the local warm rent at the lower and upper edge of
  the rent index span, for the 66 % rule of § 21 (2) EStG. Every value in
  the span counts as local rent (BFH IX R 7/20), so the lower edge decides;
  the report also shows up to which local rent the 66 % still hold.
- Rent increase check (§ 558 BGB, config `miete`, one entry per object):
  the rent may take effect after 15 months unchanged, rise by at most the
  Kappungsgrenze within three years (counted from the rent 37 months
  before, to be safe) and not exceed the upper edge of the rent index span
  in `immo_mietspiegel` (`stellplatz_miete` is taken off the rent history).
  It takes effect at the start of the third month after the letter
  arrives (§ 558b), so the letter is due in month M−3. Goal `markt` asks
  for the most the law allows; goal `66` (let to relatives) only proposes
  a rise once the 66 % quote at the lower edge falls under `schwelle_66`,
  and then just enough to restore it. The report gets a section per
  object; a proposal also gets an all-day reminder on the 1st of month
  M−3 (CalDAV, `If-None-Match: *`, UID `miete-<objekt>-<M>@n8n`) and,
  `vorlauf_tage` before that, a KOMA letter draft in Nextcloud
  `<miete.ordner>/<name>/<M>` (LaTeX source from the object's utility
  statement template, a derivation of the comparison rent as appendix 1,
  the rent index from Paperless as appendix 2, `Rechenweg.md`). A row in
  `immo_mieterhoehung` keeps a draft from being written twice. A pending
  increase is a future `miete_verlauf` entry; take it out if the tenant
  refuses. `{"miete_stichtag": "2029-12-01", "miete_test": true}` runs the
  check as of that day and writes the draft under `<miete.ordner>/Test`
  without a reminder or table row. n8n never sends anything to a tenant.
- Tax: rental result = rent − non-allocable Hausgeld − interest − AfA (the
  reserve is not deductible until spent), times the marginal rate from the
  § 32a tariff (splitting, Soli, church tax) for the year's taxable income.
- After inflation (`destatis_index`): rent, value, net worth and return in
  today's prices, next to the rent index of the Land and the national house
  price index. The report notes a value that grew more than 15 points apart
  from the national index since the purchase, and a national change of more
  than 5 % since the reference date. These are plausibility checks only: the
  valuation and the rent check do not use the indices.
- Report (Gotenberg, A4) in Nextcloud `<ordner>/Immobilienbericht <date>.pdf`:
  net worth, value, debt, cash flow after tax and the internal rate of
  return on equity; per object the valuation table, the yearly cash flow
  chart and table, and every assumption or gap; a market page with the price
  index and the tax assumptions.
- Credentials: Paperless and OpenRouter as in paperless-classify, the
  Nextcloud API one of datev-ablage, the CalDAV one of nk-abrechnung and
  the webhook header one.

## destatis-preisindizes.json

Fetches public price indices from GENESIS-Online (Destatis) for the two
reports: consumer prices (61111-0002), consumer prices by purpose, COICOP
groups with two and three digits (61111-0004), net cold rents of one
Bundesland (61111-0021, `land` in "Konfiguration") and prices of existing
homes (61262-0002).

- Trigger: Monday, Wednesday and Friday at 10:00. Consumer prices come out
  around the 10th for the month before, house prices about once a quarter.
- Data table `destatis_index`, one row per series with all values as JSON.
  Every run replaces a series as a whole, because Destatis rebases indices
  (2020=100 to 2025=100) and old and new values must not be mixed.
- The API is POST only, answers with a zipped flat CSV and reports errors as
  JSON under HTTP 200, which "Antwort prüfen" turns into a failed run. A
  table may hold at most 40,000 values per request.
- Credential: "Destatis GENESIS (n8n)" (header auth, id `DestatisApi00001`),
  empty in n8n and filled at runtime (`externalsecret-openrouter.yaml`).
- The reports only read the table. Without data they leave the section out
  and say so in the notes. The source has to be named (dl-de/by-2-0).

## haushalt-bericht.json

Monthly household report (PDF) from the bank's exports: budget against actual
per category, yearly pots, twelve-month trend, largest expenses, bookings that
matched no rule, and the securities account by region against a world index.

- Triggers: daily at 06:15 and `POST /webhook/haushalt-bericht`
  (`X-Webhook-Token` header), optional body `{"neu": true}` to rebuild an
  unchanged report.
- Input: DKB "Export Umsatzliste" PDFs and the depot CSV, uploaded to
  Paperless. The workflow finds them by their text and reads the text layer
  Paperless extracted, so n8n parses no PDF. (Running the PDF extraction in
  the n8n pod starves its health probes.) Exports may overlap: per account and
  day the newest export that covers the day wins. The booking count in the
  export header is checked against the bookings read; a mismatch, an unknown
  account and a gap between exports show up as notes in the report. `ab`
  ignores older exports.
- Categories are regex rules in the "Konfiguration" node, first match wins:
  `n` payee, `t` payee and text, `h` merchant (the shop behind a PayPal
  booking), `vz` sign, `konto` / `nicht_konto`, `nicht_t`; `ausnahmen` pins
  single bookings by date and amount. The prefixes `Einnahme:`,
  `Vermietung:` and `Sparen:` and the names `intern`, `Sondertilgung` and
  `Einmalig` decide where a booking counts; everything else is spending. No
  LLM is involved. The live rules are personal and stay out of this repo.
- `budget` holds the monthly amount per category; `topf: true` makes it a
  yearly pot (12 x the amount) instead of a monthly limit.
- Depot: funds are broken down to regions with the shares in `depot.etf`
  (maintained by hand, the report warns after a year), stocks by ISIN country
  with overrides in `isin_region`. `gruppen` sets the target allocation
  (relative weights; inside a group the regions keep their world index
  proportions). The report works out how to reach it with new money only: how
  much each group is short, how to split a new 100 EUR, how long that takes
  at the current and at higher monthly amounts, and where the current
  purchases (average of three months, matched by WKN) actually go. It flags
  single companies above `warn_einzelwert` percent including fund holdings,
  purchases into an overweight group and a depot export older than 45 days,
  and lists the group shares of the last twelve exports. It does arithmetic
  on the owner's target and names no securities to buy or sell.
- Personal inflation: the spending of the last twelve months, priced at the
  indices of the report month and of a year before, next to the official
  rate. `preise.mix` maps a category to COICOP groups with their estimated
  share of its spending; categories without an entry stay out, and the report
  shows the coverage. The change against the same months last year is split
  into price and quantity (needs bookings from January of last year). After a
  full budget year the budget is also shown at today's prices. The newest
  price month is part of the report's key, so the report is rebuilt, with its
  own message, when the index for the report month arrives.
- Report month: the last month that every account's exports cover fully.
  Output is `<ordner>/Haushaltsbericht <YYYY-MM>.pdf` in Nextcloud, and the
  data table `haushalt_berichte` keeps an unchanged report from being rebuilt.
- Pushover: one message per new report and, from day `erinnern_ab_tag` on, one
  reminder when last month's export is missing. Messages name categories and
  the depot's group shares and the inflation rates in percent, never amounts. The credential is empty in n8n and filled at runtime
  (`externalsecret-openrouter.yaml`).
- Successful executions are not saved, because they would copy the bank
  statements into n8n's database.
- Credentials: Paperless as in paperless-classify, the Nextcloud API one of
  datev-ablage, the webhook header one and "Pushover (n8n)".

## pflege-quittung.json

Monthly receipts for substitute care (Verhinderungspflege, § 39 SGB XI), one
PDF per child, built from events in the two household calendars.

- Triggers: 06:40 on days 2 to 14 for the previous month, and
  `POST /webhook/pflege-quittung` (`X-Webhook-Token` header) with an optional
  body `{"monat": "2027-01", "neu": true}`. The daily runs pick up events that
  are added or corrected late; an unchanged month writes and sends nothing.
- Input: both calendars, read whole with a `GET` on the CalDAV collection (the
  HTTP Request node has no `REPORT`). Series, moved and cancelled occurrences,
  time zones and folded lines are handled in the Code node. Calendar data
  never goes to an LLM and successful executions are not saved.
- Titles follow no fixed scheme. An event counts when it names a child and care
  ("Pflege Mia", "Oma passt auf Mia auf", one typo per long word is fine) or
  says the child is with the carer. Known places add the trip with its
  kilometres, except after "nach der ...". All-day events take the time from
  the title ("14-18 Uhr"). Paperwork ("Antrag", "Pflegekasse") is ignored.
- It asks instead of guessing. Missing child, missing time, overlapping
  entries, an unknown trip target and both children at the same time block
  that child's receipt until the event is changed. Child plus carer without a
  care word is only listed as "not counted". The same entry in both calendars
  counts once.
- Output in Nextcloud under `<ordner>`: `<Kind>/<Jahr>/Verhinderungspflege
  <YYYY-MM> <Kind>.pdf` and `Stand <Jahr>.md` with open questions, monthly
  totals and the rest up to the yearly limit. The data table
  `pflege_quittungen` holds only a hash and the names of the receipts.
- Settings are in Nextcloud, `<ordner>/einstellungen.json` (children, carer,
  rate, payment, yearly limit, places with kilometres), because they are
  personal. The Code node "Konfiguration" holds the Nextcloud user and the
  calendar URLs; placeholders here, fill them in before importing.
- Pushover: dates and counts only, no names and no amounts.
- Credentials: those of mail-triage (CalDAV), datev-ablage (Nextcloud), the
  webhook header one and "Pushover (n8n)".

## Gotchas

- claude-haiku-5.5 rejects `temperature`; with `provider.require_parameters`
  OpenRouter then finds no endpoint (404 "Filter by Parameters").
- It reasons by default and can spend all of `max_tokens` on reasoning
  (`content: null`, `finish_reason: length`): keep `reasoning.effort: low`
  and room in `max_tokens`.
- The Paperless user `n8n` sees taxonomy objects owned by another user only
  with an object permission (`view_tag`, `view_correspondent`,
  `view_documenttype`). Without it the vocabulary is mostly empty and new
  documents get duplicate correspondents.
- Run Paperless management commands that write to `/library` as uid 3000
  (or `chown -R 3000:3000` afterwards). A reindex run as root leaves the
  search index root-owned, and every document PATCH then answers 500, even
  though the change itself is already saved.
- n8n has no IMAP action node: the trigger can mark mail read but cannot set
  keywords or move it. Without a writable marker, the trigger's UID
  watermark is the only dedupe.
- Paperless answers an upload with a bare task id, not JSON: read the
  response as text, or n8n fails the node after the upload succeeded. Do
  not retry uploads either: Paperless accepts duplicates.
- An HTTP Request node with full response and `responseFormat: text` puts
  the body in `data`, not `body`.
- Strict JSON schema on OpenRouter: a nullable enum must be written as
  `anyOf: [{type: string, enum: [...]}, {type: null}]`. `type: [string,
  null]` with `null` in the enum is rejected with HTTP 400.
- "Retry" on a failed execution runs the workflow version of that
  execution, not the current one: after a fix, start a new run.
- The Nextcloud upload node takes the binary from its direct input only: a
  node in between (folder create) drops it. Create folders earlier.
- Data table nodes find a table by name (`dataTableId` mode `name`). A get
  on an empty table returns no item, so set `alwaysOutputData` and filter
  out the empty item in the Code node that reads it.
- The Nextcloud upload node answers with an item without `json`: guard
  `$input.first().json` in the node after it.

## fehlermeldung.json

Reports failed runs of all other workflows through Pushover.

- Trigger: Error Trigger. A workflow is covered when its settings carry
  `"errorWorkflow": "Fehlermeldung001"`; add that to every new workflow, and
  import this one first. Manual runs in the editor do not trigger it.
- The message names workflow, step, status code and execution id, never the
  error text: that can quote a document title, an address or a mail, and
  Pushover is an outside service. The full error is in n8n under Executions.
- One message per workflow and step within six hours; the next one says how
  many were held back in between.
- Not covered: nodes set to continue on error, and workflows that are
  inactive (`import:workflow` deactivates them until `publish:workflow`).
  The Prometheus alert `N8nWorkflowInactive` watches the latter, and the
  generic `TargetDown` covers n8n itself being down.
- Test: `POST /webhook/paperless-classify-dry` with a document id that does
  not exist. It fails after 15 s and writes nothing.
