# Grafana alerts to ntfy (docker-compose/monitoring/grafana/provisioning/alerting/homelab.yml): a token for
# the contact point.
#
# The apply job's redeploy step has already restarted the monitoring stack from this commit, so the rules
# are loaded; without GRAFANA_NTFY_TOKEN their notifications would be refused by ntfy. This request:
# 1. Reads whether the monitoring stack env (found by run_directory) already has GRAFANA_NTFY_TOKEN.
# 2. ntfy (CT 101): user "grafana", write-only on topic "homelab", a bearer token. Earlier tokens of that
#    user are removed first (only reached when the env has none).
# 3. Merges the token into the stack env (other lines kept), redeploys, checks the key.
#    The token goes CT 101 -> this job -> Komodo; not in the job log, not on argv (it does cross the
#    Warpgate SSH channel, so the session recording holds it, as for every token request).
# 4. Checks Grafana is up and loaded the two rules without provisioning errors, then publishes one test
#    message from inside the grafana container with its own GRAFANA_NTFY_TOKEN, the way the contact point
#    does: webhook-shaped JSON to http://ntfy/homelab?template=grafana over network_default.
#
# Undo: delete GRAFANA_NTFY_TOKEN from the monitoring stack env and redeploy (alerts then fail to send);
# CT 101 `docker exec ntfy ntfy user del grafana`. To drop the alerts, delete the alerting/homelab.yml file.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. Stack env"
have=$(python3 - <<'PY'
import json, os, urllib.request
def komodo(kind, typ, params):
    req = urllib.request.Request(os.environ["KOMODO_URL"] + "/" + kind + "/" + typ, json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    return json.loads(urllib.request.urlopen(req, timeout=60).read() or "null")
names = [s["name"] for s in komodo("read", "ListStacks", {})]
stack = next((n for n in names
              if (komodo("read", "GetStack", {"stack": n}).get("config") or {}).get("run_directory", "").rstrip("/")
              == "docker-compose/monitoring"), "")
env = (komodo("read", "GetStack", {"stack": stack}).get("config") or {}).get("environment") or "" if stack else ""
has = any(l.split("=", 1)[0].strip() == "GRAFANA_NTFY_TOKEN" and l.split("=", 1)[1].strip()
          for l in env.splitlines() if "=" in l)
print(stack + " " + ("yes" if has else "no"))
PY
) || { echo "komodo: could not read the stacks"; exit 1; }
STACK=${have% *}; HAS=${have#* }
[ -n "$STACK" ] || { echo "komodo: no stack with run_directory docker-compose/monitoring"; exit 1; }
echo "stack: $STACK; GRAFANA_NTFY_TOKEN already set: $HAS"

TOK=""
if [ "$HAS" = yes ]; then
  echo "== 2. ntfy: token already in the stack env, kept"
else
  echo "== 2. ntfy user grafana"
  # Progress on stderr (lands in this log); the token alone on stdout, captured, never printed
  TOK=$(PVE 'sh -s' <<'SH'
set -eu
if pct exec 101 -- docker exec ntfy ntfy user list 2>&1 | grep -q '^user grafana '; then
  echo "kept: ntfy user grafana exists" >&2
else
  # -e NAME without a value: docker takes it from its own env, so the password isn't on any argv
  pct exec 101 -- sh -c 'NTFY_PASSWORD="$(head -c 24 /dev/urandom | base64)" docker exec -e NTFY_PASSWORD ntfy ntfy user add grafana >/dev/null'
  echo "added: ntfy user grafana" >&2
fi
pct exec 101 -- docker exec ntfy ntfy access grafana homelab wo >/dev/null
echo "access: grafana write-only on homelab" >&2
for t in $(pct exec 101 -- docker exec ntfy ntfy token list grafana 2>&1 | grep -oE 'tk_[A-Za-z0-9]+'); do
  pct exec 101 -- docker exec ntfy ntfy token remove grafana "$t" >/dev/null 2>&1 && echo "removed: an earlier unused token" >&2
done
pct exec 101 -- docker exec ntfy ntfy token add grafana 2>&1 | grep -oE 'tk_[A-Za-z0-9]+' | head -n 1
SH
)
  [ -n "$TOK" ] || { echo "ntfy token add: no token returned"; exit 1; }
  echo "token: issued"
fi

echo "== 3. Stack env, redeploy"
STACK="$STACK" NEW_TOK="$TOK" python3 - <<'PY' || exit 1
import json, os, sys, time, urllib.request

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(os.environ["KOMODO_URL"] + "/" + kind + "/" + typ, json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

name, tok = os.environ["STACK"], os.environ["NEW_TOK"]
stack = komodo("read", "GetStack", {"stack": name})
if tok:
    lines, seen = [], False
    for l in (stack["config"].get("environment") or "").splitlines():
        if "=" in l and l.split("=", 1)[0].strip() == "GRAFANA_NTFY_TOKEN":
            lines.append("GRAFANA_NTFY_TOKEN=" + tok); seen = True
        else:
            lines.append(l)
    if not seen:
        lines.append("GRAFANA_NTFY_TOKEN=" + tok)
    sid = stack.get("_id") or name
    sid = sid.get("$oid", name) if isinstance(sid, dict) else sid
    komodo("write", "UpdateStack", {"id": sid, "config": {"environment": "\n".join(lines) + "\n"}})
    print("env: set GRAFANA_NTFY_TOKEN")
env = komodo("read", "GetStack", {"stack": name})["config"].get("environment") or ""
ok = any(l.split("=", 1)[0].strip() == "GRAFANA_NTFY_TOKEN" and l.split("=", 1)[1].strip()
         for l in env.splitlines() if "=" in l)
print("env read-back: " + ("ok" if ok else "MISSING GRAFANA_NTFY_TOKEN"))
if not ok:
    sys.exit(1)

uid = komodo("execute", "DeployStack", {"stack": name}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(120):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
print("komodo: deploy " + name + ": " + ("ok" if u.get("success") else "FAILED"))
if not u.get("success"):
    for log in u.get("logs", []):
        if not log.get("success", True):
            print("  failed stage: " + str(log.get("stage")))   # stage names only: logs could echo the env
    sys.exit(1)
PY

echo "== 4. Grafana"
up=no
for _ in $(seq 1 24); do
  [ "$(PVE "pct exec 101 -- docker inspect -f '{{.State.Running}}' grafana" 2>/dev/null)" = true ] \
    && PVE 'pct exec 101 -- docker exec grafana wget -qO- http://localhost:3000/api/health' 2>/dev/null | grep -q '"database": *"ok"' \
    && { up=yes; break; }
  sleep 5
done
[ "$up" = yes ] || { echo "grafana: not healthy after 2 min"; exit 1; }
echo "grafana: healthy"
# Fetch first so a failed fetch fails the request; `|| true` only on the greps: the runner uses pipefail,
# and no matching line (the good case) makes grep exit 1.
glog=$(PVE "pct exec 101 -- docker logs --since 5m grafana 2>&1") || { echo "grafana: could not read its log"; exit 1; }
errs=$(printf '%s\n' "$glog" | grep -i -E 'provisioning' | grep -i -E 'level=error' | head -n 5 || true)
if [ -n "$errs" ]; then echo "provisioning errors:"; printf '%s\n' "$errs" | cut -c1-300; exit 1; fi
echo "provisioning: no errors (rules lxc-memory-high, pvehost-oom-kill; contact point ntfy)"
# The script runs in the container's sh (stdin), so the token is expanded there and reaches the socket via
# the builtin printf: never on an argv. stdin to nc is held open: BusyBox nc half-closes on EOF.
status=$(PVE 'pct exec 101 -- docker exec -i grafana sh -s' <<'SH'
# The same shape as Grafana's webhook (JSON with title/message) through ntfy's "grafana" template, as the
# contact point sends it; arrives as "🚨 Grafana alerts ready".
body='{"status":"firing","title":"Grafana alerts ready","message":"Memory and OOM alerts from Grafana land here (docs/monitoring.md -> Alerts).","alerts":[]}'
len=$(printf '%s' "$body" | wc -c | tr -d ' ')
{ printf 'POST /homelab?template=grafana HTTP/1.0\r\nHost: ntfy\r\nAuthorization: Bearer %s\r\nContent-Type: application/json\r\nPriority: low\r\nContent-Length: %s\r\n\r\n%s' \
    "${GRAFANA_NTFY_TOKEN:-}" "$len" "$body"; sleep 5; } | nc -w 20 ntfy 80 2>/dev/null | head -n 1 | tr -d '\r'
SH
)
case $status in
  "HTTP/1."?" 200"*) echo "ntfy: test message from grafana accepted (check the phone)" ;;
  *) echo "ntfy: test message from grafana FAILED: ${status:-no response} (alerts would not arrive)"; exit 1 ;;
esac
