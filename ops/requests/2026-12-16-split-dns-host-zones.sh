# Split DNS: give every local *.$DOMAIN name its own Primary zone on both Technitium instances, so
# IPv6 and HTTPS lookups for it get an empty answer instead of Cloudflare's.
#
# Why: the local overrides were A records inside the $DOMAIN Forwarder zone. Technitium answers A from
# them but forwards every other type, so AAAA and HTTPS (type 65) came back from Cloudflare: phones on
# IPv6, and Chrome via the HTTPS record's ipv4hint, went out through Cloudflare Access instead of
# Traefik (seen 2026-12-16 with the Karakeep Android app over the tailnet). A Primary zone for the
# exact name is authoritative for all types: A -> Traefik, anything else -> NODATA. ntfy.$DOMAIN
# already worked this way. docker-tower was done by hand on 2026-12-16 (pve-root, same approach); this
# repeats it (no changes expected there) and does docker-prod, the tailnet's resolver.
#
# Names: every A record pointing at 192.168.1.x in either instance's Forwarder zone. The union, so a
# name one instance is missing (they're kept by hand and can drift) still gets its zone there; printed
# without the domain. The Forwarder-zone records stay; the more specific zone wins over them.
#
# Undo: Technitium -> Zones -> delete the per-host zones (<name>.$DOMAIN); the Forwarder-zone A
# records then answer again as before.
set -u
cat > /tmp/split-dns.py <<'PY'
import json, os, random, socket, struct, sys, urllib.parse, urllib.request

SERVERS = [("docker-tower", "192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
           ("docker-prod", "192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])]


def api(ip, tok, path, **q):
    q["token"] = tok
    with urllib.request.urlopen(f"http://{ip}:5380/api/{path}?{urllib.parse.urlencode(q)}", timeout=30) as r:
        d = json.load(r)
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


state, hosts, domain, bad = {}, {}, None, 0
for label, ip, tok in SERVERS:
    try:
        zones = {z["name"]: z["type"] for z in api(ip, tok, "zones/list")["zones"]}
        fwd = [n for n, t in zones.items() if t == "Forwarder"]
        if len(fwd) != 1:
            raise RuntimeError(f"expected one Forwarder zone, found {len(fwd)}")
        if domain not in (None, fwd[0]):
            raise RuntimeError("its Forwarder zone differs from the other instance's")
        domain = fwd[0]
        recs = api(ip, tok, "zones/records/get", domain=domain, zone=domain, listZone="true")["records"]
    except Exception as e:
        print(f"== {label}: can't read zones: {e}")
        bad += 1
        continue
    state[label] = zones
    for r in recs:
        if r["type"] == "A" and r["name"] != domain and r["rData"]["ipAddress"].startswith("192.168."):
            hosts.setdefault(r["name"], set()).add(r["rData"]["ipAddress"])
if domain is None:
    sys.exit(1)


def short(n):
    return n[: -len(domain) - 1]


for label, ip, tok in SERVERS:
    if label not in state:
        continue
    zones = state[label]
    print(f"== {label} ({ip})")
    for name, ipset in sorted(hosts.items()):
        ips = sorted(ipset)
        t = zones.get(name)
        try:
            if t and t != "Primary":
                print(f"  {short(name)}: a {t} zone already exists; left alone")
                bad += 1
                continue
            if not t:
                api(ip, tok, "zones/create", zone=name, type="Primary")
            have = sorted(r["rData"]["ipAddress"] for r in
                          api(ip, tok, "zones/records/get", domain=name, zone=name)["records"] if r["type"] == "A")
            if have != ips:
                # first one replaces whatever is there, the rest are added next to it
                for i, a_ip in enumerate(ips):
                    api(ip, tok, "zones/records/add", zone=name, domain=name, type="A", ipAddress=a_ip,
                        ttl=3600, overwrite="true" if i == 0 else "false")
        except Exception as e:
            print(f"  {short(name)}: FAILED: {e}")
            bad += 1
            continue
        a, aaaa, https = (answers(ip, name, qt) for qt in (1, 28, 65))
        ok = a == len(ips) and aaaa == 0 and https == 0
        bad += not ok
        what = "created" if not t else ("A fixed" if have != ips else "unchanged")
        verdict = "ok" if ok else ("NO ANSWER" if None in (a, aaaa, https) else "LEAKS")
        print(f"  {short(name)}: {what}; answers A={a}/{len(ips)} AAAA={aaaa} HTTPS={https}: {verdict}")
    # The rest of the domain must still be forwarded: its NS records always exist publicly
    ns = answers(ip, domain, 2)
    bad += not ns
    print(f"  rest of the domain still forwarded (NS lookup): {'ok' if ns else 'FAILED'}")
sys.exit(1 if bad else 0)
PY
python3 /tmp/split-dns.py
rc=$?
rm -f /tmp/split-dns.py
exit $rc
