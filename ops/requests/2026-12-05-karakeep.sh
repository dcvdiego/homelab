# Karakeep (docker-compose/karakeep) on docker-prod: https://karakeep.$DOMAIN
# Productivity system phase 2 (docs/productivity.md, docs/karakeep.md): the "later pile" for tabs,
# saved Reddit posts and YouTube Watch Later, tagged by the local Ollama.
#
# 1. CT 101: /docker/karakeep/{data,meilisearch} (root 700; both images run as root).
# 2. Ollama (open-webui stack): pull gemma3:4b, the tagging model the compose names (~3.3 GB, CPU).
# 3. DNS on both Technitium instances: karakeep.homelab.lan and karakeep.$DOMAIN (split DNS, A only)
#    -> 192.168.1.224 (Traefik). No Cloudflare record or tunnel rule: the *.$DOMAIN tunnel wildcard
#    already reaches Traefik, behind Cloudflare Access (like windmill).
# 4. Komodo: stack "karakeep" on docker-prod from git (docker-compose/karakeep, Pre Deploy =
#    scripts/pre-deploy-backup.sh karakeep), env DOMAIN (copied from the traefik stack, never printed),
#    NEXTAUTH_SECRET and MEILI_MASTER_KEY (generated here, never printed). An existing stack is left
#    alone (new secrets would log everyone out and lock Meilisearch's existing index). Deploy.
#
# Undo: Komodo -> Stacks -> karakeep -> Destroy, delete the stack; CT 101 `rm -r /docker/karakeep`;
# `docker exec ollama ollama rm gemma3:4b`; delete both records on both Technitium instances
# (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. CT 101: directories"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
mkdir -p /docker/karakeep/data /docker/karakeep/meilisearch
chmod 700 /docker/karakeep /docker/karakeep/data /docker/karakeep/meilisearch
ls -ld /docker/karakeep/data /docker/karakeep/meilisearch
SH
then
  echo "dirs: ok"
else
  echo "dirs: FAILED"; exit 1
fi

echo "== 2. Ollama: gemma3:4b"
# Idempotent: a pull of a model that's already there only checks its manifest.
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
docker exec ollama ollama pull gemma3:4b >/dev/null 2>&1
docker exec ollama ollama list | grep -E '^(NAME|gemma3:4b)'
SH
then
  echo "ollama: gemma3:4b ok"
else
  echo "ollama: pull FAILED (Karakeep still works; tagging jobs fail until the model is there)"
fi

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

def env_of(stack):
    env = komodo("read", "GetStack", {"stack": stack})["config"].get("environment", "")
    return dict(l.split("=", 1) for l in env.splitlines() if "=" in l and not l.lstrip().startswith("#"))

ok = True
NAME, SERVER, RUN_DIR = "karakeep", "docker-prod", "docker-compose/karakeep"
PRE = "sh ../../scripts/pre-deploy-backup.sh karakeep"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
# DOMAIN: the one Traefik serves (its certificate covers *.$DOMAIN). Never printed.
domain = env_of("traefik").get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack's env; nothing changed in Komodo or DNS")

for ip, tok in (("192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
                ("192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])):
    for zone, label in (("homelab.lan", "karakeep.homelab.lan"), (domain, "karakeep.$DOMAIN")):
        q = urllib.parse.urlencode({"token": tok, "zone": zone, "domain": f"karakeep.{zone}", "type": "A",
                                    "ipAddress": "192.168.1.224", "ttl": 3600, "overwrite": "true"})
        try:
            st = call(f"http://{ip}:5380/api/zones/records/add?{q}").get("status")
        except Exception as e:
            st = f"error ({e.__class__.__name__})"
        print(f"technitium {ip}: {label} -> 192.168.1.224: {st}")
        # LAN and the agents box resolve through docker-tower: that one must succeed. docker-prod's
        # instance (tailnet DNS) only warns.
        if ip == "192.168.1.248":
            ok &= st == "ok"
        elif st != "ok":
            print("  WARNING: record missing on 192.168.1.224 (tailnet clients won't resolve it locally)")

if NAME in stacks:
    print("komodo: stack 'karakeep' already exists; config and secrets left as they are")
else:
    servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": (f"DOMAIN={domain}\nNEXTAUTH_SECRET={secrets.token_hex(32)}\n"
                              f"MEILI_MASTER_KEY={secrets.token_hex(32)}\n"),
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    got = komodo("read", "GetStack", {"stack": NAME})["config"]
    good = (got.get("run_directory") == RUN_DIR and (got.get("pre_deploy") or {}).get("command") == PRE
            and "NEXTAUTH_SECRET=" in got.get("environment", "")
            and "MEILI_MASTER_KEY=" in got.get("environment", ""))
    print(f"komodo: stack 'karakeep' created: {'ok' if good else 'FAILED (config reads back different)'}")
    if not good:
        sys.exit(1)

uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(240):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
print(f"komodo: deploy karakeep: {'ok' if u.get('success') else 'FAILED'}")
# Failed stages: name and error tail only, every stack env value redacted (results are agent-readable)
vals = [v.strip() for v in env_of(NAME).values() if len(v.strip()) >= 4]
for log in u.get("logs", []):
    if not log.get("success"):
        err = (log.get("stderr") or "")[-1500:]
        for v in vals:
            err = err.replace(v, "<redacted>")
        print(f"  stage {log.get('stage')}: {err}")
ok &= bool(u.get("success"))

# Hand the domain to step 5 through a root-only file (not argv, not output)
fd = os.open("/tmp/karakeep-domain", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, domain.encode()); os.close(fd)
sys.exit(0 if ok else 1)
PY

echo "== 5. Up?"
PVE 'pct exec 101 -- docker ps --filter name=karakeep --format "{{.Names}}: {{.Status}}"'
# Inside the container (no domain involved, nothing secret printed)
PVE 'pct exec 101 -- sh -s' <<'SH'
for i in $(seq 1 60); do
  if docker exec karakeep-web curl -fsS -o /dev/null http://127.0.0.1:3000/api/health 2>/dev/null; then
    echo "karakeep /api/health (container): ok"; exit 0
  fi
  sleep 5
done
echo "karakeep /api/health (container): not ok after 5 min (check: docker logs karakeep-web)"
SH
# Through Traefik on docker-prod (the route LAN/tailnet clients take), never out through Cloudflare.
# The domain isn't printed.
D=$(cat /tmp/karakeep-domain 2>/dev/null); rm -f /tmp/karakeep-domain
if [ -n "$D" ] && curl -4 -fsS --max-time 20 --resolve "karakeep.$D:443:192.168.1.224" -o /dev/null \
     "https://karakeep.$D/api/health"; then
  echo "karakeep /api/health (through Traefik): ok"
else
  echo "karakeep /api/health (through Traefik): FAILED (router or DNS; the app itself may be fine)"
  exit 1
fi
echo "Next: sign up at https://karakeep.\$DOMAIN now (the first account is the admin), check that"
echo "Admin > Users lists only you, then ask for the PR that sets DISABLE_SIGNUPS=true."
