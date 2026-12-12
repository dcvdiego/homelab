# tfstate (docker-compose/tfstate) on docker-prod: Postgres for Terraform's pg state backend (docs/terraform.md).
#
# 1. CT 101: /docker/tfstate/db (70:70 = postgres in the alpine image, 700). Install this commit's scripts/db-dumps.sh (adds tfstate-db to
#    the nightly dumps); the current one is kept as /docker/scripts/db-dumps.sh.bak-2026-12-02.
# 2. Komodo: stack "tfstate" on docker-prod from git (docker-compose/tfstate, Pre Deploy =
#    scripts/pre-deploy-backup.sh tfstate), env TFSTATE_DB_PASSWORD (generated here, never printed; the owner
#    reads it in the Komodo UI for PGPASSWORD). An existing stack is left alone (a new password would not
#    match the initialised cluster). Deploy.
# 3. Check: pg_isready inside the container, and the port answers on 192.168.1.224:5434 from the host.
# No DNS, tunnel or Traefik route: Terraform connects over the LAN only.
#
# Undo: Komodo -> Stacks -> tfstate -> Destroy, delete the stack; CT 101 `rm -r /docker/tfstate` and
# `mv /docker/scripts/db-dumps.sh.bak-2026-12-02 /docker/scripts/db-dumps.sh`.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. CT 101: directory, db-dumps.sh"
if PVE 'pct exec 101 -- sh -c "set -e; mkdir -p /docker/tfstate/db; chmod 700 /docker/tfstate
        chown 70:70 /docker/tfstate/db; chmod 700 /docker/tfstate/db; ls -ldn /docker/tfstate/db"'; then
  echo "dirs: ok"
else
  echo "dirs: FAILED"; exit 1
fi
if PVE 'set -e; umask 077; cat > /root/db-dumps.sh' < scripts/db-dumps.sh \
   && PVE 'set -e
           pct exec 101 -- sh -c "[ -e /docker/scripts/db-dumps.sh.bak-2026-12-02 ] || cp -p /docker/scripts/db-dumps.sh /docker/scripts/db-dumps.sh.bak-2026-12-02"
           pct push 101 /root/db-dumps.sh /docker/scripts/db-dumps.sh.new --perms 700 --user 0 --group 0
           rm -f /root/db-dumps.sh
           pct exec 101 -- bash -n /docker/scripts/db-dumps.sh.new
           pct exec 101 -- mv /docker/scripts/db-dumps.sh.new /docker/scripts/db-dumps.sh'; then
  echo "db-dumps.sh: installed (tfstate-db added)"
else
  echo "db-dumps.sh: FAILED (previous script left in place)"; exit 1
fi

echo "== 2. Komodo stack, deploy"
python3 - <<'PY' || exit 1
import json, os, secrets, sys, time, urllib.request

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

NAME, SERVER, RUN_DIR = "tfstate", "docker-prod", "docker-compose/tfstate"
PRE = "sh ../../scripts/pre-deploy-backup.sh tfstate"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
if NAME in stacks:
    print("komodo: stack 'tfstate' already exists; config and DB password left as they are")
else:
    servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": f"TFSTATE_DB_PASSWORD={secrets.token_hex(24)}\n",
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    got = komodo("read", "GetStack", {"stack": NAME})["config"]
    good = (got.get("run_directory") == RUN_DIR and (got.get("pre_deploy") or {}).get("command") == PRE
            and "TFSTATE_DB_PASSWORD=" in got.get("environment", ""))
    print(f"komodo: stack 'tfstate' created: {'ok' if good else 'FAILED (config reads back different)'}")
    if not good:
        sys.exit(1)

uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(120):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
print(f"komodo: deploy tfstate: {'ok' if u.get('success') else 'FAILED'}")
if not u.get("success"):
    # Stage names only: the logs could echo the stack env
    for log in u.get("logs", []):
        if not log.get("success", True):
            print(f"  failed stage: {log.get('stage')}")
    sys.exit(1)
PY

echo "== 3. Check"
ok=0
for _ in $(seq 1 24); do
  if PVE 'pct exec 101 -- docker exec tfstate-db pg_isready -U postgres -d tfstate' >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
[ "$ok" = 1 ] && echo "pg_isready: ok" || { echo "pg_isready: FAILED after 2 min"; exit 1; }
if PVE 'timeout 5 bash -c "exec 3<>/dev/tcp/192.168.1.224/5434"'; then
  echo "192.168.1.224:5434 from pvehost: open"
else
  echo "192.168.1.224:5434 from pvehost: FAILED"; exit 1
fi
