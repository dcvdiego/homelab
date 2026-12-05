// Zulip capture bot: turns messages to the bot into Vikunja tasks and Karakeep links.
// Schedule: every minute (windmill/f/productivity/zulip_capture.schedule.yaml). Polls instead of a
// Zulip outgoing webhook: Zulip's Smokescreen proxy refuses LAN targets, and polling needs no
// Windmill token in Zulip.
//
// What counts as "to the bot": a direct message to it, or a message in a stream that @-mentions it.
//   <text>             -> task. Owner's DM: Vikunja "Me". Anyone in a stream, or the partner's DM: "Home"
//   +home <text>       -> task in Home        +me <text> -> task in Me (owner only)
//   t <text>           -> same as <text> (matches the `t` shell command)
//   <one URL>          -> owner: Karakeep bookmark (tag from-zulip). Others: Home task "Look at <url>"
//   help               -> usage
// The bot reacts ✅ when it saved something, ⚠️ with a reply when it couldn't.
// No LLM anywhere here: messages only go to Vikunja and Karakeep on the LAN.
import * as wmill from "windmill-client";
import { type Config, Karakeep, Vikunja, Zulip, type ZulipMessage, ZULIP_MARK, cfg } from "./lib";

// @**Full Name** or @**Full Name|123** (the _ variant is a silent mention)
const MENTION = /@_?\*\*([^*|]+)(?:\|(\d+))?\*\*/g;
const URL_ONLY = /^<?(https?:\/\/\S+?)>?$/;
export const HELP =
  "I save things for you:\n" +
  "- any text → a task (Me if you DM me, Home if it's in a stream)\n" +
  "- `+home …` / `+me …` → pick the project\n" +
  "- a link on its own → Karakeep (Home task for anyone else)\n" +
  "Notes to the vault come later (phase 3).";

/** A stream message is for the bot only if it mentions the bot itself. Not the "mentioned" flag:
 * that is also set by user-group (and, depending on the Zulip version, @all/@everyone) mentions,
 * which would turn every household announcement into a task. */
export function mentionsBot(content: string, botId?: number, botName?: string): boolean {
  for (const m of content.matchAll(MENTION)) {
    const name = m[1].trim();
    const uid = m[2];
    if ((uid !== undefined && Number(uid) === botId) || (botName !== undefined && name === botName)) return true;
  }
  return false;
}

/** Drop the mention of the bot itself; anyone else mentioned stays in the text as @Name. */
export function stripBot(content: string, botId?: number, botName?: string): string {
  const replaced = content.replace(MENTION, (_all, rawName: string, uid: string | undefined) => {
    const name = rawName.trim();
    const isBot =
      (uid !== undefined && botId !== undefined && Number(uid) === botId) ||
      (botName !== undefined && name === botName) ||
      (botId === undefined && botName === undefined);
    return isBot ? "" : `@${name}`;
  });
  // Tidy spaces left where the mention was, line by line: newlines (title / description) stay
  return replaced
    .split("\n")
    .map((l) => l.replace(/[ \t]{2,}/g, " ").trim())
    .join("\n")
    .trim();
}

/** Drop sentence punctuation after a URL ("…/docs." -> "…/docs"); keep a ")" that closes a "(". */
export function tidyUrl(u: string): string {
  const count = (ch: string) => u.split(ch).length - 1;
  while (u && ".,;:!?]'\")".includes(u.at(-1)!)) {
    if (u.at(-1) === ")" && count("(") >= count(")")) break;
    u = u.slice(0, -1);
  }
  return u;
}

export type Parsed =
  | { action: "ignore" }
  | { action: "help" }
  | { action: "link"; text: string }
  | { action: "task"; project: "me" | "home"; text: string };

export function parse(
  content: string,
  o: { isOwner: boolean; inStream: boolean; botId?: number; botName?: string },
): Parsed {
  let text = stripBot(content, o.botId, o.botName);
  if (!text) return { action: "ignore" };
  if (["help", "?"].includes(text.toLowerCase())) return { action: "help" };
  let project: "me" | "home" = o.inStream || !o.isOwner ? "home" : "me";
  text = text.replace(/^t\s+/, "");
  const picked = text.match(/^\+(me|home)\b\s*/i);
  if (picked) {
    const want = picked[1].toLowerCase() as "me" | "home";
    project = want === "home" || o.isOwner ? want : "home";
    text = text.slice(picked[0].length).trim();
  }
  if (!text) return { action: "ignore" };
  const u = text.match(URL_ONLY);
  if (u) {
    const url = tidyUrl(u[1]);
    if (o.isOwner && !picked) return { action: "link", text: url };
    return { action: "task", project, text: `Look at ${url}` };
  }
  return { action: "task", project, text };
}

/** Title and description of the task made from a message. */
export function taskFields(c: Config, msg: ZulipMessage, text: string, isOwner: boolean) {
  const nl = text.indexOf("\n");
  const title = Array.from((nl < 0 ? text : text.slice(0, nl)).trim()).slice(0, 250).join("");
  const rest = nl < 0 ? "" : text.slice(nl + 1).trim();
  const who = isOwner ? "" : `Added by ${msg.sender_full_name}, `;
  const link = `${c.zulip_url.replace(/\/+$/, "")}/#narrow/id/${msg.id}`;
  return { title, description: (rest ? rest + "\n\n" : "") + `${who}${ZULIP_MARK}: ${link}` };
}

const errName = (e: unknown) => (e instanceof Error ? e.name : typeof e);

async function handle(
  c: Config,
  z: Zulip,
  msg: ZulipMessage,
  vik: () => Promise<Vikunja>,
  kk: () => Promise<Karakeep>,
): Promise<string> {
  const isOwner = msg.sender_id === c.owner_zulip_id;
  const p = parse(msg.content, { isOwner, inStream: msg.type === "stream", botId: z.me, botName: z.meName });
  if (p.action === "ignore") return "ignored";
  if (p.action === "help") {
    await z.reply(msg, HELP);
    return "help";
  }
  if (p.action === "link") {
    const b = await (await kk()).addLink(p.text);
    // Saved from here on: nothing after this may report a failure (a resend would duplicate).
    // The tag is a nicety; z.react never throws (lib Zulip.react swallows every error).
    let tagged = "";
    try {
      await (await kk()).addTags(b.id, ["from-zulip"]);
    } catch (e) {
      tagged = `, not tagged (${errName(e)})`;
    }
    await z.react(msg.id, "check");
    return (b.alreadyExists ? "link (already saved)" : "link") + tagged;
  }
  const f = taskFields(c, msg, p.text, isOwner);
  const t = await (await vik()).createTask(c.vikunja_projects[p.project], f.title, f.description);
  await z.react(msg.id, "check"); // never throws: a saved task is never reported as failed
  return `task ${t.id} in ${p.project}`;
}

export async function main() {
  const c = await cfg();
  const z = await Zulip.create(c);
  const who = await z.get("/users/me");
  const me: number = (z.me = who.user_id);
  z.meName = who.full_name ?? undefined;
  const state = (await wmill.getState()) ?? {};
  let last: number | undefined = state.last_id ?? undefined;
  if (last === undefined) {
    // First run: start from now, never replay history
    const newest: ZulipMessage[] = (await z.get("/messages", { anchor: "newest", num_before: 1, num_after: 0 }))
      .messages;
    const id = newest.length ? newest[newest.length - 1].id : 0;
    await wmill.setState({ last_id: id });
    return { started_at: id };
  }

  // The oldest messages after the cursor, 100 at a time, until caught up (a backlog after downtime
  // is handled in one run; anything past 1000 waits for the next run, never skipped).
  const msgs: ZulipMessage[] = [];
  for (let i = 0; i < 10; i++) {
    const batch: ZulipMessage[] = (
      await z.get("/messages", {
        anchor: msgs.length ? msgs[msgs.length - 1].id : last,
        include_anchor: "false",
        num_before: 0,
        num_after: 100,
        apply_markdown: "false",
      })
    ).messages;
    msgs.push(...batch);
    if (batch.length < 100) break;
  }
  // Created only when needed
  let v: Promise<Vikunja> | undefined, k: Promise<Karakeep> | undefined;
  const vik = () => (v ??= Vikunja.create(c));
  const kk = () => (k ??= Karakeep.create(c));
  const done: [number, string][] = [];
  for (const msg of msgs) {
    last = Math.max(last, msg.id);
    if (msg.sender_id === me) continue;
    const toBot = msg.type === "private" || mentionsBot(msg.content, me, z.meName);
    if (!toBot) continue;
    try {
      done.push([msg.id, await handle(c, z, msg, vik, kk)]);
    } catch (e) {
      // one bad message must not block the rest
      await z.react(msg.id, "warning"); // never throws (lib Zulip.react)
      const detail = Array.from(e instanceof Error ? e.message : String(e)).slice(0, 200).join("");
      try {
        await z.reply(msg, `Couldn't save that (${errName(e)}: ${detail}). Try again later?`);
      } catch {
        // Zulip itself is failing: the ⚠️ (if it landed) and the job log are all we have
      }
      done.push([msg.id, `error: ${e}`]);
    }
    // Cursor saved after every handled message, so a run that dies later (Zulip or Windmill down)
    // doesn't redo the messages before it. At-least-once, not exactly-once: a run killed between
    // creating a task and this line creates it again next time. Chosen over saving first, which
    // would lose the capture instead; a rare duplicate task is the cheaper mistake.
    await wmill.setState({ last_id: msg.id });
  }
  await wmill.setState({ last_id: last });
  return { last_id: last, handled: done };
}
