#!/usr/bin/env bash
# Kiwix (docker-compose/kiwix, merged in PR #126) on docker-prod: https://kiwix.$DOMAIN
# docs/kiwix.md. Done live on 2026-12-20 (pve-root): /data/kiwix on CT 101 and the kiwix.$DOMAIN
# Primary zones on both Technitium instances. What's left needs Komodo admin, so it's this request:
#
# 1. Check /data/kiwix exists on CT 101 (read only; the stack mounts it read-only).
# 2. Komodo: stack "kiwix" on docker-prod from git (docker-compose/kiwix), env DOMAIN only (copied
#    from the traefik stack, never printed). No pre-deploy backup: the stack keeps no state. An
#    existing stack's config is checked, not changed. Deploy.
# 3. Health: the container answers, then through Traefik (the route LAN/tailnet clients take), and the
#    public route must land on Cloudflare Access (Kiwix has no login of its own).
#
# No downloads: ZIMs come later with get-zim.sh, after /data/kiwix is excluded from Backblaze.
# Undo: Komodo -> Stacks -> kiwix -> Destroy, then delete the stack.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077

cat > /tmp/kx-komodo.py <<'PY'
import json, os, sys, time, urllib.request

def call(url, data=None, headers=None, method=None, timeout=60):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

def komodo(kind, typ, params, timeout=60):
    return call(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                 "x-api-secret": os.environ["KOMODO_API_SECRET"]}, "POST", timeout)

def unquote(v):
    v = v.strip()
    return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v

def env_of(stack):
    env = komodo("read", "GetStack", {"stack": stack})["config"].get("environment", "")
    return {k.strip(): unquote(v) for k, v in (l.split("=", 1) for l in env.splitlines()
                                               if "=" in l and not l.lstrip().startswith("#"))}

def secret_file(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, value.encode()); os.close(fd)

def wait_update(uid, rounds=120):
    u = {}
    for _ in range(rounds):
        u = komodo("read", "GetUpdate", {"id": uid})
        if u.get("status") == "Complete":
            break
        time.sleep(5)
    return u

def deploy(name):
    uid = komodo("execute", "DeployStack", {"stack": name}, timeout=300)["_id"]["$oid"]
    u = wait_update(uid)
    if u.get("status") != "Complete":
        print(f"komodo: deploy {name}: STILL RUNNING after 10 min (update {uid}); check Komodo -> Updates")
        return False
    print(f"komodo: deploy {name}: {'ok' if u.get('success') else 'FAILED'}")
    vals = [v.strip() for v in env_of(name).values() if len(v.strip()) >= 4]
    for log in u.get("logs", []):
        if not log.get("success"):
            err = (log.get("stderr") or "")[-1500:]
            for v in vals:
                err = err.replace(v, "<redacted>")
            print(f"  stage {log.get('stage')}: {err}")
    return bool(u.get("success"))
PY

on_exit() {
  rc=$?
  rm -f /tmp/kx-komodo.py /tmp/kiwix-domain
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

echo "== 1. CT 101: /data/kiwix"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
test -d /data/kiwix
ls -ld /data/kiwix
echo "zim files: $(find /data/kiwix -maxdepth 1 -name '*.zim' | wc -l)"
SH
then
  echo "data dir: ok"
else
  echo "data dir: MISSING (create it: install -d -o diego -g diego /data/kiwix on CT 101); nothing changed"
  exit 1
fi

echo "== 2. Komodo stack, deploy"
python3 - <<'PY' || exit 1
exec(open("/tmp/kx-komodo.py").read())
NAME, SERVER, RUN_DIR = "kiwix", "docker-prod", "docker-compose/kiwix"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
domain = env_of("traefik").get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack env; nothing changed in Komodo")
servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}

def config_problems(got):
    want = {"run_directory": RUN_DIR, "repo": "dcvdiego/homelab", "branch": "main",
            "file_paths": ["docker-compose.yml"]}
    bad = [f"{k}={got.get(k)!r} (want {v!r})" for k, v in want.items() if got.get(k) != v]
    if got.get("server_id") != servers.get(SERVER):
        names = [n for n, i in servers.items() if i == got.get("server_id")]
        bad.append(f"server_id is {names[0] if names else 'no known server'!r} (want {SERVER!r})")
    have = {k.strip(): unquote(v) for k, v in (l.split("=", 1) for l in (got.get("environment") or "").splitlines()
                                                if "=" in l and not l.lstrip().startswith("#"))}
    if "DOMAIN" not in have:
        bad.append("environment lacks DOMAIN")
    elif have["DOMAIN"].strip() != domain:
        bad.append("environment DOMAIN differs from the traefik stack's (values not printed)")
    return bad

if NAME in stacks:
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack kiwix already exists; config " + ("ok" if not bad else "DIFFERS:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying; fix those in Komodo -> Stacks -> kiwix -> Config")
else:
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env", "environment": f"DOMAIN={domain}\n",
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack kiwix created: " + ("ok" if not bad else "config reads back DIFFERENT:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying")

secret_file("/tmp/kiwix-domain", domain)
sys.exit(0 if deploy(NAME) else 1)
PY

echo "== 3. Health checks"
PVE 'pct exec 101 -- docker ps --filter name=^kiwix$ --format "{{.Names}}: {{.Status}}"'
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
for _ in $(seq 1 24); do
  if docker exec kiwix wget -q --tries=1 -O /dev/null http://localhost:8080/ 2>/dev/null; then
    echo "kiwix (container): ok"; exit 0
  fi
  sleep 5
done
echo "kiwix (container): not ok after 2 min"
docker logs --tail 30 kiwix 2>&1 || true
exit 1
SH
then :; else exit 1; fi

D=$(cat /tmp/kiwix-domain 2>/dev/null)
if [ -z "$D" ]; then
  echo "kiwix (through Traefik): not checked, domain was not saved"
  exit 1
fi
K="https://kiwix.$D"
wait_traefik() {
  local end=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$end" ]; do
    curl -4 -fsS --max-time 10 -o /dev/null --resolve "kiwix.$D:443:192.168.1.224" "$K/" 2>/dev/null && return 0
    sleep 5
  done
  return 1
}
if wait_traefik; then
  echo "kiwix (through Traefik): ok"
else
  echo "kiwix (through Traefik): FAILED after 2 min"
  exit 1
fi

PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=kiwix.$D&type=A" |
      python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
# Only a 2xx with no Access redirect means exposed. A Cloudflare error page (403/52x), a failed
# request or an unexpected redirect is "could not check", never a false alarm.
# Runs from the home connection (the runner on docker-tower): this assumes the *.$DOMAIN Access app
# has no bypass for the home IP. True on 2026-12-20 (from home it redirects to the Access login); if
# one is ever added, this check would report "exposed" for a healthy stack.
OUT=""
if [ -n "$PUB" ]; then
  OUT=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{http_code} %{redirect_url}' \
          --resolve "kiwix.$D:443:$PUB" "$K/" 2>/dev/null) || OUT=""
fi
CODE=${OUT%% *}; LOC=${OUT#* }
case "$CODE:$LOC" in
  3??:https://*.cloudflareaccess.com/*|3??:"$K"/cdn-cgi/access/*)
     echo "public route: behind Cloudflare Access" ;;
  2??:*)
     echo "public route: !!! answered $CODE WITHOUT Cloudflare Access (checked through Cloudflare)."
     echo "public route: !!! Stop the stack (Komodo -> kiwix -> Stop) and check the Access app for *.\$DOMAIN."
     exit 1 ;;
  *) LOC=${LOC//"$D"/'$DOMAIN'}  # never print the domain
     echo "public route: could not check (HTTP ${CODE:-none}, redirect ${LOC:-none}). Re-run this request."
     exit 1 ;;
esac
echo "== done: kiwix is up with an empty library until get-zim.sh runs (docs/kiwix.md)"
