# Forgejo and the private repo

Some stacks don't belong in a public repo. They live in **`diego/homelab-private`** on a self-hosted
Forgejo (`http://git.homelab.lan:3200`, LAN only). This repo keeps all the infrastructure, including
Forgejo itself. Komodo deploys from both. Which stacks moved, and the history clean-up, are recorded in
the private repo (`docs/forgejo-split.md` there), not here.

## Pieces

| Piece | Where | Notes |
|---|---|---|
| Forgejo | `docker-compose/forgejo` on docker-tower, port 3200 | Rootless image, SQLite. Sign-in required for every page, no self-registration, every repo private, no SSH. DNS: `git.homelab.lan` on docker-tower's Technitium (docker-prod's was skipped: its API token was rejected); no Cloudflare record or tunnel rule. Komodo uses the IP, so deploys don't need the name. |
| Users | `diego` (admin), `homelabsito` (agents: write, can't push or merge `main`), `renovate-bot` | Created by `ops/requests/2026-11-14-forgejo.sh`. |
| Runner | `forgejo-runner` in the same stack | Registered to `diego/homelab-private` only, label `homelab-private-ci`, host executor: jobs run in the container, which has **no Docker socket and no secrets**. CI only (image policy check on PRs). |
| Renovate | its own Komodo stack (Phase 3) | Not a runner job: its token stays in Komodo, not in Forgejo. Scheduled for Saturdays like the Mend app here. One Renovate per platform: the Mend GitHub app keeps serving this repo. |
| PR-Agent | `docker-compose/pr-agent` on docker-tower, no published port | Webhook server, not a runner job. Forgejo posts PR, push and comment events (signed); it reviews as `pr-agent-bot`, a **read** collaborator (comments and reviews, can't push). Model key, bot token and webhook secret in the Komodo stack env. It shares the `forgejo-hooks` Docker network with Forgejo, whose webhooks may only call the host `pr-agent` (`FORGEJO__webhook__ALLOWED_HOST_LIST`). Set up by `ops/requests/2026-12-04-pr-agent-forgejo.sh`. |
| Deploys | Komodo UI | After merging in Forgejo, deploy the stack in Komodo (the stack shows the new commit). |
| Backups | Komodo pre-deploy (`scripts/pre-deploy-backup.sh forgejo`), vzdump of CT 104, and a **push mirror** of `homelab-private` to a private GitHub repo | Forgejo must not be the only copy of that code. The GitHub mirror is a backup, never the working copy. |

## Why no secrets in Forgejo

Here, deploy credentials are protected twice: the `homelab` environment needs an approval from
the phone, and the runner's `job-started.sh` refuses any job other than `apply.yml` on `main`. Forgejo
has neither: Actions secrets are repo-wide (no environments), and push-triggered workflows on any
branch of the repo get them. A branch pushed by `homelabsito`, which has write access, could run a
workflow that reads them. Branch protection on `main` doesn't help, because the workflow runs from the
branch. Registering the runner to one repo limits *which repo* can use it, not *which workflow*.

So Forgejo stores no deploy secrets at all:

- **No apply workflow.** You merge in Forgejo and deploy from the Komodo UI, which is already how you
  deploy ops stacks. The approval step is the same one tap, in Komodo instead of GitHub Mobile.
- **Renovate runs outside Forgejo Actions** (a Komodo stack with its token in the stack env).
- **PR-Agent runs outside Forgejo Actions too** (since 2026-12-04): as a job it would need the model
  key as a Forgejo secret, on the runner agents' branches use. Instead it's PR-Agent's Gitea webhook
  server, a Komodo stack with the key in the stack env. Forgejo only sends it signed events.
- The runner then has nothing to steal. It uses the host executor because the docker executor needs
  the Docker socket, which means root on docker-tower, the host that also runs Komodo Core.

## Agent flow

Same rule as here: propose and stop.

- Public repo: `gh` as `homelabsito[bot]` (AGENTS.md).
- Private repo: `git` and the Forgejo API with the `homelabsito` token at `~/.config/homelab/forgejo-token`
  on the agents box (mode 600). Send it as a scoped header (`GIT_CONFIG_KEY_0="http.http://git.homelab.lan:3200/.extraHeader"`),
  never on argv or in a URL; push and open a PR with `scripts/forgejo-pr "<title>" <body.md>` in
  `~/homelab-private`. The token can't push or merge `main`.
- Ops requests here still run on the GitHub `homelab-ops` runner. A request for a private stack is
  written so it doesn't name the stack's contents, or is done live through `pve-root` with you
  watching.

## Phases

All six done 2026-11-14 to 2026-11-17. Two follow-ups are with the owner: GitHub Support purging the old
PR refs and diff pages, and deleting the workflow runs from before the rewrite (their titles and
logs named the moved stacks).

1. **Forgejo stack** (this repo): compose, DNS, users, repo with history, branch protection,
   runner, bot token: `ops/requests/2026-11-14-forgejo.sh`. Then, by hand: sign in as `diego`
   (initial password in CT 104 `/root/forgejo-initial-password`), set a password and 2FA, and add the
   push mirror (Settings → Repository → Mirror settings) to a private GitHub repo with a fine-grained
   PAT scoped to that one repo (contents: read and write).
2. **Seed `homelab-private`**: one trim commit on top of the copied history, keeping only the moved
   stacks plus their CI scaffolding (scripts, Renovate config, image docs, `AGENTS.md`). Opened as a PR
   by `homelabsito`, merged by you.
3. **Renovate** for the private repo: the `renovate` Komodo stack (`docker-compose/renovate`, created by
   `ops/requests/2026-11-17-renovate-forgejo.sh`), `platform: forgejo`, endpoint
   `http://git.homelab.lan:3200/api/v1/`, one repository, Saturdays.
4. **Repoint Komodo** (`ops/requests/2026-11-17-komodo-repoint.sh`): a Komodo git account for
   `192.168.1.248:3200` (http, `homelabsito`, read-only token), made through the API, so Core's
   config and a restart aren't needed. The IP rather than `git.homelab.lan` keeps deploys independent
   of DNS. Every stack whose directory is in `homelab-private` is pointed at it with the same branch,
   run directory and pre-deploy, and running ones are deployed one at a time (expect a no-op). A
   failed deploy is pointed back at GitHub on the spot. Rollback: point them back at GitHub.
5. **Clean up this repo**: remove the moved files and references (#63), then rewrite history
   (git-filter-repo over every branch, verified: the final tree unchanged and no name left in any diff
   or commit message; the owner force-pushed). This is the only irreversible step. Force-pushing doesn't
   remove GitHub's pull-request refs and diff pages, so ask GitHub Support to purge them. Clones made
   before the rewrite keep the old history. Shared live config stays generic so it never names a
   private stack: `scripts/db-dumps.sh` finds MariaDB containers by image, and the CrowdSec whitelist
   covers any router named `*-access@docker` (behind Cloudflare Access; the private stacks use it).
6. **Docs**: AGENTS.md (the private-repo flow and the never-name-it rule) and docs/agent-access.md (a
   Forgejo section).

Phases 1–4 only added things; nothing here changed until Phase 5. One lesson from Phase 5: apply
redeploys every stack whose directory a merge touches, and prints their names in the public job log.
Deleting the moved directories did exactly that. Nothing here names them any more, so it can't
recur.

## Accepted trade-offs

- Two copies of CI scaffolding (scripts, Renovate config) that can drift. Keep shared files
  byte-identical; trim only what's stack-specific.
- Two Renovate dashboards on Saturdays.
- The infrastructure stays public by design. If that stops being comfortable, the escape hatch is
  the private repo absorbing everything.
