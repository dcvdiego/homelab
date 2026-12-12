# PR-Agent reviews for diego/homelab-private on Forgejo (docker-compose/pr-agent, docs/forgejo-split.md).
#
# 1. Forgejo (temporary admin "ops-setup", deleted on exit, which revokes its token): user pr-agent-bot
#    (random password nobody keeps; it only uses its token), full name "PR-Agent", READ collaborator on
#    diego/homelab-private: it can comment and review, not push. Left as is if it exists.
# 2. Only if Komodo has no "pr-agent" stack yet: a pr-agent-bot token named "pr-agent" (scopes from
#    PR-Agent's Gitea docs, write:repository and write:issue, plus read:user; the read-only collaborator
#    role caps them) and a random webhook secret, straight into a new Komodo stack "pr-agent" on
#    docker-tower with an empty OPENCODE_GO_API_KEY. Never printed. Not deployed: the compose file
#    refuses to start without the model key, which only the owner has.
# 3. Repo webhook to http://pr-agent:3000/api/v1/gitea_webhooks (JSON, PR + PR comment + PR sync
#    events), signed with the stack's secret (read from the stack env when the stack already exists).
#    A webhook with that URL is updated instead, so its secret always matches the stack's. Deliveries
#    fail until the stack is deployed; harmless.
#
# Then (owner): Komodo -> Stacks -> pr-agent -> Environment: fill OPENCODE_GO_API_KEY, Deploy.
#
# Undo: Komodo -> Stacks -> pr-agent -> Destroy, delete the stack; in Forgejo, delete the webhook
# (repo Settings -> Webhooks) and the user pr-agent-bot (Site administration -> Users), which drops its
# token and collaborator role.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
# forgejo CLI in the container; pvehost's shell is the only one that parses it, so each argument is quoted once
FJ() { PVE "pct exec 104 -- docker exec -u 1000 forgejo forgejo $(printf '%q ' "$@")"; }

echo "== 1. Forgejo: pr-agent-bot"
drop_setup_user() {
  if FJ admin user delete --username ops-setup >/dev/null 2>&1; then echo "setup user: deleted (token revoked)"
  else echo "setup user: NOT deleted: delete user ops-setup in Forgejo (Site administration > Users)"; fi
}
FJ admin user delete --username ops-setup >/dev/null 2>&1 || true   # left over from a killed run
FJ admin user create --admin --username ops-setup --email ops-setup@homelab.lan --random-password \
   --random-password-length 32 --must-change-password=false >/dev/null || { echo "setup user: FAILED"; exit 1; }
trap drop_setup_user EXIT
ADMIN_TOKEN=$(FJ admin user generate-access-token -u ops-setup -t setup \
                --scopes write:admin,write:repository,read:user --raw 2>/dev/null) || ADMIN_TOKEN=
[ -n "$ADMIN_TOKEN" ] || { echo "admin token: FAILED"; exit 1; }
export ADMIN_TOKEN

if FJ admin user list | awk '{print $2}' | grep -x pr-agent-bot >/dev/null; then   # not -q: pipefail
  echo "user pr-agent-bot: exists (left as is)"
else
  FJ admin user create --username pr-agent-bot --email pr-agent-bot@homelab.lan --random-password \
     --random-password-length 32 --must-change-password=false >/dev/null \
    && echo "user pr-agent-bot: created" || { echo "user pr-agent-bot: FAILED"; exit 1; }
fi

python3 - <<'PY' || exit 1
import json, os, sys, urllib.error, urllib.request
API = "http://192.168.1.248:3200/api/v1"
H = {"Authorization": f"token {os.environ['ADMIN_TOKEN']}", "Content-Type": "application/json"}
def api(method, path, body=None):
    req = urllib.request.Request(API + path, json.dumps(body).encode() if body is not None else None, H, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or "null")
    except urllib.error.HTTPError as e:
        return e.code, None
ok = True
st, _ = api("PATCH", "/admin/users/pr-agent-bot", {"login_name": "pr-agent-bot", "source_id": 0, "full_name": "PR-Agent"})
print(f"pr-agent-bot full name: {st}"); ok &= st == 200
st, _ = api("PUT", "/repos/diego/homelab-private/collaborators/pr-agent-bot", {"permission": "read"})
print(f"collaborator pr-agent-bot (read): {st}"); ok &= st == 204
st, perm = api("GET", "/repos/diego/homelab-private/collaborators/pr-agent-bot/permission")
print(f"pr-agent-bot permission reads back: {(perm or {}).get('permission')}"); ok &= st == 200 and (perm or {}).get("permission") == "read"
sys.exit(0 if ok else 1)
PY

echo "== 2. Komodo stack pr-agent"
# exit 0: stack exists, 3: missing, anything else: Komodo unreachable (stop before making a token)
st=0; python3 - <<'PY' || st=$?
import json, os, sys, urllib.request
req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/read/ListStacks", json.dumps({}).encode(),
        {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
         "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
with urllib.request.urlopen(req, timeout=60) as r:
    sys.exit(0 if "pr-agent" in {s["name"] for s in json.loads(r.read())} else 3)
PY
if [ "$st" -eq 0 ]; then
  echo "komodo: stack 'pr-agent' already exists; config and token left as they are"; PR_AGENT_FORGEJO_TOKEN=
elif [ "$st" -ne 3 ]; then
  echo "komodo: cannot list stacks"; exit 1
else
  # Fixed name: Forgejo refuses a second one, so a run that failed after this stops here instead of
  # piling up tokens (delete the old one in Forgejo first)
  PR_AGENT_FORGEJO_TOKEN=$(FJ admin user generate-access-token -u pr-agent-bot -t pr-agent \
                             --scopes write:repository,write:issue,read:user --raw 2>/dev/null) || PR_AGENT_FORGEJO_TOKEN=
  [ -n "$PR_AGENT_FORGEJO_TOKEN" ] || { echo "pr-agent-bot token: FAILED"; exit 1; }
  echo "pr-agent-bot token: made (goes only into the stack env)"
fi
export PR_AGENT_FORGEJO_TOKEN

python3 - <<'PY'
import json, os, re, secrets, sys, urllib.error, urllib.request
def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(f"{os.environ['KOMODO_URL']}/{kind}/{typ}", json.dumps(params).encode(),
            {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
             "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

NAME, SERVER, RUN_DIR = "pr-agent", "docker-tower", "docker-compose/pr-agent"
tok = os.environ.get("PR_AGENT_FORGEJO_TOKEN", "")
if tok:
    servers = {s["name"]: s["id"] for s in komodo("read", "ListServers", {})}
    if SERVER not in servers:
        sys.exit(f"komodo: server {SERVER} not found; stack not created")
    env = (f"PR_AGENT_FORGEJO_TOKEN={tok}\nPR_AGENT_WEBHOOK_SECRET={secrets.token_hex(32)}\n"
           "OPENCODE_GO_API_KEY=\n")
    config = {"server_id": servers[SERVER], "project_name": NAME,
              "git_provider": "github.com", "git_https": True, "repo": "dcvdiego/homelab", "branch": "main",
              "run_directory": RUN_DIR, "file_paths": ["docker-compose.yml"],
              "env_file_path": ".env", "environment": env, "auto_pull": False, "webhook_enabled": False, "send_alerts": True}
    try:
        komodo("write", "CreateStack", {"name": NAME, "config": config})
    except Exception as e:  # the token already exists in Forgejo: say so instead of a bare traceback
        sys.exit(f"komodo: CreateStack failed ({e.__class__.__name__} {getattr(e, 'code', '')}); stack not "
                 "created. Delete pr-agent-bot's token 'pr-agent' in Forgejo before rerunning")

got = (komodo("read", "GetStack", {"stack": NAME}) or {}).get("config") or {}
envs = dict(l.split("=", 1) for l in (got.get("environment") or "").splitlines() if "=" in l)
bad = [k for k in ("PR_AGENT_FORGEJO_TOKEN", "PR_AGENT_WEBHOOK_SECRET") if not envs.get(k, "").strip()]
if (got.get("run_directory") or "").strip() != RUN_DIR:
    bad.append(f"run_directory={got.get('run_directory')!r}")
print(f"komodo: stack '{NAME}' {'created' if tok else 'exists'}, read-back: {'ok' if not bad else 'DIFFERS: ' + ', '.join(bad)}")
if bad:
    if tok:
        print("the stack did not read back: delete pr-agent-bot's token 'pr-agent' in Forgejo (and the stack, "
              "if it exists) before rerunning")
    sys.exit(1)
key_set = bool(envs.get("OPENCODE_GO_API_KEY", "").strip())

print("== 3. Forgejo webhook")
API = "http://192.168.1.248:3200/api/v1"
URL = "http://pr-agent:3000/api/v1/gitea_webhooks"   # on the forgejo-hooks network
H = {"Authorization": f"token {os.environ['ADMIN_TOKEN']}", "Content-Type": "application/json"}
def api(method, path, body=None):
    req = urllib.request.Request(API + path, json.dumps(body).encode() if body is not None else None, H, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read() or "null")
    except urllib.error.HTTPError as e:
        return e.code, None
st, hooks = api("GET", "/repos/diego/homelab-private/hooks")
if st != 200:
    sys.exit(f"webhooks: cannot list ({st})")
# Forgejo never returns a hook's secret, so an existing hook gets the stack's secret again: a recreated
# stack (new secret) and an old hook would otherwise disagree and every delivery would fail its signature
hook = {"active": True, "branch_filter": "*",
        "events": ["pull_request", "pull_request_sync", "pull_request_comment"],
        "config": {"url": URL, "content_type": "json", "http_method": "post",
                   "secret": envs["PR_AGENT_WEBHOOK_SECRET"].strip()}}
old = [x for x in hooks or [] if (x.get("config") or {}).get("url") == URL]
# ALLOWED_HOST_LIST is instance-wide: count every other webhook Forgejo has (all repos, plus system and
# default hooks); counts only, a hook URL can hold a token
others, unknown = len(hooks or []) - len(old), []
page = 1
while True:
    st, repos = api("GET", f"/repos/search?limit=50&page={page}")
    data = (repos or {}).get("data") or [] if st == 200 else []
    if st != 200:
        unknown.append(f"repo list ({st})")
    for r in data:
        if r.get("full_name") != "diego/homelab-private":
            st2, h2 = api("GET", f"/repos/{r['full_name']}/hooks")
            if st2 == 200:
                others += len(h2 or [])
            else:
                unknown.append(f"a repo's hooks ({st2})")
    if len(data) < 50:
        break
    page += 1
st3, sys_hooks = api("GET", "/admin/hooks?type=all")
if st3 == 200:
    others += len(sys_hooks or [])
else:
    unknown.append(f"system hooks ({st3})")
if unknown:
    print(f"WARNING: could not list every webhook ({', '.join(unknown)}); check each repo's Settings -> "
          "Webhooks and Site administration -> Webhooks")
if others:
    print(f"WARNING: {others} other webhook(s) on this Forgejo: FORGEJO__webhook__ALLOWED_HOST_LIST=pr-agent:3000 "
          "now blocks them; check each repo's Settings -> Webhooks and Site administration -> Webhooks")
elif not unknown:
    print("other webhooks on this Forgejo: none")
if old:
    st, h = api("PATCH", f"/repos/diego/homelab-private/hooks/{old[0]['id']}", hook)
    print(f"webhook: {'updated (secret set from the stack env)' if st == 200 else f'update FAILED ({st})'}")
    ok = st == 200
else:
    st, h = api("POST", "/repos/diego/homelab-private/hooks", {"type": "gitea", **hook})
    print(f"webhook: {'created' if st == 201 else f'FAILED ({st})'}")
    ok = st == 201
if not ok:
    sys.exit(1)
print(f"webhook events: {', '.join(sorted((h or {}).get('events') or []))}")
print("next (owner): Komodo -> Stacks -> pr-agent -> Environment: " +
      ("OPENCODE_GO_API_KEY is set; deploy" if key_set else "fill OPENCODE_GO_API_KEY, then Deploy"))
PY
