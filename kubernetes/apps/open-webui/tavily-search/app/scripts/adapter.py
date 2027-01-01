#!/usr/bin/env python3
"""SearXNG-shaped search endpoint backed by the Tavily API.

GET /search?q=...&format=json&pageno=1  ->  {"query": ..., "results": [...]}

Callers that only speak SearXNG (the n8n Assistant, Firecrawl) get real search
results this way. Only the fields those two read are returned. Stdlib only.
Queries are never logged.
"""
import json
import os
import re
import sys
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

TAVILY_URL = os.environ.get("TAVILY_URL", "https://api.tavily.com/search")
KEY_FILE = os.environ.get("TAVILY_API_KEY_FILE", "/secrets/TAVILY_API_KEY")
PORT = int(os.environ.get("PORT", "8080"))
# A basic search costs one credit, no matter how many results it returns.
# 20 is Tavily's maximum and also the page size Firecrawl assumes.
MAX_RESULTS = 20
TIMEOUT_SECONDS = 20
TIME_RANGES = {"day", "week", "month", "year"}

SITE = re.compile(r"(?<!\S)(\(*)(-?)site:([^\s()]+)(\)*)", re.IGNORECASE)
# What is left of "(site:a OR site:b)" once the site: terms are gone.
EMPTY_GROUP = re.compile(r"\(\s*(?:OR\s*)*\)")


def split_query(raw):
    """Turn site:/-site: operators into Tavily's domain lists."""
    include, exclude = [], []

    def collect(match):
        opening, minus, domain, closing = match.groups()
        (exclude if minus else include).append(domain.lower())
        return f"{opening}\0{closing}"

    text = SITE.sub(collect, raw)
    if include or exclude:
        # Drop the ORs that joined site: terms, keep every other OR.
        text = re.sub(r"\0(?:\s+(?:OR|\|)\s+\0)+", "\0", text)
        text = EMPTY_GROUP.sub(" ", text.replace("\0", " "))
        text = " ".join(text.split())
    # Tavily needs a query even for a bare "site:example.com".
    return text or " ".join(include), include, exclude


def tavily_search(raw, time_range=None):
    query, include, exclude = split_query(raw)
    body = {"query": query, "search_depth": "basic", "max_results": MAX_RESULTS}
    if include:
        body["include_domains"] = include
    if exclude:
        body["exclude_domains"] = exclude
    if time_range in TIME_RANGES:
        body["time_range"] = time_range
    # Read on every call, so a rotated key needs no restart.
    with open(KEY_FILE, encoding="utf-8") as handle:
        key = handle.read().strip()
    request = urllib.request.Request(
        TAVILY_URL,
        data=json.dumps(body).encode(),
        headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=TIMEOUT_SECONDS) as response:
        found = json.load(response).get("results") or []
    results = []
    for item in found:
        if not item.get("url"):
            continue
        result = {
            "url": item["url"],
            "title": item.get("title") or item["url"],
            "content": item.get("content") or "",
            "engine": "tavily",
        }
        if item.get("published_date"):
            result["publishedDate"] = item["published_date"]
        results.append(result)
    return results


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path == "/healthz":
            return self.reply(200, {"status": "ok"})
        if url.path != "/search":
            return self.reply(404, {"error": "not found"})
        params = {name: values[0] for name, values in parse_qs(url.query).items()}
        query = params.get("q", "").strip()
        if not query:
            return self.reply(400, {"error": "q is missing"})
        # Tavily has no second page. Firecrawl stops at the first empty one.
        if params.get("pageno", "1") != "1":
            return self.reply(200, {"query": query, "results": []})
        try:
            results = tavily_search(query, params.get("time_range"))
        except urllib.error.HTTPError as error:
            # 401 = key, 429 = too fast, 432/433 = monthly limit reached.
            log(f"Tavily answered {error.code}")
            return self.reply(502, {"error": f"Tavily answered {error.code}"})
        except (OSError, ValueError) as error:
            log(f"Tavily request failed: {type(error).__name__}")
            return self.reply(502, {"error": "Tavily request failed"})
        log(f"search ok, {len(results)} results")
        return self.reply(200, {"query": query, "results": results})

    def log_message(self, *args):
        """No access log: the request line contains the query."""


def log(message):
    print(message, file=sys.stderr, flush=True)


if __name__ == "__main__":
    log(f"listening on :{PORT}")
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
