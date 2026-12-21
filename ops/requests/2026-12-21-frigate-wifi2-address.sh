#!/usr/bin/env bash
# Frigate: the second WiFi camera moved to 192.168.1.70. FRIGATE_WIFI2_IP in the frigate stack still has
# its old address, where nothing answers, so it has sent no frames since at least 2026-12-10 and
# "Frigate camera has no frames" fires for it.
#
# 1. Read only: from inside the frigate container, open the camera's RTSP stream at the new address with
#    the login Frigate already uses. One attempt per stream: Reolink locks the account after about 5
#    failed logins. Stops here, nothing changed, if either doesn't open.
# 2. Komodo: set FRIGATE_WIFI2_IP in the frigate stack env (other lines kept, values never printed),
#    redeploy. Frigate restarts: about a minute without detection or recording on every camera.
# 3. Wait until that camera sends frames, and list every camera's fps.
#
# Undo: Komodo -> Stacks -> frigate -> Config -> Environment, put the old address back, redeploy.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PROM=http://192.168.1.224:9090
NEW_IP=192.168.1.70

echo "== 1. Camera at $NEW_IP"
PVE "pct exec 101 -- sh -s -- $NEW_IP" <<'SH' || { echo "nothing changed"; exit 1; }
set -eu
# The URL holds the login, so ffprobe's messages are never printed, only a reason.
docker exec frigate sh -c '
  p=$(ls /usr/lib/ffmpeg/*/bin/ffprobe 2>/dev/null | tail -n 1); [ -n "$p" ] || p=$(command -v ffprobe) || { echo "no ffprobe in the container"; exit 1; }
  for s in main sub; do
    if out=$(timeout 25 "$p" -v error -rtsp_transport tcp -select_streams v:0 -show_entries stream=codec_name,width,height \
             -of csv=p=0 "rtsp://$FRIGATE_WIFI_USER:$FRIGATE_WIFI_PASSWORD@$1:554/h264Preview_01_$s" 2>&1); then
      echo "$s stream: $(printf "%s\n" "$out" | grep -E "^[a-z0-9]+,[0-9]+,[0-9]+" | head -n 1)"
    else
      case $out in *401*|*nauthorized*) why="login refused" ;; *404*) why="no such stream" ;; *) why="no answer or not RTSP" ;; esac
      echo "$s stream: FAILED ($why)"; exit 1
    fi
  done' sh "$1"
SH

echo "== 2. Komodo: frigate stack env, redeploy"
NEW_IP="$NEW_IP" python3 - <<'PY' || exit 1
import json, os, sys, time, urllib.request

def komodo(kind, typ, params, timeout=60):
    req = urllib.request.Request(os.environ["KOMODO_URL"] + "/" + kind + "/" + typ, json.dumps(params).encode(),
                                 {"Content-Type": "application/json", "x-api-key": os.environ["KOMODO_API_KEY"],
                                  "x-api-secret": os.environ["KOMODO_API_SECRET"]}, method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read() or "null")

NAME, KEY, NEW = "frigate", "FRIGATE_WIFI2_IP", os.environ["NEW_IP"]

def is_key(l):
    return "=" in l and l.split("=", 1)[0].strip() == KEY

def value(l):
    return l.split("=", 1)[1].strip().strip("'\"")

def env_lines():
    return (komodo("read", "GetStack", {"stack": NAME})["config"].get("environment") or "").splitlines()

before = env_lines()
hits = [l for l in before if is_key(l)]
if len(hits) != 1:
    sys.exit(f"{KEY}: found {len(hits)} times in the stack env, expected 1; nothing changed")
if value(hits[0]) == NEW:
    print(f"env: {KEY} is already {NEW}")
else:
    after = [f"{KEY}={NEW}" if is_key(l) else l for l in before]
    sid = komodo("read", "GetStack", {"stack": NAME})["_id"]
    sid = sid["$oid"] if isinstance(sid, dict) else sid
    komodo("write", "UpdateStack", {"id": sid, "config": {"environment": "\n".join(after) + "\n"}})
    got = env_lines()
    if [l.strip() for l in got if l.strip()] != [l.strip() for l in after if l.strip()]:
        sys.exit("env read-back: DIFFERS from what was written; not deploying")
    print(f"env: {KEY} {value(hits[0])} -> {NEW}; the other lines are unchanged")

uid = komodo("execute", "DeployStack", {"stack": NAME}, timeout=300)["_id"]["$oid"]
u = {}
for _ in range(120):
    u = komodo("read", "GetUpdate", {"id": uid})
    if u.get("status") == "Complete":
        break
    time.sleep(5)
print("komodo: deploy frigate: " + ("ok" if u.get("success") else "FAILED"))
if not u.get("success"):
    for log in u.get("logs", []):
        if not log.get("success", True):
            print("  failed stage: " + str(log.get("stage")))   # stage names only: logs could echo the env
    sys.exit(1)
PY

echo "== 3. Frames"
# The live config may use another name than the repo's wifi_cam2: read which stream uses FRIGATE_WIFI2_IP.
cam=$(PVE 'pct exec 101 -- sh -s' <<'SH'
awk '/^    [A-Za-z0-9_]+:[[:space:]]*$/ {n=$1; sub(/:$/, "", n)} /FRIGATE_WIFI2_IP.*_main/ {print n; exit}' /docker/frigate/config/config.yml
SH
) || cam=""
[ -n "$cam" ] || { echo "could not find the camera that uses FRIGATE_WIFI2_IP in the live config"; exit 1; }
fps=0
for _ in $(seq 1 24); do
  sleep 10
  # only samples scraped after the restart: a stale one can't pass, the camera was at 0 before
  fps=$(curl -fsS -G "$PROM/api/v1/query" --data-urlencode "query=frigate_camera_fps{camera_name=\"$cam\"}" \
        | jq -r '.data.result[0].value[1] // "0"') || fps=0
  awk -v f="$fps" 'BEGIN {exit !(f >= 1)}' && break
done
curl -fsS -G "$PROM/api/v1/query" --data-urlencode 'query=frigate_camera_fps' \
  | jq -r '.data.result[] | "\(.metric.camera_name): \(.value[1]) fps"' | sort
awk -v f="$fps" 'BEGIN {exit !(f >= 1)}' || { echo "$cam: still no frames after 4 min; see docker logs frigate"; exit 1; }
echo "done: $cam sends frames"
