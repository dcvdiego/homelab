# pvehost: ship the systemd journal to Loki with Grafana Alloy, so pvehost's logs (Proxmox, kernel, NUT,
# smartd, sshd, CT start/stop) sit next to the containers' in Grafana. Until now Loki had only docker-prod.
#
# 1. Grafana's apt repo, with its signing key checked against the fingerprint below (B53A…8545, the
#    key apt.grafana.com serves since 2023), in its own keyring that only this repo may use.
# 2. apt install alloy; config from this commit (ops/pvehost/alloy/config.alloy), memory cap drop-in,
#    no usage reporting to Grafana Labs, HTTP UI on 127.0.0.1 only; alloy in group systemd-journal.
# 3. Start it, then ask Loki for pvehost lines (the first start reads back 12 h of journal).
#
# Disk and space: about 0.5 MB of journal a day; Loki keeps 14 days. Alloy writes only its read position.
#
# Undo: ssh pve-root 'systemctl disable --now alloy; apt-get purge -y alloy;
#   rm -rf /etc/systemd/system/alloy.service.d /etc/apt/sources.list.d/grafana.sources
#   /etc/apt/keyrings/grafana.gpg /var/lib/alloy; systemctl daemon-reload; apt-get update'
# The lines already in Loki age out after 14 days.
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. Grafana apt repo"
PVE 'sh -s' <<'SH' || { echo "apt repo: FAILED"; exit 1; }
set -eu
FPR=B53AE77BADB630A683046005963FA27710458545
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
curl -fsSL https://apt.grafana.com/gpg.key -o "$tmp/key"
got=$(gpg --show-keys --with-colons "$tmp/key" | awk -F: '/^fpr/{print $10; exit}')
[ "$got" = "$FPR" ] || { echo "key fingerprint $got != $FPR: stopping"; exit 1; }
install -d -m 755 /etc/apt/keyrings
gpg --dearmor < "$tmp/key" > "$tmp/grafana.gpg"
if ! cmp -s "$tmp/grafana.gpg" /etc/apt/keyrings/grafana.gpg; then
  install -m 644 "$tmp/grafana.gpg" /etc/apt/keyrings/grafana.gpg; echo "keyring: written"
else echo "keyring: unchanged"; fi
cat > "$tmp/grafana.sources" <<'EOF'
Types: deb
URIs: https://apt.grafana.com
Suites: stable
Components: main
Signed-By: /etc/apt/keyrings/grafana.gpg
EOF
if ! cmp -s "$tmp/grafana.sources" /etc/apt/sources.list.d/grafana.sources; then
  install -m 644 "$tmp/grafana.sources" /etc/apt/sources.list.d/grafana.sources; echo "sources: written"
else echo "sources: unchanged"; fi
SH

echo "== 2. install alloy and its config"
PVE 'sh -s' <<'SH' || { echo "install: FAILED"; exit 1; }
set -eu
export DEBIAN_FRONTEND=noninteractive
apt-get update -q -o Dir::Etc::sourcelist=sources.list.d/grafana.sources -o Dir::Etc::sourceparts=- \
  -o APT::Get::List-Cleanup=0 >/dev/null
if dpkg -s alloy >/dev/null 2>&1; then echo "alloy: already installed"
else apt-get install -y -q alloy >/dev/null; echo "alloy: installed"; fi
dpkg-query -W -f='alloy ${Version}\n' alloy
SH
if ! PVE 'set -e; umask 022; cat > /etc/alloy/config.alloy.new' < ops/pvehost/alloy/config.alloy; then
  echo "copy config: FAILED"; exit 1
fi
if ! PVE 'set -e; umask 022; mkdir -p /etc/systemd/system/alloy.service.d; cat > /etc/systemd/system/alloy.service.d/limits.conf' \
     < ops/pvehost/alloy/alloy.service.d-limits.conf; then
  echo "copy drop-in: FAILED"; exit 1
fi
PVE 'sh -s' <<'SH' || { echo "configure: FAILED"; exit 1; }
set -eu
/usr/bin/alloy validate /etc/alloy/config.alloy.new
chown root:alloy /etc/alloy/config.alloy.new; chmod 640 /etc/alloy/config.alloy.new
mv /etc/alloy/config.alloy.new /etc/alloy/config.alloy
# /etc/default/alloy is the package's; only CUSTOM_ARGS is ours
sed -i 's|^CUSTOM_ARGS=.*|CUSTOM_ARGS="--server.http.listen-addr=127.0.0.1:12345 --disable-reporting"|' /etc/default/alloy
grep -E '^(CONFIG_FILE|CUSTOM_ARGS)=' /etc/default/alloy
grep -q '^CUSTOM_ARGS=".*--disable-reporting' /etc/default/alloy || { echo "CUSTOM_ARGS not set"; exit 1; }
usermod -a -G systemd-journal alloy
id -nG alloy
systemctl daemon-reload
systemctl enable alloy >/dev/null 2>&1
systemctl restart alloy
sleep 10
systemctl is-active alloy
systemctl show alloy -p MemoryMax -p MemoryCurrent
journalctl -u alloy --since "-1min" --no-pager -o cat | grep -iE 'level=(error|warn)' | tail -5 || true
SH

echo "== 3. pvehost lines in Loki"
sleep 20
n=$(curl -fsS -G http://192.168.1.224:3100/loki/api/v1/query \
      --data-urlencode 'query=sum(count_over_time({host="pvehost"}[15m]))' \
    | jq -r '.data.result[0].value[1] // "0"')
echo "pvehost lines in Loki, last 15 min: $n"
curl -fsS http://192.168.1.224:3100/loki/api/v1/label/unit/values | jq -c '.data | map(select(test("nut|pve|smartd")))'
[ "$n" != "0" ] || { echo "no pvehost lines in Loki: check 'journalctl -u alloy' on pvehost"; exit 1; }
echo "done"
