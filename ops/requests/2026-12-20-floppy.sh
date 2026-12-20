#!/usr/bin/env bash
# Floppy (docker-compose/floppy) on docker-prod: https://floppy.$DOMAIN
# Self-hosted media and game tracker (docs/floppy.md), a Yamtrack fork; Trakt replacement.
#
# 1. CT 101: /docker/floppy/{db,backups,redis} (db and backups 1000:1000 mode 750: the app runs as
#    abc, uid/gid 1000, and its entrypoint chowns them anyway; redis root, the image's own user).
# 2. DNS on both Technitium instances: floppy.homelab.lan and floppy.$DOMAIN (split DNS, A only)
#    -> 192.168.1.224 (Traefik). No Cloudflare record or tunnel rule: the *.$DOMAIN tunnel wildcard
#    already reaches Traefik behind Cloudflare Access (like karakeep and paperless).
# 3. Komodo: stack "floppy" on docker-prod from git (docker-compose/floppy, Pre Deploy =
#    sh ../../scripts/pre-deploy-backup.sh floppy), env DOMAIN (copied from traefik, never printed)
#    and FLOPPY_SECRET (generated here, never printed). An existing stack's config is left alone:
#    a new FLOPPY_SECRET would break every saved integration credential. Deploy.
# 4. Health: Docker's healthcheck (the image's /health/ probe), then through Traefik (the route
#    LAN/tailnet clients take), and the public route must land on Cloudflare Access.
# 5. Owner account "owner": created only if no superuser exists yet, with manage.py inside the
#    container as abc (so no root-owned SQLite files). Signups stay closed throughout
#    (REGISTRATION=False in the compose). Password generated on CT 101, saved to
#    /root/floppy-initial-password (mode 600, never printed), passed on stdin.
#
# Optional keys (TMDB_API for the Trakt import, IGDB, Steam, Trakt OAuth) are added by hand in Komodo
# later; docs/floppy.md.
#
# Undo: Komodo -> Stacks -> floppy -> Destroy, delete the stack; CT 101 `rm -r /docker/floppy
# /root/floppy-initial-password`; delete both records on both Technitium instances
# (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077

cat > /tmp/fl-komodo.py <<'PY'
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
    v = v.strip()
    return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"" else v

def env_of(stack):
    env = komodo("read", "GetStack", {"stack": stack})["config"].get("environment", "")
    return {k.strip(): unquote(v) for k, v in (l.split("=", 1) for l in env.splitlines()
                                               if "=" in l and not l.lstrip().startswith("#"))}

def secret_file(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, value.encode()); os.close(fd)

PENDING = "/tmp/fl-pending"

def wait_update(uid, rounds=240):
    u = {}
    for _ in range(rounds):
        u = komodo("read", "GetUpdate", {"id": uid})
        if u.get("status") == "Complete":
            break
        time.sleep(5)
    return u

def deploy(name):
    if os.path.exists(PENDING):
        prev = open(PENDING).read().strip()
        print(f"komodo: waiting for the earlier deploy {prev} to finish first")
        try:
            done = wait_update(prev).get("status") == "Complete"
        except Exception:
            done = True
        if not done:
            print(f"komodo: earlier deploy {prev} STILL RUNNING; not starting another. Check Komodo -> Updates")
            return False
        os.remove(PENDING)
    uid = komodo("execute", "DeployStack", {"stack": name}, timeout=300)["_id"]["$oid"]
    secret_file(PENDING, uid)
    u = wait_update(uid)
    if u.get("status") == "Complete":
        os.remove(PENDING)
    if u.get("status") != "Complete":
        print(f"komodo: deploy {name}: STILL RUNNING after 20 min (update {uid}); check Komodo -> Updates"
              " before re-running")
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
  if [ -s /tmp/fl-actions ]; then
    echo "== STILL TO DO BY HAND"
    sort -u /tmp/fl-actions
  fi
  rm -f /tmp/fl-actions /tmp/floppy-domain /tmp/fl-komodo.py
  exit "$rc"
}
trap on_exit EXIT
rm -f /tmp/fl-actions
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

echo "== 1. CT 101: directories"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
mkdir -p /docker/floppy/db /docker/floppy/backups /docker/floppy/redis
chown 1000:1000 /docker/floppy/db /docker/floppy/backups
chmod 750 /docker/floppy /docker/floppy/db /docker/floppy/backups
chmod 700 /docker/floppy/redis
ls -ld /docker/floppy /docker/floppy/db /docker/floppy/backups /docker/floppy/redis
SH
then
  echo "dirs: ok"
else
  echo "dirs: FAILED"; exit 1
fi

echo "== 2+3. DNS, Komodo stack, deploy"
python3 - <<'PY' || exit 1
exec(open("/tmp/fl-komodo.py").read())
ok = True
NAME, SERVER, RUN_DIR = "floppy", "docker-prod", "docker-compose/floppy"
PRE = "sh ../../scripts/pre-deploy-backup.sh floppy"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
domain = env_of("traefik").get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack env; nothing changed in Komodo or DNS")

for ip, tok in (("192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
                ("192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])):
    for zone, label in (("homelab.lan", "floppy.homelab.lan"), (domain, "floppy.$DOMAIN")):
        q = urllib.parse.urlencode({"token": tok, "zone": zone, "domain": f"floppy.{zone}", "type": "A",
                                    "ipAddress": "192.168.1.224", "ttl": 3600, "overwrite": "true"})
        try:
            st = call(f"http://{ip}:5380/api/zones/records/add?{q}").get("status")
        except Exception as e:
            st = f"error ({e.__class__.__name__})"
        print(f"technitium {ip}: {label} -> 192.168.1.224: {st}")
        if ip == "192.168.1.248":
            if st != "ok":
                print("  FAILED: LAN clients won't resolve it to Traefik")
            ok &= st == "ok"
        elif st != "ok":
            action = (f"ACTION: add {label} A 192.168.1.224 on docker-prod's Technitium by hand (tailnet"
                      " clients need it), and renew TECHNITIUM_PROD_TOKEN")
            print(f"  {action}")
            with open("/tmp/fl-actions", "a") as fh:
                fh.write(f"- {action}\n")

servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {"limit": 500})}

def config_problems(got):
    want = {"run_directory": RUN_DIR, "repo": "dcvdiego/homelab", "branch": "main",
            "file_paths": ["docker-compose.yml"]}
    bad = [f"{k}={got.get(k)!r} (want {v!r})" for k, v in want.items() if got.get(k) != v]
    if ((got.get("pre_deploy") or {}).get("command") or "").strip() != PRE:
        bad.append(f"pre_deploy.command={(got.get('pre_deploy') or {}).get('command')!r} (want {PRE!r})")
    if got.get("server_id") != servers.get(SERVER):
        names = [n for n, i in servers.items() if i == got.get("server_id")]
        bad.append(f"server_id is {names[0] if names else 'no known server'!r} (want {SERVER!r})")
    env = got.get("environment", "")
    bad += [f"environment lacks {k}" for k in ("DOMAIN", "FLOPPY_SECRET")
            if not any(l.startswith(k + "=") for l in env.splitlines())]
    return bad

if NAME in stacks:
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack floppy already exists; config " + ("ok" if not bad else "DIFFERS:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying; fix those in Komodo -> Stacks -> floppy -> Config")
else:
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": f"DOMAIN={domain}\nFLOPPY_SECRET={secrets.token_urlsafe(48)}\n",
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack floppy created: " + ("ok" if not bad else "config reads back DIFFERENT:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying")

secret_file("/tmp/floppy-domain", domain)
ok &= deploy(NAME)
sys.exit(0 if ok else 1)
PY

echo "== 4. Health checks"
PVE 'pct exec 101 -- docker ps --filter name=floppy --format "{{.Names}}: {{.Status}}"'
# The image's healthcheck: start_period 300 s, interval 45 s, so give it up to 10 min
PVE 'pct exec 101 -- sh -s' <<'SH'
for _ in $(seq 1 120); do
  s=$(docker inspect -f '{{.State.Health.Status}}' floppy 2>/dev/null)
  if [ "$s" = healthy ]; then echo "floppy (container healthcheck): ok"; exit 0; fi
  sleep 5
done
echo "floppy (container healthcheck): '$s' after 10 min (check: docker logs floppy)"
exit 1
SH
[ $? -eq 0 ] || exit 1

D=$(cat /tmp/floppy-domain 2>/dev/null)
if [ -z "$D" ]; then
  echo "floppy (through Traefik): not checked, domain was not saved"
  exit 1
fi
F="https://floppy.$D"
wait_traefik() {
  local end=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$end" ]; do
    curl -4 -fsS --max-time 10 -o /dev/null --resolve "floppy.$D:443:192.168.1.224" \
      "$F/accounts/login/" 2>/dev/null && return 0
    sleep 5
  done
  return 1
}
if wait_traefik; then
  echo "floppy (through Traefik): ok"
else
  echo "floppy (through Traefik): FAILED after 2 min"
  exit 1
fi

PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=floppy.$D&type=A" |
      python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
LOC="" ; GOT=no
if [ -n "$PUB" ]; then
  LOC=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{redirect_url}' \
          --resolve "floppy.$D:443:$PUB" "$F/accounts/login/" 2>/dev/null) && GOT=yes
fi
case "$GOT:$LOC" in
  yes:https://*.cloudflareaccess.com/*) echo "public route: behind Cloudflare Access" ;;
  yes:*) echo "public route: !!! answered WITHOUT Cloudflare Access (checked from outside)."
         echo "public route: !!! Stop the stack (Komodo -> floppy -> Stop) and check the Access app for *.\$DOMAIN."
         exit 1 ;;
  *) echo "public route: could not check (public DNS lookup or request failed). Re-run this request."
     exit 1 ;;
esac

echo "== 5. Owner account"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
umask 077
# `manage.py shell` may print other lines first: only the last line is the answer
exists=$(docker exec -u abc floppy python manage.py shell -c \
  "from django.contrib.auth import get_user_model; print(get_user_model().objects.filter(is_superuser=True).exists())" | tail -n 1)
case "$exists" in
  True) echo "owner: a superuser already exists (skipped)"; exit 0 ;;
  False) ;;
  *) echo "owner: could not ask Floppy ('$exists')"; exit 1 ;;
esac
pw_file=/root/floppy-initial-password
if [ ! -s "$pw_file" ]; then
  docker exec floppy python -c "import secrets; print(secrets.token_urlsafe(24))" > "$pw_file"
  chmod 600 "$pw_file"
fi
docker exec -i -u abc floppy python manage.py shell -c \
  "import sys; from django.contrib.auth import get_user_model; U = get_user_model(); U.objects.create_superuser(username='owner', password=sys.stdin.read().strip())" < "$pw_file"
ok=$(docker exec -i -u abc floppy python manage.py shell -c \
  "import sys; from django.contrib.auth import authenticate; print(authenticate(username='owner', password=sys.stdin.read().strip()) is not None)" < "$pw_file" | tail -n 1)
[ "$ok" = True ] || { echo "owner: created, but signing in with the saved password FAILED"; exit 1; }
echo "owner: created 'owner' and checked the password (saved in CT 101 $pw_file, mode 600)"
SH
then
  echo "- Sign in to https://floppy.\$DOMAIN as 'owner' (password in CT 101 /root/floppy-initial-password), change the password, and delete that file" >> /tmp/fl-actions
  echo "- Add TMDB_API (and any other optional keys, docs/floppy.md) to the floppy stack env in Komodo and redeploy, before the Trakt import" >> /tmp/fl-actions
else
  echo "owner: FAILED"
  exit 1
fi
