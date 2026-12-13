# Partner accounts (docs/productivity.md): a Zulip invitation into #home, and a Vikunja account with
# Home shared read & write, so the household list replaces Google Keep's checklists.
#
# Who: the partner's details are not in this repo (public). They come from two Komodo variables the
# owner adds first (Komodo -> Settings -> Variables, both marked secret), never printed:
#   PARTNER_EMAIL              their email: Zulip invitation and Vikunja account
#   PARTNER_VIKUNJA_USERNAME   their Vikunja login name (a-z 0-9 . _ -)
#
# 1. Zulip (CT 101, container zulip): an invitation by email from the organization owner, as a member,
#    subscribed to #home plus the organization's default channels, valid 7 days. Sent through Zulip's
#    own mail (smtp-relay). Skipped if they already have an account (then only #home is ensured) or a
#    pending invitation from the last 7 days. Runs Zulip's own do_invite_users (what Settings ->
#    Invite users calls) inside `manage.py shell`.
# 2. Vikunja (notes stack, notes-vikunja-1): `vikunja user create` with a random password saved first in
#    CT 101 /root/partner-vikunja-initial-password (mode 600, never printed; reused by a re-run).
#    Vikunja gives them their own Inbox project. Skipped if the username already exists.
# 3. Share the top-level project "Home" with them, read & write (Vikunja's users_projects row, what
#    Project -> Share -> user does), then sign in as them and check Home is in their project list.
#
# The password is in `vikunja user create`'s argv inside CT 101 for the second it runs (the CLI only
# reads it from a flag or a terminal). Nothing else puts a value on a command line.
#
# Undo: Zulip -> Organization settings -> Invitations -> Revoke (or Users -> Deactivate);
# Vikunja: `docker exec notes-vikunja-1 /app/vikunja/vikunja user delete <id> --now --confirm`
# (removes the share too); CT 101 `rm /root/partner-vikunja-initial-password`; delete the two Komodo
# variables.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
umask 077
trap 'rm -f /tmp/partner.env' EXIT

echo "== 0. Partner details (Komodo variables)"
python3 - <<'PY' || exit 1
import json, os, re, shlex, sys, urllib.request

def komodo(typ, params):
    req = urllib.request.Request(
        f"{os.environ['KOMODO_URL']}/read/{typ}", json.dumps(params).encode(),
        {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
         "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read())

# Komodo unreachable or the key refused is a different problem from a missing variable: list first,
# so only a variable that really isn't there leads to "add it".
try:
    names = {v.get("name") for v in komodo("ListVariables", {})}
except Exception as e:
    sys.exit(f"komodo: could not list variables ({type(e).__name__}: {getattr(e, 'code', '')}); check Komodo"
             " and the runner's API key, not the variables")


def var(name):
    if name not in names:
        print(f"komodo: variable {name} not found")
        return ""
    try:
        return (komodo("GetVariable", {"name": name}).get("value") or "").strip()
    except Exception as e:
        sys.exit(f"komodo: {name} exists but could not be read ({type(e).__name__}); check Komodo")


email, user = var("PARTNER_EMAIL"), var("PARTNER_VIKUNJA_USERNAME").lower()
ok = True
if not re.fullmatch(r"[^\s@'\"\\]+@[^\s@'\"\\]+\.[A-Za-z]{2,}", email):
    print("PARTNER_EMAIL: missing or not an email address"); ok = False
if not re.fullmatch(r"[a-z0-9][a-z0-9._-]{1,39}", user):
    print("PARTNER_VIKUNJA_USERNAME: missing, or not 2-40 of a-z 0-9 . _ -"); ok = False
if not ok:
    sys.exit("  ACTION: add both Komodo variables (Settings -> Variables, secret), then run Actions -> apply with request: ops/requests/2026-12-13-partner-accounts.sh")
fd = os.open("/tmp/partner.env", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, f"P_EMAIL={shlex.quote(email)}\nP_USER={shlex.quote(user)}\n".encode())
os.close(fd)
print("partner details: ok")
PY

# To CT 101 as a root-only file (stdin, never argv); the copy on pvehost is removed either way
PVE 'umask 077; cat > /root/partner.env || exit 1
     pct push 101 /root/partner.env /root/partner.env --perms 600 --user 0 --group 0; rc=$?
     rm -f /root/partner.env; exit $rc' < /tmp/partner.env || { echo "could not copy the details to CT 101"; exit 1; }

echo "== 1. Zulip: invitation"
PVE 'pct exec 101 -- sh -s' <<'SH'
set -u
cleanup() { docker exec zulip rm -f /tmp/partner.env /tmp/partner-invite.py; }
trap cleanup EXIT
cat > /root/partner-invite.py <<'PY'
import shlex, sys
from datetime import timedelta
from django.conf import settings
from django.db import transaction
from django.utils.timezone import now
from zerver.actions.invites import do_invite_users
from zerver.actions.streams import bulk_add_subscriptions
from zerver.models import PreregistrationUser, UserProfile
from zerver.models.streams import get_stream

vals = {}
for line in open("/tmp/partner.env"):
    k, _, v = line.strip().partition("=")
    vals[k] = shlex.split(v)[0] if v else ""
email = vals["P_EMAIL"]

owners = UserProfile.objects.filter(role=UserProfile.ROLE_REALM_OWNER, is_active=True, is_bot=False) \
    .exclude(realm__string_id=settings.SYSTEM_BOT_REALM).order_by("id")
realms = {u.realm_id for u in owners}
if len(realms) != 1:
    sys.exit(f"zulip: expected one organization with an owner, found {len(realms)}")
owner = owners[0]
realm = owner.realm
try:
    home = get_stream("home", realm)
except Exception:
    sys.exit("zulip: no #home channel")

user = UserProfile.objects.filter(realm=realm, delivery_email__iexact=email).first()
if user is not None:
    if not user.is_active:
        sys.exit("zulip: their account exists but is deactivated: Organization settings -> Users -> Reactivate")
    _, already = bulk_add_subscriptions(realm, [home], [user], acting_user=owner)
    print("zulip: account exists; #home: " + ("already subscribed" if already else "subscribed now"))
    sys.exit(0)

pending = PreregistrationUser.objects.filter(realm=realm, email__iexact=email, status=0,
                                             invited_at__gte=now() - timedelta(days=7))
if pending.exists():
    print(f"zulip: invitation already pending (sent {pending.latest('invited_at').invited_at:%Y-%m-%d}); not sending another")
    sys.exit(0)

try:
    with transaction.atomic(durable=True):
        do_invite_users(owner, [email], [home], invite_expires_in_minutes=7 * 24 * 60,
                        include_realm_default_subscriptions=True,
                        invite_as=PreregistrationUser.INVITE_AS["MEMBER"])
except Exception as e:  # InvitationError's details hold the address: print only its message
    sys.exit(f"zulip: invitation FAILED: {type(e).__name__}: {getattr(e, 'msg', '')}")
print("zulip: invitation sent (member, #home + default channels, valid 7 days)")
PY
docker cp /root/partner.env zulip:/tmp/partner.env \
  && docker cp /root/partner-invite.py zulip:/tmp/partner-invite.py \
  && docker exec zulip chown zulip /tmp/partner.env /tmp/partner-invite.py \
  && docker exec zulip chmod 600 /tmp/partner.env \
  || { echo "zulip: could not copy the script into the container"; rm -f /root/partner-invite.py; exit 1; }
rm -f /root/partner-invite.py
out=$(docker exec -u zulip zulip /home/zulip/deployments/current/manage.py shell \
  -c 'exec(open("/tmp/partner-invite.py").read())' 2>&1); rc=$?
printf '%s\n' "$out" | grep -v -i -e warning -e '^$' | tail -n 5
exit $rc
SH
z=$?
[ "$z" -eq 0 ] || echo "zulip: step failed (exit $z)"

echo "== 2+3. Vikunja: account and Home share"
PVE 'pct exec 101 -- sh -s' <<'SH'
set -u
. /root/partner.env
V=notes-vikunja-1; DB=notes-db-1; PWF=/root/partner-vikunja-initial-password
sql() { docker exec -i "$DB" sh -c 'exec mariadb -N -B -uroot -p"$MYSQL_ROOT_PASSWORD" vikunja'; }
# The username is checked against [a-z0-9._-] before it gets here, so it is safe inside SQL quotes.
uid() { echo "SELECT id FROM users WHERE username='$P_USER';" | sql; }

ID=$(uid) || { echo "vikunja: could not query the database"; exit 1; }
if [ -n "$ID" ]; then
  echo "vikunja: account already exists (user $ID); not touching it"
else
  # Saved before the account exists; a password an earlier run saved is reused (that run may have
  # created nothing, or its answer was lost).
  if [ ! -s "$PWF" ]; then
    (umask 077; head -c 24 /dev/urandom | base64 | tr -d '/+=\n' > "$PWF") || { echo "vikunja: could not save a password"; exit 1; }
  fi
  if docker exec "$V" /app/vikunja/vikunja user create -u "$P_USER" -e "$P_EMAIL" -p "$(cat "$PWF")" >/dev/null 2>&1; then
    ID=$(uid)
    echo "vikunja: account created (user $ID); password in CT 101 $PWF"
  else
    echo "vikunja: user create FAILED (is the email already used by another account?)"; exit 1
  fi
fi
[ -n "$ID" ] || { echo "vikunja: account not found after create"; exit 1; }

HOME_ID=$(echo "SELECT id FROM projects WHERE title='Home' AND is_archived=0 AND (parent_project_id IS NULL OR parent_project_id=0);" | sql)
[ "$(printf '%s\n' "$HOME_ID" | grep -c .)" -eq 1 ] || { echo "vikunja: expected one top-level project 'Home', found: $(printf '%s' "$HOME_ID" | tr '\n' ' ')"; exit 1; }
CUR=$(echo "SELECT permission FROM users_projects WHERE user_id=$ID AND project_id=$HOME_ID;" | sql)
case "$CUR" in
  1) echo "vikunja: Home (project $HOME_ID) already shared, read & write" ;;
  "") echo "INSERT INTO users_projects (user_id, project_id, permission, created, updated) VALUES ($ID, $HOME_ID, 1, NOW(), NOW());" | sql \
        && echo "vikunja: Home (project $HOME_ID) shared, read & write" || { echo "vikunja: share FAILED"; exit 1; } ;;
  *) echo "UPDATE users_projects SET permission=1, updated=NOW() WHERE user_id=$ID AND project_id=$HOME_ID;" | sql \
        && echo "vikunja: Home (project $HOME_ID) permission $CUR -> 1 (read & write)" || { echo "vikunja: share FAILED"; exit 1; } ;;
esac

# Check as them: sign in (only possible while the initial password is unchanged) and list projects
if [ -s "$PWF" ]; then
  IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$V" | awk '{print $1}')
  TOKEN=$(python3 -c 'import json,sys; print(json.dumps({"username": sys.argv[1], "password": open(sys.argv[2]).read().strip(), "long_token": False}))' "$P_USER" "$PWF" \
    | curl -s --max-time 15 -H 'Content-Type: application/json' -d @- "http://$IP:3456/api/v1/login" \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("token",""))' 2>/dev/null)
  if [ -z "$TOKEN" ]; then
    echo "vikunja: sign-in check: could not sign in (password changed already? then check by hand)"
  elif curl -s --max-time 15 -H "Authorization: Bearer $TOKEN" "http://$IP:3456/api/v1/projects?per_page=200" \
      | python3 -c 'import json,sys; sys.exit(0 if any(p["id"]==int(sys.argv[1]) for p in json.load(sys.stdin)) else 1)' "$HOME_ID"; then
    echo "vikunja: sign-in check: ok, they see Home"
  else
    echo "vikunja: sign-in check: FAILED, Home is not in their project list"; exit 1
  fi
fi
SH
v=$?
PVE 'pct exec 101 -- rm -f /root/partner.env'

echo "== Next"
if [ "$z" -eq 0 ]; then
  echo "Zulip: they get an email from Zulip; the link signs them up straight into #home. Not arrived?"
  echo "  Organization settings -> Invitations -> Resend."
else
  echo "Zulip: NOT done (see step 1); invite them from Zulip -> Invite users, or fix and re-run"
fi
if [ "$v" -eq 0 ]; then
  echo "Vikunja: give them their username and the password from CT 101 /root/partner-vikunja-initial-password"
  echo "  (https://tasks.\$DOMAIN, or Tasks.org via CalDAV); they change it, then delete that file."
else
  echo "Vikunja: NOT done (see step 2+3); don't hand anything over yet"
fi
[ "$z" -eq 0 ] && [ "$v" -eq 0 ]
