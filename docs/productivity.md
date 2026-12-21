# Productivity system

How notes, tasks, links and household discussion fit together, and which homelab services do what.
Built for ADHD and **no scheduling**: capture fast, let agents do the filing in reviewable batches,
pick what to do by energy and feel. Research and reasoning behind it: the 2026-12 planning sessions.

## Method

GTD-lite (capture → next action → contexts, never time blocks) · bullet-journal syntax for capture ·
ACE folders and a LYT Home note · Johnny.Decimal addresses · Final Version Perfected for picking ·
agents offload **logistics** (filing, linking, reminding, finding), never **thinking**.

## Who does what

| Job | Tool | Shared? |
|---|---|---|
| Capture | `j` / `t` in zsh (dotfiles `~/.config/zsh/capture.zsh`), Obsidian mobile, Zulip capture bot (tasks and links) | — |
| Know | Obsidian vault, synced by LiveSync; from phase 3 a server-side copy committed to Forgejo `diego/vault` for agents and history | **No**, personal |
| Do | Vikunja `tasks.$DOMAIN`: projects Inbox / Me / Home; board Now (≤3) / Next / Later / Done | Home only: shared with your partner (read & write); it also reaches Zulip through the bot |
| Decide together | Zulip `#home`, one topic per project | **Yes**, the shared space |
| Later pile | Karakeep `karakeep.$DOMAIN` ([karakeep.md](karakeep.md)), tagged by local Ollama | — |
| Paperwork | Paperless-ngx + paperless-gpt (phase 3) | — |
| Glue | Windmill scripts in `windmill/f/productivity` ([README](../windmill/README.md)) | — |
| Nudges | ntfy, Home Assistant (context, never clock times) | — |

## Phases

1. **Capture & do** (done): vault skeleton, Vikunja board/labels/filters, `j`/`t`.
2. **Partner & links** (done 2026-12-05): Zulip `#home` + capture bot, Karakeep stack, Vikunja Home → Zulip and a
   Saturday catch-up, tab / Watch Later / Reddit import (`scripts/karakeep-import.py`).
3. **Agent loop & paperwork** (next, after a week or two of using phase 2): server-side vault copy + Forgejo history, nightly proposals into `00 Inbox/_proposals.md`, Saturday digest,
   Paperless-ngx, HA context reminders.
4. Optional: Hermes as a Zulip-DM front end (read-only vault, proposals only).

## Vikunja

`scripts/vikunja-bootstrap.py` sets it up, idempotent, `--dry-run` first. Run it yourself on the
machine where you use `t`: it signs in as you, and writes a token that can **only create tasks**
to `~/.config/vikunja/` (0600). Agents hold no Vikunja credentials.

| | |
|---|---|
| Labels | `low-energy` `focus` `out-of-house` `together` `fun` `waiting` |
| Saved filters | 🎈 Free time (`fun`), 🔋 Low energy, ⏰ Real deadlines (≤14 d), 🧹 Stale (30 d+) |
| Boards (Me, Home) | Now (limit 3) / Next / Later / Done. New tasks land in Later; Done marks done |

Tested against a disposable `vikunja/vikunja:2.7.1` before the first real run.

## Models and data (phase 2+)

Cloud models only with **zero data retention** confirmed for that exact model (OpenCode Go lists
retention per model; check its model list API `zdr` flag, as terms changed in 2026-07 and some
agreements renew monthly), never a tier that trains on prompts. Health, money and documents
(`Atlas/10-19 Life admin/`, Paperless) stay on local Ollama. The vault's
`System/Context/preferences.md` holds the same rule for agents.

## Phase 2: the household loop

Your partner has a Vikunja account with Home shared (read & write) for lists, but never needs it: Home
tasks also come in through Zulip and go back out to it. Vikunja sign-ups are closed
(`VIKUNJA_SERVICE_ENABLEREGISTRATION`); reopen them briefly for a new account.

- Anyone in `#home` @-mentions the capture bot (or DMs it) → task in Vikunja Home, ✅ on the message.
- A Home task added or finished in Vikunja → one line in `#home` › `tasks` (`home_sync`, every 5 min).
- Saturday 10:00 → `#home` › `weekly catch-up`: real deadlines, what's open, what got done. That's the
  household review: one message, read whenever.
- Links you send the bot go to your Karakeep, not the household.

Polling everywhere, no webhooks: Zulip's outgoing webhooks (Smokescreen) and Vikunja's webhook client
both refuse LAN targets by default, and polling keeps Windmill tokens out of other apps' config.
Reddit can't be synced any more (RSS ended 2026-11-17, API closing): share posts to Karakeep instead of
saving them. YouTube Watch Later has no API: one Takeout import, then share to Karakeep.
