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
# Names: every A record pointing at 192.168.1.x in the instances' Forwarder zones; printed without the
# domain. A name only one instance has (they're kept by hand and can drift) is copied to the other only
# if it's in COPY below: making a name local on the tailnet takes Cloudflare Access out of its path,
# so that's a reviewed choice, not a side effect. paperless is the one such name today: docs/paperless.md
# wants it local on both, and its request never reached docker-prod (stale token). Any other one-sided
# name is reported as ONLY ON and left alone. Never guessed either: a name with different IPs on the
# two instances, or an existing per-host zone that disagrees with the Forwarder record, is reported as
# CONFLICT and left alone. The Forwarder-zone records stay; the more specific zone wins over them.
#
# Undo: Technitium -> Zones -> delete the per-host zones (<name>.$DOMAIN); the Forwarder-zone A
# records then answer again as before.
set -u
cat > /tmp/split-dns.py <<'PY'
import json, os, random, socket, struct, sys, urllib.parse, urllib.request

SERVERS = [("docker-tower", "192.168.1.248", os.environ["TECHNITIUM_TOWER_TOKEN"]),
           ("docker-prod", "192.168.1.224", os.environ["TECHNITIUM_PROD_TOKEN"])]
# Names (without the domain) that may be copied to an instance that lacks them; see the header
COPY = {"paperless"}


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


state, seen, domain, bad = {}, {}, None, 0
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
            seen.setdefault(r["name"], {}).setdefault(label, set()).add(r["rData"]["ipAddress"])
if len(state) < len(SERVERS):
    # The cross-instance checks (ONLY ON, CONFLICT) need both lists: change nothing on either
    print("not changing anything: every instance must be readable first")
    sys.exit(1)


def short(n):
    return n[: -len(domain) - 1]


# A name on only one instance is copied to the other only if it's in COPY. A name whose IPs differ
# between the instances is reported and left alone: which one is right is the owner's call.
hosts = {}
for name, per in sorted(seen.items()):
    if len(per) < len(state) and short(name) not in COPY:
        print(f"ONLY ON {', '.join(sorted(per))}: {short(name)}; not copied (add it to COPY if it should be"
              " local on every instance), left alone")
        bad += 1
        continue
    sets = {frozenset(v) for v in per.values()}
    if len(sets) > 1:
        print(f"CONFLICT {short(name)}: the instances point it at different IPs "
              f"({'; '.join(f'{k}: {sorted(v)}' for k, v in sorted(per.items()))}); left alone")
        bad += 1
        continue
    hosts[name] = sorted(next(iter(sets)))

for label, ip, tok in SERVERS:
    if label not in state:
        continue
    zones = state[label]
    print(f"== {label} ({ip})")
    for name, ips in hosts.items():
        t = zones.get(name)
        try:
            if t and t != "Primary":
                print(f"  {short(name)}: a {t} zone already exists; left alone")
                bad += 1
                continue
            if t:
                # An existing per-host zone is the source of truth now: never overwritten from the
                # (possibly stale) Forwarder-zone record, only reported if they differ.
                have = sorted(r["rData"]["ipAddress"] for r in
                              api(ip, tok, "zones/records/get", domain=name, zone=name)["records"] if r["type"] == "A")
                if have != ips:
                    print(f"  CONFLICT {short(name)}: its own zone says {have}, the Forwarder record {ips};"
                          " left alone (fix the stale one by hand)")
                    bad += 1
                    continue
            else:
                api(ip, tok, "zones/create", zone=name, type="Primary")
                try:
                    for a_ip in ips:
                        api(ip, tok, "zones/records/add", zone=name, domain=name, type="A", ipAddress=a_ip, ttl=3600)
                except Exception:
                    # An empty zone would answer NODATA for A too, hiding the Forwarder record: undo it
                    try:
                        api(ip, tok, "zones/delete", zone=name)
                        print(f"  {short(name)}: record add failed; empty zone removed again")
                    except Exception as e2:
                        print(f"  {short(name)}: record add failed AND the empty zone couldn't be removed ({e2});"
                              " delete it by hand or the name won't resolve")
                    raise
        except Exception as e:
            print(f"  {short(name)}: FAILED: {e}")
            bad += 1
            continue
        a, aaaa, https = (answers(ip, name, qt) for qt in (1, 28, 65))
        ok = a == len(ips) and aaaa == 0 and https == 0
        bad += not ok
        what = "unchanged" if t else "created"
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
