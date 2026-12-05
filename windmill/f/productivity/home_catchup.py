# Saturday catch-up in Zulip #home: what's open in the Home project, what has a real deadline soon,
# and what got done this week. One message a week, no times, nothing to schedule: a list to talk over.
# Schedule: Saturdays 10:00 Europe/London (home_catchup.schedule.yaml).
from datetime import datetime, timedelta, timezone

from f.productivity.lib import Vikunja, Zulip, cfg

TOPIC = "weekly catch-up"
ZERO = "0001-01-01"


def short(title, n=100):
    title = " ".join(title.split()).replace("[", "(").replace("]", ")")
    return title if len(title) <= n else title[:n - 1] + "…"


def fmt(t, base):
    return f"[{short(t['title'])}]({base}/tasks/{t['id']})"


def capped(items, n):
    # First n items, plus "…and N more": keeps the message far below Zulip's 10,000-character limit
    shown = items[:n]
    return shown, (f"\n- …and {len(items) - n} more" if len(items) > n else "")


def build(open_tasks, done_tasks, base, today):
    soon = [t for t in open_tasks if t.get("due_date") and not t["due_date"].startswith(ZERO)
            and datetime.fromisoformat(t["due_date"].replace("Z", "+00:00")).date() <= today + timedelta(days=14)]
    soon_ids = {t["id"] for t in soon}
    rest = [t for t in open_tasks if t["id"] not in soon_ids]
    parts = [f"**Home, week of {today:%d %b}**"]
    if soon:
        shown, more = capped(sorted(soon, key=lambda t: t["due_date"]), 15)
        parts.append("⏰ **Real deadlines (next 2 weeks)**\n" + "\n".join(
            f"- {fmt(t, base)}: due {t['due_date'][:10]}" for t in shown) + more)
    if rest:
        shown, more = capped(sorted(rest, key=lambda t: t["id"]), 15)
        parts.append(f"📋 **Open ({len(rest)})**\n" + "\n".join(f"- {fmt(t, base)}" for t in shown) + more)
    if done_tasks:
        shown, more = capped(sorted(done_tasks, key=lambda t: t["id"]), 20)
        parts.append(f"✅ **Done this week ({len(done_tasks)})**\n" + "\n".join(
            f"- {short(t['title'])}" for t in shown) + more)
    if len(parts) == 1:
        parts.append("Nothing open. 🎉")
    parts.append("_Anything to add? Mention the capture bot with it._")
    msg = "\n\n".join(parts)
    # Zulip refuses messages over 10,000 characters: a catch-up that doesn't post helps nobody
    return msg if len(msg) <= 9500 else msg[:9400].rsplit("\n", 1)[0] + "\n\n…(cut: see Vikunja)"


def main():
    c = cfg()
    v = Vikunja(c)
    home = c["vikunja_projects"]["home"]
    open_tasks = v.tasks(f"project in {home} && done = false")
    done_tasks = v.tasks(f"project in {home} && done = true && done_at > now-7d")
    msg = build(open_tasks, done_tasks, c["vikunja_url"].rstrip("/"), datetime.now(timezone.utc).date())
    Zulip(c).to_stream(c.get("home_stream", "home"), TOPIC, msg)
    return {"open": len(open_tasks), "done": len(done_tasks)}
