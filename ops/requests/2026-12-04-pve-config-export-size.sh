# pve-config-export: leave files over 50 MB in /root and /usr/local out of the daily host config tarball.
# The first export (2026-12-04) was 1.9 GB, almost all /root/jellyfin-201-backup-2026-09-22.tar.gz (an
# old one-off backup). Kept 14 deep, that is ~26 GB on /docker, and as a fresh gzip every night rustic
# can't dedup it, so ~1.9 GB would go off-site daily. Skipped files are listed in the journal.
#
# 1. pvehost: install this commit's /usr/local/sbin/pve-config-export.sh, run it once.
# 2. Delete earlier exports over 100 MB in /docker/backups/pvehost (only the 2026-12-04 one), once the new
#    export exists and is small.
#
# Undo: install the previous script from git (ops/pvehost/pve-config-export/ at the parent commit). The
# deleted export is a copy of host config that the new export also holds (minus the jellyfin archive,
# which stays in /root untouched).
set -u
PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== 1. pvehost: install, run"
if PVE 'set -e; umask 022; cat > /usr/local/sbin/pve-config-export.sh.new' < ops/pvehost/pve-config-export/pve-config-export.sh \
   && PVE 'sh -s' <<'SH'
set -e
chmod 700 /usr/local/sbin/pve-config-export.sh.new
bash -n /usr/local/sbin/pve-config-export.sh.new
mv /usr/local/sbin/pve-config-export.sh.new /usr/local/sbin/pve-config-export.sh
systemctl start pve-config-export.service
journalctl -u pve-config-export.service --since "-10min" --no-pager -o cat | grep -E '^(skipped|ok|tar failed)'
SH
then echo "pve-config-export: updated, export done"
else echo "pve-config-export: FAILED"; exit 1; fi

echo "== 2. remove oversized earlier exports"
PVE 'sh -s' <<'SH'
set -eu
D=/flash/subvols/subvol-100-disk-0/backups/pvehost
newest=$(ls -t "$D"/pvehost-config-*.tar.gz | head -n 1)
size=$(stat -c %s "$newest")
echo "newest: $(basename "$newest") $((size / 1024 / 1024)) MB"
if [ "$size" -gt $((100 * 1024 * 1024)) ]; then
  echo "newest export is still over 100 MB: nothing deleted"; exit 1
fi
find "$D" -maxdepth 1 -name 'pvehost-config-*.tar.gz' -size +100M -print -delete | sed 's/^/deleted: /'
ls -ln "$D"
SH
