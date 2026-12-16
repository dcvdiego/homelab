# Split DNS: give every local *.$DOMAIN name its own Primary zone on both Technitium instances, so
# IPv6 and HTTPS lookups for it get an empty answer instead of Cloudflare's.
#
# Why: the local overrides were A records inside the $DOMAIN Forwarder zone. Technitium answers A from
# them but forwards every other type, so AAAA and HTTPS (type 65) came back from Cloudflare: phones on
# IPv6, and Chrome via the HTTPS record's ipv4hint, went out through Cloudflare Access instead of
# Traefik (seen 2026-12-16 with the Karakeep Android app over the tailnet). A Primary zone for the
# exact name is authoritative for all types: A -> Traefik, anything else -> NODATA. ntfy.$DOMAIN
# already worked this way. docker-tower was done by hand on 2026-12-16 (pve-root, same code); this
# repeats it (no changes expected there) and does docker-prod, the tailnet's resolver.
#
# Names: every A record in the Forwarder zone that points at 192.168.1.x (printed without the
# domain). The Forwarder-zone records stay; the more specific zone wins over them.
#
# Undo: Technitium -> Zones -> delete the per-host zones (<name>.$DOMAIN); the Forwarder-zone A
# records then answer again as before.
set -u
cat > /tmp/split-dns.py <<'PY'
import json, os, random, socket, struct, sys, urllib.parse, urllib.request

base, tok = sys.argv[1], os.environ["TOK"]
host = urllib.parse.urlparse(base).hostname


def api(path, **q):
    q["token"] = tok
    with urllib.request.urlopen(f"{base}/api/{path}?{urllib.parse.urlencode(q)}", timeout=30) as r:
        d = json.load(r)
    if d.get("status") != "ok":
        raise SystemExit(f"  {path}: {d.get('status')} {d.get('errorMessage', '')}")
    return d["response"]


def answers(name, qtype):
    # Plain UDP DNS query to this instance; returns the answer count (no dig on the runner)
    qid = random.randrange(65536)
    q = struct.pack(">HHHHHH", qid, 0x0100, 1, 0, 0, 0)
    q += b"".join(bytes([len(p)]) + p.encode() for p in name.split(".")) + b"\0"
    q += struct.pack(">HH", qtype, 1)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(5)
    s.sendto(q, (host, 53))
    r = s.recv(4096)
    return struct.unpack(">H", r[6:8])[0]


zones = {z["name"]: z["type"] for z in api("zones/list")["zones"]}
fwd = [n for n, t in zones.items() if t == "Forwarder"]
if len(fwd) != 1:
    raise SystemExit(f"  expected one Forwarder zone, found {len(fwd)}")
D = fwd[0]
recs = api("zones/records/get", domain=D, zone=D, listZone="true")["records"]
hosts = {}  # name -> all its local IPs (a name with several A records keeps all of them)
for r in recs:
    if r["type"] == "A" and r["name"] != D and r["rData"]["ipAddress"].startswith("192.168."):
        hosts.setdefault(r["name"], []).append(r["rData"]["ipAddress"])
short = lambda n: n[: -len(D) - 1]
bad = 0
for name, ips in sorted(hosts.items()):
    ips = sorted(set(ips))
    t = zones.get(name)
    if t and t != "Primary":
        print(f"  {short(name)}: a {t} zone already exists; left alone"); bad += 1; continue
    if not t:
        api("zones/create", zone=name, type="Primary")
    have = sorted(r["rData"]["ipAddress"] for r in api("zones/records/get", domain=name, zone=name)["records"]
                  if r["type"] == "A")
    if have != ips:
        # first one replaces whatever is there, the rest are added next to it
        for i, ip in enumerate(ips):
            api("zones/records/add", zone=name, domain=name, type="A", ipAddress=ip, ttl=3600,
                overwrite="true" if i == 0 else "false")
    a, aaaa, https = answers(name, 1), answers(name, 28), answers(name, 65)
    ok = a == len(ips) and aaaa == 0 and https == 0
    bad += not ok
    what = "created" if not t else ("A fixed" if have != ips else "unchanged")
    print(f"  {short(name)}: {what}; answers A={a}/{len(ips)} AAAA={aaaa} HTTPS={https}: {'ok' if ok else 'LEAKS'}")
# The rest of the domain must still be forwarded: its NS records always exist publicly
fwd_ok = answers(D, 2) > 0
bad += not fwd_ok
print(f"  rest of the domain still forwarded (NS lookup): {'ok' if fwd_ok else 'FAILED'}")
sys.exit(1 if bad else 0)
PY
rc=0
for pair in "docker-tower 192.168.1.248 TECHNITIUM_TOWER_TOKEN" "docker-prod 192.168.1.224 TECHNITIUM_PROD_TOKEN"; do
  read -r name ip var <<<"$pair"
  echo "== $name ($ip)"
  TOK="${!var}" python3 /tmp/split-dns.py "http://$ip:5380" || rc=1
done
rm -f /tmp/split-dns.py
exit $rc
