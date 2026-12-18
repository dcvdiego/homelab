# Adding Services, Traefik, and Auth Patterns

All externally exposed services use `${DOMAIN}` for subdomain routing via Traefik labels. `DOMAIN` is set per stack in Komodo's environment (never committed).

## Adding a new service — checklist

Do ALL of these in order:

0. Follow [docs/image-versions.md](image-versions.md#adding-or-updating-a-stack) (read project docs, pin `tag@sha256:digest`, record the rule, configure Renovate and release notes).
1. Create `docker-compose/<service-name>/` with `docker-compose.yml` and `example.env`.
2. Add Traefik labels to the service in `docker-compose.yml` (router + service port).
3. Do NOT bind the HTTP port to the host (remove `ports:` for the web UI).
4. Add `DOMAIN=` to `example.env`.
5. Decide the auth strategy from the table below before enabling a middleware.
6. **Add a Cloudflare DNS CNAME** for `<subdomain>.$DOMAIN` → `$CF_TUNNEL.cfargotunnel.com` (`proxied=true`) via the Cloudflare API ([docs/apis-and-cli.md](apis-and-cli.md#cloudflare-api-dns--tunnel)).
7. **Add a Cloudflare Tunnel ingress rule** mapping `<subdomain>.$DOMAIN` → `https://traefik` with `noTLSVerify: true`.
8. **Add Technitium DNS records** on **both** instances (`192.168.1.248` and `192.168.1.224`):
   - `<service>.homelab.lan` A record → `192.168.1.224`
   - If the service needs local split-DNS for `<subdomain>.$DOMAIN`, create a per-host Primary zone (not a Forwarder-zone A record): see [docs/networking.md](networking.md#split-dns-names-are-per-host-primary-zones).

Steps 6–8 apply to every new externally-accessible service, not just Traefik itself.

## Auth strategy by client type

| Client type | Auth approach | Forward auth safe? |
|---|---|---|
| Browser-only (Grafana, Komodo, Tandoor) | Authentik forward auth via Traefik | Yes |
| Has mobile app with API (Immich, Vikunja, ntfy) | Native OIDC or app's built-in auth | **No — breaks mobile** |
| Has API/sync client (Vaultwarden, CouchDB) | App's own auth | **No — breaks client** |
| Proxmox | Native OIDC at node level, nothing to do with Traefik | N/A |

## Enabling Authentik forward auth on a service

Uncomment the middleware label on the router, then in the Authentik UI:
1. Create a **Proxy Provider** (Forward auth single application) for the subdomain.
2. Assign it to an **Application**.
3. The embedded outpost picks it up automatically.

The middleware is defined on `authentik-server` in the `security` stack and referenced cross-stack as `authentik-forwardauth@docker`.
