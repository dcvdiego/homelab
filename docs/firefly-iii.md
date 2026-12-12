# Firefly III

Personal finance manager plus its Data Importer, stack `firefly-iii` on docker-prod
(`docker-compose/firefly-iii`). Set up by `ops/requests/2026-11-27-firefly-iii.sh`.

| What | Where |
|---|---|
| Firefly III | `https://firefly.$DOMAIN` (container `firefly-iii`) |
| Data Importer | `https://firefly-importer.$DOMAIN` (container `firefly-iii-importer`) |
| Database | MariaDB 11.8 `firefly-iii-db`, data in `/docker/firefly-iii/db` |
| Attachments | `/docker/firefly-iii/upload` (33:33) |
| Daily cron | `firefly-iii-cron`, 03:00 UTC, calls `/api/v1/cron/<STATIC_CRON_TOKEN>` |
| Secrets | Komodo stack env (`example.env` lists them). Never in git. |
| Backups | vzdump/PBS (`/docker`), nightly MariaDB dump (`scripts/db-dumps.sh`), Komodo pre-deploy |

Reachable on LAN/tailnet directly (Technitium split DNS → Traefik) and from outside only through
Cloudflare Access (tunnel wildcard). Phone apps therefore work on the tailnet, not over the internet,
once docker-prod's Technitium has the records: its API token is rejected in every request so far, so
the request prints an ACTION line to add them by hand.

## First start (owner)

1. **Sign in**: the request already made your account (so nobody on the LAN or tailnet can register
   first and become admin): email = the Zulip admin email, password in CT 101
   `/root/firefly-initial-password`. Change the password (*Profile*), then delete that file.
   Registration is closed (single user mode, Firefly III's default, once one account exists).
2. *Profile → 2FA*: turn it on.
3. *Profile → OAuth → Create new client*: name `Data Importer`, redirect URL
   `https://firefly-importer.$DOMAIN/callback`, **uncheck "Confidential"**. Note the client ID.
4. Open `https://firefly-importer.$DOMAIN`, enter the client ID, authorise. The importer keeps no
   token: it asks Firefly III every session (that's what keeps it safe without a login of its own).
5. Create your asset accounts in Firefly III (current account, each credit card) before importing,
   so imports map onto them instead of creating new ones.

## Getting bank data in (UK, as of 2026-12)

The importer pulls from aggregators, not from banks directly. Checked for Lloyds, AMEX, Chase UK,
Santander and Virgin Money:

| Route | Cost | Covers our banks? | Notes |
|---|---|---|---|
| **CSV / OFX export from online banking** | free | yes, all five | Download, upload to the importer, save the config JSON and reuse it. PDF statements must be turned into CSV first. |
| **BankSync** (`SIMPLEFIN_TOKEN`) | ~$7/mo for 5 connections, daily sync; 14-day trial | all five named on its UK page | Plugs in as a SimpleFIN source (setup token, valid 7 days). UK route: Salt Edge (FCA FRN 822499). Australian company; no user reports found yet. |
| **Lunch Flow** (`LUNCH_FLOW_API_KEY`) | £4.99/mo for 4 connections, +£1 each | check its coverage page | Built into the importer. UK route is GoCardless; some users report banks stuck on "pending". |
| **Synci** (`SIMPLEFIN_TOKEN`) | €2/connection/mo | unclear (pages say Europe & NZ) | SimpleFIN source like BankSync. |
| **Enable Banking** (`ENABLE_BANKING_*`) | free for own accounts | **no** | UK list in its control panel: ABN AMRO, Barclays, Coutts, HSBC, NatWest, RBS only. |
| TrueLayer, Tink | — | — | Live access only through sales; free tiers are sandbox. |
| GoCardless Bank Account Data | — | — | Closed to new sign-ups (July 2025). |

Aggregator consents expire (often after 90 days). Expect to re-authorise each bank now and then; the
importer then returns no new transactions.

**Before adding any provider key:** the importer's pages have no login of their own: with a key in its
env, anyone on the LAN or tailnet could use it to fetch your bank data. So the compose file reads no
provider key at all. Adding one is a PR that, in the same change, adds the variable to the importer's
`environment` (e.g. `SIMPLEFIN_TOKEN: ${SIMPLEFIN_TOKEN:?}`) and uncomments the forward-auth label,
with the Authentik provider created first (Phase 2, step 1). CSV imports need no key and go through
your Firefly login.

### Lloyds first (trial)

- **Free, now:** Lloyds online banking → statement → *Export* → CSV. Importer → *Import file* → upload →
  map the columns (date, description, amount: Lloyds uses separate debit and credit columns) → at the
  end, *download the configuration file*. The next import reuses it in a couple of clicks.
- **Automated (paid):** for BankSync: connect Lloyds there, create a SimpleFIN setup token, put it in
  the Komodo stack env as `SIMPLEFIN_TOKEN`, and merge the PR that wires it in with forward auth
  (above), which redeploys. In the
  importer, pick SimpleFIN and map the Lloyds account to your Firefly III asset account. Lunch Flow is
  the same with `LUNCH_FLOW_API_KEY`.

### Later: AMEX, Chase, Santander, Virgin Money

Same flow per bank, one connection each in the aggregator. Things to check first:
- **Chase UK**: check the aggregator's coverage list first. If Chase isn't there, use its statement
  export.
- **AMEX UK**: import into an asset account with the role *Credit card*. The same goes for any other
  card.
- Transfers between your own accounts (current account → card payment) come in twice, once per side.
  Use the importer's mapping step, or a Firefly rule, so they become one transfer.

## Phase 2: scheduled imports

Not set up yet, on purpose: it needs a long-lived Firefly III token in the importer. To add it:
1. Turn on forward auth on the importer router (commented label in the compose file) and create the
   Authentik proxy provider (AGENTS.md → *Enabling Authentik forward auth*). Needed for any provider
   key too. No other router in this repo uses the middleware yet: check the importer asks for an
   Authentik login before adding a key.
2. Add `FIREFLY_III_ACCESS_TOKEN` (*Profile → OAuth → Personal access tokens*), `AUTO_IMPORT_SECRET`
   (≥16 chars), `CAN_POST_AUTOIMPORT=true`, `IMPORT_DIR_ALLOWLIST=/import`, and mount
   `/docker/firefly-iii/import:/import` with the saved config JSONs.
3. A cron line in `firefly-iii-cron` that POSTs to `http://firefly-iii-importer:8080/autoimport?directory=/import&secret=…`
   ([docs](https://docs.firefly-iii.org/how-to/data-importer/import/automated/)). Keep it to once a day:
   many banks allow only 4 background fetches a day.

## Mail and a forgotten password

No mail is sent: `MAIL_MAILER: array` drops every mail (registration, password reset, notifications).
It is not `log`, because that would put password-reset links, token included, into the container
log and so into Loki. To send real mail, point it at the `smtp-relay` stack (`MAIL_MAILER: smtp`,
`MAIL_HOST: smtp-relay`, `MAIL_PORT: 8025`, `MAIL_FROM` an address smtp2go accepts), as zulip does.

Until then "forgot password" does nothing. To set a new one on CT 101 (type it, then Enter; it echoes):

```sh
docker exec -it -u www-data firefly-iii php -r 'require "/var/www/html/vendor/autoload.php";
  $a = require "/var/www/html/bootstrap/app.php"; $a->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
  $u = FireflyIII\User::first(); $u->password = Illuminate\Support\Facades\Hash::make(trim(fgets(STDIN)));
  $u->save(); echo "password changed\n";'
```

## Upgrades

Renovate PRs, label `review` (docs/image-versions.md). Firefly III migrates at startup and some
upgrades are destructive, so the pre-deploy backup (DB dump + uploads) runs first. Restore: see
`scripts/pre-deploy-backup.sh`. `APP_KEY` must never change after the first start.
