// Vikunja "Home" -> Zulip #home: one line when a Home task is added in Vikunja or marked done.
// Schedule: every 5 minutes (home_sync.schedule.yaml). Polls instead of a Vikunja webhook: Vikunja's
// webhook client refuses LAN targets unless outgoingrequests.allownonroutableips is turned on.
// Tasks the Zulip bot created are not announced again (they already got their ✅ in Zulip).
import * as wmill from "windmill-client";
import { type Task, Vikunja, Zulip, ZULIP_MARK, cfg, short } from "./lib";

const TOPIC = "tasks";
export const MAX_LINES = 40;

/** Milliseconds since the epoch, or null for "never".
 * Vikunja 2.7.1 sends every task timestamp as an ISO string (pkg/models/tasks.go: Created, Updated,
 * DoneAt, DueDate are time.Time), e.g. "2026-12-05T10:00:00Z"; zero time "0001-01-01T00:00:00Z"
 * means "never" (it parses to year 1, so it is never after `since`). A number (Unix seconds, as very
 * old Vikunja sent) is accepted too. */
export function ts(s: string | number | null | undefined): number | null {
  if (!s) return null;
  if (typeof s === "number") return s * 1000;
  const t = Date.parse(s);
  if (Number.isNaN(t)) throw new Error(`not a timestamp: ${s}`);
  return t;
}

/** -> lines and keys. keys: what was announced, so the next run (whose window overlaps this one by
 * the time the query took) doesn't announce it twice. */
export function linesFor(tasks: Task[], since: number, baseUrl: string, seen: Set<string> = new Set()) {
  const lines: string[] = [];
  const keys: string[] = [];
  for (const t of [...tasks].sort((a, b) => a.id - b.id)) {
    const link = `[${short(t.title)}](${baseUrl}/tasks/${t.id})`;
    const who = t.created_by?.name || t.created_by?.username || "";
    const created = ts(t.created);
    const doneAt = ts(t.done_at);
    if (created !== null && created > since && !(t.description ?? "").includes(ZULIP_MARK) && !seen.has(`+${t.id}`)) {
      lines.push(`➕ ${link}` + (who ? ` (${who})` : ""));
      keys.push(`+${t.id}`);
    }
    if (t.done && doneAt !== null && doneAt > since && !seen.has(`✓${t.id}`)) {
      lines.push(`✅ ${link}`);
      keys.push(`✓${t.id}`);
    }
  }
  return { lines, keys };
}

export async function main() {
  const c = await cfg();
  const now = new Date();
  const state = (await wmill.getState()) ?? {};
  if (!("since" in state)) {
    await wmill.setState({ since: now.toISOString() });
    return { started_at: now.toISOString() };
  }
  const since = ts(state.since)!;
  const home = c.vikunja_projects.home;
  // "updated" covers both creation and done. Reach back to the last run plus an hour, so a Windmill
  // outage doesn't drop announcements (capped at a week; the "> since" checks stop repeats).
  const hours = Math.min(168, Math.ceil((now.getTime() - since) / 3_600_000) + 1);
  const tasks = await (await Vikunja.create(c)).tasks(`project in ${home} && updated > now-${hours}h`);
  const { lines, keys } = linesFor(tasks, since, c.vikunja_url.replace(/\/+$/, ""), new Set(state.seen ?? []));
  if (lines.length) {
    // At most MAX_LINES (a bulk move or a long outage can bring hundreds): one message, far below
    // Zulip's 10,000-character limit, so a backlog can never stall the sync. The rest is in Vikunja.
    const shown = lines.slice(0, MAX_LINES);
    if (lines.length > MAX_LINES) shown.push(`…and ${lines.length - MAX_LINES} more changes in Vikunja`);
    await (await Zulip.create(c)).toStream(c.home_stream ?? "home", TOPIC, shown.join("\n"));
  }
  // Saved right after the post: a run killed between the two re-posts the same lines once (a
  // harmless repeat in #home); saving first would drop them instead.
  await wmill.setState({ since: now.toISOString(), seen: keys });
  return { posted: lines };
}
