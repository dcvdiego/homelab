#!/usr/bin/env bash
# Download the newest release of each ZIM into /data/kiwix (docs/kiwix.md).
#
#   get-zim.sh [--prune] <dir>/<name> ...     e.g. get-zim.sh wikipedia/wikipedia_en_all_nopic
#   get-zim.sh [--prune] -f zims.txt           one <dir>/<name> per line, # comments allowed
#
# <name> is the filename without its _YYYY-MM.zim date. Downloads resume (wget -c) into <file>.part,
# are checked against the mirror's .sha256 and only then renamed to .zim, so the kiwix container
# (which picks up *.zim within 5 min) never sees a half-written file.
# --prune deletes older dated copies of the same name once the new one is verified.
# Safe to re-run (e.g. monthly from cron): names already at the newest date are skipped.
set -euo pipefail

MIRROR=${KIWIX_MIRROR:-https://download.kiwix.org/zim}
DEST=${KIWIX_DIR:-/data/kiwix}
prune=0 names=()

while (($#)); do
  case $1 in
    --prune) prune=1 ;;
    -f) shift; [[ -r ${1:-} ]] || { echo "!! -f needs a readable list file"; exit 1; }
        while read -r l || [[ -n $l ]]; do l=${l%%#*}; l=${l//[[:space:]]/}; [[ -n $l ]] && names+=("$l"); done <"$1" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) names+=("$1") ;;
  esac
  shift
done
((${#names[@]})) || { sed -n '2,12p' "$0"; exit 1; }
mkdir -p "$DEST"
cd "$DEST"

fail=0
for entry in "${names[@]}"; do
  dir=${entry%/*} name=${entry##*/}
  [[ $dir != "$entry" && -n $name ]] || { echo "!! $entry: expected <dir>/<name>"; fail=1; continue; }
  file=$(curl -fsSL "$MIRROR/$dir/" | grep -oE "\"${name}_[0-9]{4}-[0-9]{2}\.zim\"" | tr -d '"' | sort -u | tail -1) || true
  if [[ -z $file ]]; then echo "!! $entry: not found on the mirror"; fail=1; continue; fi
  if [[ -f $file ]]; then echo "== $file already here"; else
    echo ">> $file"
    want=$(curl -fsSL "$MIRROR/$dir/$file.sha256" | awk '{print $1}') || true
    if [[ -z $want ]]; then echo "!! $file: no checksum from the mirror, skipping"; fail=1; continue; fi
    if ! wget -c -q --show-progress -O "$file.part" "$MIRROR/$dir/$file"; then
      echo "!! $file: download failed, re-run to resume"; fail=1; continue
    fi
    echo "   verifying sha256"
    if [[ $(sha256sum "$file.part" | awk '{print $1}') != "$want" ]]; then
      echo "!! $file: checksum mismatch, deleting the .part"; rm -f "$file.part"; fail=1; continue
    fi
    mv "$file.part" "$file"
  fi
  if ((prune)); then
    for old in "${name}"_????-??.zim; do
      [[ -f $old && $old < $file ]] && { echo "   pruning $old"; rm -f -- "$old"; }
    done
  fi
done
exit $fail
