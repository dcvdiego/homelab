# Split DNS for floppy.$DOMAIN: its own Primary zone on both Technitium instances, like every other
# local *.$DOMAIN name since 2026-12-16 (docs/networking.md, "Split-DNS names are per-host Primary
# zones"). 2026-12-20-floppy.sh only added an A record in the $DOMAIN Forwarder zone, so AAAA and HTTPS
# (type 65) lookups were forwarded to Cloudflare: phones on Wi-Fi/tailnet got Traefik's IPv4 address
# plus Cloudflare's IPv6 addresses and ECH keys, and the browser refused the certificate (HSTS, no way
# to continue). Same code as ops/requests/2026-12-16-split-dns-host-zones.sh (api, answers, the
# create-then-verify step), limited to this one name: nothing else is touched.
#
# Undo: Technitium -> Zones -> delete floppy.$DOMAIN on both instances; the Forwarder-zone A record
# then answers again as before.
set -u
cat > /tmp/floppy-dns.py <<'PY'
import json, os, random, socket, struct, sys, urllib.parse, urllib.request

SERVERS = [("docker-tower", "192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
           ("docker-prod", "192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])]
HOST, IP = "floppy", "192.168.1.224"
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


bad = 0
for label, ip, tok in SERVERS:
    print(f"== {label} ({ip})")
    try:
        zones = {z["name"]: z["type"] for z in api(ip, tok, "zones/list")["zones"]}
        fwd = [n for n, t in zones.items() if t == "Forwarder"]
        if len(fwd) != 1:
            raise RuntimeError(f"expected one Forwarder zone, found {len(fwd)}")
        domain = fwd[0]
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
sys.exit(1 if bad else 0)
PY
python3 /tmp/floppy-dns.py
rc=$?
rm -f /tmp/floppy-dns.py
exit $rc
