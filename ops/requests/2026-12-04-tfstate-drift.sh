# Nightly Terraform drift check: credentials for the tfstate stack's "drift" service (docker-compose/tfstate/drift.sh).
#
# The apply job's redeploy step has already started tfstate-drift from this commit; without credentials it
# only logs "not configured". This request:
# 1. Reads which of DRIFT_PVE_TOKEN / DRIFT_NTFY_TOKEN the Komodo stack env already has (key names only).
# 2. ntfy (CT 101): user "tfstate-drift", write-only on topic "homelab", a bearer token.
# 3. pvehost: token terraform@pve!drift with --privsep 1 and PVEAuditor on the *token*, so it stays read-only
#    even when the terraform@pve user gets a write role (phase 2). An existing token whose secret isn't in
#    the stack env is replaced (Proxmox can't show a secret again).
# 4. Merges the two values into the tfstate stack env (other lines kept), redeploys, checks the keys.
#    Secrets go pvehost -> this job -> Komodo; not in the job log and not on argv. They do cross the
#    Warpgate SSH channel, so the session recording on CT 106 holds them (as for every earlier token request).
# 5. From inside tfstate-drift: a test notification, then one check now (expected: no drift).
#
# Re-run (run 47408608721 died in step 3 on the runner's Python 3.10: backslash in an f-string): Actions ->
# apply -> Run workflow, request = this file. Steps 2 and 3 replace the tokens the failed run left behind.
#
# Undo: delete DRIFT_PVE_TOKEN and DRIFT_NTFY_TOKEN from the stack env in Komodo and redeploy (the check then
# skips); on pvehost `pveum user token remove terraform@pve drift`; CT 101
# `docker exec ntfy ntfy user del tfstate-drift`. To drop the service, remove it from the compose file.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

# komodo_env: prints the names of the non-empty DRIFT_* keys in the tfstate stack env
komodo_env() {
  python3 - <<'PY'
import json, os, urllib.request
req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/read/GetStack", json.dumps({"stack": "tfstate"}).encode(),
                             {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                              "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
env = json.loads(urllib.request.urlopen(req, timeout=60).read())["config"].get("environment") or ""
keys = [l.split("=", 1)[0].strip() for l in env.splitlines() if "=" in l and l.split("=", 1)[1].strip()]
print(" ".join(k for k in keys if k.startswith("DRIFT_")))
PY
}

echo "== 1. Stack env"
have=$(komodo_env) || { echo "komodo: could not read the tfstate stack"; exit 1; }
echo "already set: ${have:-none}"

NTFY_TOK=""
case " $have " in
  *" DRIFT_NTFY_TOKEN "*) echo "== 2. ntfy: token already in the stack env, kept" ;;
  *)
    echo "== 2. ntfy user tfstate-drift"
    # Progress on stderr (lands in this log); the token alone on stdout, captured, never printed
    NTFY_TOK=$(PVE 'sh -s' <<'SH'
set -eu
if pct exec 101 -- docker exec ntfy ntfy user list 2>&1 | grep -q '^user tfstate-drift '; then
  echo "kept: ntfy user tfstate-drift exists" >&2
else
  # -e NAME without a value: docker takes it from its own env, so the password isn't on any argv
  pct exec 101 -- sh -c 'NTFY_PASSWORD="$(head -c 24 /dev/urandom | base64)" docker exec -e NTFY_PASSWORD ntfy ntfy user add tfstate-drift >/dev/null'
  echo "added: ntfy user tfstate-drift" >&2
fi
pct exec 101 -- docker exec ntfy ntfy access tfstate-drift homelab wo >/dev/null
echo "access: tfstate-drift write-only on homelab" >&2
# Tokens from an earlier run whose value never reached the stack env (only that case gets here)
for t in $(pct exec 101 -- docker exec ntfy ntfy token list tfstate-drift 2>&1 | grep -oE 'tk_[A-Za-z0-9]+'); do
  pct exec 101 -- docker exec ntfy ntfy token remove tfstate-drift "$t" >/dev/null 2>&1 && echo "removed: an earlier unused token" >&2
done
pct exec 101 -- docker exec ntfy ntfy token add tfstate-drift 2>&1 | grep -oE 'tk_[A-Za-z0-9]+' | head -n 1
SH
)
    [ -n "$NTFY_TOK" ] || { echo "ntfy token add: no token returned"; exit 1; }
    echo "token: issued"
    ;;
esac

PVE_TOK=""
case " $have " in
  *" DRIFT_PVE_TOKEN "*) echo "== 3. PVE: token already in the stack env, kept" ;;
  *)
    echo "== 3. PVE token terraform@pve!drift (privsep, PVEAuditor on the token)"
    PVE 'pveum user token remove terraform@pve drift >/dev/null 2>&1 && echo "removed: previous drift token (secret unknown)" || true'
    json=$(PVE 'pveum user token add terraform@pve drift --privsep 1 --comment "nightly drift check (tfstate stack)" --output-format json') \
      || { echo "pveum token add: FAILED"; exit 1; }
    PVE_TOK=$(printf '%s' "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["full-tokenid"] + "=" + d["value"])') \
      || { echo "pveum token add: unexpected output"; exit 1; }
    unset json
    PVE "pveum acl modify / --tokens 'terraform@pve!drift' --roles PVEAuditor" || { echo "token ACL: FAILED"; exit 1; }
    echo "token: created; its effective permissions on /vms/101:"
    PVE "pveum user token permissions terraform@pve drift --path /vms/101 --output-format json" \
      | python3 -c 'import json,sys; d=json.load(sys.stdin); print("  " + ", ".join(sorted(next(iter(d.values()), {}))))'
    ;;
esac

echo "== 4. Stack env, redeploy"
NEW_NTFY="$NTFY_TOK" NEW_PVE="$PVE_TOK" python3 - <<'PY' || exit 1
import json, os, sys, time, urllib.request

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

new = {k: v for k, v in (("DRIFT_NTFY_TOKEN", os.environ["NEW_NTFY"]), ("DRIFT_PVE_TOKEN", os.environ["NEW_PVE"])) if v}
stack = komodo("read", "GetStack", {"stack": "tfstate"})
if new:
    lines, seen = [], set()
    for l in (stack["config"].get("environment") or "").splitlines():
        k = l.split("=", 1)[0].strip()
        if "=" in l and k in new:
            lines.append(f"{k}={new[k]}"); seen.add(k)
        else:
            lines.append(l)
    lines += [f"{k}={v}" for k, v in new.items() if k not in seen]
    sid = stack.get("_id") or "tfstate"
    sid = sid.get("$oid", "tfstate") if isinstance(sid, dict) else sid
    komodo("write", "UpdateStack", {"id": sid, "config": {"environment": "\n".join(lines) + "\n"}})
    print(f"env: set {sorted(new)}")
env = komodo("read", "GetStack", {"stack": "tfstate"})["config"].get("environment") or ""
present = {l.split("=", 1)[0].strip() for l in env.splitlines() if "=" in l and l.split("=", 1)[1].strip()}
missing = [k for k in ("TFSTATE_DB_PASSWORD", "DRIFT_PVE_TOKEN", "DRIFT_NTFY_TOKEN") if k not in present]
print(f"env read-back: {'ok' if not missing else 'MISSING ' + ', '.join(missing)}")
if missing:
    sys.exit(1)

uid = komodo("execute", "DeployStack", {"stack": "tfstate"}, timeout=300)["_id"]["$oid"]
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

echo "== 5. First check"
up=no
for _ in $(seq 1 24); do
  [ "$(PVE "pct exec 101 -- docker inspect -f '{{.State.Running}}' tfstate-drift" 2>/dev/null)" = true ] && { up=yes; break; }
  sleep 5
done
[ "$up" = yes ] || { echo "tfstate-drift: not running"; PVE 'pct exec 101 -- docker ps -a --filter name=tfstate --format "{{.Names}}: {{.Status}}"'; exit 1; }
if PVE 'pct exec 101 -- docker exec tfstate-drift sh /drift/drift.sh notify-test'; then
  echo "ntfy: test notification accepted (200; check the phone)"
else
  echo "ntfy: test notification FAILED (see the line above; drift alerts would not arrive)"; exit 1
fi
PVE 'pct exec 101 -- docker exec tfstate-drift sh /drift/drift.sh once' > /tmp/drift-first.log 2>&1
rc=$?
grep -E 'drift: |^Plan:|No changes|Error' /tmp/drift-first.log | head -n 20
rm -f /tmp/drift-first.log
case $rc in
  0) echo "first check: no drift" ;;
  2) echo "first check: DRIFT (ntfy sent; full plan: docker exec tfstate-drift cat /tmp/drift/plan.log). Setup itself is done." ;;
  *) echo "first check: FAILED (exit $rc)"; exit 1 ;;
esac
