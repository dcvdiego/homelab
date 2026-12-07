"""Wake-on-demand proxy for the model server (llama-swap) on the GPU PC.

Only POSTs (real prompts) wake the PC. Model lists are answered from the last known copy while it
sleeps, so opening Open WebUI doesn't wake it. Only the OpenAI API under /v1/ is passed on.
"""
import http.client, json, os, select, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ["PC_HOST"]
MAC = os.environ["PC_MAC"]
PORT = int(os.environ.get("PC_PORT", "9292"))
ALIVE_PORT = int(os.environ.get("PC_ALIVE_PORT", "22"))  # open whenever Windows is up, even in gaming mode
BCAST = os.environ.get("WOL_BROADCAST", "255.255.255.255")
WOL_PORT = int(os.environ.get("WOL_PORT", "9"))
LISTEN = os.environ.get("LISTEN", "0.0.0.0:9293")
WAKE_TIMEOUT = float(os.environ.get("WAKE_TIMEOUT", "120"))
REPLY_TIMEOUT = float(os.environ.get("REPLY_TIMEOUT", "600"))
MAX_BODY = 64 * 1024 * 1024
MODELS = [m.strip() for m in os.environ.get("MODELS", "qwen4-35b").split(",") if m.strip()]
HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
       "transfer-encoding", "upgrade", "host", "content-length", "expect"}

models_cache = json.dumps({"object": "list", "data": [
    {"id": m, "object": "model", "owned_by": "llama-swap"} for m in MODELS]}).encode()
waking_until = 0.0  # while a wake is in progress, other prompts wait for it too


def log(msg):
    print(time.strftime("%F %T"), msg, flush=True)


def fetch_models(timeout=2):
    """The model list from the PC, or None if the server isn't reachable."""
    global models_cache
    c = http.client.HTTPConnection(HOST, PORT, timeout=timeout)
    try:
        c.request("GET", "/v1/models")
        r = c.getresponse()
        body = r.read()
        if r.status != 200:
            return None
        models_cache = body
        return body
    except (OSError, http.client.HTTPException):
        return None
    finally:
        c.close()


def pc_alive():
    try:
        socket.create_connection((HOST, ALIVE_PORT), timeout=2).close()
        return True
    except OSError:
        return False


def send_wol():
    packet = b"\xff" * 6 + bytes.fromhex(MAC.replace(":", "").replace("-", "")) * 16
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
        s.sendto(packet, (BCAST, WOL_PORT))


def ensure_awake():
    """None when the server is ready, otherwise an error message for the user."""
    global waking_until
    if fetch_models() is not None:
        return None
    if time.monotonic() >= waking_until and pc_alive():
        # Awake but no model server: gaming mode, or it is just starting.
        end = time.monotonic() + 10
        while time.monotonic() < end:
            time.sleep(1)
            if fetch_models() is not None:
                return None
        return "The GPU PC is on but its model server is off (Gaming Mode?)."
    log("PC asleep, sending Wake-on-LAN")
    end = time.monotonic() + WAKE_TIMEOUT
    waking_until = end
    while time.monotonic() < end:
        try:
            send_wol()
        except OSError as e:
            log(f"Wake-on-LAN failed: {e}")
        pause = time.monotonic() + 3
        if fetch_models() is not None:
            log("PC is ready")
            waking_until = 0.0
            return None
        time.sleep(max(0, pause - time.monotonic()))
    log("PC did not wake")
    waking_until = 0.0
    return f"The GPU PC did not wake up within {WAKE_TIMEOUT:.0f} seconds."


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, status, body, close=False):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(body)

    def error(self, status, msg):
        self.reply(status, json.dumps({"error": {"message": msg, "type": "server_error"}}).encode(), close=True)

    def do_GET(self):
        path = self.path.split("?")[0].rstrip("/")
        if path == "/health":
            return self.reply(200, b'{"status":"ok"}')
        if path == "/v1/models":
            return self.reply(200, fetch_models() or models_cache)
        self.error(404, "Not found")

    def do_POST(self):
        path = self.path.split("?")[0]
        if not path.startswith("/v1/") or ".." in path or "%" in path:
            return self.error(404, "Not found")
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.error(411, "Content-Length required")
        if not 0 <= n <= MAX_BODY:
            return self.error(413, "Request too large")
        body = self.rfile.read(n)
        problem = ensure_awake()
        if problem:
            return self.error(503, problem)
        self.forward(body)

    def forward(self, body):
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        c = http.client.HTTPConnection(HOST, PORT, timeout=REPLY_TIMEOUT)
        done = threading.Event()
        started = False
        try:
            c.connect()
            threading.Thread(target=self.watch_client, args=(c.sock, done), daemon=True).start()
            c.request("POST", self.path, body, headers)
            r = c.getresponse()
            started = True
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() not in HOP and k.lower() not in ("date", "server"):
                    self.send_header(k, v)
            self.send_header("Connection", "close")  # the end of the stream ends the reply
            self.close_connection = True
            self.end_headers()
            while chunk := r.read1(65536):
                self.wfile.write(chunk)
                self.wfile.flush()
        except (OSError, http.client.HTTPException) as e:
            self.close_connection = True
            if not started:
                try:
                    self.error(502, f"The model server stopped responding ({type(e).__name__}).")
                except OSError:
                    pass
        finally:
            done.set()
            c.close()

    def watch_client(self, upstream, done):
        """If the client presses Stop, drop the upstream request so the GPU stops too."""
        while not done.wait(0.5):
            try:
                readable, _, _ = select.select([self.connection], [], [], 0)
                if readable and not self.connection.recv(1, socket.MSG_PEEK):
                    upstream.shutdown(socket.SHUT_RDWR)
                    return
            except (OSError, ValueError):
                return


if __name__ == "__main__":
    if len(MAC.replace(":", "").replace("-", "")) != 12:
        sys.exit("PC_MAC is not a MAC address")
    host, port = LISTEN.rsplit(":", 1)
    log(f"listening on {LISTEN}, model server {HOST}:{PORT}")
    ThreadingHTTPServer((host, int(port)), Handler).serve_forever()
