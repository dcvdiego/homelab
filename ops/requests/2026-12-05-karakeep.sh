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
#    NEXTAUTH_SECRET and MEILI_MASTER_KEY (generated here, never printed), KARAKEEP_DISABLE_SIGNUPS=false
#    (only until step 6). An existing stack is left alone (new secrets would log everyone out and lock
#    Meilisearch's existing index). Deploy.
# 5. Health: inside the container, then through Traefik (the route LAN/tailnet clients take).
# 6. Owner account: Karakeep makes the first signup the admin and has no "first user only" mode, so
#    this request signs the owner up itself, seconds after the deploy: email = the Zulip stack's
#    ZULIP_ADMIN_EMAIL (never printed), name "Owner", a random password saved first in CT 101
#    /root/karakeep-initial-password (mode 600, never printed). Change both in Karakeep after signing in.
# 7. Close signups: KARAKEEP_DISABLE_SIGNUPS=true in the stack env, redeploy, check the container sees it.
#    Steps 6-7 run only while the env still says false, so a re-run changes nothing.
#
# Undo: Komodo -> Stacks -> karakeep -> Destroy, delete the stack; CT 101 `rm -r /docker/karakeep
# /root/karakeep-initial-password`; `docker exec ollama ollama rm gemma3:4b`; delete both records on
# both Technitium instances (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077

# Komodo helpers shared by the Python steps (root-only file, removed on exit)
cat > /tmp/kk-komodo.py <<'PY'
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

def deploy(name):
    uid = komodo("execute", "DeployStack", {"stack": name}, timeout=300)["_id"]["$oid"]
    u = {}
    for _ in range(240):
        u = komodo("read", "GetUpdate", {"id": uid})
        if u.get("status") == "Complete":
            break
        time.sleep(5)
    print(f"komodo: deploy {name}: {'ok' if u.get('success') else 'FAILED'}")
    # Failed stages: name and error tail only, every stack env value redacted (results are agent-readable)
    vals = [v.strip() for v in env_of(name).values() if len(v.strip()) >= 4]
    for log in u.get("logs", []):
        if not log.get("success"):
            err = (log.get("stderr") or "")[-1500:]
            for v in vals:
                err = err.replace(v, "<redacted>")
            print(f"  stage {log.get('stage')}: {err}")
    return bool(u.get("success"))

def secret_file(path, value):
    # root-only file for the bash steps: never argv, never output
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, value.encode()); os.close(fd)
PY

# close_signups: KARAKEEP_DISABLE_SIGNUPS=true in the stack env, redeploy, check the container sees it.
# Step 7 calls it, and so does the EXIT trap whenever the request stops after the deploy with signups
# still open (DNS, health check, or owner account failing): Karakeep must never stay up with signups
# open, since the first account to sign up becomes the admin.
CLOSED=no
close_signups() {
  python3 - <<'PY' || return 1
exec(open("/tmp/kk-komodo.py").read())
NAME = "karakeep"
stack = komodo("read", "GetStack", {"stack": NAME})
sid = stack.get("_id") or NAME
sid = sid.get("$oid", NAME) if isinstance(sid, dict) else sid
lines = stack["config"].get("environment", "").splitlines()
new = "\n".join("KARAKEEP_DISABLE_SIGNUPS=true" if l.startswith("KARAKEEP_DISABLE_SIGNUPS=") else l
                for l in lines) + "\n"
komodo("write", "UpdateStack", {"id": sid, "config": {"environment": new}})
if env_of(NAME).get("KARAKEEP_DISABLE_SIGNUPS", "").strip() != "true":
    sys.exit("komodo: env did not take KARAKEEP_DISABLE_SIGNUPS=true; signups still OPEN")
print("komodo: KARAKEEP_DISABLE_SIGNUPS=true")
sys.exit(0 if deploy(NAME) else 1)
PY
  if [ "$(PVE 'pct exec 101 -- docker exec karakeep-web printenv DISABLE_SIGNUPS' 2>/dev/null)" = true ]; then
    CLOSED=yes
    echo "signups: closed (karakeep-web sees DISABLE_SIGNUPS=true)"
  else
    echo "signups: container does not show DISABLE_SIGNUPS=true; check the deploy above"
    return 1
  fi
}

on_exit() {
  rc=$?
  if [ -e /tmp/karakeep-open ] && [ "$CLOSED" != yes ]; then
    echo "== Closing signups on the way out (an earlier step failed)"
    close_signups || echo "signups still OPEN: set KARAKEEP_DISABLE_SIGNUPS=true in Komodo and redeploy NOW"
  fi
  rm -f /tmp/karakeep-domain /tmp/karakeep-open /tmp/karakeep-owner /tmp/kk-body /tmp/kk-resp /tmp/kk-komodo.py
  exit "$rc"
}
trap on_exit EXIT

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
exec(open("/tmp/kk-komodo.py").read())
ok = True
NAME, SERVER, RUN_DIR = "karakeep", "docker-prod", "docker-compose/karakeep"
PRE = "sh ../../scripts/pre-deploy-backup.sh karakeep"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
# DOMAIN: the one Traefik serves (its certificate covers *.$DOMAIN). Never printed.
domain = env_of("traefik").get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack env; nothing changed in Komodo or DNS")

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
        # LAN and the agents box resolve through docker-tower: that one must succeed. docker-prod
        # instance (tailnet DNS) only warns.
        if ip == "192.168.1.248":
            ok &= st == "ok"
        elif st != "ok":
            print("  WARNING: record missing on 192.168.1.224 (tailnet clients will not resolve it locally)")

if NAME in stacks:
    print("komodo: stack karakeep already exists; config and secrets left as they are")
else:
    servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": (f"DOMAIN={domain}\nNEXTAUTH_SECRET={secrets.token_hex(32)}\n"
                              f"MEILI_MASTER_KEY={secrets.token_hex(32)}\nKARAKEEP_DISABLE_SIGNUPS=false\n"),
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    got = komodo("read", "GetStack", {"stack": NAME})["config"]
    good = (got.get("run_directory") == RUN_DIR and (got.get("pre_deploy") or {}).get("command") == PRE
            and all(k + "=" in got.get("environment", "")
                    for k in ("NEXTAUTH_SECRET", "MEILI_MASTER_KEY", "KARAKEEP_DISABLE_SIGNUPS")))
    print(f"komodo: stack karakeep created: {'ok' if good else 'FAILED (config reads back different)'}")
    if not good:
        sys.exit(1)

ok &= deploy(NAME)
secret_file("/tmp/karakeep-domain", domain)
# Steps 6-7 only while signups are still open (first run, or a run that stopped before closing them)
if env_of(NAME).get("KARAKEEP_DISABLE_SIGNUPS", "true").strip() == "false":
    secret_file("/tmp/karakeep-open", "1")
    owner = env_of("zulip").get("ZULIP_ADMIN_EMAIL", "").strip() if "zulip" in stacks else ""
    if owner:
        secret_file("/tmp/karakeep-owner", owner)
    else:
        print("owner email: ZULIP_ADMIN_EMAIL not found in the zulip stack env")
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
# Through Traefik on docker-prod, never out through Cloudflare. The domain isn't printed.
D=$(cat /tmp/karakeep-domain 2>/dev/null)
K="https://karakeep.$D"
CURL() { curl -4 -sS --max-time 20 --resolve "karakeep.$D:443:192.168.1.224" "$@"; }
if [ -n "$D" ] && CURL -f -o /dev/null "$K/api/health"; then
  echo "karakeep /api/health (through Traefik): ok"
else
  echo "karakeep /api/health (through Traefik): FAILED (router or DNS; the app itself may be fine)"
  exit 1
fi

if [ ! -e /tmp/karakeep-open ]; then
  echo "== 6+7. Owner account, close signups: skipped (signups already closed)"
  exit 0
fi

# Step 6 never leaves signups open: whatever happens here, step 7 closes them. If the account
# wasn't created, the owner opens them again on purpose (docs/karakeep.md, "Accounts").
OWNER=failed
echo "== 6. Owner account"
if [ ! -s /tmp/karakeep-owner ]; then
  echo "owner: no ZULIP_ADMIN_EMAIL in the zulip stack env; account not created"
else
  PW=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
  # Saved in CT 101 first, so an account is never created with a password nobody has
  # pct push options per the Proxmox man page: --perms, --user, --group. The copy on pvehost is
  # removed whether or not the push worked.
  if ! printf '%s\n' "$PW" | PVE 'umask 077; cat > /root/kk-pw || exit 1
         pct push 101 /root/kk-pw /root/karakeep-initial-password --perms 600 --user 0 --group 0; rc=$?
         rm -f /root/kk-pw; exit $rc'; then
    echo "owner: could not save a password in CT 101; account not created"
  else
    # Password through stdin (printf is a builtin: never in any process's argv), body to a root-only file
    printf '%s' "$PW" | python3 -c '
import json, sys
email = open("/tmp/karakeep-owner").read().strip()
with open("/tmp/kk-body", "w") as f:
    json.dump({"email": email, "password": sys.stdin.read(), "name": "Owner"}, f)
'
    # Better Auth checks Origin against NEXTAUTH_URL. Response not printed.
    code=$(CURL -o /tmp/kk-resp -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
             -H "Origin: $K" --data-binary @/tmp/kk-body "$K/api/auth/sign-up/email")
    role=$(python3 -c 'import json; print(json.load(open("/tmp/kk-resp")).get("user", {}).get("role", ""))' 2>/dev/null)
    rm -f /tmp/kk-body /tmp/kk-resp
    if [ "$code" = 200 ] && [ "$role" = admin ]; then
      OWNER=created
      echo "owner: account created as admin (email = Zulip admin email); password in CT 101 /root/karakeep-initial-password"
    elif [ "$code" = 422 ] || [ "$code" = 400 ]; then
      OWNER=exists
      PVE 'pct exec 101 -- rm -f /root/karakeep-initial-password'
      echo "owner: signup refused with HTTP $code (account most likely exists from an earlier run)"
    else
      PVE 'pct exec 101 -- rm -f /root/karakeep-initial-password'
      echo "owner: signup FAILED (HTTP $code, role '$role'); account not created"
    fi
  fi
fi
unset PW

echo "== 7. Close signups"
close_signups || exit 1
if [ "$OWNER" = failed ]; then
  echo "Signups are closed, but no owner account was created (see step 6). To make it yourself:"
  echo "Komodo: KARAKEEP_DISABLE_SIGNUPS=false, deploy, sign up at once, set it back to true, deploy."
  exit 1
fi
echo "Next: sign in at https://karakeep.\$DOMAIN with the Zulip admin email and the password from"
echo "CT 101 /root/karakeep-initial-password, change the password and name, then delete that file."
