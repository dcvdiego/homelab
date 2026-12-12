# Firefly III + Data Importer (docker-compose/firefly-iii) on docker-prod:
#   https://firefly.$DOMAIN and https://firefly-importer.$DOMAIN
#
# 1. CT 101: /docker/firefly-iii/db (MariaDB; the image chowns it) and /docker/firefly-iii/upload
#    (attachments, owned by 33:33 = www-data, the user Firefly III runs as). Nightly dumps need no
#    change: scripts/db-dumps.sh finds every mariadb container by image.
# 2. Before anything is deployed: from the internet both hostnames must land on Cloudflare Access (the
#    *.$DOMAIN wildcard app), checked from outside like the karakeep request. Access answers at
#    Cloudflare's edge, so this works with nothing running yet. Registration is open until the owner
#    registers (the first account becomes admin), so if either hostname answers WITHOUT Access (or
#    the check can't be made) the request stops here, nothing deployed. Same on every re-run.
# 3. DNS on both Technitium instances: firefly / firefly-importer .homelab.lan and .$DOMAIN (split DNS,
#    A only) -> 192.168.1.224 (Traefik). No Cloudflare record or tunnel rule: the *.$DOMAIN tunnel
#    wildcard already reaches Traefik, behind Cloudflare Access (like windmill).
# 4. Komodo: stack "firefly-iii" on docker-prod from git (docker-compose/firefly-iii, Pre Deploy =
#    scripts/pre-deploy-backup.sh firefly-iii), env DOMAIN (copied from the traefik stack) and
#    FIREFLY_APP_KEY, FIREFLY_STATIC_CRON_TOKEN (32 hex chars each), FIREFLY_DB_PASSWORD,
#    FIREFLY_DB_ROOT_PASSWORD (generated here, never printed). An existing stack is left alone (new DB
#    passwords would not match the initialised database, a new APP_KEY would break sessions). Deploy,
#    unless Komodo already reports the stack running: a re-run (e.g. for a DNS warning) never stops a
#    live Firefly III (the pre-deploy backup stops it) or redeploys it.
#    The provider keys (ENABLE_BANKING_*, LUNCH_FLOW_API_KEY, SIMPLEFIN_TOKEN) are added later by the
#    owner in Komodo, and only after forward auth is on for the importer (docs/firefly-iii.md).
# 5. Both apps answer /health with 200 through Traefik (the LAN route), or the request fails.
#
# After it runs (owner, docs/firefly-iii.md): register the first user at https://firefly.$DOMAIN right
# away (the first account registered becomes the owner/admin), turn on 2FA, and create the importer's
# OAuth client.
#
# Undo: Komodo -> Stacks -> firefly-iii -> Destroy, delete the stack; CT 101 `rm -r /docker/firefly-iii`;
# delete the four records on both Technitium instances (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. CT 101: directories"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
mkdir -p /docker/firefly-iii/db /docker/firefly-iii/upload
chmod 700 /docker/firefly-iii
chown 33:33 /docker/firefly-iii/upload
chmod 750 /docker/firefly-iii/upload
ls -ld /docker/firefly-iii /docker/firefly-iii/db /docker/firefly-iii/upload
SH
then
  echo "dirs: ok"
else
  echo "dirs: FAILED"; exit 1
fi

echo "== 2. From the internet: behind Cloudflare Access (checked before anything is deployed)"
# DOMAIN: the one Traefik serves, from the traefik stack's env. Never printed.
D=$(python3 - <<'PY'
import json, os, urllib.request
def komodo(typ, params):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/read/{typ}", json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read() or "null")
try:
    if "traefik" in {s["name"] for s in komodo("ListStacks", {"limit": 500})}:
        env = komodo("GetStack", {"stack": "traefik"})["config"].get("environment", "")
        for l in env.splitlines():
            if l.startswith("DOMAIN="):
                print(l.split("=", 1)[1].strip().strip('"').strip("'"))
                break
except Exception:
    pass
PY
)
if [ -z "$D" ]; then
  echo "DOMAIN: not found in the traefik stack's env (or Komodo unreachable); nothing deployed"; exit 1
fi
# Public DNS via Cloudflare's DoH (local DNS answers with Traefik), then the request to that address:
# it must be redirected to Cloudflare Access, never reach Traefik.
for host in firefly firefly-importer; do
  PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
          "https://cloudflare-dns.com/dns-query?name=$host.$D&type=A" |
        python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
  LOC="" GOT=no
  if [ -n "$PUB" ]; then
    LOC=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{redirect_url}' \
            --resolve "$host.$D:443:$PUB" "https://$host.$D/" 2>/dev/null) && GOT=yes
  fi
  case "$GOT:$LOC" in
    yes:https://*.cloudflareaccess.com/*) echo "$host.\$DOMAIN public route: behind Cloudflare Access" ;;
    yes:*) echo "$host.\$DOMAIN public route: !!! reaches the homelab WITHOUT Cloudflare Access."
           echo "Nothing deployed. Fix the Access app for *.\$DOMAIN, then re-run."; exit 1 ;;
    *) echo "$host.\$DOMAIN public route: could not check (public DNS lookup or request failed)."
       echo "Nothing deployed. Re-run this request."; exit 1 ;;
  esac
done

echo "== 3+4. DNS, Komodo stack, deploy"
python3 - <<'PY' || exit 1
import json, os, secrets, sys, time, urllib.parse, urllib.request

def call(url, data=None, headers=None, method=None, timeout=60):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

def komodo(kind, typ, params, timeout=60):
    return call(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                 "x-api-secret": os.environ["KOMODO_API_SECRET"]}, "POST", timeout)

def unquote(v):
    # Komodo keeps env values as typed: the traefik stack has DOMAIN='…' (quotes and all), which made
    # the Windmill request's $DOMAIN records fail (2026-11-25-windmill-fixup.sh, karakeep #105)
    v = v.strip()
    return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v

def env_of(stack):
    env = komodo("read", "GetStack", {"stack": stack})["config"].get("environment", "")
    return {k.strip(): unquote(v) for k, v in (l.split("=", 1) for l in env.splitlines()
                                               if "=" in l and not l.lstrip().startswith("#"))}

ok = True
NAME, SERVER, RUN_DIR = "firefly-iii", "docker-prod", "docker-compose/firefly-iii"
PRE = "sh ../../scripts/pre-deploy-backup.sh firefly-iii"

listed = komodo("read", "ListStacks", {"limit": 500})
stacks = {s["name"] for s in listed}
state = {s["name"]: ((s.get("info") or {}).get("state") or "") for s in listed}.get(NAME, "")
# DOMAIN: the one Traefik serves (its certificate covers *.$DOMAIN). Never printed.
domain = env_of("traefik").get("DOMAIN", "") if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack's env; nothing changed in Komodo or DNS")

for ip, tok in (("192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
                ("192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])):
    for host in ("firefly", "firefly-importer"):
        for zone, label in (("homelab.lan", f"{host}.homelab.lan"), (domain, f"{host}.$DOMAIN")):
            q = urllib.parse.urlencode({"token": tok, "zone": zone, "domain": f"{host}.{zone}", "type": "A",
                                        "ipAddress": "192.168.1.224", "ttl": 3600, "overwrite": "true"})
            try:
                st = call(f"http://{ip}:5380/api/zones/records/add?{q}").get("status")
            except Exception as e:
                st = f"error ({e.__class__.__name__})"
            print(f"technitium {ip}: {label} -> 192.168.1.224: {st}")
            # LAN and the agents box resolve through docker-tower: that one must succeed. docker-prod's
            # instance (tailnet DNS) only warns, so a rejected token there doesn't block the stack.
            if ip == "192.168.1.248":
                ok &= st == "ok"
            elif st != "ok":
                # Its token in this repo's secrets has been rejected ("invalid-token") in every request
                # so far: not blocking, but named, so it gets added by hand
                print(f"  ACTION: add {label} A 192.168.1.224 on docker-prod's Technitium by hand (tailnet"
                      " clients need it), and renew TECHNITIUM_PROD_TOKEN")

servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}
SECRET_KEYS = ("FIREFLY_APP_KEY", "FIREFLY_STATIC_CRON_TOKEN", "FIREFLY_DB_PASSWORD", "FIREFLY_DB_ROOT_PASSWORD")

def config_problems(got):
    """Fields this request sets that don't read back as set: names, and the non-secret values seen."""
    want = {"run_directory": RUN_DIR, "repo": "dcvdiego/homelab", "branch": "main",
            "file_paths": ["docker-compose.yml"]}
    bad = [f"{k}={got.get(k)!r} (want {v!r})" for k, v in want.items() if got.get(k) != v]
    # Komodo stores the command with a trailing newline (what failed this check for windmill, tfstate
    # and the first karakeep run)
    if ((got.get("pre_deploy") or {}).get("command") or "").strip() != PRE:
        bad.append(f"pre_deploy.command={(got.get('pre_deploy') or {}).get('command')!r} (want {PRE!r})")
    if got.get("server_id") != servers.get(SERVER):
        bad.append(f"server_id is not {SERVER}'s")
    env = got.get("environment", "")
    bad += [f"environment lacks {k}" for k in ("DOMAIN",) + SECRET_KEYS
            if not any(l.startswith(k + "=") for l in env.splitlines())]
    return bad

if NAME in stacks:
    # Made by an earlier run: secrets are left as they are, but the config is checked before any deploy
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack 'firefly-iii' already exists; config " + ("ok" if not bad else "DIFFERS:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying; fix those in Komodo -> Stacks -> firefly-iii -> Config")
else:
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    env = (f"DOMAIN={domain}\n"
           f"FIREFLY_APP_KEY={secrets.token_hex(16)}\n"            # exactly 32 chars, [0-9a-f]
           f"FIREFLY_STATIC_CRON_TOKEN={secrets.token_hex(16)}\n"  # exactly 32 chars
           f"FIREFLY_DB_PASSWORD={secrets.token_hex(24)}\n"
           f"FIREFLY_DB_ROOT_PASSWORD={secrets.token_hex(24)}\n"
           "ENABLE_BANKING_APP_ID=\nENABLE_BANKING_PRIVATE_KEY=\nLUNCH_FLOW_API_KEY=\nSIMPLEFIN_TOKEN=\n")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env", "environment": env,
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack 'firefly-iii' created: " + ("ok" if not bad else "config reads back DIFFERENT:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying")

if state.lower() == "running":
    # A re-run: Firefly III is up. Deploying would stop it for the pre-deploy backup and recreate it.
    print("komodo: firefly-iii already running; not redeployed")
else:
    # First deploy: the pre-deploy skips (nothing running yet). Allow 20 min for the image pulls. A stack
    # that exists but isn't running (an earlier run's deploy failed) is deployed again here.
    uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
    u = {}
    for _ in range(240):
        u = komodo("read", "GetUpdate", {"id": uid})
        if u.get("status") == "Complete":
            break
        time.sleep(5)
    print(f"komodo: deploy firefly-iii: {'ok' if u.get('success') else 'FAILED'}")
    # Failed stages: name and error tail only, every stack env value redacted (results are agent-readable)
    vals = [v.strip() for v in env_of(NAME).values() if len(v.strip()) >= 4]
    for log in u.get("logs", []):
        if not log.get("success"):
            err = (log.get("stderr") or "")[-1500:]
            for v in vals:
                err = err.replace(v, "<redacted>")
            print(f"  stage {log.get('stage')}: {err}")
    ok &= bool(u.get("success"))

fd = os.open("/tmp/firefly-domain", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, domain.encode()); os.close(fd)
sys.exit(0 if ok else 1)
PY

echo "== 5. Reachable through Traefik"
D=$(cat /tmp/firefly-domain); rm -f /tmp/firefly-domain
# First start runs the migrations: allow 5 min. Forced IPv4 + --resolve: never out through Cloudflare.
# Step 2 can't see this route (Access answers at Cloudflare's edge), so it must work here or fail.
# /health on both apps (routes/web.php in firefly-iii and in data-importer v2.3.5, HealthcheckController:
# 200 "OK"; Firefly III's also queries the database), answered by the app itself, so a
# router in front of a crash-looping container doesn't pass. Checked from the agents box, which
# resolves through docker-tower: the tailnet's DNS (docker-prod) is only covered by step 3's ACTION.
reach=ok
for host in firefly firefly-importer; do
  code=000
  for _ in $(seq 1 60); do
    code=$(curl -4 -sS -o /dev/null -w '%{http_code}' --max-time 10 \
             --resolve "$host.$D:443:192.168.1.224" "https://$host.$D/health" 2>/dev/null) || code=000
    [ "$code" = 200 ] && break
    sleep 5
  done
  case "$code" in
    200) echo "$host.\$DOMAIN/health: 200" ;;
    *) echo "$host.\$DOMAIN: HTTP $code after 5 min: FAILED (router, DNS or the container; see below)"; reach=failed ;;
  esac
done
PVE 'pct exec 101 -- docker ps -a --filter name=firefly-iii --format "{{.Names}}: {{.Status}}"'
if [ "$reach" != ok ]; then
  echo "Not reachable on the LAN route: don't register yet. Re-running this request won't redeploy a running stack."
  exit 1
fi
# Firefly III can't make its first user outside its test mode (system:create-first-user refuses), so
# the owner does it in the browser. Until then anyone on the LAN/tailnet could register first.
echo "!!! Registration is OPEN: the first account becomes admin. Owner: register at https://firefly.\$DOMAIN"
echo "!!! now, then Administration -> Configuration -> Single user mode (docs/firefly-iii.md, First start)."
