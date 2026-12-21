# pvehost: turn off openipmi, failed since 2026-12-04. pvehost is a desktop board with no IPMI/BMC
# (no /dev/ipmi*); the service came in with ipmitool, which prometheus-node-exporter-collectors
# recommends. Left failed, it would trip the new "systemd unit failed" alert for nothing.
#
# Stops if an IPMI device exists after all. Undo: ssh pve-root 'systemctl enable --now openipmi'.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }
PVE 'sh -s' <<'SH' || { echo "openipmi: FAILED"; exit 1; }
set -eu
if ls /dev/ipmi* >/dev/null 2>&1; then echo "an IPMI device exists: leaving openipmi alone"; exit 1; fi
echo "before: $(systemctl is-active openipmi || true), $(systemctl is-enabled openipmi 2>/dev/null || true)"
systemctl disable --now openipmi >/dev/null 2>&1 || true
systemctl reset-failed openipmi 2>/dev/null || true
echo "after: $(systemctl is-active openipmi || true), $(systemctl is-enabled openipmi 2>/dev/null || true)"
failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')
echo "failed units on pvehost now: ${failed:-none}"
systemctl is-failed --quiet openipmi && { echo "openipmi still failed"; exit 1; }
echo done
SH
