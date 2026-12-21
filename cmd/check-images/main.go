// check-images: image version policy check (CI, and before opening a PR). Rules: docs/image-versions.md.
//
// For every image in a compose file or Dockerfile that Renovate watches (renovate.json ignorePaths
// excluded) it checks:
//  1. pinned as tag@sha256:<digest>, no ${VARS} (Renovate can't read them);
//  2. an exact version tag, not latest/stable/main/a bare major (companions that copy their app's
//     upstream compose verbatim are exempt: scripts/image-policy.json "upstream_compose");
//  3. a row in docs/image-versions.md, i.e. someone read that project's docs;
//  4. named in a renovate.json packageRule, i.e. it has an update rule;
//     4b. a release-notes source in scripts/image-policy.json "release_notes", so updates to it get the
//     project's upgrade notes quoted on the Renovate dashboard and PRs (cmd/release-notes);
//  5. with --base <ref>: images under "sequential" in scripts/image-policy.json move at most one
//     release line per PR (authentik, Nextcloud, MongoDB docs forbid skipping).
//
// Exit 1 on any failure; prints GitHub annotations.
//
//	go run ./cmd/check-images [--base origin/main] [--root .]
package main

import (
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"github.com/dcvdiego/homelab/internal/cli"
	"github.com/dcvdiego/homelab/internal/imagelib"
	"github.com/dcvdiego/homelab/internal/policy"
	"github.com/dcvdiego/homelab/internal/pystr"
)

var (
	rolling = map[string]bool{"latest": true, "stable": true, "main": true, "master": true, "release": true,
		"develop": true, "dev": true, "nightly": true, "edge": true, "beta": true, "next": true, "testing": true}
	digestRx   = regexp.MustCompile(`^sha256:[0-9a-f]{64}$`)
	bareMajor  = regexp.MustCompile(`^v?\d+(-[a-z0-9]+)?$`)
	docsRow    = regexp.MustCompile("(?m)^\\|\\s*`([^`]+)`")
	errorLines []string
)

func fail(path string, line int, msg string) {
	errorLines = append(errorLines, fmt.Sprintf("::error file=%s,line=%d::%s", path, line, msg))
}

type key struct{ file, svc string }

type found struct {
	line int
	ref  string
}

// images lists (file, service or FROM:<line>) -> (line, ref) for watched files, in sorted file order.
func images(t policy.Tree, ren *policy.Renovate) ([]key, map[key]found) {
	var order []key
	out := map[key]found{}
	add := func(k key, f found) {
		if _, ok := out[k]; !ok {
			order = append(order, k)
		}
		out[k] = f
	}
	for _, rel := range t.Files("docker-compose", false, true) {
		if !ren.Watched(rel) {
			continue
		}
		name := rel[strings.LastIndex(rel, "/")+1:]
		if policy.IsCompose(name) {
			for _, im := range imagelib.Services(t.Read(rel)) {
				add(key{rel, im.Service}, found{im.Line, im.Ref})
			}
		} else if name == "Dockerfile" || strings.HasPrefix(name, "Dockerfile.") {
			for n, line := range strings.Split(t.Read(rel), "\n") {
				if img, ok := policy.FromLine(line); ok && img != "scratch" {
					add(key{rel, fmt.Sprintf("FROM:%d", n+1)}, found{n + 1, img})
				}
			}
		}
	}
	return order, out
}

func main() { cli.Main(run) }

func run() int {
	fs := flag.NewFlagSet("check-images", flag.ExitOnError)
	base := fs.String("base", "", "git ref to compare against for the sequential-release rule, e.g. origin/main")
	root := fs.String("root", ".", "repo checkout to check")
	cli.Parse(fs, os.Args[1:])

	ren := policy.LoadRenovate(filepath.Join(*root, "renovate.json"))
	pol := policy.Load(filepath.Join(*root, "scripts/image-policy.json"))
	docs, err := os.ReadFile(filepath.Join(*root, "docs/image-versions.md"))
	cli.Check(err)
	documented := map[string]bool{}
	for _, m := range docsRow.FindAllStringSubmatch(pystr.Text(docs), -1) {
		documented[imagelib.NormRepo(m[1])] = true
	}
	notes := map[string]bool{}
	for _, k := range policy.PublicKeys(pol.ReleaseNotes) {
		notes[imagelib.NormRepo(k)] = true
	}
	companions := pol.Companions()

	order, current := images(policy.Tree{Root: *root}, ren)
	for _, k := range order {
		n, ref := current[k].line, current[k].ref
		rel, svc := k.file, k.svc
		stack := strings.Split(rel, "/")[1]
		if strings.Contains(ref, "${") {
			fail(rel, n, fmt.Sprintf("%s: image uses a variable (%s); write the image literally so Renovate can update it", svc, ref))
			continue
		}
		r := imagelib.ParseRef(ref)
		if r.Tag == "" || r.Digest == "" || !digestRx.MatchString(r.Digest) {
			fail(rel, n, fmt.Sprintf("%s: pin as %s:<version>@sha256:<digest> (got %s)", svc, r.Repo, ref))
		}
		if r.Tag != "" && !companions[[2]string{stack, svc}] && (rolling[strings.ToLower(r.Tag)] || bareMajor.MatchString(r.Tag)) {
			fail(rel, n, fmt.Sprintf("%s: '%s' is a moving tag; pin the exact version the project releases", svc, r.Tag))
		}
		norm := imagelib.NormRepo(r.Repo)
		if !documented[norm] {
			fail(rel, n, fmt.Sprintf("%s: %s has no row in docs/image-versions.md: read the project's install/upgrade "+
				"docs and add its rule (AGENTS.md, 'Adding or updating a stack')", svc, r.Repo))
		}
		if !notes[norm] {
			fail(rel, n, fmt.Sprintf("%s: %s has no release-notes source under \"release_notes\" in "+
				"scripts/image-policy.json: add where the project publishes its release/upgrade notes", svc, r.Repo))
		}
		if !ren.HasRule(r.Repo) {
			fail(rel, n, fmt.Sprintf("%s: %s isn't named in any renovate.json packageRule; classify it (weekly batch "+
				"or review) as docs/image-versions.md says", svc, r.Repo))
		}
	}

	if *base != "" {
		_, before := images(policy.Tree{Root: *root, Rev: *base}, ren)
		for _, k := range order {
			n, ref := current[k].line, current[k].ref
			r := imagelib.ParseRef(ref)
			rule, ok := pol.Seq(imagelib.NormRepo(r.Repo))
			if !ok {
				rule, ok = pol.Seq(r.Repo)
			}
			old, inBase := before[k]
			if !ok || rule.Line == "" || !inBase {
				continue
			}
			oldTag := imagelib.ParseRef(old.ref).Tag
			if oldTag == "" || oldTag == r.Tag {
				continue
			}
			line := regexp.MustCompile(`^(?:` + rule.Line + `)`)
			oldM, newM := line.FindStringSubmatch(oldTag), line.FindStringSubmatch(r.Tag)
			if newM == nil {
				fail(k.file, n, fmt.Sprintf("%s: %s doesn't look like a release (%s)", r.Repo, r.Tag, rule.Line))
				continue
			}
			if oldM == nil { // the base wasn't pinned to a release yet (e.g. a moving tag): nothing to compare
				fmt.Printf("::notice file=%s,line=%d::%s: %s -> %s, release-line check skipped\n", k.file, n, r.Repo, oldTag, r.Tag)
				continue
			}
			tags, err := imagelib.TagsOf(r.Repo)
			cli.Check(err)
			set := map[string]bool{}
			for _, t := range tags {
				if m := line.FindStringSubmatch(t); m != nil {
					set[m[1]] = true
				}
			}
			var lines []string
			for l := range set {
				lines = append(lines, l)
			}
			sort.Slice(lines, func(i, j int) bool { return lessVersion(lines[i], lines[j]) })
			a, b := index(lines, oldM[1]), index(lines, newM[1])
			if a >= 0 && b >= 0 && b-a > 1 {
				skipped := lines[a+1 : b]
				fail(k.file, n, fmt.Sprintf("%s: %s -> %s skips release line(s) %s; its docs "+
					"say upgrade through each one (%s). Change this PR to the newest %s.x first.",
					r.Repo, oldTag, r.Tag, strings.Join(skipped, ", "), rule.Docs, skipped[0]))
			}
		}
	}

	if len(errorLines) > 0 {
		fmt.Println(strings.Join(errorLines, "\n"))
		return 1
	}
	fmt.Printf("image policy: %d images ok\n", len(order))
	return 0
}

func index(s []string, v string) int {
	for i, x := range s {
		if x == v {
			return i
		}
	}
	return -1
}

// lessVersion compares "1.2.3" numerically part by part, like Python's [int(x) for x in s.split(".")].
func lessVersion(a, b string) bool {
	pa, pb := strings.Split(a, "."), strings.Split(b, ".")
	for i := 0; i < len(pa) && i < len(pb); i++ {
		x, err1 := strconv.Atoi(pa[i])
		y, err2 := strconv.Atoi(pb[i])
		if err1 != nil || err2 != nil {
			panic(fmt.Sprintf("release line %q or %q isn't numeric", a, b))
		}
		if x != y {
			return x < y
		}
	}
	return len(pa) < len(pb)
}
