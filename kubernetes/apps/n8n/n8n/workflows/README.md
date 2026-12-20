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
- Vocabulary (document types, tags, correspondents) is read live from
  Paperless on every run, so the workflow holds no personal data. The LLM
  answers in a strict JSON schema whose enums are that vocabulary.
- Model: `anthropic/claude-haiku-5.5` on OpenRouter, restricted to
  zero-data-retention providers (`provider.zdr`).
- The Code node "Prüfen & planen" validates the answer: correspondent by exact
  name, then a conservative fuzzy match, else it creates a new one. It
  rebuilds the full `custom_fields` list, because a PATCH replaces it.
  "Steuer" mirrors the Steuerjahr field. Low confidence, a fuzzy or new
  correspondent, or no topic tag add the tag `KI-prüfen`.
- `mode: backfill` only fills gaps: titles that are not
  `A - B - C`, a missing type or the type "Dokument", and documents tagged
  KI-prüfen. It never overwrites custom fields and clears the inbox tag "Neu".
- Credentials: `PaperlessApi0001` (header auth, token of the Paperless user
  `n8n`, group "Standard User"), `PaperlessHook001` (webhook header
  secret, also stored in the Paperless workflow) and `OpenRouterN8n001`
  (key injected by `CREDENTIALS_OVERWRITE_DATA`, which only fills EMPTY
  fields: import this credential with `"apiKey": ""`, a placeholder blocks it).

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
