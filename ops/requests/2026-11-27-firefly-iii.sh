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
#    No bank-data provider keys: the compose file doesn't read any until a PR adds them together with
#    forward auth on the importer (docs/firefly-iii.md).
# 5. Both apps answer /health with 200 through Traefik (the LAN route), or the request fails.
# 6. Owner account, straight away (registration is open until the first account exists, and that one
#    becomes admin): made from inside the container, email = the Zulip stack's ZULIP_ADMIN_EMAIL
#    (never printed), a random password saved first in CT 101 /root/firefly-initial-password (mode
#    600, never printed). Then checked to be the only account; anyone who registered first is named,
#    with how to start over. A re-run reuses the saved password and accepts the existing owner.
#
# After it runs (owner, docs/firefly-iii.md): sign in with the Zulip admin email and the saved password,
# change it, turn on 2FA, delete /root/firefly-initial-password, and create the importer's OAuth client.
#
# Undo: Komodo -> Stacks -> firefly-iii -> Destroy, delete the stack; CT 101 `rm -r /docker/firefly-iii
# /root/firefly-initial-password`;
# delete the four records on both Technitium instances (/api/zones/records/delete).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
# Hand-over files (domain, owner email, the owner PHP script) never outlive the run
trap 'rm -f /tmp/firefly-domain /tmp/firefly-owner /tmp/ff-owner.php' EXIT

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
           f"FIREFLY_DB_ROOT_PASSWORD={secrets.token_hex(24)}\n")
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

if not ok:
    # docker-tower's records failed: without them LAN clients don't reach Traefik and steps 5-6 (health,
    # owner account) can't run, so nothing is deployed with registration left open. Stack config stays.
    sys.exit("technitium: docker-tower records failed (above); not deploying. Fix and re-run.")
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

def secret_file(path, value):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, value.encode()); os.close(fd)

# Owner account email (step 6): the Zulip admin email, as for Karakeep. Never printed.
owner = env_of("zulip").get("ZULIP_ADMIN_EMAIL", "").strip() if "zulip" in stacks else ""
if owner:
    secret_file("/tmp/firefly-owner", owner)
secret_file("/tmp/firefly-domain", domain)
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

echo "== 6. Owner account"
# Registration is open until the first account exists, and that account becomes the owner (admin). So
# the request makes it right away, from inside the container, the way Firefly III's own
# system:create-first-user does (that command refuses outside its test mode): UserRepository::store
# with role "owner", the password, then the NewUserRegistered event (its listener creates the user's
# group; the queue is "sync", so it runs inline). Single user mode is on by default, so registration
# closes with this account. Then it checks this is the ONLY account: anyone who registered first shows
# up here. Email = the Zulip admin email (never printed); password saved in CT 101 first, never printed.
manual() {
  echo "owner: $1"
  echo "owner: !!! Registration is still OPEN (first account = admin). Fix that and re-run this request,"
  echo "owner: !!! or register yourself at https://firefly.\$DOMAIN now (docs/firefly-iii.md, First start)."
  rm -f /tmp/firefly-owner /tmp/ff-owner.php
  exit 1
}
[ -s /tmp/firefly-owner ] || manual "no ZULIP_ADMIN_EMAIL in the zulip stack env"
# The PHP script carries email and password (base64 JSON, so no quoting), goes to the container on
# stdin (never argv) and lives here only in a root-only file. It prints one STATUS line and nothing
# else: on an error only the exception class, since messages and traces could hold the email.
# With an empty password the script only looks: STATUS EXISTS/TAKEN if there are accounts, else EMPTY.
umask 077
make_php() {  # make_php: password on stdin -> /tmp/ff-owner.php
  python3 -c '
import base64, json, sys
email = open("/tmp/firefly-owner").read().strip()
b64 = base64.b64encode(json.dumps({"email": email, "password": sys.stdin.read()}).encode()).decode()
php = r"""<?php
try {
    require "/var/www/html/vendor/autoload.php";
    $app = require "/var/www/html/bootstrap/app.php";
    $app->make(\Illuminate\Contracts\Console\Kernel::class)->bootstrap();
    $in    = json_decode(base64_decode("B64"), true);
    $repo  = app(\FireflyIII\Repositories\User\UserRepositoryInterface::class);
    $users = \FireflyIII\User::all();
    if ($users->count() > 0) {
        $mine = $users->firstWhere("email", $in["email"]);
        // A re-run after this step worked (the password may have been changed since): fine
        if (null !== $mine && $repo->hasRole($mine, "owner")) { echo "\nSTATUS EXISTS " . $users->count() . "\n"; exit(0); }
        echo "\nSTATUS TAKEN " . $users->count() . "\n"; exit(3);
    }
    if ("" === $in["password"]) { echo "\nSTATUS EMPTY\n"; exit(0); }
    $user = $repo->store(["blocked" => false, "blocked_code" => null, "email" => $in["email"], "role" => "owner"]);
    $user->password = \Illuminate\Support\Facades\Hash::make($in["password"]);
    $user->save();
    $user->setRememberToken(\Illuminate\Support\Str::random(60));
    event(new \FireflyIII\Events\Security\System\NewUserRegistered(new \FireflyIII\Notifications\Notifiables\OwnerNotifiable(), $user));
    $fresh = \FireflyIII\User::find($user->id);
    $n     = \FireflyIII\User::count();
    $done  = $repo->hasRole($fresh, "owner") && null !== $fresh->user_group_id;
    echo "\nSTATUS " . (1 !== $n ? "RACE $n" : ($done ? "CREATED" : "INCOMPLETE")) . "\n";
} catch (\Throwable $e) {
    echo "\nSTATUS ERROR " . get_class($e) . "\n"; exit(4);
}
""".replace("B64", b64)
open("/tmp/ff-owner.php", "w").write(php)
'
}
# As www-data (uid 33), the app's own user: as root it could create a log file the app can't write
run_php() {
  RES=$(PVE 'pct exec 101 -- docker exec -i -u www-data firefly-iii php' < /tmp/ff-owner.php 2>/dev/null | grep '^STATUS ' | tail -n 1)
  rm -f /tmp/ff-owner.php
}
# Look first: an existing owner (a re-run, maybe after the password was changed and the CT 101 file
# deleted, as the docs say) needs no password at all, so none is made or saved.
printf '' | make_php
run_php
if [ "$RES" = "STATUS EMPTY" ]; then
  # A password left in CT 101 by an earlier run is reused (its account may exist with exactly that
  # password). CT 101 answers HAVE + the password, or NONE; anything else stops here.
  SAVED=$(PVE 'pct exec 101 -- sh -c "if [ -e /root/firefly-initial-password ]; then echo HAVE; cat /root/firefly-initial-password; else echo NONE; fi"' 2>/dev/null)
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
    printf '%s\n' "$PW" | PVE 'umask 077; cat > /root/ff-pw || exit 1
           pct push 101 /root/ff-pw /root/firefly-initial-password --perms 600 --user 0 --group 0; rc=$?
           rm -f /root/ff-pw; exit $rc' || manual "could not save a password in CT 101"
  fi
  printf '%s' "$PW" | make_php
  unset PW
  run_php
fi
rm -f /tmp/firefly-owner
case "$RES" in
  "STATUS CREATED")
    echo "owner: account ready as owner/admin; registration closed (single user mode)."
    echo "owner: sign in at https://firefly.\$DOMAIN with the Zulip admin email and the password in CT 101"
    echo "owner: /root/firefly-initial-password, change it, turn on 2FA, then delete that file." ;;
  "STATUS EXISTS 1")
    echo "owner: already set up (your owner account is the only one); nothing changed." ;;
  "STATUS EXISTS "*)
    echo "owner: your owner account exists, plus other accounts (${RES#STATUS EXISTS } in all): check"
    echo "owner: Administration -> Users and delete any you don't know."; exit 1 ;;
  "STATUS TAKEN "*|"STATUS RACE "*)
    echo "owner: !!! another account registered FIRST and is the admin (${RES#STATUS }). Firefly III is new"
    echo "owner: !!! and empty, so start it over: Komodo -> firefly-iii -> Destroy; CT 101:"
    echo "owner: !!! rm -rf /docker/firefly-iii/db/*; then re-run this request."; exit 1 ;;
  "STATUS INCOMPLETE")
    echo "owner: account created but its role or group didn't read back; sign in and check before use"; exit 1 ;;
  *)
    manual "account not confirmed (${RES:-no answer from the container}); password kept in CT 101 for the re-run" ;;
esac
