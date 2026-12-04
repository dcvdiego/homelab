#!/bin/sh
# Nightly Terraform drift check: the tfstate stack's "drift" service (docs/terraform.md -> Drift).
#
# Clones main, runs `terraform plan -detailed-exitcode` against pvehost with a read-only token, and
# pushes to ntfy when the plan isn't empty (exit 2: someone changed a container in the Proxmox UI, or
# merged code that was never applied) or when the check itself fails. Only the resource headers and the
# Plan: line go to stdout (docker logs, Loki, which has no auth); the full plan, attribute values included,
# stays in the container: `docker exec tfstate-drift cat /tmp/drift/plan.log` (replaced by the next check).
#
# Usage: drift.sh [loop|once|notify-test]   (loop: once a day at $DRIFT_AT UTC; the image has no tzdata)
# Exit codes of `once`: 0 no drift, 2 drift, 1 check failed, 3 not configured, 4 another check running.
# notify-test exits 1 when the push doesn't get a 200.
set -u

REPO=${DRIFT_REPO:-https://github.com/dcvdiego/homelab}
AT=${DRIFT_AT:-03:30}
W=/tmp/drift

log() { echo "$(date -u '+%F %T') drift: $*"; }

# notify <title> <tags> <priority> <body>
# Raw HTTP/1.0 over BusyBox nc: the token reaches the socket through the shell's builtin printf, so it is
# never on an argv (`sudo docker top`, allowed for the read-only ai-agent user, shows argv; wget --header
# would put it there). Plain http only: ntfy is reached over the internal Docker network.
notify() {
  if [ -z "${NTFY_TOKEN:-}" ]; then log "ntfy: no token, not sent: $1"; return 0; fi
  url=${NTFY_URL:-http://ntfy}; hp=${url#http://}; hp=${hp%%/*}
  host=${hp%%:*}; port=80; [ "$host" = "$hp" ] || port=${hp#*:}
  len=$(printf '%s' "$4" | wc -c | tr -d ' ')
  status=$(printf 'POST /%s HTTP/1.0\r\nHost: %s\r\nAuthorization: Bearer %s\r\nTitle: %s\r\nTags: %s\r\nPriority: %s\r\nContent-Length: %s\r\nConnection: close\r\n\r\n%s' \
             "${NTFY_TOPIC:-homelab}" "$hp" "$NTFY_TOKEN" "$1" "$2" "$3" "$len" "$4" \
           | nc -w 20 "$host" "$port" 2>/dev/null | head -n 1 | tr -d '\r')
  case $status in
    "HTTP/1."?" 200"*) ;;
    *) log "ntfy: push failed ($1): ${status:-no response}"; return 1 ;;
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
      what=$(grep -E '^  # .* (will be|must be)' "$W/plan.log" | sed 's/^  # //' | head -n 20)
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
  loop)
    log "daily at $AT UTC (repo $REPO)"
    [ -n "${PROXMOX_VE_API_TOKEN:-}" ] || log "WARNING: PROXMOX_VE_API_TOKEN empty: checks will be skipped until it is set"
    [ -n "${NTFY_TOKEN:-}" ] || log "WARNING: NTFY_TOKEN empty: drift and failures will only be logged, not pushed"
    last=""
    while :; do
      if [ "$(date -u +%H:%M)" = "$AT" ] && [ "$last" != "$(date -u +%F)" ]; then
        last=$(date -u +%F)
        run_check; log "check finished (exit $?)"
      fi
      sleep 30
    done
    ;;
  *) echo "usage: $0 [loop|once|notify-test]" >&2; exit 64 ;;
esac
