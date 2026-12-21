#!/usr/bin/env bash
# Paperless-ngx (docker-compose/paperless) on docker-prod: https://paperless.$DOMAIN
# Productivity system phase 3 (docs/productivity.md, docs/paperless.md): OCR document management
# with PostgreSQL 18, Valkey 9, Gotenberg and Apache Tika.
#
# 1. CT 101: /docker/paperless/{db,data,media,export,consume} (db 999:999 mode 700 for Postgres 18;
#    app dirs 1000:1000 mode 750 for USERMAP_UID/GID 1000).
# 2. DNS on both Technitium instances: paperless.homelab.lan and paperless.$DOMAIN (split DNS, A
#    only) -> 192.168.1.224 (Traefik). No Cloudflare record or tunnel rule: the *.$DOMAIN tunnel
#    wildcard already reaches Traefik behind Cloudflare Access (like windmill and karakeep).
# 3. Komodo: stack "paperless" on docker-prod from git (docker-compose/paperless, Pre Deploy =
#    sh ../../scripts/pre-deploy-backup.sh paperless), env DOMAIN (copied from traefik, never
#    printed), PAPERLESS_SECRET_KEY and PAPERLESS_DBPASS (generated here, never printed). An
#    existing stack's config is left alone so secrets are never rotated underneath a running DB.
#    Deploy.
# 4. Health: Postgres TCP ready, Paperless login page inside the container, then through Traefik
#    (the route LAN/tailnet clients take), and verify the public route lands on Cloudflare Access.
# 5. Initial superuser ("admin"): created only if no superuser exists yet. Password generated on
#    CT 101 and written to /root/paperless-initial-password (mode 600, never printed).
# 6. Nightly DB dumps: update CT 101 /docker/scripts/db-dumps.sh (after deploy succeeds) so
#    paperless-db is included in nightly dumps.
#
# Undo: Komodo -> Stacks -> paperless -> Destroy, delete the stack; CT 101 `rm -r /docker/paperless
# /root/paperless-initial-password` and remove `paperless-db` from /docker/scripts/db-dumps.sh;
# delete both records on both Technitium instances (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077

cat > /tmp/pl-komodo.py <<'PY'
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

PENDING = "/tmp/pl-pending"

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
  if [ -s /tmp/pl-actions ]; then
    echo "== STILL TO DO BY HAND"
    sort -u /tmp/pl-actions
  fi
  rm -f /tmp/pl-actions /tmp/paperless-domain /tmp/pl-komodo.py
  exit "$rc"
}
trap on_exit EXIT
rm -f /tmp/pl-actions
trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM

echo "== 1. CT 101: directories"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
mkdir -p /docker/paperless/db /docker/paperless/data /docker/paperless/media \
         /docker/paperless/export /docker/paperless/consume
chown 999:999 /docker/paperless/db
chmod 700 /docker/paperless/db
chown 1000:1000 /docker/paperless/data /docker/paperless/media \
                /docker/paperless/export /docker/paperless/consume
chmod 750 /docker/paperless /docker/paperless/data /docker/paperless/media \
          /docker/paperless/export /docker/paperless/consume
ls -ld /docker/paperless /docker/paperless/db /docker/paperless/data /docker/paperless/media \
       /docker/paperless/export /docker/paperless/consume
SH
then
  echo "dirs: ok"
else
  echo "dirs: FAILED"; exit 1
fi

echo "== 2+3. DNS, Komodo stack, deploy"
python3 - <<'PY' || exit 1
exec(open("/tmp/pl-komodo.py").read())
ok = True
NAME, SERVER, RUN_DIR = "paperless", "docker-prod", "docker-compose/paperless"
PRE = "sh ../../scripts/pre-deploy-backup.sh paperless"

stacks = {s["name"] for s in komodo("read", "ListStacks", {"limit": 500})}
domain = env_of("traefik").get("DOMAIN", "").strip() if "traefik" in stacks else ""
if not domain:
    sys.exit("DOMAIN: not found in the traefik stack env; nothing changed in Komodo or DNS")

for ip, tok in (("192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
                ("192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])):
    for zone, label in (("homelab.lan", "paperless.homelab.lan"), (domain, "paperless.$DOMAIN")):
        q = urllib.parse.urlencode({"token": tok, "zone": zone, "domain": f"paperless.{zone}", "type": "A",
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
            action = (f"ACTION: add {label} A 192.168.1.224 on docker-prod's Technitium by hand (tailnet clients:"
                      " mobile app needs it), and renew TECHNITIUM_PROD_TOKEN")
            print(f"  {action}")
            with open("/tmp/pl-actions", "a") as fh:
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
    bad += [f"environment lacks {k}" for k in ("DOMAIN", "PAPERLESS_SECRET_KEY", "PAPERLESS_DBPASS")
            if not any(l.startswith(k + "=") for l in env.splitlines())]
    return bad

if NAME in stacks:
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack paperless already exists; config " + ("ok" if not bad else "DIFFERS:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying; fix those in Komodo -> Stacks -> paperless -> Config")
else:
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env",
              "environment": (f"DOMAIN={domain}\n"
                              f"PAPERLESS_SECRET_KEY={secrets.token_urlsafe(48)}\n"
                              f"PAPERLESS_DBPASS={secrets.token_hex(32)}\n"),
              "pre_deploy": {"path": "", "command": PRE},
              "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    komodo("write", "CreateStack", {"name": NAME, "config": config})
    bad = config_problems(komodo("read", "GetStack", {"stack": NAME})["config"])
    print("komodo: stack paperless created: " + ("ok" if not bad else "config reads back DIFFERENT:"))
    for b in bad:
        print(f"  {b}")
    if bad:
        sys.exit("komodo: not deploying")

secret_file("/tmp/paperless-domain", domain)
ok &= deploy(NAME)
sys.exit(0 if ok else 1)
PY

echo "== 4. Health checks"
PVE 'pct exec 101 -- docker ps --filter name=paperless --format "{{.Names}}: {{.Status}}"'
PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
for _ in $(seq 1 30); do
  if docker exec paperless-db pg_isready -h 127.0.0.1 -U paperless -d paperless >/dev/null 2>&1; then
    echo "paperless-db (TCP): ok"; break
  fi
  sleep 2
done
for _ in $(seq 1 60); do
  if docker exec paperless-webserver curl -fsS -o /dev/null http://127.0.0.1:8000/accounts/login/ 2>/dev/null; then
    echo "paperless-webserver (container): ok"; exit 0
  fi
  sleep 5
done
echo "paperless-webserver (container): not ok after 5 min (check: docker logs paperless-webserver)"
exit 1
SH

D=$(cat /tmp/paperless-domain 2>/dev/null)
if [ -z "$D" ]; then
  echo "paperless (through Traefik): not checked, domain was not saved"
  exit 1
fi
P="https://paperless.$D"
wait_traefik() {
  local end=$((SECONDS + 120))
  while [ "$SECONDS" -lt "$end" ]; do
    curl -4 -fsS --max-time 10 -o /dev/null --resolve "paperless.$D:443:192.168.1.224" \
      "$P/accounts/login/" 2>/dev/null && return 0
    sleep 5
  done
  return 1
}
if wait_traefik; then
  echo "paperless (through Traefik): ok"
else
  echo "paperless (through Traefik): FAILED after 2 min"
  exit 1
fi

PUB=$(curl -4 -sS --max-time 15 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=paperless.$D&type=A" |
      python3 -c 'import json, sys; a = [x["data"] for x in json.load(sys.stdin).get("Answer", []) if x["type"] == 1]; print(a[0] if a else "")' 2>/dev/null)
LOC="" ; GOT=no
if [ -n "$PUB" ]; then
  LOC=$(curl -4 -sS -o /dev/null --max-time 20 -w '%{redirect_url}' \
          --resolve "paperless.$D:443:$PUB" "$P/accounts/login/" 2>/dev/null) && GOT=yes
fi
case "$GOT:$LOC" in
  yes:https://*.cloudflareaccess.com/*) echo "public route: behind Cloudflare Access" ;;
  yes:*) echo "public route: !!! answered WITHOUT Cloudflare Access (checked from outside)."
         echo "public route: !!! Stop the stack (Komodo -> paperless -> Stop) and check the Access app for *.\$DOMAIN."
         exit 1 ;;
  *) echo "public route: could not check (public DNS lookup or request failed). Re-run this request."
     exit 1 ;;
esac

echo "== 5. Initial superuser"
if PVE 'pct exec 101 -- sh -s' <<'SH'
set -eu
umask 077
# `manage.py shell` prints "N objects imported automatically" first: only the last line is the answer
exists=$(docker exec paperless-webserver python3 manage.py shell -c \
  "from django.contrib.auth import get_user_model; print(get_user_model().objects.filter(is_superuser=True).exists())" | tail -n 1)
if [ "$exists" = "True" ]; then
  echo "superuser: already exists (skipped)"
  exit 0
fi
pw_file=/root/paperless-initial-password
if [ ! -s "$pw_file" ]; then
  docker exec paperless-webserver python3 -c "import secrets; print(secrets.token_urlsafe(24))" > "$pw_file"
  chmod 600 "$pw_file"
fi
docker exec -i paperless-webserver python3 manage.py shell -c \
  "import sys; from django.contrib.auth import get_user_model; U = get_user_model(); pw = sys.stdin.read().strip(); U.objects.create_superuser('admin', 'admin@homelab.lan', pw)" < "$pw_file"
echo "superuser: created 'admin' (password saved in CT 101 $pw_file, mode 600)"
SH
then
  echo "- Sign in to https://paperless.\$DOMAIN as 'admin' (password in CT 101 /root/paperless-initial-password), change the password, and remove that file" >> /tmp/pl-actions
else
  echo "superuser: FAILED"
  exit 1
fi

echo "== 6. Nightly DB dumps"
if [ -f scripts/db-dumps.sh ]; then
  if PVE 'pct exec 101 -- sh -c "cat > /docker/scripts/db-dumps.sh.tmp && chmod 755 /docker/scripts/db-dumps.sh.tmp && mv /docker/scripts/db-dumps.sh.tmp /docker/scripts/db-dumps.sh"' < scripts/db-dumps.sh; then
    echo "db-dumps.sh: updated"
  else
    echo "db-dumps.sh: WARNING could not update /docker/scripts/db-dumps.sh on CT 101"
    echo "- Copy scripts/db-dumps.sh to CT 101 /docker/scripts/db-dumps.sh" >> /tmp/pl-actions
  fi
fi
