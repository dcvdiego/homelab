// Wake-on-demand proxy for the model server (llama-swap) on the GPU PC.
//
// Only POSTs (real prompts) wake the PC. Model lists are answered from the last known copy while it
// sleeps, so opening Open WebUI doesn't wake it. Only the OpenAI API under /v1/ is passed on, and
// only with the API key.
import { createHash, timingSafeEqual } from "node:crypto";
import { connect } from "node:net";

const env = process.env;
const HOST = env.PC_HOST ?? "";
const API_KEY = env.API_KEY ?? "";
const MAC = (env.PC_MAC ?? "").replace(/[:-]/g, "");
const PORT = Number(env.PC_PORT ?? 9292);
const ALIVE_PORT = Number(env.PC_ALIVE_PORT ?? 22); // open whenever Windows is up, even in gaming mode
const BROADCAST = env.WOL_BROADCAST ?? "255.255.255.255";
const WOL_PORT = Number(env.WOL_PORT ?? 9);
const LISTEN = env.LISTEN ?? "0.0.0.0:9293";
const WAKE_TIMEOUT = Number(env.WAKE_TIMEOUT ?? 120) * 1000;
const REPLY_TIMEOUT = Number(env.REPLY_TIMEOUT ?? 600) * 1000; // longest silence from the model server
const MODELS = (env.MODELS ?? "qwen4-35b").split(",").map((m) => m.trim()).filter(Boolean);

if (!HOST) fail("PC_HOST is not set");
if (!API_KEY) fail("API_KEY is not set");
if (!/^[0-9a-f]{12}$/i.test(MAC)) fail("PC_MAC is not a MAC address");

const SERVER = `http://${HOST}:${PORT}`;
const MAGIC_PACKET = Buffer.from("ff".repeat(6) + MAC.repeat(16), "hex");
const NOT_FORWARDED = [
  "authorization", // our own key; the model server has none
  "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
  "transfer-encoding", "upgrade", "host", "content-length", "expect", "date", "server",
];

let modelList = JSON.stringify({
  object: "list",
  data: MODELS.map((id) => ({ id, object: "model", owned_by: "llama-swap" })),
});
let wakingUntil = 0; // while a wake is in progress, other prompts wait for it too

function fail(msg: string): never {
  console.error(msg);
  process.exit(1);
}

function log(msg: string) {
  console.log(new Date().toISOString(), msg);
}

/** Refreshes the model list from the PC. False if the server isn't reachable. */
async function serverReady(): Promise<boolean> {
  try {
    const r = await fetch(`${SERVER}/v1/models`, { signal: AbortSignal.timeout(2000), keepalive: false });
    const body = await r.text();
    if (r.status !== 200) return false;
    modelList = body;
    return true;
  } catch {
    return false;
  }
}

function pcAlive(): Promise<boolean> {
  return new Promise((resolve) => {
    const s = connect({ host: HOST, port: ALIVE_PORT });
    const finish = (alive: boolean) => {
      clearTimeout(timer);
      s.destroy();
      resolve(alive);
    };
    const timer = setTimeout(finish, 2000, false);
    s.on("connect", () => finish(true));
    s.on("error", () => finish(false));
  });
}

/** Undefined when the server is ready, otherwise an error message for the user. */
async function ensureAwake(): Promise<string | undefined> {
  if (await serverReady()) return;
  if (Date.now() >= wakingUntil && (await pcAlive())) {
    // Awake but no model server: gaming mode, or it is just starting.
    const end = Date.now() + 10_000;
    while (Date.now() < end) {
      await Bun.sleep(1000);
      if (await serverReady()) return;
    }
    return "The GPU PC is on but its model server is off (Gaming Mode?).";
  }
  log("PC asleep, sending Wake-on-LAN");
  const end = Date.now() + WAKE_TIMEOUT;
  wakingUntil = end;
  while (Date.now() < end) {
    const pause = Bun.sleep(3000);
    try {
      udp.send(MAGIC_PACKET, WOL_PORT, BROADCAST);
    } catch (e) {
      log(`Wake-on-LAN failed: ${e}`);
    }
    if (await serverReady()) {
      log("PC is ready");
      wakingUntil = 0;
      return;
    }
    await pause;
  }
  log("PC did not wake");
  wakingUntil = 0;
  return `The GPU PC did not wake up within ${WAKE_TIMEOUT / 1000} seconds.`;
}

function json(body: string, status = 200): Response {
  return new Response(body, { status, headers: { "Content-Type": "application/json" } });
}

function error(status: number, message: string): Response {
  return json(JSON.stringify({ error: { message, type: "server_error" } }), status);
}

function forwardable(from: Headers): Headers {
  const headers = new Headers(from);
  for (const name of NOT_FORWARDED) headers.delete(name);
  return headers;
}

/** Sends the prompt to the PC and streams the reply back. */
async function forward(req: Request, path: string, body: ArrayBuffer): Promise<Response> {
  const abort = new AbortController();
  // If the client presses Stop, drop the upstream request so the GPU stops too.
  req.signal.addEventListener("abort", () => abort.abort());
  if (req.signal.aborted) abort.abort();

  let timer: Timer | undefined;
  const stopTimer = () => clearTimeout(timer);
  const restartTimer = () => {
    stopTimer();
    timer = setTimeout(() => abort.abort(), REPLY_TIMEOUT);
  };
  abort.signal.addEventListener("abort", stopTimer);
  if (!abort.signal.aborted) restartTimer();
  try {
    const r = await fetch(SERVER + path, {
      method: "POST",
      headers: forwardable(req.headers),
      body,
      signal: abort.signal,
      redirect: "manual",
      keepalive: false, // a pooled connection would be dead after the PC sleeps
      decompress: false,
      timeout: false, // Bun's own 5 minute limit; REPLY_TIMEOUT replaces it
    } as RequestInit);
    const headers = forwardable(r.headers);
    const reader = r.body?.getReader();
    if (!reader) {
      stopTimer();
      return new Response(null, { status: r.status, headers });
    }
    const stream = new ReadableStream({
      async pull(out) {
        try {
          const { done, value } = await reader.read();
          if (done) {
            stopTimer();
            out.close();
          } else {
            restartTimer();
            out.enqueue(value);
          }
        } catch (e) {
          stopTimer();
          out.error(e);
        }
      },
      cancel: () => abort.abort(),
    });
    return new Response(stream, { status: r.status, headers });
  } catch (e) {
    stopTimer();
    return error(502, `The model server stopped responding (${(e as Error).name}).`);
  }
}

const sha256 = (s: string) => createHash("sha256").update(s).digest();
const EXPECTED_AUTH = sha256(`Bearer ${API_KEY}`);

function authorized(req: Request): boolean {
  return timingSafeEqual(sha256(req.headers.get("authorization") ?? ""), EXPECTED_AUTH);
}

async function handle(req: Request): Promise<Response> {
  const { pathname, search } = new URL(req.url); // also resolves any ".."
  if (req.method === "GET" && pathname === "/health") return json('{"status":"ok"}');
  if (!authorized(req)) return error(401, "Wrong or missing API key");
  if (req.method === "GET" && pathname.replace(/\/+$/, "") === "/v1/models") {
    await serverReady();
    return json(modelList);
  }
  if (req.method === "POST" && pathname.startsWith("/v1/") && !pathname.includes("%")) {
    const body = await req.arrayBuffer();
    const problem = await ensureAwake();
    return problem ? error(503, problem) : forward(req, pathname + search, body);
  }
  return error(404, "Not found");
}

const udp = await Bun.udpSocket({});
udp.setBroadcast(true);

const [hostname, port] = LISTEN.split(":");
Bun.serve({
  hostname,
  port: Number(port),
  idleTimeout: 0, // waking the PC and loading a model can take minutes
  maxRequestBodySize: 64 * 1024 * 1024,
  fetch: handle,
  error: (e) => {
    log(`Error: ${e.message}`);
    return error(500, "Internal error");
  },
});
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => process.exit(0));
log(`listening on ${LISTEN}, model server ${HOST}:${PORT}`);
