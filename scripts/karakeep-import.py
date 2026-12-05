#!/usr/bin/env python3
"""Bulk-import links into Karakeep: YouTube Watch Later, saved Reddit posts, tab dumps.

Run it on your own machine (it uses your Karakeep API key; agents hold none). Dry run by default.

  KARAKEEP_URL=https://karakeep.example KARAKEEP_API_KEY=... \\
    python3 scripts/karakeep-import.py FILE... [--list NAME] [--tag TAG]... [--apply]

What FILE can be (detected by content):
  - Google Takeout YouTube playlist CSV ("Watch later-videos.csv"): a "Video ID" column
  - Reddit data export CSV (saved_posts.csv, saved_comments.csv): a "permalink" column
  - any other CSV: every cell that is an http(s) URL
  - a bookmarks HTML export (Netscape format, what browsers and OneTab/Tab Session Manager export)
  - plain text: every http(s) URL in it (one per line, or pasted from anywhere)

Karakeep de-duplicates by URL, so re-running is safe: existing bookmarks are counted, not doubled.
Crawling and (local, CPU) AI tagging are queued in Karakeep and can take hours for a big import;
the bookmarks themselves appear straight away.
Also reads KARAKEEP_URL / KARAKEEP_API_KEY from ~/.config/karakeep/env (KEY=value lines).
"""
import argparse
import csv
import html
import io
import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.request

UA = "karakeep-import/1"  # Cloudflare rejects urllib's default User-Agent (error 1010)
URL = re.compile(r"https?://[^\s<>\"']+")
HREF = re.compile(r"<a\s[^>]*href=\"(https?://[^\"]+)\"", re.I)


def load_env():
    f = pathlib.Path.home() / ".config/karakeep/env"
    if f.exists():
        for line in f.read_text().splitlines():
            k, sep, v = line.strip().partition("=")
            if sep and not k.startswith("#"):
                os.environ.setdefault(k.strip(), v.strip().strip("'\""))


def tidy(u):
    # Trailing punctuation from prose or markdown, not from the URL: "see https://x.example/a." or
    # "(https://x.example/a)". A ")" stays when it closes a "(" inside the URL (Wikipedia's Foo_(bar)).
    while u and u[-1] in ".,;:!?]'\")":
        if u[-1] == ")" and u.count("(") >= u.count(")"):
            break
        u = u[:-1]
    return u


def urls_from(path: pathlib.Path):
    text = path.read_text(encoding="utf-8-sig", errors="replace")
    head = text.lstrip()[:500].lower()
    # Bookmark exports only: the Netscape header, or an .html/.htm file. A text file that merely
    # contains an HTML snippet stays text, so its bare URLs aren't dropped.
    if head.startswith("<!doctype netscape-bookmark-file") or path.suffix.lower() in (".html", ".htm"):
        return "bookmarks HTML", [html.unescape(u) for u in HREF.findall(text)]
    if path.suffix.lower() == ".csv":
        rows = list(csv.DictReader(io.StringIO(text)))
        # Ragged rows: a long one has a None key (extra cells, a list), a short one None values
        cols = {c.strip().lower(): c for c in (rows[0].keys() if rows else []) if isinstance(c, str)}
        cell = lambda r, k: (r.get(cols[k]) or "").strip()  # noqa: E731
        if "video id" in cols:
            return "YouTube playlist CSV", [f"https://www.youtube.com/watch?v={cell(r, 'video id')}"
                                            for r in rows if cell(r, "video id")]
        if "permalink" in cols:
            out = []
            for r in rows:
                p = cell(r, "permalink")
                if p:
                    out.append(p if p.startswith("http") else "https://www.reddit.com" + p)
            return "Reddit export CSV", out
        # A row longer than the header puts its extra cells in a list (DictReader restkey): scan those too
        cells = (c for r in rows for v in r.values() for c in (v if isinstance(v, list) else [v]))
        return "CSV", [c.strip() for c in cells if isinstance(c, str) and URL.fullmatch(c.strip())]
    return "text", [tidy(u) for u in URL.findall(text)]


class Api:
    def __init__(self, base, key):
        self.base = base.rstrip("/") + "/api/v1"
        self.h = {"Authorization": f"Bearer {key}", "User-Agent": UA, "Accept": "application/json"}

    def call(self, method, path, body=None):
        h = dict(self.h)
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        req = urllib.request.Request(self.base + path, data=data, headers=h, method=method)
        for attempt in range(4):
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    raw = r.read()
                    return json.loads(raw) if raw else {}
            except urllib.error.HTTPError as e:
                if e.code in (429, 502, 503, 504) and attempt < 3:
                    time.sleep(2 ** attempt * 2)
                    continue
                raise SystemExit(f"{method} {path} -> HTTP {e.code}: {e.read()[:300].decode(errors='replace')}"
                                 "\nStopped. Re-run the same command: links already imported are skipped.")
            except urllib.error.URLError as e:
                if attempt < 3:
                    time.sleep(2 ** attempt * 2)
                    continue
                raise SystemExit(f"{method} {path} -> {e.reason}\n"
                                 "Stopped. Re-run the same command: links already imported are skipped.")
        raise SystemExit(f"{method} {path}: no answer after 4 tries")  # unreachable, kept explicit


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="+", type=pathlib.Path)
    ap.add_argument("--list", help="add every bookmark to this Karakeep list (created if missing)")
    ap.add_argument("--tag", action="append", default=[], help="tag to add (repeatable)")
    ap.add_argument("--apply", action="store_true", help="actually import (default: dry run)")
    a = ap.parse_args()

    seen, urls = set(), []
    for f in a.files:
        kind, found = urls_from(f)
        new = [u for u in found if not (u in seen or seen.add(u))]
        print(f"{f.name}: {kind}, {len(found)} links ({len(new)} new in this run)")
        urls += new
    if not urls:
        sys.exit("no links found")
    print(f"\n{len(urls)} links -> Karakeep" + (f", list '{a.list}'" if a.list else "")
          + (f", tags {a.tag}" if a.tag else ""))
    for u in urls[:5]:
        print("  ", u)
    if len(urls) > 5:
        print(f"   … and {len(urls) - 5} more")
    if not a.apply:
        print("\nDry run: nothing sent. Add --apply to import.")
        return

    load_env()
    base, key = os.environ.get("KARAKEEP_URL"), os.environ.get("KARAKEEP_API_KEY")
    if not base or not key:
        sys.exit("set KARAKEEP_URL and KARAKEEP_API_KEY (env or ~/.config/karakeep/env)")
    api = Api(base, key)
    list_id = None
    if a.list:
        lists = api.call("GET", "/lists")["lists"]
        list_id = next((l["id"] for l in lists if l["name"] == a.list), None)
        if not list_id:
            list_id = api.call("POST", "/lists", {"name": a.list, "icon": "📥"})["id"]
            print(f"created list '{a.list}'")
    added = existed = 0
    for i, u in enumerate(urls, 1):
        b = api.call("POST", "/bookmarks", {"type": "link", "url": u})
        if b.get("alreadyExists"):
            existed += 1
        else:
            added += 1
        if a.tag:
            api.call("POST", f"/bookmarks/{b['id']}/tags", {"tags": [{"tagName": t} for t in a.tag]})
        if list_id:
            api.call("PUT", f"/lists/{list_id}/bookmarks/{b['id']}")
        if i % 25 == 0 or i == len(urls):
            print(f"  {i}/{len(urls)}  (new {added}, already there {existed})")
    print(f"\nDone: {added} new, {existed} already in Karakeep. Crawling and tagging continue in Karakeep.")


if __name__ == "__main__":
    main()
