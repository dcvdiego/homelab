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
6. **Cloudflare:** usually nothing. The `*.$DOMAIN` tunnel wildcard already reaches Traefik, behind the `*.$DOMAIN` Cloudflare Access app (windmill, karakeep, paperless, kiwix). Name the Traefik router `<service>-access` so CrowdSec's Access whitelist covers it, and have the request check that the public route lands on Access. Only a service that needs different Access rules (like ntfy's service token) gets its own CNAME to `$CF_TUNNEL.cfargotunnel.com` (`proxied=true`), tunnel ingress rule (`https://traefik`, `noTLSVerify: true`) and Access app ([docs/apis-and-cli.md](apis-and-cli.md#cloudflare-api-dns--tunnel)).
7. **Komodo stack and host directories:** an ops request creates and deploys the stack (see [docs/apis-and-cli.md](apis-and-cli.md#komodo-docker-stacks)). Merging the compose file alone doesn't create it.
8. **Add Technitium DNS records** on **both** instances (`192.168.1.248` and `192.168.1.224`):
   - `<service>.homelab.lan` A record → `192.168.1.224`
   - If the service needs local split-DNS for `<subdomain>.$DOMAIN`, create a per-host Primary zone (not a Forwarder-zone A record): see [docs/networking.md](networking.md#split-dns-names-are-per-host-primary-zones).

Step 7 applies to every new stack, step 8 to every service with a hostname. Do them in one ops request (the DNS calls and `CreateStack` all run on the runner), not as steps for the owner.

## Auth strategy by client type

| Client type | Auth approach | Forward auth safe? |
|---|---|---|
| Browser-only (Grafana, Komodo, Tandoor) | Authentik forward auth via Traefik | Yes |
| Has mobile app with API (Immich, Vikunja, ntfy) | Native OIDC or app's built-in auth | **No — breaks mobile** |
| Has API/sync client (Vaultwarden, CouchDB) | App's own auth | **No — breaks client** |
| Proxmox | Native OIDC at node level, nothing to do with Traefik | N/A |

## Authentik is LAN and tailnet only

The `authentik` router skips every request that came through the Cloudflare tunnel (it carries `Cf-Ray`), so
`au.$DOMAIN` answers 404 from the internet. This assumes the tunnel is the only public way in: a port forward,
Tailscale Funnel or second proxy to Traefik would expose it again. Local clients reach it through its own Technitium zone; `pvehost`,
which resolves through 1.1.1.1, has it in `/etc/hosts`. Consequence: signing in to Proxmox or Immich with
authentik needs the LAN or the tailnet. Sessions that are already signed in, and Immich's own password login
(`/auth/login?autoLaunch=0`), work from anywhere.

## Enabling Authentik forward auth on a service

Uncomment the middleware label on the router, then in the Authentik UI:
1. Create a **Proxy Provider** (Forward auth single application) for the subdomain.
2. Assign it to an **Application**.
3. The embedded outpost picks it up automatically.

The middleware is defined on `authentik-server` in the `security` stack and referenced cross-stack as `authentik-forwardauth@docker`.
