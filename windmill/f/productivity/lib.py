# Shared helpers for the productivity flows (docs/productivity.md, phase 2). Imported by the other
# scripts in this folder as `from f.productivity.lib import ...`. Stdlib only.
#
# Workspace items the scripts read (create them in the Windmill UI; never in git):
#   f/productivity/config              variable, plain JSON (example in windmill/README.md)
#   f/productivity/zulip_bot_api_key   secret variable: the capture bot's API key
#   f/productivity/vikunja_token       secret variable: Vikunja API token (tasks create/read, projects read)
#   f/productivity/karakeep_api_key    secret variable: Karakeep API key (owner's account)
import base64
import json
import urllib.error
import urllib.parse
import urllib.request

import wmill

UA = "homelab-productivity/1"  # Cloudflare rejects urllib's default User-Agent (error 1010)
def short(title, n=100):
    """A task title for a Zulip line: one line, at most n characters, brackets that can't break a link."""
    title = " ".join((title or "").split()).replace("[", "(").replace("]", ")")
    return title if len(title) <= n else title[:n - 1] + "…"


ZULIP_MARK = "via Zulip capture"  # in descriptions of tasks the bot created: home_sync skips them


def cfg() -> dict:
    return json.loads(wmill.get_variable("f/productivity/config"))


def http(method, url, *, headers=None, json_body=None, form=None, timeout=30):
    data = None
    h = {"User-Agent": UA, "Accept": "application/json", **(headers or {})}
    if json_body is not None:
        data = json.dumps(json_body).encode()
        h["Content-Type"] = "application/json"
    elif form is not None:
        data = urllib.parse.urlencode(form).encode()
        h["Content-Type"] = "application/x-www-form-urlencoded"
    req = urllib.request.Request(url, data=data, headers=h, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = r.read()
    except urllib.error.HTTPError as e:
        # Status and the start of the body only: never the request (it can carry a token)
        detail = e.read()[:300].decode(errors="replace")
        raise RuntimeError(f"{method} {urllib.parse.urlsplit(url).path} -> HTTP {e.code}: {detail}") from None
    return json.loads(body) if body else None


class Zulip:
    def __init__(self, c: dict):
        self.base = c["zulip_url"].rstrip("/") + "/api/v1"
        key = wmill.get_variable("f/productivity/zulip_bot_api_key")
        tok = base64.b64encode(f"{c['zulip_bot_email']}:{key}".encode()).decode()
        self.h = {"Authorization": f"Basic {tok}"}

    def get(self, path, **params):
        q = urllib.parse.urlencode({k: json.dumps(v) if isinstance(v, (list, dict)) else v
                                    for k, v in params.items()})
        return http("GET", f"{self.base}{path}?{q}", headers=self.h)

    def post(self, path, **form):
        return http("POST", f"{self.base}{path}", headers=self.h,
                    form={k: json.dumps(v) if isinstance(v, (list, dict)) else v for k, v in form.items()})

    def to_stream(self, stream, topic, content):
        return self.post("/messages", type="stream", to=stream, topic=topic, content=content)

    def reply(self, msg, content):
        if msg["type"] == "stream":
            return self.to_stream(msg["display_recipient"], msg["subject"], content)
        # Everyone in the conversation except the bot itself
        me = getattr(self, "me", None)
        return self.post("/messages", type="direct",
                         to=[u["id"] for u in msg["display_recipient"] if u["id"] != me], content=content)

    def react(self, msg_id, emoji):
        # Zulip's own emoji names (tools/setup/emoji/emoji_names.py), not GitHub's: "check" is ✅
        # (U+2705; "check_mark" is ✔️), "warning" is ⚠️ (U+26A0).
        try:
            self.post(f"/messages/{msg_id}/reactions", emoji_name=emoji)
        except Exception:  # HTTP error, timeout, Zulip down: a missing ✅ never fails a capture
            pass


class Vikunja:
    def __init__(self, c: dict):
        self.base = c["vikunja_url"].rstrip("/") + "/api/v1"
        self.h = {"Authorization": "Bearer " + wmill.get_variable("f/productivity/vikunja_token")}

    def create_task(self, project_id, title, description=""):
        return http("PUT", f"{self.base}/projects/{project_id}/tasks", headers=self.h,
                    json_body={"title": title, "description": description})

    def tasks(self, filter_, per_page=50):
        """Every task matching a Vikunja filter (e.g. "project in 3 && done = false")."""
        out, page = [], 1
        while True:
            q = urllib.parse.urlencode({"filter": filter_, "page": page, "per_page": per_page})
            batch = http("GET", f"{self.base}/tasks?{q}", headers=self.h) or []
            out += batch
            if len(batch) < per_page:
                return out
            page += 1


class Karakeep:
    def __init__(self, c: dict):
        self.base = c["karakeep_url"].rstrip("/") + "/api/v1"
        self.h = {"Authorization": "Bearer " + wmill.get_variable("f/productivity/karakeep_api_key")}

    def add_link(self, url, note=None):
        # Returns the bookmark itself (OpenAPI spec v0.35.0: schema Bookmark, "id" required), plus
        # "alreadyExists": true when the URL was saved before (201 new, 200 existing). Checked live.
        body = {"type": "link", "url": url}
        if note:
            body["note"] = note
        return http("POST", f"{self.base}/bookmarks", headers=self.h, json_body=body)

    def add_tags(self, bookmark_id, tags):
        return http("POST", f"{self.base}/bookmarks/{bookmark_id}/tags", headers=self.h,
                    json_body={"tags": [{"tagName": t} for t in tags]})


def main():
    """Setup check: run it once from the Windmill UI after creating the variables. Calls each
    service with its credentials and reports ok or the error, without changing anything."""
    c = cfg()
    out = {}
    def vikunja():
        v = Vikunja(c)
        q = urllib.parse.urlencode({"filter": f"project in {c['vikunja_projects']['home']}", "per_page": 1})
        http("GET", f"{v.base}/tasks?{q}", headers=v.h)
        return "tasks readable"

    def karakeep():
        k = Karakeep(c)
        http("GET", f"{k.base}/bookmarks?limit=1", headers=k.h)
        return "bookmarks readable"

    checks = {"zulip": lambda: f"bot user {Zulip(c).get('/users/me')['user_id']}",
              "vikunja": vikunja, "karakeep": karakeep}
    for name, fn in checks.items():
        try:
            out[name] = "ok: " + fn()
        except Exception as e:  # report every service, not just the first failure
            out[name] = f"FAILED: {e}"
    return out
