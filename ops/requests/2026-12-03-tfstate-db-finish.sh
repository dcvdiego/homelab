# Finish ops/requests/2026-12-02-tfstate-db.sh (run 47079204415). That run made /docker/tfstate/db (70:70,
# empty), installed db-dumps.sh and created the Komodo stack "tfstate", then stopped: its config read-back
# check failed (the same check failed for windmill on 2026-11-25, run 45658103634, and the cause was never
# pinned down). The stack was never deployed, so no database exists yet.
#
# 1. Read the stack and report, per field, whether it matches: run_directory and pre_deploy (values shown,
#    they aren't secret) and TFSTATE_DB_PASSWORD (present or not; only env *key names* are printed).
# 2. Fix what differs with UpdateStack. A missing password is generated only while /docker/tfstate/db is
#    still empty (a new one would not match an initialised cluster).
# 3. Deploy, then pg_isready inside the container and the port from pvehost.
#
# Undo: as in 2026-12-02-tfstate-db.sh (Komodo -> Stacks -> tfstate -> Destroy, delete; CT 101 rm -r /docker/tfstate).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

if PVE 'pct exec 101 -- sh -c "[ -z \"\$(ls -A /docker/tfstate/db)\" ]"'; then
  export DB_EMPTY=1; echo "data dir: empty (no cluster yet)"
else
  export DB_EMPTY=0; echo "data dir: has a cluster"
fi

echo "== 1+2. Komodo stack config"
python3 - <<'PY' || exit 1
import json, os, secrets, sys, time, urllib.request

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

NAME, RUN_DIR = "tfstate", "docker-compose/tfstate"
PRE = "sh ../../scripts/pre-deploy-backup.sh tfstate"

stack = komodo("read", "GetStack", {"stack": NAME})
cfg = stack.get("config") or {}
env = cfg.get("environment")
env_lines = env.splitlines() if isinstance(env, str) else []
keys = [l.split("=", 1)[0].strip() for l in env_lines if "=" in l and not l.lstrip().startswith("#")]
pw = next((l.split("=", 1)[1].strip() for l in env_lines if l.strip().startswith("TFSTATE_DB_PASSWORD=")), "")

run_dir = cfg.get("run_directory")
pre = (cfg.get("pre_deploy") or {}).get("command") if isinstance(cfg.get("pre_deploy"), dict) else cfg.get("pre_deploy")
print(f"run_directory: {run_dir!r} -> {'ok' if run_dir == RUN_DIR else 'DIFFERS'}")
print(f"pre_deploy.command: {pre!r} -> {'ok' if pre == PRE else 'DIFFERS'}")
print(f"environment: type {type(env).__name__}, keys {keys}, TFSTATE_DB_PASSWORD {'set' if pw else 'MISSING'}")
print(f"config keys returned: {sorted(cfg)}")

update = {}
if run_dir != RUN_DIR:
    update["run_directory"] = RUN_DIR
if pre != PRE:
    update["pre_deploy"] = {"path": "", "command": PRE}
if not pw:
    if os.environ["DB_EMPTY"] != "1":
        sys.exit("password missing but the data dir already has a cluster: set TFSTATE_DB_PASSWORD by hand in the Komodo UI")
    update["environment"] = f"TFSTATE_DB_PASSWORD={secrets.token_hex(24)}\n"
if update:
    sid = stack.get("_id") or NAME
    sid = sid.get("$oid", NAME) if isinstance(sid, dict) else sid
    komodo("write", "UpdateStack", {"id": sid, "config": update})
    print(f"updated: {sorted(update)}")
    cfg = komodo("read", "GetStack", {"stack": NAME}).get("config") or {}
    e = cfg.get("environment") if isinstance(cfg.get("environment"), str) else ""
    print(f"after update: run_directory ok={cfg.get('run_directory') == RUN_DIR}, "
          f"pre_deploy ok={(cfg.get('pre_deploy') or {}).get('command') == PRE}, "
          f"password set={'TFSTATE_DB_PASSWORD=' in e}")
else:
    print("nothing to update")

uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(120):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
print(f"komodo: deploy tfstate: {'ok' if u.get('success') else 'FAILED'}")
if not u.get("success"):
    for log in u.get("logs", []):
        if not log.get("success", True):
            print(f"  failed stage: {log.get('stage')}")   # stage names only: logs could echo the env
    sys.exit(1)
PY

echo "== 3. Check"
ok=0
for _ in $(seq 1 24); do
  if PVE 'pct exec 101 -- docker exec tfstate-db pg_isready -U postgres -d tfstate' >/dev/null 2>&1; then ok=1; break; fi
  sleep 5
done
[ "$ok" = 1 ] && echo "pg_isready: ok" || { echo "pg_isready: FAILED after 2 min"; PVE 'pct exec 101 -- docker ps -a --filter name=tfstate --format "{{.Names}}: {{.Status}}"'; exit 1; }
PVE 'timeout 5 bash -c "exec 3<>/dev/tcp/192.168.1.224/5434"' \
  && echo "192.168.1.224:5434 from pvehost: open" || { echo "192.168.1.224:5434 from pvehost: FAILED"; exit 1; }
PVE 'pct exec 101 -- ls -ldn /docker/tfstate/db'
