// Saturday catch-up in Zulip #home: what's open in the Home project, what has a real deadline soon,
// and what got done this week. One message a week, no times, nothing to schedule: a list to talk over.
// Schedule: Saturdays 10:00 Europe/London (home_catchup.schedule.yaml).
import { type Task, Vikunja, Zulip, cfg, short } from "./lib";

const TOPIC = "weekly catch-up";
const ZERO = "0001-01-01";
const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

const fmt = (t: Task, base: string) => `[${short(t.title)}](${base}/tasks/${t.id})`;

/** First n items, plus "…and N more": keeps the message far below Zulip's 10,000-character limit. */
function capped<T>(items: T[], n: number): [T[], string] {
  return [items.slice(0, n), items.length > n ? `\n- …and ${items.length - n} more` : ""];
}

/** YYYY-MM-DD, UTC. */
const isoDate = (d: Date) => d.toISOString().slice(0, 10);

/** today: the UTC date the catch-up is for. */
export function build(openTasks: Task[], doneTasks: Task[], base: string, today: Date): string {
  const horizon = isoDate(new Date(today.getTime() + 14 * 86_400_000));
  // A due date's calendar day as Vikunja wrote it (the date part of its ISO timestamp)
  const soon = openTasks.filter((t) => t.due_date && !t.due_date.startsWith(ZERO) && t.due_date.slice(0, 10) <= horizon);
  const soonIds = new Set(soon.map((t) => t.id));
  const rest = openTasks.filter((t) => !soonIds.has(t.id));
  const day = String(today.getUTCDate()).padStart(2, "0");
  const parts = [`**Home, week of ${day} ${MONTHS[today.getUTCMonth()]}**`];
  if (soon.length) {
    const [shown, more] = capped([...soon].sort((a, b) => (a.due_date! < b.due_date! ? -1 : a.due_date! > b.due_date! ? 1 : 0)), 15);
    parts.push("⏰ **Real deadlines (next 2 weeks)**\n" +
      shown.map((t) => `- ${fmt(t, base)}: due ${t.due_date!.slice(0, 10)}`).join("\n") + more);
  }
  if (rest.length) {
    const [shown, more] = capped([...rest].sort((a, b) => a.id - b.id), 15);
    parts.push(`📋 **Open (${rest.length})**\n` + shown.map((t) => `- ${fmt(t, base)}`).join("\n") + more);
  }
  if (doneTasks.length) {
    const [shown, more] = capped([...doneTasks].sort((a, b) => a.id - b.id), 20);
    parts.push(`✅ **Done this week (${doneTasks.length})**\n` + shown.map((t) => `- ${short(t.title)}`).join("\n") + more);
  }
  if (parts.length === 1) parts.push("Nothing open. 🎉");
  parts.push("_Anything to add? Mention the capture bot with it._");
  const msg = parts.join("\n\n");
  // Zulip refuses messages over 10,000 characters: a catch-up that doesn't post helps nobody
  const chars = Array.from(msg);
  if (chars.length <= 9500) return msg;
  const head = chars.slice(0, 9400).join("");
  const cut = head.lastIndexOf("\n");
  return (cut < 0 ? head : head.slice(0, cut)) + "\n\n…(cut: see Vikunja)";
}

export async function main() {
  const c = await cfg();
  const v = await Vikunja.create(c);
  const home = c.vikunja_projects.home;
  const openTasks = await v.tasks(`project in ${home} && done = false`);
  const doneTasks = await v.tasks(`project in ${home} && done = true && done_at > now-7d`);
  const msg = build(openTasks, doneTasks, c.vikunja_url.replace(/\/+$/, ""), new Date());
  await (await Zulip.create(c)).toStream(c.home_stream ?? "home", TOPIC, msg);
  return { open: openTasks.length, done: doneTasks.length };
}
