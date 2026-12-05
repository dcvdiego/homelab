# Vikunja "Home" -> Zulip #home: one line when a Home task is added in Vikunja or marked done.
# Schedule: every 5 minutes (home_sync.schedule.yaml). Polls instead of a Vikunja webhook: Vikunja's
# webhook client refuses LAN targets unless outgoingrequests.allownonroutableips is turned on.
# Tasks the Zulip bot created are not announced again (they already got their ✅ in Zulip).
import math
from datetime import datetime, timezone

import wmill
from f.productivity.lib import ZULIP_MARK, Vikunja, Zulip, cfg, short

TOPIC = "tasks"


def ts(s):
    # Vikunja 2.7.1 sends every task timestamp as an ISO string (pkg/models/tasks.go: Created, Updated,
    # DoneAt, DueDate are time.Time), e.g. "2026-12-05T10:00:00Z"; zero time "0001-01-01T00:00:00Z"
    # means "never". A number (Unix seconds, as very old Vikunja sent) is accepted too.
    if not s:
        return None
    if isinstance(s, (int, float)):
        return datetime.fromtimestamp(s, timezone.utc)
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


MAX_LINES = 40


def lines_for(tasks, since, base_url, seen=()):
    """-> (lines, keys). keys: what was announced, so the next run (whose window overlaps this
    one by the time the query took) doesn't announce it twice."""
    out, keys = [], []
    for t in sorted(tasks, key=lambda t: t["id"]):
        link = f"[{short(t['title'])}]({base_url}/tasks/{t['id']})"
        who = (t.get("created_by") or {}).get("name") or (t.get("created_by") or {}).get("username") or ""
        created, done_at = ts(t.get("created")), ts(t.get("done_at"))
        if created and created > since and ZULIP_MARK not in (t.get("description") or "") \
                and f"+{t['id']}" not in seen:
            out.append(f"➕ {link}" + (f" ({who})" if who else ""))
            keys.append(f"+{t['id']}")
        if t.get("done") and done_at and done_at > since and f"✓{t['id']}" not in seen:
            out.append(f"✅ {link}")
            keys.append(f"✓{t['id']}")
    return out, keys


def main():
    c = cfg()
    now = datetime.now(timezone.utc)
    state = wmill.get_state() or {}
    if "since" not in state:
        wmill.set_state({"since": now.isoformat()})
        return {"started_at": now.isoformat()}
    since = datetime.fromisoformat(state["since"])
    home = c["vikunja_projects"]["home"]
    # "updated" covers both creation and done. Reach back to the last run plus an hour, so a Windmill
    # outage doesn't drop announcements (capped at a week; the "> since" checks stop repeats).
    hours = min(168, math.ceil((now - since).total_seconds() / 3600) + 1)
    tasks = Vikunja(c).tasks(f"project in {home} && updated > now-{hours}h")
    lines, keys = lines_for(tasks, since, c["vikunja_url"].rstrip("/"), set(state.get("seen", [])))
    if lines:
        # At most MAX_LINES (a bulk move or a long outage can bring hundreds): one message, far below
        # Zulip's 10,000-character limit, so a backlog can never stall the sync. The rest is in Vikunja.
        shown = lines[:MAX_LINES] + ([f"…and {len(lines) - MAX_LINES} more changes in Vikunja"]
                                     if len(lines) > MAX_LINES else [])
        Zulip(c).to_stream(c.get("home_stream", "home"), TOPIC, "\n".join(shown))
    # Saved right after the post: a run killed between the two re-posts the same lines once (a
    # harmless repeat in #home); saving first would drop them instead.
    wmill.set_state({"since": now.isoformat(), "seen": keys})
    return {"posted": lines}
