# Workflow changes waiting for the owner

The GitHub App `homelabsito[bot]` can't push to `.github/workflows/` (by design: an agent must not
change what runs in CI). Workflow changes are proposed here and moved into place by the owner.

| File | Goes to | What |
|---|---|---|
| `image-policy.yml` | `.github/workflows/image-policy.yml` (replaces) | Same jobs, run with the Go tools (`cmd/check-images`, `cmd/upstream-compose`) instead of `scripts/*.py`. The Renovate sync job builds main's `upstream-compose` and passes main's policy, as before |
| `release-notes.yml` | `.github/workflows/release-notes.yml` (replaces) | Same jobs, with `cmd/release-notes` and `cmd/post-comments`; the PR job builds main's copies |
| `ops-check.yml` | `.github/workflows/ops-check.yml` (replaces) | `cmd/check-compose-komodo` instead of the Python script, plus gofmt, `go vet` and `go test` for `cmd/` and `internal/` |

All three pin `actions/setup-go` by commit and read the Go version from `go.mod`.

From the owner's machine, after the PR that added them is merged. This also deletes the Python
scripts they replace, so main never has workflows calling a deleted script. Plain git commands, one per
line, that work in PowerShell and bash:

```
git switch main
git pull
git mv -f ops/pending-workflows/image-policy.yml .github/workflows/image-policy.yml
git mv -f ops/pending-workflows/release-notes.yml .github/workflows/release-notes.yml
git mv -f ops/pending-workflows/ops-check.yml .github/workflows/ops-check.yml
git rm scripts/imagelib.py scripts/check-images.py scripts/upstream-compose.py scripts/release-notes.py scripts/post-comments.py scripts/check-compose-komodo.py
git commit -m "CI: run the Go tools, remove the Python scripts"
git push
```

No repository settings change is needed. Afterwards, run release-notes once by hand (Actions →
release-notes → Run workflow) to check the dashboard comments come out the same.

Leave this README here for the next one.
