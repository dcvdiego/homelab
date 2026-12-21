// upstream-compose keeps companion images (database, cache, queue) in line with each project's own
// compose file.
//
// Immich, authentik and Zulip publish a compose file per release and their docs say to use the images
// in it. For every stack under "upstream_compose" in scripts/image-policy.json this reads the app
// version we pin, downloads the project's compose file for that version, and compares the companion
// images with ours.
//
//	--check   (default) report; exit 1 on drift that isn't listed under allow_drift
//	--fix     rewrite drifting companion image lines to the upstream image (tag@digest; the digest is
//	          upstream's, or the registry's current one for that tag when upstream has none)
//	--root    repo checkout to read and write (default: .)
//	--policy  image-policy.json to follow (default: <root>/scripts/image-policy.json); the CI sync job
//	          builds main's copy of this tool and passes main's policy, with --root at the PR checkout
//	--report  write a Markdown report to this file (used for the weekly drift issue)
//	--stack   only this stack (repeatable)
//
// Exit 2: upstream added or removed a companion service, or pins one without a tag. That needs a person: --fix doesn't touch it.
// An upstream service we leave out on purpose goes under "omitted" ({service: reason}): reported, not
// an error. Any other failure exits 1.
package main

import (
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"github.com/dcvdiego/homelab/internal/cli"
	"github.com/dcvdiego/homelab/internal/imagelib"
	"github.com/dcvdiego/homelab/internal/policy"
	"github.com/dcvdiego/homelab/internal/pystr"
)

type stackList []string

func (s *stackList) String() string     { return strings.Join(*s, ",") }
func (s *stackList) Set(v string) error { *s = append(*s, v); return nil }

var client = &http.Client{Timeout: 30 * time.Second}

// fetch returns the first of urls (with {version} filled in) that exists; 404s are skipped.
func fetch(urls []string, version string) (string, string) {
	for _, u := range urls {
		url := strings.ReplaceAll(u, "{version}", version)
		r, err := client.Get(url)
		cli.Check(err)
		body, err := io.ReadAll(r.Body)
		r.Body.Close()
		cli.Check(err)
		if r.StatusCode == 404 {
			continue
		}
		if r.StatusCode >= 300 {
			panic(fmt.Sprintf("%s: HTTP %d", url, r.StatusCode))
		}
		return url, string(body)
	}
	return "", ""
}

func main() { cli.Main(run) }

func run() int {
	fs := flag.NewFlagSet("upstream-compose", flag.ExitOnError)
	check := fs.Bool("check", false, "report only (default)")
	fix := fs.Bool("fix", false, "rewrite drifting companion images")
	root := fs.String("root", ".", "repo checkout to read and write")
	policyPath := fs.String("policy", "", "image-policy.json (default <root>/scripts/image-policy.json)")
	reportPath := fs.String("report", "", "write a Markdown report here")
	var only stackList
	fs.Var(&only, "stack", "only these stacks (repeatable)")
	cli.Parse(fs, os.Args[1:])
	if *check && *fix {
		cli.Die("upstream-compose: --check and --fix are mutually exclusive")
	}
	if *policyPath == "" {
		*policyPath = filepath.Join(*root, "scripts/image-policy.json")
	}
	pol := policy.Load(*policyPath)

	var report []string
	worst, failed := 0, false
	for _, stack := range pol.Stacks() {
		if len(only) > 0 && !contains(only, stack) {
			continue
		}
		cfg := pol.Stack(stack)
		path := filepath.Join(*root, "docker-compose", stack, "docker-compose.yml")
		b, err := os.ReadFile(path)
		cli.Check(err)
		text := pystr.Text(b)
		ours := map[string]imagelib.Image{}
		for _, im := range imagelib.Services(text) {
			ours[im.Service] = im
		}
		app, ok := ours[cfg.App.Service]
		if !ok {
			panic(fmt.Sprintf("%s: no service %q in %s", stack, cfg.App.Service, path))
		}
		version := imagelib.ParseRef(app.Ref).TagOrNone()
		lines := []string{fmt.Sprintf("### `%s`: %s %s ([upgrade docs](%s))", stack, cfg.App.Image, version, cfg.Docs), ""}
		for _, svc := range cfg.SameVersion {
			im, ok := ours[svc]
			if !ok {
				panic(fmt.Sprintf("%s: no service %q in %s", stack, svc, path))
			}
			if imagelib.ParseRef(im.Ref).TagOrNone() != version {
				lines = append(lines, fmt.Sprintf("- **drift**: `%s` is not on %s (must match `%s`)", svc, version, cfg.App.Service))
				worst, failed = max(worst, 1), true
			}
		}

		url, upstream := fetch(cfg.URLs, version)
		if upstream == "" {
			lines = append(lines, fmt.Sprintf("- **error**: no upstream compose found for %s (tried %s)", version, strings.Join(cfg.URLs, ", ")))
			report = append(report, lines...)
			report = append(report, "")
			worst, failed = max(worst, 1), true
			continue
		}
		lines[0] += fmt.Sprintf(", [upstream compose](%s)", url)
		theirs := map[string]string{}
		for _, im := range imagelib.Services(upstream) {
			theirs[im.Service] = im.Ref
		}
		type edit struct {
			line int
			img  string
		}
		var edits []edit
		for _, ourSvc := range cfg.Companions.Keys {
			theirSvc := policy.String(cfg.Companions, ourSvc)
			theirRef, ok := theirs[theirSvc]
			if !ok {
				lines = append(lines, fmt.Sprintf("- **structural**: upstream %s no longer has `%s`: remove `%s` "+
					"from the stack by hand (check the release notes first)", version, theirSvc, ourSvc))
				worst = 2
				continue
			}
			im, ok := ours[ourSvc]
			if !ok {
				lines = append(lines, fmt.Sprintf("- **structural**: our stack has no `%s` (upstream `%s`)", ourSvc, theirSvc))
				worst = 2
				continue
			}
			t, o := imagelib.ParseRef(theirRef), imagelib.ParseRef(im.Ref)
			same := imagelib.NormRepo(t.Repo) == imagelib.NormRepo(o.Repo) && t.HasTag == o.HasTag && t.Tag == o.Tag &&
				(t.Digest == "" || t.Digest == o.Digest)
			if same {
				l := fmt.Sprintf("- ok: `%s` = `%s:%s`", ourSvc, t.Repo, t.TagOrNone())
				if t.Digest != "" {
					l += " (upstream digest)"
				}
				lines = append(lines, l)
				continue
			}
			if cfg.AllowDrift.Has(ourSvc) {
				if why := policy.String(cfg.AllowDrift, ourSvc); why != "" {
					lines = append(lines, fmt.Sprintf("- allowed drift: `%s` is `%s`, upstream `%s`. %s", ourSvc, im.Ref, theirRef, why))
					continue
				}
			}
			if t.Tag == "" { // we pin tag@digest, so there is no image line to write
				lines = append(lines, fmt.Sprintf("- **structural**: `%s` is `%s`, upstream %s uses `%s`, which has no tag: "+
					"pick the matching tag by hand", ourSvc, im.Ref, version, theirRef))
				worst = 2
				continue
			}
			lines = append(lines, fmt.Sprintf("- **drift**: `%s` is `%s`, upstream %s uses `%s`", ourSvc, im.Ref, version, theirRef))
			worst = max(worst, 1)
			digest := t.Digest
			if digest == "" {
				digest, err = imagelib.DigestOf(t.Repo, t.TagOrNone())
				cli.Check(err)
			}
			img := fmt.Sprintf("%s:%s@%s", t.Repo, t.TagOrNone(), digest)
			replaced := false
			for i := range edits {
				if edits[i].line == im.Line {
					edits[i].img, replaced = img, true
				}
			}
			if !replaced {
				edits = append(edits, edit{im.Line, img})
			}
		}
		mapped := map[string]bool{cfg.App.Service: true}
		for _, k := range cfg.Companions.Keys {
			mapped[policy.String(cfg.Companions, k)] = true
		}
		for _, s := range cfg.SameVersion {
			mapped[s] = true
		}
		for _, svc := range cfg.Omitted.Keys {
			why := policy.String(cfg.Omitted, svc)
			if _, ok := theirs[svc]; ok {
				lines = append(lines, fmt.Sprintf("- omitted: upstream `%s`. %s", svc, why))
				mapped[svc] = true
			} else {
				lines = append(lines, fmt.Sprintf("- stale: `omitted` lists `%s`, which upstream %s no longer has (delete the entry)", svc, version))
			}
		}
		var unmapped []string
		for svc := range theirs {
			if !mapped[svc] {
				unmapped = append(unmapped, svc)
			}
		}
		sort.Strings(unmapped)
		appName := cfg.App.Image[strings.LastIndex(cfg.App.Image, "/")+1:]
		for _, svc := range unmapped {
			if strings.Contains(theirs[svc], appName) {
				continue // another service on the app image
			}
			lines = append(lines, fmt.Sprintf("- **structural**: upstream %s has a service we don't map: `%s` (`%s`)", version, svc, theirs[svc]))
			worst = 2
		}

		if *fix && len(edits) > 0 {
			out := strings.Split(text, "\n")
			for _, e := range edits {
				m := imagelib.ImageLine.FindStringSubmatch(out[e.line-1])
				out[e.line-1] = fmt.Sprintf("%simage: %s%s", m[1], e.img, m[3])
				lines = append(lines, fmt.Sprintf("- fixed: line %d -> `%s`", e.line, e.img))
			}
			cli.Check(os.WriteFile(path, []byte(strings.Join(out, "\n")), 0o644))
		}
		report = append(report, lines...)
		report = append(report, "")
	}

	body := strings.Join(report, "\n")
	fmt.Println(body)
	if *reportPath != "" {
		cli.Check(os.WriteFile(*reportPath, []byte(body), 0o644))
	}
	if *fix && worst == 1 && !failed {
		worst = 0 // every companion drift was rewritten
	}
	return worst
}

func contains(s []string, v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}
