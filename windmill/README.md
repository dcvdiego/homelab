# Windmill scripts

Code for the homelab's Windmill (`https://windmill.$DOMAIN`, [docs/windmill.md](../docs/windmill.md)),
pushed with the Windmill CLI. Only code and schedules live here: config and API keys are Windmill
variables, created in the UI and never synced (`wmill.yaml`).

## f/productivity (phase 2 of [docs/productivity.md](../docs/productivity.md))

| Script | Runs | Does |
|---|---|---|
| `zulip_capture` | every minute | Messages to the Zulip capture bot → Vikunja tasks (Me/Home) or Karakeep links; ✅ reaction |
| `home_sync` | every 5 min | Vikunja Home: task added in Vikunja or marked done → one line in `#home` › `tasks` |
| `home_catchup` | Saturday 10:00 | `#home` › `weekly catch-up`: real deadlines, what's open, what got done |
| `lib` | (library) | Shared HTTP helpers. Run it by hand as a **setup check**: it calls Zulip, Vikunja and Karakeep and reports each |

No LLM in any of them. Talking to the bot (DM it, or @-mention it in a channel):

```
buy filters for the hood          → task in Me (your DM) / Home (channel, or your partner's DM)
+home fix the bathroom tap        → task in Home        +me … → task in Me (only you)
https://some.link/article         → Karakeep (yours);  from anyone else: Home task "Look at …"
help                              → usage
```

Everything after the first line of a message becomes the task description.

## Setup (once)

1. **Zulip** (`chat.$DOMAIN`, as an admin):
   - Create the channel `#home` if it doesn't exist and add your partner.
   - Settings → Personal → Bots → Add a new bot: type **Generic**, name it e.g. "Capture". Note its
     email and API key.
   - Add the bot to `#home` (channel settings → Subscribers).
   - Your own user ID: click your name → View profile (the "User ID" line).
2. **Vikunja** → Settings → API Tokens → new token "windmill", expiry ~2 years, permissions
   **tasks: create, read_all** only. The project IDs for Me and Home are in `~/.config/vikunja/env`
   (`VIKUNJA_ME`, `VIKUNJA_HOME`) on the machine where you ran `vikunja-bootstrap.py`.
3. **Karakeep** → Settings → API Keys → new key "windmill" ([docs/karakeep.md](../docs/karakeep.md)).
4. **Windmill** (your workspace) → Variables → New variable, all with paths under `f/productivity/`
   (create the folder `productivity` first if Windmill asks):
   - `f/productivity/config`, **not** secret, JSON:
     ```json
     {"zulip_url": "https://chat.example.com", "zulip_bot_email": "capture-bot@chat.example.com",
      "owner_zulip_id": 8, "home_stream": "home",
      "vikunja_url": "https://tasks.example.com", "vikunja_projects": {"me": 2, "home": 3},
      "karakeep_url": "https://karakeep.example.com"}
     ```
   - secret: `f/productivity/zulip_bot_api_key`, `f/productivity/vikunja_token`,
     `f/productivity/karakeep_api_key`.
5. **Push** from your machine (the CLI version should match the server, 1.884.1):
   ```bash
   npm i -g windmill-cli@1.884.1
   wmill workspace add homelab homelab https://windmill.$DOMAIN   # the workspace is "homelab"; token: Windmill → account settings → Tokens
   cd ~/homelab/windmill && wmill sync push --dry-run && wmill sync push
   ```
   Schedules come in **enabled**, so do step 4 first. `#home` must exist with the bot subscribed
   before `home_sync` and `home_catchup` run (they post there).

   **Switching a schedule on or off:** use the toggle in Windmill → Schedules (or the API's
   `schedules/setenabled`). Redeploying a schedule with `enabled` changed does **not** change it:
   on 2026-12-05 both `#home` schedules were redeployed as enabled and stayed off, and the sync
   silently never ran. After any change, check the toggle and that a run appears.
6. **Check:** in Windmill run `f/productivity/lib` once. All three should say `ok`. Then, each with a
   ✅ within a minute (the scripts were tested against stub APIs; this is the real check):
   - DM the bot `help` (it answers), and `test task` (task in Vikunja Me);
   - in `#home`, @-mention the bot with `test home task` (task in Vikunja Home: proves stream mentions reach it);
   - DM it a link (bookmark in Karakeep, tagged `from-zulip`).
   Delete the test task(s) and bookmark afterwards.

The first run of `zulip_capture` and `home_sync` only records where "now" is; nothing older is
replayed.

## Changing a script

The scripts are TypeScript on Bun (no Python: AGENTS.md → Windmill). Shared code is imported
relatively (`import { Zulip } from "./lib"`); only `windmill-client` comes from npm.

Edit the `.ts` here, then `wmill generate-metadata` (refreshes the `.script.lock`/`.script.yaml` and
`wmill-lock.yaml` when imports or arguments change), commit, and `wmill sync push`.

**Testing a change:** a draft's `./lib` import resolves to the *deployed* `lib`, so a draft that needs
a changed `lib` can't be test-run until `lib` is deployed. Test the logic first: the parsing and
message-building functions are exported and pure (`parse`, `linesFor`, `build`), so call them from
a scratch script or `bun` locally. A manual run has its own state (Windmill keys state by script
*and* trigger), so a test run of `zulip_capture` or `home_sync` only records "now" and never touches
the schedules' cursors (`f/productivity/<script>/schedule-f-productivity-<script>`).
`home_catchup` posts to `#home` on every run: don't test-run it.
