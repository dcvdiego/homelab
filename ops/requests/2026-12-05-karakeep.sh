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
#    NEXTAUTH_SECRET and MEILI_MASTER_KEY (generated here, never printed), KARAKEEP_DISABLE_SIGNUPS=true.
#    An existing stack's config is left alone (new secrets would log everyone out and lock
#    Meilisearch's existing index). Deploy, with signups closed.
# 5. Health: inside the container, then through Traefik (the route LAN/tailnet clients take); and from
#    the internet the hostname must land on Cloudflare Access, or the request stops.
# 6. Owner account, while CT 101 /docker/karakeep/.owner-pending exists (written in step 1 when
#    Karakeep has no database yet, removed once the owner account exists): a re-run finishes a setup
#    whose first run failed anywhere, and never touches a Karakeep that already has its owner. Karakeep makes the first signup the admin and
#    has no "first user only" mode, so this request signs the owner up itself: email = the Zulip
#    stack's ZULIP_ADMIN_EMAIL (never printed), name "Owner", a random password saved first in CT 101
#    /root/karakeep-initial-password (mode 600, never printed). Only once both are in hand are signups
#    opened (KARAKEEP_DISABLE_SIGNUPS=false + redeploy), and in the same redeploy Karakeep leaves
#    Traefik (KARAKEEP_TRAEFIK=false): no route from the LAN/tailnet while they're open. The signup
#    runs from inside the container.
# 7. Close signups and bring the Traefik route back (redeploy, check the container sees it). The EXIT
#    trap does the same if anything fails while they're open; if even that fails, Karakeep is left
#    without a route, so still unreachable. Then sign in as the owner and list the accounts.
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

def unquote(v):
    # Komodo keeps env values as typed: the traefik stack has DOMAIN='…' (quotes and all), which made
    # the Windmill request's $DOMAIN records fail (2026-11-25-windmill-fixup.sh)
    v = v.strip()
    return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v


def env_of(stack):
    env = komodo("read", "GetStack", {"stack": stack})["config"].get("environment", "")
    return {k.strip(): unquote(v) for k, v in (l.split("=", 1) for l in env.splitlines()
                                               if "=" in l and not l.lstrip().startswith("#"))}

PENDING = "/tmp/kk-pending"  # id of a deploy that was still running when we stopped waiting


def wait_update(uid, rounds=240):
    u = {}
    for _ in range(rounds):
        u = komodo("read", "GetUpdate", {"id": uid})
        if u.get("status") == "Complete":
            break
        time.sleep(5)
    return u


def deploy(name):
    # Never two deploys of the stack at once: one this request left running (timed out) is waited for
    # first, so a later deploy (e.g. the one closing signups) is always the last to land.
    if os.path.exists(PENDING):
        prev = open(PENDING).read().strip()
        print(f"komodo: waiting for the earlier deploy {prev} to finish first")
        try:
            done = wait_update(prev).get("status") == "Complete"
        except Exception:  # Komodo doesn't know that id (any more): nothing to wait for
            done = True
        if not done:
            print(f"komodo: earlier deploy {prev} STILL RUNNING; not starting another. Check Komodo -> Updates")
            return False
        os.remove(PENDING)
    uid = komodo("execute", "DeployStack", {"stack": name}, timeout=300)["_id"]["$oid"]
    # Recorded before waiting, cleared only once Komodo says it's complete: if the wait itself fails
    # (Komodo restarting, a timeout), the next deploy still knows this one may be running.
    secret_file(PENDING, uid)
    u = wait_update(uid)
    if u.get("status") == "Complete":
        os.remove(PENDING)
    if u.get("status") != "Complete":
        # Not a failure: Komodo is still at it (first pulls, the pre-deploy backup). Say so, so nobody
        # "fixes" a deploy that is about to finish. Counted as not ok for this run.
        print(f"komodo: deploy {name}: STILL RUNNING after 20 min (update {uid}); check Komodo -> Updates"
              " before re-running")
        return False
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

def set_signups(name, disabled):
    # Signups and Traefik flip together: KARAKEEP_DISABLE_SIGNUPS=false always comes with
    # KARAKEEP_TRAEFIK=false (no route at all: nothing on the LAN/tailnet reaches Karakeep while
    # signups are open), and closing them brings the route back. Read back, redeploy.
    stack = komodo("read", "GetStack", {"stack": name})
    sid = stack.get("_id") or name
    sid = sid.get("$oid", name) if isinstance(sid, dict) else sid
    traefik = "true" if disabled == "true" else "false"
    want = [f"KARAKEEP_DISABLE_SIGNUPS={disabled}", f"KARAKEEP_TRAEFIK={traefik}"]
    lines = [l for l in stack["config"].get("environment", "").splitlines()
             if not l.startswith(("KARAKEEP_DISABLE_SIGNUPS=", "KARAKEEP_TRAEFIK="))]
    # The whole config as read, with only the environment changed: correct whether UpdateStack merges
    # (it does, per docs.rs komodo_client) or replaces, so server, repo, secrets and the pre-deploy
    # backup can't be lost (same pattern as 2026-11-17-komodo-repoint). Read back anyway below.
    config = dict(stack["config"], environment="\n".join(lines + want) + "\n")
    komodo("write", "UpdateStack", {"id": sid, "config": config})
    got = komodo("read", "GetStack", {"stack": name})["config"]
    if (got.get("pre_deploy") or {}).get("command") != (stack["config"].get("pre_deploy") or {}).get("command"):
        sys.exit("komodo: UpdateStack changed the pre-deploy command; stopping before any deploy")
    env = env_of(name)
    if env.get("KARAKEEP_DISABLE_SIGNUPS", "").strip() != disabled or env.get("KARAKEEP_TRAEFIK", "").strip() != traefik:
        sys.exit(f"komodo: env did not take {' '.join(want)}")
    print(f"komodo: {' '.join(want)}")
    return deploy(name)

def secret_file(path, value):
    # root-only file for the bash steps: never argv, never output
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, value.encode()); os.close(fd)
PY

# DISABLE_SIGNUPS as karakeep-web sees it: "true", something else (e.g. "false", "unset"), or "error"
# when CT 101 couldn't be asked (SSH/pct/docker failing, three tries), which callers never read as open.
container_signups() {
  local v
  for _ in 1 2 3; do
    if v=$(PVE 'pct exec 101 -- docker exec karakeep-web sh -c "printenv DISABLE_SIGNUPS || echo unset"' 2>/dev/null) \
       && [ -n "$v" ]; then
      echo "$v"; return
    fi
    sleep 5
  done
  echo error
}

# close_signups: signups closed + Traefik route back, redeploy, check the container sees it. Step 7
# calls it, and so does the EXIT trap whenever the request stops while signups are open. If closing
# fails, Karakeep stays out of Traefik (signups open but unreachable from the LAN/tailnet): safe.
OPEN=no
close_signups() {
  python3 - <<'PY' || return 1
exec(open("/tmp/kk-komodo.py").read())
sys.exit(0 if set_signups("karakeep", "true") else 1)
PY
  local seen
  seen=$(container_signups)
  if [ "$seen" = true ]; then
    OPEN=no
    echo "signups: closed (karakeep-web sees DISABLE_SIGNUPS=true)"
  elif [ "$seen" = error ]; then
    # The deploy above reported ok; only the check failed. Not redeploying again for that.
    OPEN=no
    echo "signups: closing deploy ok, but CT 101 didn't answer the check; look in Komodo that karakeep"
    echo "signups: runs with KARAKEEP_DISABLE_SIGNUPS=true, and (the account check didn't run) that"
    echo "signups: Admin -> Users lists only you"
    return 1
  else
    echo "signups: container does not show DISABLE_SIGNUPS=true; check the deploy above"
    return 1
  fi
}

on_exit() {
  rc=$?
  if [ "$OPEN" = yes ]; then
    echo "== Closing signups on the way out (an earlier step failed)"
    close_signups || echo "signups not confirmed closed. Karakeep has no Traefik route until a deploy with KARAKEEP_DISABLE_SIGNUPS=true and KARAKEEP_TRAEFIK=true finishes: if Komodo shows that deploy still running, wait for it; otherwise set both in Komodo and deploy"
  fi
  # Owner to-dos collected on the way (no secrets, no domain): repeated as the log's last lines
  if [ -s /tmp/kk-actions ]; then
    echo "== STILL TO DO BY HAND"
    sort -u /tmp/kk-actions
  fi
  # /tmp/kk-pending (a Komodo update id, not secret) is kept on purpose: a re-run waits for that deploy
  rm -f /tmp/kk-actions /tmp/karakeep-domain /tmp/karakeep-owner /tmp/kk-body /tmp/kk-resp /tmp/kk-jar /tmp/kk-komodo.py
  exit "$rc"
}
trap on_exit EXIT
rm -f /tmp/kk-actions  # to-dos from an earlier run are not this run's
# bash already runs the EXIT trap when SIGTERM/INT/HUP kill it (tested, foreground child or not);
# these only make the exit status say so. SIGKILL can't be caught by anything.
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

echo "== 1. CT 101: directories"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
mkdir -p /docker/karakeep/data /docker/karakeep/meilisearch
chmod 700 /docker/karakeep /docker/karakeep/data /docker/karakeep/meilisearch
# No database yet = Karakeep never ran = no accounts: the owner account is still to make (step 6),
# in this run or, if a later step fails, the next one. Set before anything is created or deployed.
if [ ! -e /docker/karakeep/data/db.db ]; then
  touch /docker/karakeep/.owner-pending
  echo "owner account: to be created (fresh Karakeep)"
fi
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

echo "== 3+4. DNS, Komodo stack, deploy (signups closed)"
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
        # Required on docker-tower (the LAN and the agents box resolve through it). docker-prod's instance
        # is the tailnet's DNS, which the phone app and browser extension need (through Cloudflare,
        # Access blocks the API), but its token in this repo's secrets is rejected ("invalid-token" in
        # every request so far): not blocking, but named, so it gets added by hand.
        if ip == "192.168.1.248":
            if st != "ok":
                print("  FAILED: LAN clients won't resolve it to Traefik")
            ok &= st == "ok"
        elif st != "ok":
            action = (f"ACTION: add {label} A 192.168.1.224 on docker-prod's Technitium by hand (tailnet clients:"
                      " phone app, browser extension, need it), and renew TECHNITIUM_PROD_TOKEN")
            print(f"  {action}")
            with open("/tmp/kk-actions", "a") as fh:
                fh.write(f"- {action}\n")

servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}


def config_problems(got):
    """Fields this request sets that don't read back as set: names, and the non-secret values seen."""
    want = {"run_directory": RUN_DIR, "repo": "dcvdiego/homelab", "branch": "main",
            "file_paths": ["docker-compose.yml"]}
    bad = [f"{k}={got.get(k)!r} (want {v!r})" for k, v in want.items() if got.get(k) != v]
    # Komodo stores the command with a trailing newline (seen in 2026-12-03-tfstate-db-finish's
    # report): that's what failed this check for windmill, tfstate and the first karakeep run
    if ((got.get("pre_deploy") or {}).get("command") or "").strip() != PRE:
        bad.append(f"pre_deploy.command={(got.get('pre_deploy') or {}).get('command')!r} (want {PRE!r})")
    if got.get("server_id") != servers.get(SERVER):
        names = [n for n, i in servers.items() if i == got.get("server_id")]
        bad.append(f"server_id is {names[0] if names else 'no known server'!r} (want {SERVER!r};"
                   f" id types: got {type(got.get('server_id')).__name__}, list {type(servers.get(SERVER)).__name__})")
    env = got.get("environment", "")
    bad += [f"environment lacks {k}" for k in ("DOMAIN", "NEXTAUTH_SECRET", "MEILI_MASTER_KEY", "KARAKEEP_DISABLE_SIGNUPS")
            if not any(l.startswith(k + "=") for l in env.splitlines())]
    return bad


if NAME in stacks:
    # Made by an earlier run: secrets and accounts are left as they are, but its config is checked
    # (an earlier run may have stopped right after creating it because of exactly this check)
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack karakeep already exists; config " + ("ok" if not bad else "DIFFERS:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying; fix those in Komodo -> Stacks -> karakeep -> Config (or delete the"
                 " stack, never deployed, and re-run)")
else:
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": (f"DOMAIN={domain}\nNEXTAUTH_SECRET={secrets.token_hex(32)}\n"
                              f"MEILI_MASTER_KEY={secrets.token_hex(32)}\nKARAKEEP_DISABLE_SIGNUPS=true\n"),
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    # Every field this request set reads back as set (so a field-name or id-format mismatch shows here,
    # before any deploy, not at deploy time), and what differs is named
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack karakeep created: " + ("ok" if not bad else "config reads back DIFFERENT:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying")

owner = env_of("zulip").get("ZULIP_ADMIN_EMAIL", "").strip() if "zulip" in stacks else ""
if owner:
    secret_file("/tmp/karakeep-owner", owner)

secret_file("/tmp/karakeep-domain", domain)
ok &= deploy(NAME)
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
# Before any route check: a run killed hard (SIGKILL, host crash) inside the step-6 window leaves
# signups open and no Traefik route. Closing them here also brings the route back, so a re-run heals.
case "$(container_signups)" in
  true)  echo "signups: closed" ;;
  error) echo "signups: could not ask CT 101 (SSH/pct failed); re-run this request"; exit 1 ;;
  *)     echo "signups: karakeep-web does not show DISABLE_SIGNUPS=true; closing them"
         OPEN=yes
         close_signups || exit 1 ;;
esac
# Through Traefik on docker-prod, never out through Cloudflare. The domain isn't printed.
D=$(cat /tmp/karakeep-domain 2>/dev/null)
K="https://karakeep.$D"
CURL() { curl -4 -sS --max-time 20 --resolve "karakeep.$D:443:192.168.1.224" "$@"; }
# Traefik only routes to karakeep-web once Docker reports it healthy (not while "starting"), which
# lags the app's own health by up to a minute after a deploy: the first apply got a 404 here.
# A real 2-minute deadline: each try is capped at 10 s, so a hanging connection can't stretch it.
wait_traefik() {
  local end=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$end" ]; do
    CURL -f --max-time 10 -o /dev/null "$K/api/health" 2>/dev/null && return 0
    sleep 5
  done
  return 1
}
if [ -z "$D" ]; then
  echo "karakeep /api/health (through Traefik): not checked, the domain wasn't saved by step 3+4"
  exit 1
fi
if wait_traefik; then
  echo "karakeep /api/health (through Traefik): ok"
else
  echo "karakeep /api/health (through Traefik): FAILED after 2 min (router or DNS; the app itself may be fine)"
  exit 1
fi
# From the internet it must hit Cloudflare Access (the *.$DOMAIN wildcard app), never Karakeep itself.
# Public DNS via Cloudflare's DoH (local DNS answers with Traefik), then the request to that address.
PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=karakeep.$D&type=A" |
      python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
LOC="" ; GOT=no
if [ -n "$PUB" ]; then
  LOC=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{redirect_url}' \
          --resolve "karakeep.$D:443:$PUB" "$K/api/health" 2>/dev/null) && GOT=yes
fi
case "$GOT:$LOC" in
  yes:https://*.cloudflareaccess.com/*) echo "public route: behind Cloudflare Access" ;;
  yes:*) echo "public route: !!! answered WITHOUT Cloudflare Access (checked from outside)."
         echo "public route: !!! Stop the stack (Komodo -> karakeep -> Stop) and check the Access app for *.\$DOMAIN."
         exit 1 ;;
  *) echo "public route: could not check (public DNS lookup or request failed, not an Access problem as"
     echo "public route: far as we know). Re-run this request; it carries on from here."
     exit 1 ;;
esac

# yes / no from CT 101; anything else (SSH or pct failing) is an error, never "already set up"
pending=$(PVE 'pct exec 101 -- sh -c "if [ -e /docker/karakeep/.owner-pending ]; then echo yes; else echo no; fi"' 2>/dev/null)
case "$pending" in
  no)  echo "== 6+7. Owner account: skipped (already set up)"; exit 0 ;;
  yes) ;;
  *)   echo "== 6. Owner account: could not check CT 101 (SSH/pct failed); re-run this request"; exit 1 ;;
esac

echo "== 6. Owner account"
manual() {
  echo "owner: $1; signups never opened."
  echo "Fix that and re-run this request: it picks up at step 6."
  exit 1
}
[ -s /tmp/karakeep-owner ] || manual "no ZULIP_ADMIN_EMAIL in the zulip stack env"
# The password lives in CT 101 before any account can use it. A password left there by an earlier run
# is reused: if that run's signup reached Karakeep but its answer was lost, the account exists with
# exactly this password, and the sign-in below finds it.
# CT 101 answers HAVE + the password, or NONE. Anything else (SSH or pct failing) stops here: making a
# new password then could orphan an account that already uses the saved one.
SAVED=$(PVE 'pct exec 101 -- sh -c "if [ -e /root/karakeep-initial-password ]; then echo HAVE; cat /root/karakeep-initial-password; else echo NONE; fi"' 2>/dev/null)
case "${SAVED%%$'\n'*}" in
  HAVE) PW=$(printf '%s\n' "$SAVED" | sed -n 2p)
        [ -n "$PW" ] || { unset SAVED; manual "the saved password file in CT 101 is empty; look at it first"; } ;;
  NONE) PW="" ;;
  *) unset SAVED; manual "could not read CT 101 (SSH/pct failed)" ;;
esac
unset SAVED
if [ -n "$PW" ]; then
  echo "owner: reusing the password an earlier run saved in CT 101"
else
  PW=$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')
  # pct push options per the Proxmox man page: --perms, --user, --group. The copy on pvehost is
  # removed either way.
  printf '%s\n' "$PW" | PVE 'umask 077; cat > /root/kk-pw || exit 1
         pct push 101 /root/kk-pw /root/karakeep-initial-password --perms 600 --user 0 --group 0; rc=$?
         rm -f /root/kk-pw; exit $rc' || manual "could not save a password in CT 101"
fi
# Request body with the password (via stdin: printf is a builtin, so never in any argv) -> root-only file
printf '%s' "$PW" | python3 -c '
import json, sys
email = open("/tmp/karakeep-owner").read().strip()
with open("/tmp/kk-body", "w") as f:
    json.dump({"email": email, "password": sys.stdin.read(), "name": "Owner"}, f)
'
unset PW

# Signups open from here until close_signups (step 7, or the EXIT trap if anything below fails), and
# for all that time Karakeep has no Traefik route: the signup goes from inside the container.
OPEN=yes
python3 - <<'PY' || exit 1
exec(open("/tmp/kk-komodo.py").read())
sys.exit(0 if set_signups("karakeep", "false") else 1)
PY
UP=no
for _ in $(seq 1 24); do
  PVE 'pct exec 101 -- docker exec karakeep-web curl -fsS -o /dev/null http://127.0.0.1:3000/api/health' 2>/dev/null && { UP=yes; break; }
  sleep 5
done
if [ "$UP" != yes ]; then
  # Signups are closed again by the EXIT trap; the saved password and the marker make a re-run resume
  echo "owner: karakeep-web not healthy 2 min after the redeploy (docker logs karakeep-web); no signup tried."
  echo "owner: re-run this request once it's up."
  exit 1
fi
# auth <sign-up|sign-in>: POST the body (on stdin, never argv) from inside karakeep-web, set code and
# role. Better Auth checks Origin against NEXTAUTH_URL (sign-in ignores the extra "name"). Not printed.
auth() {
  local out
  out=$(PVE "pct exec 101 -- docker exec -i karakeep-web curl -s -w '\n%{http_code}' -X POST \
             -H 'Content-Type: application/json' -H 'Origin: $K' --data-binary @- \
             http://127.0.0.1:3000/api/auth/$1/email" < /tmp/kk-body 2>/dev/null)
  code=${out##*$'\n'}
  role=$(printf '%s' "${out%$'\n'*}" | python3 -c 'import json, sys; print(json.load(sys.stdin).get("user", {}).get("role", ""))' 2>/dev/null)
}
auth sign-up
if [ "$code" != 200 ]; then
  # Maybe the account already exists (an earlier run's lost answer): sign in with the saved password
  signup_code=$code
  auth sign-in
  [ "$code" = 200 ] || code="$signup_code"
fi
if [ "$code" = 200 ] && [ "$role" = admin ]; then
  OWNER=created
  PVE 'pct exec 101 -- rm -f /docker/karakeep/.owner-pending'
  echo "owner: account ready as admin (email = Zulip admin email); password in CT 101 /root/karakeep-initial-password"
elif [ "$code" = 200 ] && [ "$role" != user ]; then
  # 200 but no readable role: don't guess, and certainly don't suggest wiping anything
  OWNER=failed
  echo "owner: account answered 200 but its role couldn't be read ('$role'). Not wiping anything: sign in"
  echo "owner: at karakeep.\$DOMAIN after this run and check Admin is in the menu. Password kept in CT 101"
elif [ "$code" = 200 ]; then
  # role is exactly "user": Karakeep makes only the FIRST signup admin: something signed up first (only another container on
  # network_default could have: there was no Traefik route)
  OWNER=race
  PVE 'pct exec 101 -- rm -f /docker/karakeep/.owner-pending'
  echo "owner: !!! your account exists but is NOT admin (role '$role'): another account signed up first"
  echo "owner: !!! and is the ADMIN. Karakeep is brand new and empty, so start it over (docs/karakeep.md,"
  echo "owner: !!! Accounts): Komodo -> karakeep -> Stop; CT 101: rm -rf /docker/karakeep/data/*"
  echo "owner: !!! /docker/karakeep/meilisearch/*; then re-run this request."
else
  OWNER=failed
  # Password file kept: the account may exist with it even though no answer said so
  echo "owner: signup FAILED (HTTP $code); account not confirmed. Password kept in CT 101 for the re-run"
fi

echo "== 7. Close signups"
close_signups || exit 1
if [ "$OWNER" = created ]; then
  # Did anyone else register while signups were open? Sign in as the owner (the admin) and list the
  # accounts (tRPC users.list, admin only). Only the count is printed. Traefik needs the redeployed
  # container healthy first.
  others=""
  wait_traefik || echo "accounts: Karakeep not reachable through Traefik after 2 min"
  if [ "$(CURL -o /dev/null -c /tmp/kk-jar -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
          -H "Origin: $K" --data-binary @/tmp/kk-body "$K/api/auth/sign-in/email")" = 200 ]; then
    others=$(CURL -b /tmp/kk-jar -H "Origin: $K" \
               "$K/api/trpc/users.list?batch=1&input=%7B%220%22%3A%7B%22json%22%3Anull%7D%7D" | python3 -c '
import json, sys
users = json.load(sys.stdin)[0]["result"]["data"]["json"]["users"]
owner = open("/tmp/karakeep-owner").read().strip().lower()
print(sum(1 for u in users if u["email"].lower() != owner))' 2>/dev/null)
  fi
  rm -f /tmp/kk-body /tmp/kk-jar
  case "$others" in
    0) echo "accounts: only the owner's" ;;
    "") echo "accounts: could not list them; check Admin -> Users once you've signed in"; exit 1 ;;
    *) echo "accounts: !!! $others other account(s) registered while signups were open: delete them in"
       echo "accounts: !!! Admin -> Users (you are the admin)"; exit 1 ;;
  esac
fi
rm -f /tmp/kk-body
if [ "$OWNER" = race ]; then
  exit 1
fi
if [ "$OWNER" = failed ]; then
  echo "Signups are closed, but the owner account is not confirmed (step 6). Fix the cause above and"
  echo "re-run this request: it picks up at step 6."
  exit 1
fi
echo "Next: sign in at https://karakeep.\$DOMAIN with the Zulip admin email and the password from"
echo "CT 101 /root/karakeep-initial-password, change the password and name, then delete that file."
