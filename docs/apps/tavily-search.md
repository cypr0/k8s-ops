# tavily-search

> **Namespace**  open-webui
> **Source**     plain manifests and one Python script (`kubernetes/apps/open-webui/tavily-search/app/`), image `python:*-alpine`
> **Hostname**   none; `tavily-search.open-webui.svc.cluster.local:8080`, in-cluster only

## What it does here
Answers SearXNG's JSON search API (`GET /search?q=…&format=json`) with results from Tavily. The n8n Assistant and Firecrawl support SearXNG but not Tavily, so this adapter gives both a working web search. It is not a SearXNG and has no web page.

## Architecture at a glance
- **Depends on:** Tavily (`api.tavily.com`) and the 1Password item `tavily`, field `TAVILY_API_KEY`.
- **Depended on by:** n8n (`N8N_INSTANCE_AI_SEARXNG_URL`) and Firecrawl (`SEARXNG_ENDPOINT`). Open WebUI talks to Tavily directly.

## Behaviour
- **One credit per search.** The adapter always asks for 20 results with `search_depth: basic`; the number of results does not change the price. Open WebUI, n8n and Firecrawl share the monthly allowance of the one key.
- **`site:` and `-site:` become Tavily's domain filters.** Both callers write domain filters as operators into the query. Other operators (`filetype:` and so on) go to Tavily as plain text.
- **No second page.** `pageno` above 1 returns an empty list, so more than 20 results are not possible.
- **Errors are 502** with Tavily's status in the log: 401 = key, 429 = too many requests, 432/433 = allowance used up. n8n shows the failure; Firecrawl logs it and answers with no results.
- **Queries are not logged**, neither here nor in an access log.

## Access
No authentication. The CiliumNetworkPolicy admits only n8n and Firecrawl, and lets the pod reach DNS and `api.tavily.com` only.

## Common operations
- Rotate the key: change it in 1Password. The script reads the mounted file on every search, so no restart is needed.
- Check it: the log has one line per search (`search ok, 20 results`). `/healthz` does not call Tavily.
