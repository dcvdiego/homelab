# Zulip capture bot: turns messages to the bot into Vikunja tasks and Karakeep links.
# Schedule: every minute (windmill/f/productivity/zulip_capture.schedule.yaml). Polls instead of a
# Zulip outgoing webhook: Zulip's Smokescreen proxy refuses LAN targets, and polling needs no
# Windmill token in Zulip.
#
# What counts as "to the bot": a direct message to it, or a message in a stream that @-mentions it.
#   <text>             -> task. Owner's DM: Vikunja "Me". Anyone in a stream, or the partner's DM: "Home"
#   +home <text>       -> task in Home        +me <text> -> task in Me (owner only)
#   t <text>           -> same as <text> (matches the `t` shell command)
#   <one URL>          -> owner: Karakeep bookmark (tag from-zulip). Others: Home task "Look at <url>"
#   help               -> usage
# The bot reacts ✅ when it saved something, ⚠️ with a reply when it couldn't.
# No LLM anywhere here: messages only go to Vikunja and Karakeep on the LAN.
import re

import wmill
from f.productivity.lib import ZULIP_MARK, Karakeep, Vikunja, Zulip, cfg

# @**Full Name** or @**Full Name|123** (the _ variant is a silent mention)
MENTION = re.compile(r"@_?\*\*([^*|]+)(?:\|(\d+))?\*\*")
URL_ONLY = re.compile(r"^<?(https?://\S+?)>?$")
HELP = ("I save things for you:\n"
        "- any text → a task (Me if you DM me, Home if it's in a stream)\n"
        "- `+home …` / `+me …` → pick the project\n"
        "- a link on its own → Karakeep (Home task for anyone else)\n"
        "Notes to the vault come later (phase 3).")


def mentions_bot(content: str, bot_id, bot_name) -> bool:
    """A stream message is for the bot only if it mentions the bot itself. Not the "mentioned" flag:
    that is also set by user-group (and, depending on the Zulip version, @all/@everyone) mentions,
    which would turn every household announcement into a task."""
    for m in MENTION.finditer(content):
        name, uid = m.group(1).strip(), m.group(2)
        if (uid is not None and int(uid) == bot_id) or (bot_name is not None and name == bot_name):
            return True
    return False


def strip_bot(content: str, bot_id=None, bot_name=None) -> str:
    """Drop the mention of the bot itself; anyone else mentioned stays in the text as @Name."""
    def one(m):
        name, uid = m.group(1).strip(), m.group(2)
        is_bot = (uid is not None and bot_id is not None and int(uid) == bot_id) or \
                 (bot_name is not None and name == bot_name) or (bot_id is None and bot_name is None)
        return "" if is_bot else f"@{name}"
    # Tidy spaces left where the mention was, line by line: newlines (title / description) stay
    lines = [re.sub(r"[ \t]{2,}", " ", l).strip() for l in MENTION.sub(one, content).split("\n")]
    return "\n".join(lines).strip()


def tidy_url(u: str) -> str:
    """Drop sentence punctuation after a URL ("…/docs." -> "…/docs"); keep a ")" that closes a "("."""
    while u and u[-1] in ".,;:!?]'\")":
        if u[-1] == ")" and u.count("(") >= u.count(")"):
            break
        u = u[:-1]
    return u


def parse(content: str, *, is_owner: bool, in_stream: bool, bot_id=None, bot_name=None):
    """-> (action, project_key, text). action: task | link | help | ignore."""
    text = strip_bot(content, bot_id, bot_name)
    if not text:
        return "ignore", None, ""
    if text.lower() in ("help", "?"):
        return "help", None, ""
    project = "home" if (in_stream or not is_owner) else "me"
    text = re.sub(r"^t\s+", "", text)
    picked = re.match(r"^\+(me|home)\b\s*", text, re.I)
    if picked:
        want = picked.group(1).lower()
        project = want if (want == "home" or is_owner) else "home"
        text = text[picked.end():].strip()
    if not text:
        return "ignore", None, ""
    u = URL_ONLY.match(text)
    if u:
        url = tidy_url(u.group(1))
        if is_owner and not picked:
            return "link", None, url
        return "task", project, f"Look at {url}"
    return "task", project, text


def message_link(c, msg):
    return f"{c['zulip_url'].rstrip('/')}/#narrow/id/{msg['id']}"


def handle(c, z, msg, vik, kk):
    is_owner = msg["sender_id"] == c["owner_zulip_id"]
    action, project, text = parse(msg["content"], is_owner=is_owner, in_stream=msg["type"] == "stream",
                                  bot_id=z.me, bot_name=getattr(z, "me_name", None))
    if action == "ignore":
        return "ignored"
    if action == "help":
        z.reply(msg, HELP)
        return "help"
    if action == "link":
        b = kk().add_link(text)
        # Saved from here on: nothing after this may report a failure (a resend would duplicate).
        # The tag is a nicety; z.react never raises (lib.Zulip.react swallows every error).
        try:
            kk().add_tags(b["id"], ["from-zulip"])
            tagged = ""
        except Exception as e:
            tagged = f", not tagged ({e.__class__.__name__})"
        z.react(msg["id"], "check")
        return ("link (already saved)" if b.get("alreadyExists") else "link") + tagged
    title, _, rest = text.partition("\n")
    who = "" if is_owner else f"Added by {msg['sender_full_name']}, "
    desc = (rest.strip() + "\n\n" if rest.strip() else "") + f"{who}{ZULIP_MARK}: {message_link(c, msg)}"
    t = vik().create_task(c["vikunja_projects"][project], title.strip()[:250], desc)
    z.react(msg["id"], "check")  # never raises (lib.Zulip.react): a saved task is never reported as failed
    return f"task {t['id']} in {project}"


def main():
    c = cfg()
    z = Zulip(c)
    who = z.get("/users/me")
    me = z.me = who["user_id"]
    z.me_name = who.get("full_name")
    state = wmill.get_state() or {}
    last = state.get("last_id")
    if last is None:
        # First run: start from now, never replay history
        newest = z.get("/messages", anchor="newest", num_before=1, num_after=0)["messages"]
        wmill.set_state({"last_id": newest[-1]["id"] if newest else 0})
        return {"started_at": newest[-1]["id"] if newest else 0}

    # The oldest messages after the cursor, 100 at a time, until caught up (a backlog after downtime
    # is handled in one run; anything past 1000 waits for the next run, never skipped).
    msgs = []
    for _ in range(10):
        batch = z.get("/messages", anchor=msgs[-1]["id"] if msgs else last, include_anchor="false",
                      num_before=0, num_after=100, apply_markdown="false")["messages"]
        msgs += batch
        if len(batch) < 100:
            break
    clients = {}
    vik = lambda: clients.setdefault("v", Vikunja(c))  # noqa: E731  (created only when needed)
    kk = lambda: clients.setdefault("k", Karakeep(c))  # noqa: E731
    done = []
    for msg in msgs:
        last = max(last, msg["id"])
        if msg["sender_id"] == me:
            continue
        to_bot = msg["type"] == "private" or mentions_bot(msg["content"], me, z.me_name)
        if not to_bot:
            continue
        try:
            done.append((msg["id"], handle(c, z, msg, vik, kk)))
        except Exception as e:  # one bad message must not block the rest
            z.react(msg["id"], "warning")  # never raises (lib.Zulip.react)
            try:
                z.reply(msg, f"Couldn't save that ({e.__class__.__name__}: {str(e)[:200]}). Try again later?")
            except Exception:
                pass  # Zulip itself is failing: the ⚠️ (if it landed) and the job log are all we have
            done.append((msg["id"], f"error: {e}"))
        # Cursor saved after every handled message, so a run that dies later (Zulip or Windmill down)
        # doesn't redo the messages before it. At-least-once, not exactly-once: a run killed between
        # creating a task and this line creates it again next time. Chosen over saving first, which
        # would lose the capture instead; a rare duplicate task is the cheaper mistake.
        wmill.set_state({"last_id": msg["id"]})
    wmill.set_state({"last_id": last})
    return {"last_id": last, "handled": done}
