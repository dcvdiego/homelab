#!/bin/sh
# Nightly Terraform drift check: the tfstate stack's "drift" service (docs/terraform.md -> Drift).
#
# Clones main, runs `terraform plan -detailed-exitcode` against pvehost with a read-only token, and
# pushes to ntfy when the plan isn't empty (exit 2: someone changed a container in the Proxmox UI, or
# merged code that was never applied) or when the check itself fails. Only the resource headers and the
# Plan: line go to stdout (docker logs, Loki, which has no auth); the full plan, attribute values included,
# stays in the container: `docker exec tfstate-drift cat /tmp/drift/plan.log` (replaced by the next check).
# After every nightly check it pushes to Uptime Kuma (up: the check ran, drift or not; down: it failed), so a
# dead container or a stuck loop shows up as a missed heartbeat.
#
# Usage: drift.sh [loop|once|notify-test|kuma-test]   (loop: once a day at $DRIFT_AT UTC; the image has no tzdata)
# Exit codes of `once`: 0 no drift, 2 drift, 1 check failed, 3 not configured, 4 another check running.
# notify-test and kuma-test (sends one "up" beat) exit 1 when the push doesn't get a 200.
set -u

REPO=${DRIFT_REPO:-https://github.com/dcvdiego/homelab}
AT=${DRIFT_AT:-03:30}
W=/tmp/drift

log() { echo "$(date -u '+%F %T') drift: $*"; }

# printf '<request>' | http <url>: raw HTTP/1.0 over BusyBox nc, prints the response (CRs removed). A pipe, not
# $(…): command substitution would strip the request's final CRLF. stdin is held open for 5 s because nc
# half-closes the connection when its input ends, and Kuma's Node server then drops it without answering.
# Tokens reach the socket through the shell's builtin printf, so they are never on an argv (`sudo docker
# top`, allowed for the read-only ai-agent user, shows argv; wget --header or a URL would put them there).
# Plain http only: ntfy and Kuma are reached over the internal Docker network.
http() {
  hp=${1#http://}; hp=${hp%%/*}; host=${hp%%:*}; port=80; [ "$host" = "$hp" ] || port=${hp#*:}
  { cat; sleep 5; } | nc -w 20 "$host" "$port" 2>/dev/null | tr -d '\r'
}

# notify <title> <tags> <priority> <body>
notify() {
  if [ -z "${NTFY_TOKEN:-}" ]; then log "ntfy: no token, not sent: $1"; return 0; fi
  url=${NTFY_URL:-http://ntfy}
  len=$(printf '%s' "$4" | wc -c | tr -d ' ')
  status=$(printf 'POST /%s HTTP/1.0\r\nHost: %s\r\nAuthorization: Bearer %s\r\nTitle: %s\r\nTags: %s\r\nPriority: %s\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
             "${NTFY_TOPIC:-homelab}" "${url#http://}" "$NTFY_TOKEN" "$1" "$2" "$3" "$len" "$4" | http "$url" | head -n 1)
  case $status in
    "HTTP/1."?" 200"*) ;;
    *) log "ntfy: push failed ($1): ${status:-no response}"; return 1 ;;
  esac
}

# kuma <up|down> <msg: no spaces>: Uptime Kuma push monitor "Terraform: drift check (push)"
kuma() {
  if [ -z "${KUMA_PUSH_TOKEN:-}" ]; then log "kuma: no push token, heartbeat not sent"; return 0; fi
  url=${KUMA_URL:-http://uptime-kuma:3001}
  resp=$(printf 'GET /api/push/%s?status=%s&msg=%s&ping= HTTP/1.0\r\nHost: %s\r\nConnection: close\r\n\r\n' \
             "$KUMA_PUSH_TOKEN" "$1" "$2" "${url#http://}" | http "$url")
  case $resp in
    *'"ok":true'*) log "kuma: heartbeat $1 ($2)" ;;   # Kuma's JSON answer; a 200 alone can be its web UI
    *) log "kuma: push failed ($1): $(printf '%s\n' "$resp" | sed -n '1p;$p' | tr '\n' ' ')"; return 1 ;;
  esac
}

fail() {
  log "FAILED: $1"
  notify "Terraform drift check failed" "x" "default" "$1
$2
Logs: docker logs tfstate-drift"
}

check() {
  if [ -z "${PROXMOX_VE_API_TOKEN:-}" ] || [ -z "${PGPASSWORD:-}" ]; then
    log "not configured (PROXMOX_VE_API_TOKEN or PGPASSWORD empty): skipped"
    return 3
  fi
  if ! { cd / && rm -rf "$W" && mkdir -p "$W"; }; then fail "could not prepare $W" "(container filesystem)"; return 1; fi
  if ! git clone -q --depth 1 "$REPO" "$W/repo" > "$W/git.log" 2>&1; then
    fail "git clone failed" "$(tail -n 3 "$W/git.log")"; return 1
  fi
  cd "$W/repo/terraform" || { fail "no terraform/ directory on main" "Moved or renamed? Update drift.sh."; return 1; }
  log "checking $(git -C "$W/repo" rev-parse --short HEAD)"
  if ! terraform init -input=false -no-color > "$W/init.log" 2>&1; then
    cat "$W/init.log"; fail "terraform init failed" "$(tail -n 5 "$W/init.log")"; return 1
  fi
  # -lock=false: a read-only plan must not block (or be blocked by) a plan/apply run from WSL
  terraform plan -input=false -no-color -lock=false -detailed-exitcode > "$W/plan.log" 2>&1
  rc=$?
  grep -E '^  # |^Plan:|^No changes' "$W/plan.log"
  case $rc in
    0) log "no drift" ;;
    2)
      summary=$(grep -E '^Plan:' "$W/plan.log")
      # Resource headers plus the changed attributes and their blocks ("~ memory {", "~ dedicated = 4096 -> 1536"):
      # ntfy needs a login, unlike Loki, so values go in the alert but not in the log. Terraform already
      # prints "(sensitive value)" for attributes the provider marks sensitive.
      what=$(awk '
        /^Terraform will perform the following actions/ { on = 1; next }
        !on { next }
        /^  # .* (will be|must be)/ { sub(/^  # /, ""); print; next }
        /^  (~|\+|-|-\/\+|\+\/-) resource / { next }
        /^ +(~|\+|-) / { sub(/^    /, "  "); print }
      ' "$W/plan.log" | head -n 30)
      log "DRIFT: $summary"
      notify "Terraform drift on pvehost" "warning" "high" "${summary:-Plan is not empty}
$what
Either the change was made outside Terraform (put it in terraform/ or undo it), or merged code was never applied.
Full plan: docker exec tfstate-drift cat $W/plan.log"
      ;;
    *) fail "terraform plan failed (exit $rc)" "$(grep -A3 -E '^(│ )?Error' "$W/plan.log" | head -n 8)"; rc=1 ;;
  esac
  return "$rc"
}

# One check at a time: a manual `once` and the nightly run share $W. flock is released when the process
# dies, so a killed run can't leave a stale lock.
run_check() {
  ( flock -n 9 || { log "another check is running: skipped"; exit 4; }; check ) 9>"$W.lock"
}

case "${1:-loop}" in
  once) run_check; exit $? ;;
  notify-test) notify "Terraform drift check ready" "white_check_mark" "low" \
                 "Nightly at $AT UTC from the tfstate stack. Alerts here on drift or when the check fails."; exit $? ;;
  kuma-test) kuma up test; exit $? ;;
  loop)
    log "daily at $AT UTC (repo $REPO)"
    [ -n "${PROXMOX_VE_API_TOKEN:-}" ] || log "WARNING: PROXMOX_VE_API_TOKEN empty: checks will be skipped until it is set"
    [ -n "${NTFY_TOKEN:-}" ] || log "WARNING: NTFY_TOKEN empty: drift and failures will only be logged, not pushed"
    [ -n "${KUMA_PUSH_TOKEN:-}" ] || log "WARNING: KUMA_PUSH_TOKEN empty: no Uptime Kuma heartbeat"
    last=""
    while :; do
      if [ "$(date -u +%H:%M)" = "$AT" ] && [ "$last" != "$(date -u +%F)" ]; then
        last=$(date -u +%F)
        run_check; rc=$?; log "check finished (exit $rc)"
        case $rc in
          0) kuma up no-drift ;;
          2) kuma up drift-found ;;    # the check works; the drift itself was pushed to ntfy
          1) kuma down check-failed ;;
        esac                           # 3 (not configured), 4 (busy): no beat, so Kuma alerts after 25 h
      fi
      sleep 30
    done
    ;;
  *) echo "usage: $0 [loop|once|notify-test|kuma-test]" >&2; exit 64 ;;
esac
