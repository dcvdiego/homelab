// Shared helpers for the productivity scripts (docs/productivity.md, phase 2). Imported by the other
// scripts in this folder as `import { ... } from "./lib"`. No npm packages besides windmill-client.
//
// Workspace items the scripts read (create them in the Windmill UI; never in git):
//   f/productivity/config              variable, plain JSON (example in windmill/README.md)
//   f/productivity/zulip_bot_api_key   secret variable: the capture bot's API key
//   f/productivity/vikunja_token       secret variable: Vikunja API token (tasks create/read, projects read)
//   f/productivity/karakeep_api_key    secret variable: Karakeep API key (owner's account)
import * as wmill from "windmill-client";

export const UA = "homelab-productivity/1"; // Cloudflare rejects some default User-Agents (error 1010)
export const ZULIP_MARK = "via Zulip capture"; // in descriptions of tasks the bot created: home_sync skips them

export type Config = {
  zulip_url: string;
  zulip_bot_email: string;
  owner_zulip_id: number;
  home_stream?: string;
  vikunja_url: string;
  vikunja_projects: { me: number; home: number };
  karakeep_url: string;
};

// Vikunja task fields the scripts read. Timestamps are ISO strings; "0001-01-01T00:00:00Z" means "never".
export type Task = {
  id: number;
  title: string;
  description?: string;
  done?: boolean;
  done_at?: string | number | null;
  created?: string | number | null;
  due_date?: string | null;
  created_by?: { name?: string; username?: string } | null;
};

// Zulip message fields the scripts read (GET /messages).
export type ZulipMessage = {
  id: number;
  type: "stream" | "private";
  sender_id: number;
  sender_full_name: string;
  content: string;
  subject: string;
  display_recipient: string | { id: number }[];
};

/** A task title for a Zulip line: one line, at most n characters, brackets that can't break a link. */
export function short(title: string | null | undefined, n = 100): string {
  const t = (title ?? "").split(/\s+/).filter(Boolean).join(" ").replaceAll("[", "(").replaceAll("]", ")");
  const chars = Array.from(t); // code points, so an emoji is never cut in half
  return chars.length <= n ? t : chars.slice(0, n - 1).join("") + "…";
}

export async function cfg(): Promise<Config> {
  return JSON.parse(await wmill.getVariable("f/productivity/config"));
}

export class HttpError extends Error {
  name = "HttpError";
}

type Params = Record<string, string | number | boolean | object>;

// Lists and objects go as JSON (Zulip's convention for array/object parameters), the rest as text.
function encode(params: Params): string {
  const q = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) q.set(k, typeof v === "object" ? JSON.stringify(v) : String(v));
  return q.toString();
}

export async function http(
  method: string,
  url: string,
  opts: { headers?: Record<string, string>; json?: unknown; form?: Params; timeoutMs?: number } = {},
): Promise<any> {
  const headers: Record<string, string> = { "User-Agent": UA, Accept: "application/json", ...opts.headers };
  let body: string | undefined;
  if (opts.json !== undefined) {
    body = JSON.stringify(opts.json);
    headers["Content-Type"] = "application/json";
  } else if (opts.form !== undefined) {
    body = encode(opts.form);
    headers["Content-Type"] = "application/x-www-form-urlencoded";
  }
  const r = await fetch(url, { method, headers, body, signal: AbortSignal.timeout(opts.timeoutMs ?? 30_000) });
  const text = await r.text();
  if (!r.ok) {
    // Status and the start of the body only: never the request (it can carry a token)
    throw new HttpError(`${method} ${new URL(url).pathname} -> HTTP ${r.status}: ${text.slice(0, 300)}`);
  }
  return text ? JSON.parse(text) : null;
}

export class Zulip {
  base: string;
  h: Record<string, string>;
  me?: number; // the bot's own user id, set by zulip_capture
  meName?: string;

  static async create(c: Config): Promise<Zulip> {
    return new Zulip(c, await wmill.getVariable("f/productivity/zulip_bot_api_key"));
  }

  constructor(c: Config, key: string) {
    this.base = c.zulip_url.replace(/\/+$/, "") + "/api/v1";
    this.h = { Authorization: "Basic " + Buffer.from(`${c.zulip_bot_email}:${key}`).toString("base64") };
  }

  get(path: string, params: Params = {}) {
    return http("GET", `${this.base}${path}?${encode(params)}`, { headers: this.h });
  }

  post(path: string, form: Params) {
    return http("POST", `${this.base}${path}`, { headers: this.h, form });
  }

  toStream(stream: string, topic: string, content: string) {
    return this.post("/messages", { type: "stream", to: stream, topic, content });
  }

  reply(msg: ZulipMessage, content: string) {
    if (msg.type === "stream") return this.toStream(msg.display_recipient as string, msg.subject, content);
    // Everyone in the conversation except the bot itself
    const to = (msg.display_recipient as { id: number }[]).map((u) => u.id).filter((id) => id !== this.me);
    return this.post("/messages", { type: "direct", to, content });
  }

  async react(msgId: number, emoji: string): Promise<void> {
    // Zulip's own emoji names (tools/setup/emoji/emoji_names.py), not GitHub's: "check" is ✅
    // (U+2705; "check_mark" is ✔️), "warning" is ⚠️ (U+26A0).
    try {
      await this.post(`/messages/${msgId}/reactions`, { emoji_name: emoji });
    } catch {
      // HTTP error, timeout, Zulip down: a missing ✅ never fails a capture
    }
  }
}

export class Vikunja {
  base: string;
  h: Record<string, string>;

  static async create(c: Config): Promise<Vikunja> {
    return new Vikunja(c, await wmill.getVariable("f/productivity/vikunja_token"));
  }

  constructor(c: Config, token: string) {
    this.base = c.vikunja_url.replace(/\/+$/, "") + "/api/v1";
    this.h = { Authorization: "Bearer " + token };
  }

  createTask(projectId: number, title: string, description = ""): Promise<Task> {
    return http("PUT", `${this.base}/projects/${projectId}/tasks`, { headers: this.h, json: { title, description } });
  }

  /** Every task matching a Vikunja filter (e.g. "project in 3 && done = false"). */
  async tasks(filter: string, perPage = 50): Promise<Task[]> {
    const out: Task[] = [];
    for (let page = 1; ; page++) {
      const q = encode({ filter, page, per_page: perPage });
      const batch: Task[] = (await http("GET", `${this.base}/tasks?${q}`, { headers: this.h })) ?? [];
      out.push(...batch);
      if (batch.length < perPage) return out;
    }
  }
}

export class Karakeep {
  base: string;
  h: Record<string, string>;

  static async create(c: Config): Promise<Karakeep> {
    return new Karakeep(c, await wmill.getVariable("f/productivity/karakeep_api_key"));
  }

  constructor(c: Config, key: string) {
    this.base = c.karakeep_url.replace(/\/+$/, "") + "/api/v1";
    this.h = { Authorization: "Bearer " + key };
  }

  // Returns the bookmark itself (OpenAPI spec v0.35.0: schema Bookmark, "id" required), plus
  // "alreadyExists": true when the URL was saved before (201 new, 200 existing). Checked live.
  addLink(url: string, note?: string): Promise<{ id: string; alreadyExists?: boolean }> {
    const json: Record<string, string> = { type: "link", url };
    if (note) json.note = note;
    return http("POST", `${this.base}/bookmarks`, { headers: this.h, json });
  }

  // Body {tags: [{tagName}]}: objects, not plain strings (OpenAPI attachTagsToBookmark: each item has
  // tagId or tagName; an unknown name is created). Checked live 2026-12-05: from-zulip attached.
  addTags(bookmarkId: string, tags: string[]) {
    return http("POST", `${this.base}/bookmarks/${bookmarkId}/tags`, {
      headers: this.h,
      json: { tags: tags.map((tagName) => ({ tagName })) },
    });
  }
}

/** Setup check: run it once from the Windmill UI after creating the variables. Calls each service
 * with its credentials and reports ok or the error, without changing anything. */
export async function main() {
  const c = await cfg();
  const checks: Record<string, () => Promise<string>> = {
    zulip: async () => `bot user ${(await (await Zulip.create(c)).get("/users/me")).user_id}`,
    vikunja: async () => {
      const v = await Vikunja.create(c);
      const q = encode({ filter: `project in ${c.vikunja_projects.home}`, per_page: 1 });
      await http("GET", `${v.base}/tasks?${q}`, { headers: v.h });
      return "tasks readable";
    },
    karakeep: async () => {
      const k = await Karakeep.create(c);
      await http("GET", `${k.base}/bookmarks?limit=1`, { headers: k.h });
      return "bookmarks readable";
    },
  };
  const out: Record<string, string> = {};
  for (const [name, fn] of Object.entries(checks)) {
    try {
      out[name] = "ok: " + (await fn());
    } catch (e) {
      out[name] = `FAILED: ${e}`; // report every service, not just the first failure
    }
  }
  return out;
}
