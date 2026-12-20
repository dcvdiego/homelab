# docker-prod (CT 101): turn off systemd-resolved, which fails at every boot and which nothing uses.
#
# Why it fails: Tailscale (DNS mode "direct") rewrites /etc/resolv.conf on every network change and
# restarts systemd-resolved each time if it is running. At boot Docker's bridges cause 6 restarts in
# about 5 s; systemd allows 5 starts in 10 s, so it ends as failed (start-limit-hit), on 2026-12-04,
# 12-18 and 12-20. Restarting it would only last until the next boot.
#
# Why it isn't needed: /etc/resolv.conf points at Tailscale (100.100.100.100), nsswitch.conf has no
# "resolve", and the copy Tailscale restores when it stops has 1.1.1.1. It has been down since
# 2026-12-04 with DNS working.
#
# Keeps /etc/systemd/resolved.conf.d/no-stub-listener.conf: without it, a resolved turned on again
# would take :53 from technitium-dns. Stops if something does depend on resolved; turns it back on if
# lookups fail afterwards.
#
# Undo: ssh pve-root "pct exec 101 -- sh -c 'systemctl reset-failed systemd-resolved; systemctl enable --now systemd-resolved'"
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PVE 'pct exec 101 -- sh -s' <<'SH' || { echo "systemd-resolved: FAILED"; exit 1; }
set -eu
U=systemd-resolved
state() { echo "$(systemctl is-active $U 2>/dev/null || true), $(systemctl is-enabled $U 2>/dev/null || true)"; }
lookup() { for _ in 1 2 3; do getent hosts github.com >/dev/null && return 0; sleep 2; done; return 1; }

case $(readlink -f /etc/resolv.conf) in
  /run/systemd/resolve/*) echo "/etc/resolv.conf comes from $U: leaving it alone"; exit 1 ;;
esac
if grep -q '^nameserver 127\.0\.0\.53' /etc/resolv.conf; then echo "/etc/resolv.conf uses $U's stub: leaving it alone"; exit 1; fi
if grep -Eq '^hosts:.*[[:space:]]resolve([[:space:]]|$)' /etc/nsswitch.conf; then echo "nsswitch.conf uses $U: leaving it alone"; exit 1; fi
[ -f /etc/systemd/resolved.conf.d/no-stub-listener.conf ] || { echo "no-stub-listener.conf is missing: look first"; exit 1; }
lookup || { echo "lookups already fail before the change: look first"; exit 1; }

echo "before: $(state)"
systemctl disable --now $U 2>/dev/null
systemctl reset-failed $U 2>/dev/null || true
echo "after: $(state)"
if ! lookup; then
  echo "lookups fail: turning $U back on"
  systemctl enable --now $U || echo "could NOT turn $U back on"
  echo "now: $(state)"
  exit 1
fi
echo "lookups: ok"
[ "$(state)" = "inactive, disabled" ] || { echo "expected inactive, disabled"; exit 1; }
failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
echo "failed units on docker-prod now: ${failed:-none}"
echo done
SH
