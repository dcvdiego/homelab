# pvehost: NUT's upsd (TCP 3493) answers only localhost and docker-prod (192.168.1.224), not the whole LAN.
# PR-Agent review on #122: upsd serves UPS state without a login and has no client ACL, so any LAN
# device (IoT included) could read it. docker-prod is the only remote client (nut-exporter, Home
# Assistant), checked with `ss` on 2026-12-17.
#
# 1. Install ops/pvehost/nut/nut-guard.nft + nut-guard.service (own nft table inet nut_guard, port 3493
#    only, loaded before upsd at boot), check the syntax, enable and start it.
#    Before that, docker-prod must be able to connect to 3493 (direct TCP test from CT 101); if it can't,
#    nothing is installed (the guard can't be checked against a baseline that is already broken).
# 2. Check from both sides: from this runner (docker-tower, 192.168.1.248) port 3493 must now time out;
#    from docker-prod the same direct TCP test must still connect. Only if that one fails (the guard
#    blocked docker-prod) is the table removed again. The Prometheus job is then reported, not acted on.
#
# Undo: ssh pve-root 'systemctl disable nut-guard; nft delete table inet nut_guard;
#   rm /etc/systemd/system/nut-guard.service /etc/nut/nut-guard.nft; systemctl daemon-reload'
#   (the unit has no ExecStop on purpose: stopping it doesn't reopen upsd).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PROM=http://192.168.1.224:9090

nut_health() {
  curl -fsS "$PROM/api/v1/targets?state=active" \
    | jq -r '[.data.activeTargets[] | select(.labels.job == "nut") | .health] | first // "none"'
}

from_prod() {
  PVE 'pct exec 101 -- timeout 5 bash -c "exec 3<>/dev/tcp/192.168.1.148/3493"' >/dev/null 2>&1
}

echo "== 0. baseline"
from_prod || { echo "docker-prod can't reach 192.168.1.148:3493 even without the guard: nothing installed"; exit 1; }
echo "from docker-prod: connects"

echo "== 1. install"
if ! PVE 'set -e; umask 022; cat > /etc/nut/nut-guard.nft.new' < ops/pvehost/nut/nut-guard.nft; then
  echo "copy nft: FAILED"; exit 1
fi
if ! PVE 'set -e; umask 022; cat > /etc/systemd/system/nut-guard.service' < ops/pvehost/nut/nut-guard.service; then
  echo "copy unit: FAILED"; exit 1
fi
PVE 'sh -s' <<'SH' || { echo "install: FAILED"; exit 1; }
set -eu
/usr/sbin/nft -c -f /etc/nut/nut-guard.nft.new
mv /etc/nut/nut-guard.nft.new /etc/nut/nut-guard.nft
chmod 644 /etc/nut/nut-guard.nft
systemctl daemon-reload
systemctl enable nut-guard.service >/dev/null 2>&1
systemctl restart nut-guard.service
systemctl is-active nut-guard.service
/usr/sbin/nft list table inet nut_guard
SH

echo "== 2. check"
if timeout 5 bash -c 'exec 3<>/dev/tcp/192.168.1.148/3493' 2>/dev/null; then
  echo "from docker-tower: port 3493 still OPEN: guard not effective"; exit 1
fi
echo "from docker-tower (192.168.1.248): blocked"
if ! from_prod; then
  echo "from docker-prod (192.168.1.224): BLOCKED by the guard: removing it again"
  PVE 'systemctl disable nut-guard.service; /usr/sbin/nft delete table inet nut_guard' >/dev/null 2>&1 || true
  exit 1
fi
echo "from docker-prod (192.168.1.224): connects"
sleep 35   # two scrapes (15 s) after the guard: health is the last scrape's
echo "prometheus job nut: $(nut_health || echo unknown) (reported only)"
PVE '/usr/sbin/nft list chain inet nut_guard input' | grep -o 'counter packets [0-9]* bytes [0-9]*' | sed 's/^/dropped so far (v4, v6): /'
echo "done"
