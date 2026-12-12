# Terraform

`terraform/` describes the Proxmox containers on pvehost with the [bpg/proxmox](https://bpg.sh/docs/)
provider. State lives in Postgres (`docker-compose/tfstate`, the `tfstate-db` container on docker-prod), never
in git: it can hold secrets and this repo is public.

| Layer | Tool |
|---|---|
| Containers, PVE users/tokens/storage, later Cloudflare | Terraform (here) |
| Config inside pvehost (later the LXCs) | Ansible ([ansible.md](ansible.md)) |
| Compose stacks | Komodo, from `docker-compose/` |
| One-off changes | `ops/requests/` |

## Phases

1. **Adopt (now).** `imports.tf` imports the seven CTs; `containers.tf` mirrors `pct config`. Every container
   has `prevent_destroy`; mount points, device passthrough and the OS template are in `ignore_changes`
   (reasons at the top of `containers.tf`). The token is read-only, so nothing on pvehost can change yet.
   Done when `terraform plan` reports **no changes** after the import apply.
2. **Manage.** Give the token a write role (below), then change memory, cores, tags, startup order etc. in
   code. Set `protection = true` on every CT.
3. **More resources.** PVE users, tokens and ACLs (`terraform@pve`, `prometheus@pve`), PBS storage and the
   backup jobs; then Cloudflare (tunnel ingress, DNS, Access). Hostnames that name private stacks can't be
   in this public repo: that config goes in `homelab-private` (docs/forgejo-split.md).
4. **Drift.** Done: the nightly check below.

## One-time setup

1. **State database.** Merge the PR with `ops/requests/2026-12-02-tfstate-db.sh`; it creates the `tfstate`
   Komodo stack with a generated password. Read `TFSTATE_DB_PASSWORD` from the stack's env in the Komodo UI.
2. **PVE user and token** (on pvehost, as root). Read-only to begin with:
   ```bash
   pveum user add terraform@pve --comment "Terraform (homelab repo)"   # "already exists" is fine
   pveum acl modify / --users terraform@pve --roles PVEAuditor
   pveum user token add terraform@pve homelab --privsep 0   # prints the secret once
   ```
   For phase 2, add a write role instead of widening PVEAuditor:
   ```bash
   pveum role add TerraformCT --privs "VM.Allocate VM.Audit VM.Config.CPU VM.Config.Memory VM.Config.Disk \
     VM.Config.Network VM.Config.Options VM.PowerMgmt Datastore.Audit Datastore.AllocateSpace Sys.Audit SDN.Use"
   pveum acl modify / --users terraform@pve --roles TerraformCT
   ```
3. **Environment** (WSL `.env`, never committed):
   ```bash
   PROXMOX_VE_API_TOKEN='terraform@pve!homelab=<secret>'
   PG_CONN_STR='postgres://postgres@192.168.1.224:5434/tfstate?sslmode=disable'
   PGPASSWORD='<TFSTATE_DB_PASSWORD>'
   ```
   `sslmode=disable` is LAN-only traffic to a port bound to 192.168.1.224; don't point this at the tailnet.

## Running it

```bash
source .env && cd terraform
terraform init                    # first time, or after a provider bump
terraform plan -out=tfplan        # phase 1: "7 to import, 0 to add, 0 to change, 0 to destroy"
terraform apply tfplan
```

If the first plan shows changes besides the imports, don't apply them: the code is wrong, not the
container. Fix the attribute in `containers.tf` to match `pct config <vmid>` and plan again. Expected
suspects: `description` (trailing newline), `cpu.cores` on 101/104 (unset), the console and DNS defaults.

Before any apply in phase 2+, keep a copy of the state: `terraform state pull > ~/tfstate-$(date +%F).json`
(contains secrets: `chmod 600`). The nightly `db-dumps.sh` and the Komodo pre-deploy backup cover the database.

## Drift check (nightly)

The `drift` service of the `tfstate` stack (`docker-compose/tfstate/drift.sh`, container `tfstate-drift`
on docker-prod) runs every night at **03:30 UTC**:

1. clones `main` (public repo, no credentials), `terraform init` with a provider cache;
2. `terraform plan -detailed-exitcode -lock=false` (a read-only plan never blocks a run from WSL);
3. exit 0: nothing; **exit 2 (drift)**: ntfy on `homelab`, high priority, with the plan summary and the
   resources that differ; **any error**: ntfy "check failed" with the error lines.

The ntfy alert lists each resource with its changed attributes (`~ memory {` / `~ dedicated = 4096 -> 1536`),
so it says what differs without opening a shell; Terraform prints `(sensitive value)` for secrets.
The logs (`docker logs tfstate-drift`, Loki `{container="tfstate-drift"}`) get only the resource headers and
the `Plan:` line, because Loki has no auth and a plan prints every attribute a provider doesn't mark
sensitive. The full plan stays in the container until the next check:
`docker exec tfstate-drift cat /tmp/drift/plan.log`.

After each nightly check it pushes to the Uptime Kuma monitor **Terraform: drift check (push)** (25 h
heartbeat): up when the check ran (drift or not; drift itself is the ntfy alert above), down when it failed.
No beat in 25 h means the container is gone or its loop is stuck. Test it with `… drift.sh kuma-test`.

Drift means one of two things: someone changed a container outside Terraform (the RAM bump on
docker-prod and agents would have shown here), or code was merged without `terraform apply`. Either
update `terraform/` to match, or apply.

Credentials, set in the Komodo stack env by `ops/requests/2026-12-04-tfstate-drift.sh`:

| Env | What | Scope |
|---|---|---|
| `DRIFT_PVE_TOKEN` | `terraform@pve!drift` | `--privsep 1`, PVEAuditor on the **token**: read-only even after phase 2 widens the user |
| `DRIFT_NTFY_TOKEN` | ntfy user `tfstate-drift` | write-only on `homelab` |
| `DRIFT_KUMA_PUSH_TOKEN` | push token of the Kuma monitor | set by hand (below); same value as `KUMA_PUSH_TFSTATE_DRIFT` in the owner's `.env` |
| `TFSTATE_DB_PASSWORD` | the stack's own DB password | reaches `tfstate-db:5432` on the stack network |

The Kuma token is the one credential set by hand, because the monitor is created by
`scripts/uptime-kuma-monitors.py` in the private repo, from the owner's `.env`:

1. WSL: `echo "KUMA_PUSH_TFSTATE_DRIFT=$(openssl rand -hex 16)" >> .env`, then run the Kuma script
   (AGENTS.md → Uptime Kuma). It creates the monitor.
2. Komodo → Stacks → tfstate → Environment: add `DRIFT_KUMA_PUSH_TOKEN=<the same value>`, redeploy.
3. `docker exec tfstate-drift sh /drift/drift.sh kuma-test` → `kuma: heartbeat up (test)`.

Run a check now: `docker exec tfstate-drift sh /drift/drift.sh once` (exit 0/2/1/3/4 = none/drift/failed/not
configured/another check running); test the alert path: `… drift.sh notify-test`.

Keep the image's Terraform (`hashicorp/terraform` in the compose file, bumped by Renovate's weekly batch)
at or above the one on WSL: an older binary refuses state written by a newer one, and the check reports
"check failed".

## Why not in CI yet

The `homelab-ops` runner only runs `apply.yml` on `main` (its job-started guard), and a `plan` on an unmerged PR
would run unreviewed code next to the PVE token. Planned: after merge, `apply.yml` runs `terraform plan` and
writes it to `/docker/ops/results/<run id>/` (job logs are public), and a second approval applies it.

## Gotchas

- **Mount points are positional.** Adding or removing one before an existing one recreates the container.
- **Raw `lxc.*` lines** (USB serial, TUN, FUSE, DRI on 101/102/201) are invisible to API tokens; edit them
  in `/etc/pve/lxc/<vmid>.conf`, not here.
- **Renaming a key** in `local.containers` needs a `moved {}` block.
- **Provider pinned to `~> 0.125.0`**: bpg is pre-1.0, so read its changelog before a minor bump.
