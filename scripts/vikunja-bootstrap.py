#!/usr/bin/env python3
"""Set up Vikunja for the no-schedule task system (docs/productivity.md), and the `t` capture CLI.

Run it yourself, on the machine where you'll use `t` (it signs in as you; agents hold no Vikunja
credentials by design):

    python3 scripts/vikunja-bootstrap.py --dry-run     # show what would change
    python3 scripts/vikunja-bootstrap.py               # apply

It signs in with your username/password (or VIKUNJA_TOKEN if set) and, read-before-write, so it is
safe to re-run:

  * projects  Inbox (made your default project, so app/web quick-add lands there too), Me, Home
  * Me/Home kanban: Now (limit 3) / Next / Later / Done; new tasks land in Later; Done marks done
  * labels    low-energy, focus, out-of-house, together, fun, waiting
  * saved filters  Free time, Low energy, Real deadlines, Stale (30d+); re-runs repair a filter
    whose query drifted (e.g. a label deleted and recreated with a new id)
  * for `t`: ~/.config/vikunja/env (project ids; rewritten whenever missing or stale) and
    ~/.config/vikunja/token, an API token that can only create tasks (created once, 0600, never printed)

Undo: delete the projects/labels/filters in the web UI, the token under Settings → API tokens, and
~/.config/vikunja.
"""
import argparse
import datetime as dt
import getpass
import json
import os
import pathlib
import sys
import urllib.error
import urllib.parse
import urllib.request



def default_url():
    """VIKUNJA_URL, else https://tasks.$DOMAIN from site.env (gitignored; site facts stay out of this repo)."""
    if os.environ.get("VIKUNJA_URL"):
        return os.environ["VIKUNJA_URL"]
    site = pathlib.Path(__file__).resolve().parent.parent / "site.env"
    if site.exists():
        for line in site.read_text().splitlines():
            if line.startswith("DOMAIN="):
                return f"https://tasks.{line.split('=', 1)[1].strip()}"
    return None

PROJECTS = [  # (title, identifier, description)
    ("Me", "ME", "My own things: errands, hobbies, homelab. Board: Now (max 3) / Next / Later / Done."),
    ("Home", "HOME", "Household. Discussion lives in Zulip #home, one topic per project."),
]
BUCKETS = [("Now", 3), ("Next", 0), ("Later", 0), ("Done", 0)]
LABELS = [  # (title, colour, description)
    ("low-energy", "4caf50", "Doable when tired"),
    ("focus", "3f51b5", "Needs a clear head"),
    ("out-of-house", "ff9800", "Needs going somewhere"),
    ("together", "e91e63", "Needs both of us"),
    ("fun", "ffeb3b", "Hobbies and things I want to do: the free-time menu"),
    ("waiting", "9e9e9e", "Waiting on someone else"),
]
# (title, description, filter); {label} placeholders are replaced with label ids
FILTERS = [
    ("🎈 Free time", "The menu: pick whatever jumps out.", "done = false && labels in {fun}"),
    ("🔋 Low energy", "Things that work when tired.", "done = false && labels in {low-energy}"),
    ("⏰ Real deadlines", "Due in the next 14 days (or overdue).", "done = false && due_date < now+14d"),
    ("🧹 Stale (30d+)", "Untouched for a month: keep or drop?", "done = false && updated < now-30d"),
]


class API:
    def __init__(self, base, dry_run):
        self.base = base.rstrip("/") + "/api/v1"
        self.token = None
        self.dry = dry_run

    def call(self, method, path, body=None, query=None, write=False):
        if write and self.dry:
            print(f"  [dry-run] {method} {path} {json.dumps(body, ensure_ascii=False) if body else ''}")
            return {"id": -1, **(body or {})}
        url = self.base + path + ("?" + urllib.parse.urlencode(query) if query else "")
        req = urllib.request.Request(url, method=method,
                                     data=json.dumps(body).encode() if body is not None else None)
        req.add_header("Content-Type", "application/json")
        # Cloudflare's browser integrity check rejects urllib's default UA (403, error 1010).
        req.add_header("User-Agent", "vikunja-bootstrap/1")
        if self.token:
            req.add_header("Authorization", f"Bearer {self.token}")
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                raw = r.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            msg = e.read().decode(errors="replace")[:300]
            raise SystemExit(f"{method} {path} -> HTTP {e.code}: {msg}")

    def all(self, path, query=None):
        out, page = [], 1
        while True:
            q = {"page": page, "per_page": 50, **(query or {})}
            items = self.call("GET", path, query=q) or []
            out += items
            if len(items) < 50:
                return out
            page += 1


def sign_in(api):
    if os.environ.get("VIKUNJA_TOKEN"):
        api.token = os.environ["VIKUNJA_TOKEN"]
        return
    user = input("Vikunja username: ").strip()
    body = {"username": user, "password": getpass.getpass("Password: ")}
    totp = input("TOTP code (enter if none): ").strip()
    if totp:
        body["totp_passcode"] = totp
    api.token = api.call("POST", "/login", body)["token"]


def ensure_projects(api):
    projects = {p["title"].lower(): p for p in api.all("/projects") if p["id"] > 0}
    user = api.call("GET", "/user")
    settings = user.get("settings") or {}
    default_id = settings.get("default_project_id")
    # Inbox = the project called "Inbox"; else, your current default project (say so); else create one.
    inbox = projects.get("inbox")
    if inbox:
        print(f"= project Inbox (id {inbox['id']})")
    elif default_id and (p := next((p for p in projects.values() if p["id"] == default_id), None)):
        inbox = p
        print(f"= project {p['title']} (your default project, used as the inbox; rename it to "
              f"Inbox or create an Inbox project to change that)")
    else:
        print("+ project Inbox")
        inbox = api.call("PUT", "/projects", {"title": "Inbox", "identifier": "IN"}, write=True)
    # Make it the default, so quick-add in the web UI and the apps lands there too (not just `t`).
    if default_id != inbox["id"]:
        print(f"~ default project -> {inbox['title']}")
        if inbox["id"] == -1:
            print("  [dry-run] would set the default once the project exists")
        else:
            api.call("POST", "/user/settings/general",
                     {**settings, "default_project_id": inbox["id"]}, write=True)
    out = {"inbox": inbox}
    for title, ident, desc in PROJECTS:
        p = projects.get(title.lower())
        if p:
            print(f"= project {title} (id {p['id']})")
        else:
            print(f"+ project {title}")
            p = api.call("PUT", "/projects",
                         {"title": title, "identifier": ident, "description": desc}, write=True)
        out[title.lower()] = p
    return out


def ensure_board(api, project):
    if project["id"] == -1:
        print(f"  [dry-run] would set up the board of {project['title']} once it exists")
        return
    views = api.call("GET", f"/projects/{project['id']}/views") or []
    kanban = next((v for v in views if v["view_kind"] == "kanban"), None)
    if not kanban:
        print(f"! {project['title']}: no kanban view, skipping the board")
        return
    vid = kanban["id"]
    base = f"/projects/{project['id']}/views/{vid}/buckets"
    buckets = api.call("GET", base) or []
    by_title = {b["title"].lower(): b for b in buckets}
    # A fresh project has To-Do / Doing / Done: reuse the first two as Now / Next when empty.
    for old, new in (("to-do", "now"), ("doing", "next")):
        b = by_title.get(old)
        if b and new not in by_title and not b.get("count"):
            by_title[new] = by_title.pop(old)
            by_title[new]["_rename"] = True
    result = {}
    for pos, (title, limit) in enumerate(BUCKETS, start=1):
        b = by_title.get(title.lower())
        want = {"title": title, "limit": limit, "position": float(pos * 100)}
        if not b:
            print(f"+ {project['title']} bucket {title}")
            b = api.call("PUT", base, want, write=True)
        elif b.get("_rename") or b["title"] != title or b.get("limit", 0) != limit \
                or b.get("position") != want["position"]:
            print(f"~ {project['title']} bucket {b['title']} -> {title} (limit {limit or 'none'})")
            api.call("POST", f"{base}/{b['id']}", {**b, **want, "project_view_id": vid}, write=True)
        else:
            print(f"= {project['title']} bucket {title}")
        result[title] = b
    want_default, want_done = result["Later"]["id"], result["Done"]["id"]
    if kanban.get("default_bucket_id") != want_default or kanban.get("done_bucket_id") != want_done:
        print(f"~ {project['title']} board: new tasks -> Later, Done bucket marks done")
        api.call("POST", f"/projects/{project['id']}/views/{vid}",
                 {**kanban, "default_bucket_id": want_default, "done_bucket_id": want_done},
                 write=True)


def ensure_labels(api):
    labels = {l["title"].lower(): l for l in api.all("/labels")}
    ids = {}
    for title, colour, desc in LABELS:
        l = labels.get(title)
        if l:
            print(f"= label {title} (id {l['id']})")
        else:
            print(f"+ label {title}")
            l = api.call("PUT", "/labels",
                         {"title": title, "hex_color": colour, "description": desc}, write=True)
        ids[title] = l["id"]
    return ids


def ensure_filters(api, label_ids):
    # Saved filters show up as pseudo-projects with id = -(filter id) - 1.
    existing = {p["title"]: -p["id"] - 1 for p in api.all("/projects") if p["id"] < -1}
    for title, desc, query in FILTERS:
        q = query
        for name, lid in label_ids.items():
            q = q.replace("{" + name + "}", str(lid))
        if "-1" not in q.split():  # validate the query unless it refers to a label not created yet
            api.call("GET", "/tasks", query={"filter": q, "per_page": 1})
        want = {"title": title, "description": desc,
                "filters": {"filter": q, "filter_include_nulls": False}}
        fid = existing.get(title)
        if fid is None:
            print(f"+ filter {title}: {q}")
            api.call("PUT", "/filters", want, write=True)
            continue
        current = api.call("GET", f"/filters/{fid}")
        have = (current.get("filters") or {}).get("filter")
        if have == q and current.get("description") == desc:
            print(f"= filter {title}")
        else:
            # Label recreated (new id), query edited by hand, or FILTERS changed: put ours back.
            print(f"~ filter {title}: {have!r} -> {q!r}")
            api.call("POST", f"/filters/{fid}", {**current, **want}, write=True)


def write_private(path, content):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.fchmod(fd, 0o600)  # the open() mode only applies to new files; fix a pre-existing looser one
    with os.fdopen(fd, "w") as f:
        f.write(content)


def capture_config(api, projects):
    """~/.config/vikunja/env (project ids, no secret): rewritten whenever missing or stale.
    ~/.config/vikunja/token: created once; delete it (and the token in Vikunja) to make a new one."""
    cfg = pathlib.Path.home() / ".config" / "vikunja"
    env = (f"VIKUNJA_URL={api.base[:-len('/api/v1')]}\n"
           f"VIKUNJA_INBOX={projects['inbox']['id']}\n"
           f"VIKUNJA_ME={projects['me']['id']}\n"
           f"VIKUNJA_HOME={projects['home']['id']}\n")
    if not api.dry:
        cfg.mkdir(parents=True, exist_ok=True)
        os.chmod(cfg, 0o700)
    env_path = cfg / "env"
    if env_path.exists() and env_path.read_text() == env:
        print(f"= {env_path}")
    elif api.dry or any(p["id"] == -1 for p in projects.values()):
        print(f"  [dry-run] would write {env_path}")
    else:
        print(f"{'~' if env_path.exists() else '+'} {env_path} (project ids for `t`)")
        write_private(env_path, env)

    tok_path = cfg / "token"
    if tok_path.exists():
        print(f"= {tok_path} (delete it and the token in Vikunja to make a new one)")
        return
    routes = api.call("GET", "/routes") or {}
    # Find the permission that allows PUT /projects/{id}/tasks (task creation).
    perm = None
    for group, rs in routes.items():
        for name, r in (rs or {}).items():
            if r.get("method") == "PUT" and r.get("path", "").rstrip("/").endswith("/tasks") \
                    and "/projects/" in r.get("path", ""):
                perm = (group, name)
    if not perm:
        print("! couldn't find the task-create permission in /routes; create a token by hand "
              f"(Settings → API tokens, tasks: create) and put it in {tok_path}")
        return
    expires = (dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=730)).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"+ API token 'capture (t)' with only {perm[0]}.{perm[1]}, expires {expires[:10]}")
    tok = api.call("PUT", "/tokens", {"title": "capture (t)", "expires_at": expires,
                                      "permissions": {perm[0]: [perm[1]]}}, write=True)
    if api.dry:
        return
    write_private(tok_path, tok["token"] + "\n")
    print(f"  wrote {tok_path} (0600, not printed)")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default=default_url(), help="default: VIKUNJA_URL, or tasks.$DOMAIN from site.env")
    ap.add_argument("--dry-run", action="store_true", help="read only; print what would change")
    ap.add_argument("--no-token", action="store_true", help="skip the `t` capture config (token and env)")
    args = ap.parse_args()
    if not args.url:
        ap.error("no URL: pass --url, set VIKUNJA_URL, or create site.env with DOMAIN=")
    api = API(args.url, args.dry_run)
    info = api.call("GET", "/info")
    print(f"Vikunja {info.get('version')} at {args.url}")
    sign_in(api)
    projects = ensure_projects(api)
    for key in ("me", "home"):
        ensure_board(api, projects[key])
    label_ids = ensure_labels(api)
    ensure_filters(api, label_ids)
    if not args.no_token:
        capture_config(api, projects)
    print("done" + (" (dry run, nothing changed)" if args.dry_run else ""))


if __name__ == "__main__":
    sys.exit(main())
