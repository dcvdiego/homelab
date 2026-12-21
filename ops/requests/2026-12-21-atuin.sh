#!/usr/bin/env bash
# Atuin sync server (docker-compose/atuin) on docker-prod: https://atuin.$DOMAIN (docs/atuin.md)
#
# 1. CT 101: /docker/atuin/config, 1000:1000 mode 750 (the image runs as uid 1000).
# 2. DNS on both Technitium instances -> 192.168.1.224 (Traefik): atuin.homelab.lan (A record) and
#    atuin.$DOMAIN as its own Primary zone (docs/networking.md, split DNS). An existing zone is
#    checked, not changed. No Cloudflare change: the *.$DOMAIN wildcard is already behind Access.
# 3. Komodo: stack "atuin" on docker-prod from git, env DOMAIN only (copied from the traefik stack,
#    never printed), Pre Deploy = the backup script. An existing stack is checked, not changed. Deploy.
# 4. Health: the image's healthcheck, then through Traefik, and the public route must land on
#    Cloudflare Access.
# 5. User "diego" with `atuin-server admin user create` (registration stays closed). Password generated
#    on CT 101, passed on stdin, saved in /root/atuin-initial-password (600), never printed. Skipped
#    if the user exists.
#
# Undo: Komodo -> Stacks -> atuin -> Destroy, delete the stack; on both Technitium instances delete the
# atuin.$DOMAIN zone and the atuin.homelab.lan record; on CT 101 remove /docker/atuin and
# /root/atuin-initial-password.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077
TMP=$(mktemp -d) || exit 1
export TMP
trap 'rm -rf "$TMP"' EXIT
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

echo "== 1. CT 101: directory"
PVE 'pct exec 101 -- sh -s' <<'SH' || { echo "dir: FAILED"; exit 1; }
set -eu
mkdir -p /docker/atuin/config
chown 1000:1000 /docker/atuin/config
chmod 750 /docker/atuin/config
ls -ld /docker/atuin/config
SH

echo "== 2+3. DNS, Komodo stack, deploy"
python3 - <<'PY' || exit 1
import json, os, sys, time, urllib.parse, urllib.request

NAME, SERVER, RUN_DIR, IP = "atuin", "docker-prod", "docker-compose/atuin", "192.168.1.224"
PRE = "sh ../../scripts/pre-deploy-backup.sh atuin"

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

def parse_env(text):
    out = {}
    for l in (text or "").splitlines():
        if "=" in l and not l.lstrip().startswith("#"):
            k, v = l.split("=", 1)
            v = v.strip()
            out[k.strip()] = v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v
    return out

def config_of(stack):
    return komodo("read", "GetStack", {"stack": stack})["config"]

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
domain = parse_env(config_of("traefik").get("environment")).get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack env; nothing changed in Komodo or DNS")

def dns(ip, tok, path, **q):
    # The token is in the URL: report the endpoint and error type only, never the exception text
    q["token"] = tok
    try:
        with urllib.request.urlopen(f"http://{ip}:5380/api/{path}?{urllib.parse.urlencode(q)}", timeout=30) as r:
            d = json.load(r)
    except Exception as e:
        raise RuntimeError(f"{path}: {type(e).__name__} {getattr(e, 'code', '')}".rstrip()) from None
    if d.get("status") != "ok":
        raise RuntimeError(f"{path}: status {d.get('status')}")
    return d.get("response") or {}

dns_ok, host = True, f"{NAME}.{domain}"
for ip, tok in (("192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
                (IP, os.environ["TECHNITIUM_PROD_TOKEN"])):
    try:
        dns(ip, tok, "zones/records/add", zone="homelab.lan", domain=f"{NAME}.homelab.lan", type="A",
            ipAddress=IP, ttl=3600, overwrite="true")
        print(f"technitium {ip}: {NAME}.homelab.lan -> {IP}: ok")
        zones = {z["name"]: z["type"] for z in dns(ip, tok, "zones/list")["zones"]}
        if host in zones:
            have = [r["rData"]["ipAddress"] for r in
                    dns(ip, tok, "zones/records/get", domain=host, zone=host)["records"] if r["type"] == "A"]
            if zones[host] != "Primary" or have != [IP]:
                raise RuntimeError(f"{NAME}.$DOMAIN zone exists but is {zones[host]} with A={have}; left alone")
            print(f"technitium {ip}: {NAME}.$DOMAIN zone: already there, ok")
        else:
            dns(ip, tok, "zones/create", zone=host, type="Primary")
            try:
                dns(ip, tok, "zones/records/add", zone=host, domain=host, type="A", ipAddress=IP, ttl=3600)
            except Exception:
                dns(ip, tok, "zones/delete", zone=host)  # an empty zone would hide the name
                raise
            print(f"technitium {ip}: {NAME}.$DOMAIN zone -> {IP}: created")
    except Exception as e:
        print(f"technitium {ip}: FAILED: {e}")
        dns_ok = False
if not dns_ok:
    sys.exit("DNS: not deploying; fix the instance above and add a new request")

servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}
if SERVER not in servers:
    sys.exit(f"komodo: server {SERVER} not found; stack not created")
want = {"server_id": servers[SERVER], "repo": "dcvdiego/homelab", "branch": "main",
        "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"]}
if NAME in stacks:
    print("komodo: stack atuin already exists")
else:
    komodo("write", "CreateStack", {"name": NAME, "config": {
        **want, "project_name": NAME, "git_provider": "github.com", "git_https": True,
        "env_file_path": ".env", "environment": f"DOMAIN={domain}\n", "pre_deploy": {"path": "", "command": PRE},
        "auto_pull": False, "webhook_enabled": False, "send_alerts": True}})
    print("komodo: stack atuin created")
got = config_of(NAME)
bad = [k for k, v in want.items() if got.get(k) != v]
if ((got.get("pre_deploy") or {}).get("command") or "").strip() != PRE:
    bad.append("pre_deploy")
if parse_env(got.get("environment")).get("DOMAIN") != domain:
    bad.append("environment DOMAIN")
if bad:
    sys.exit("komodo: not deploying; config DIFFERS: " + ", ".join(bad) + " (Komodo -> Stacks -> atuin -> Config)")
print("komodo: config read-back: ok")

with open(os.path.join(os.environ["TMP"], "domain"), "w") as f:
    f.write(domain)
uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(120):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
if u.get("status") != "Complete":
    sys.exit(f"komodo: deploy STILL RUNNING after 10 min (update {uid}); check Komodo -> Updates")
print(f"komodo: deploy: {'ok' if u.get('success') else 'FAILED'}")
for log in u.get("logs", []):
    if not log.get("success"):
        print(f"  stage {log.get('stage')}: {(log.get('stderr') or '')[-1500:].replace(domain, '$DOMAIN')}")
sys.exit(0 if u.get("success") else 1)
PY

echo "== 4. Health checks"
PVE 'pct exec 101 -- sh -s' <<'SH' || exit 1
s=none
for _ in $(seq 1 36); do
  s=$(docker inspect -f '{{.State.Health.Status}}' atuin 2>/dev/null)
  if [ "$s" = healthy ]; then echo "atuin (container healthcheck): ok"; exit 0; fi
  sleep 5
done
echo "atuin (container healthcheck): '$s' after 3 min"
docker logs --tail 30 atuin 2>&1
exit 1
SH

D=$(cat "$TMP/domain")
A="https://atuin.$D"
ok=no
for _ in $(seq 1 24); do
  if curl -4 -fsS --max-time 10 -o /dev/null --resolve "atuin.$D:443:192.168.1.224" "$A/healthz" 2>/dev/null; then
    ok=yes; break
  fi
  sleep 5
done
[ "$ok" = yes ] || { echo "atuin (through Traefik): FAILED after 2 min"; exit 1; }
echo "atuin (through Traefik): ok"

# Public route: only a 2xx means exposed; anything but an Access redirect is "could not check".
PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=atuin.$D&type=A" |
      python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
OUT=""
if [ -n "$PUB" ]; then
  OUT=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{http_code} %{redirect_url}' \
          --resolve "atuin.$D:443:$PUB" "$A/healthz" 2>/dev/null) || OUT=""
fi
case "$OUT" in
  3??\ https://*.cloudflareaccess.com/*|3??\ "$A"/cdn-cgi/access/*)
    echo "public route: behind Cloudflare Access" ;;
  2??\ *)
    echo "public route: !!! answered WITHOUT Cloudflare Access; user not created."
    echo "public route: !!! Stop the stack (Komodo -> atuin -> Stop) and check the Access app for *.\$DOMAIN."
    exit 1 ;;
  *)
    echo "public route: could not check (HTTP ${OUT%% *}); user not created. Add a new request to retry."
    exit 1 ;;
esac

echo "== 5. User"
PVE 'pct exec 101 -- sh -s' <<'SH' || { echo "user: FAILED"; exit 1; }
set -eu
umask 077
f=/root/atuin-initial-password
new=no
if [ ! -s "$f" ]; then
  head -c 24 /dev/urandom | base64 | tr '+/' '-_' > "$f"
  new=yes
fi
if out=$(docker exec -i atuin atuin-server admin user create --email diego@homelab.lan diego < "$f" 2>&1); then
  echo "user: diego created (password in CT 101 $f, mode 600)"
elif printf '%s' "$out" | grep -q username_unique_idx; then
  [ "$new" = no ] || rm -f "$f" # not this user's password
  echo "user: diego already exists (skipped)"
else
  [ "$new" = no ] || rm -f "$f"
  echo "user: create failed:"; printf '%s\n' "$out" | tail -n 15
  exit 1
fi
SH
echo "== done. Next: log in from the first machine (docs/atuin.md)"
