# authentik (au.$DOMAIN) reachable without Cloudflare: step 1 of making it LAN and tailnet only.
#
# Why: it's a login page used a few times a year, always by people who have the LAN or the tailnet, so it
# doesn't need a public route. Today even pvehost and Immich reach it through Cloudflare, so closing that
# route alone would break both logins. This gives them the local path first and changes nothing else.
#
# 1. au.$DOMAIN gets its own Primary zone on both Technitium instances -> Traefik (docs/networking.md,
#    "Split-DNS names are per-host Primary zones"). Same code as 2026-12-24-floppy-split-dns.sh.
# 2. pvehost resolves through 1.1.1.1, not Technitium: one marked line in its /etc/hosts.
# 3. Checks that pvehost and the Immich container both fetch their OpenID configuration from Traefik's
#    LAN address. Only when this ends in "READY" is it safe to merge the PR that closes the public route.
#
# Undo: Technitium -> Zones -> delete au.$DOMAIN on both instances; on pvehost delete the /etc/hosts line
# ending in "# homelab: authentik local" (backup: /etc/hosts.bak-authentik-local).
set -u
cat > /tmp/authentik-dns.py <<'PY'
import json, os, random, socket, struct, sys, urllib.parse, urllib.request

SERVERS = [("docker-tower", "192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
           ("docker-prod", "192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])]
HOST, IP = "au", "192.168.1.224"
def api(ip, tok, path, **q):
    # The token is in the URL: errors are re-raised with the endpoint and error type only, so no
    # exception text that could carry the URL ever reaches the (agent-readable) log.
    q["token"] = tok
    try:
        with urllib.request.urlopen(f"http://{ip}:5380/api/{path}?{urllib.parse.urlencode(q)}", timeout=30) as r:
            d = json.load(r)
    except Exception as e:
        raise RuntimeError(f"{path}: {type(e).__name__} {getattr(e, 'code', '')}".rstrip()) from None
    if d.get("status") != "ok":
        raise RuntimeError(f"{path}: {d.get('status')} {d.get('errorMessage', '')}")
    return d["response"]


def answers(ip, name, qtype):
    # Answer count from a plain UDP DNS query (no dig on the runner); None if no reply after 3 tries
    q = b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0" + struct.pack(">HH", qtype, 1)
    for _ in range(3):
        qid = random.randrange(65536)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.settimeout(5)
        try:
            s.sendto(struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0) + q, (ip, 53))
            r = s.recv(4096)
            if struct.unpack(">H", r[:2])[0] == qid:
                return struct.unpack(">H", r[6:8])[0]
        except OSError:
            pass
        finally:
            s.close()
    return None


bad, found = 0, set()
for label, ip, tok in SERVERS:
    print(f"== {label} ({ip})")
    try:
        zones = {z["name"]: z["type"] for z in api(ip, tok, "zones/list")["zones"]}
        fwd = [n for n, t in zones.items() if t == "Forwarder"]
        if len(fwd) != 1:
            raise RuntimeError(f"expected one Forwarder zone, found {len(fwd)}")
        domain = fwd[0]
        found.add(domain)
        name = f"{HOST}.{domain}"
        t = zones.get(name)
        if t and t != "Primary":
            raise RuntimeError(f"a {t} zone already exists; left alone")
        if t:
            have = sorted(r["rData"]["ipAddress"] for r in
                          api(ip, tok, "zones/records/get", domain=name, zone=name)["records"] if r["type"] == "A")
            if have != [IP]:
                raise RuntimeError(f"its own zone already says {have}; left alone (fix it by hand)")
            what = "unchanged"
        else:
            api(ip, tok, "zones/create", zone=name, type="Primary")
            try:
                api(ip, tok, "zones/records/add", zone=name, domain=name, type="A", ipAddress=IP, ttl=3600)
            except Exception:
                # An empty zone would answer NODATA for A too, hiding the Forwarder record: undo it
                try:
                    api(ip, tok, "zones/delete", zone=name)
                    print(f"  {HOST}: record add failed; empty zone removed again")
                except Exception as e2:
                    print(f"  {HOST}: record add failed AND the empty zone couldn't be removed ({e2});"
                          " delete it by hand or the name won't resolve")
                raise
            what = "created"
        a, aaaa, https = (answers(ip, name, qt) for qt in (1, 28, 65))
        ok = a == 1 and aaaa == 0 and https == 0
        verdict = "ok" if ok else ("NO ANSWER" if None in (a, aaaa, https) else "LEAKS")
        print(f"  {HOST}: {what}; answers A={a}/1 AAAA={aaaa} HTTPS={https}: {verdict}")
        ns = answers(ip, domain, 2)
        print(f"  rest of the domain still forwarded (NS lookup): {'ok' if ns else 'FAILED'}")
        bad += (not ok) + (not ns)
    except Exception as e:
        print(f"  {HOST}: FAILED: {e}")
        bad += 1
if len(found) != 1:
    print("the instances don't agree on the domain")
    bad += 1
else:
    with open(sys.argv[1], "w") as out:
        out.write(found.pop())
sys.exit(1 if bad else 0)
PY
domfile=$(mktemp)
rc=0
python3 /tmp/authentik-dns.py "$domfile" || rc=$?
DOMAIN=$(cat "$domfile")
rm -f /tmp/authentik-dns.py "$domfile"
[ "$rc" = 0 ] || { echo "DNS step failed: pvehost not touched, don't close the public route"; exit 1; }
[[ "$DOMAIN" =~ ^[a-z0-9.-]+$ ]] || { echo "unexpected domain value; stopping"; exit 1; }

PVE() { ssh -F "$OPS_SSH_CONFIG" pve "$@"; }

echo "== pvehost"
PVE "bash -s -- au.$DOMAIN" <<'SH' || { echo "pvehost: FAILED, don't close the public route"; exit 1; }
set -euo pipefail
name=$1 ip=192.168.1.224 mark='# homelab: authentik local'
line="$ip $name $mark"
if grep -qxF "$line" /etc/hosts; then
  echo "  /etc/hosts: unchanged"
elif grep -vE '^[[:space:]]*#' /etc/hosts | grep -qwF "$name"; then
  echo "  /etc/hosts already has another entry for this name; left alone"; exit 1
else
  cp -p /etc/hosts /etc/hosts.bak-authentik-local
  [ -z "$(tail -c1 /etc/hosts)" ] || echo >> /etc/hosts
  echo "$line" >> /etc/hosts
  echo "  /etc/hosts: line added"
fi
# curl's own errors name the host, so only its exit code is printed
got=$(curl -fs -m 15 -o /dev/null -w '%{http_code} %{remote_ip}' "https://$name/application/o/pvehost/.well-known/openid-configuration" 2>/dev/null) ||
  got="$got (curl exit $?)"
echo "  Proxmox's OpenID configuration: $got"
[ "$got" = "200 $ip" ]
SH

echo "== Immich"
# The container resolves through docker-prod's Technitium; an old answer can be cached for a few minutes.
PVE "pct exec 101 -- bash -s -- au.$DOMAIN" <<'SH' || { echo "Immich: FAILED, don't close the public route"; exit 1; }
set -euo pipefail
name=$1 ip=192.168.1.224 got=
for _ in $(seq 1 20); do
  got=$(timeout 20 docker exec immich_server node -e '
    const n = process.argv[1];
    require("dns").lookup(n, { all: true }, async (e, a) => {
      if (e) { console.log("lookup " + e.code); return; }
      const ips = a.map((x) => x.address).join(",");
      try {
        const r = await fetch(`https://${n}/application/o/immich/.well-known/openid-configuration`,
          { signal: AbortSignal.timeout(10000) });
        console.log(r.status + " " + ips);
      } catch (x) { console.log("fetch failed " + ips); }
    });' "$name") || got="docker exec failed"
  [ "$got" = "200 $ip" ] && break
  sleep 15
done
echo "  Immich's OpenID configuration: $got"
[ "$got" = "200 $ip" ]
SH
echo "READY: authentik works without Cloudflare for Proxmox and Immich; the public route can be closed"
