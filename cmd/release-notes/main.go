// release-notes: breaking changes and upgrade notes for pending image updates, quoted from each
// project's official release notes. Sources per image: scripts/image-policy.json "release_notes".
// Rules: docs/image-versions.md.
//
//	--dashboard N   every update listed in the Renovate dashboard issue N ("Renovate: image updates")
//	--base REF      a PR: every image whose tag changed between git REF and the work tree
//
// For each update it reads every release between the running version and the target (not just the
// newest one), keeps the sections about breaking changes / upgrade steps / deprecations, and prints
// Markdown for GitHub comments (stdout, or one file per comment with --out-dir). Read-only: posting
// is the workflow's job (.github/workflows/release-notes.yml, with cmd/post-comments). Quotes only,
// no summaries: what's written is what the project wrote, with a link to the full notes. --root
// reads another checkout's compose files and sources (CI runs main's build against a PR's checkout).
//
// Source kinds (scripts/image-policy.json "release_notes"):
//
//	{"github": "owner/repo", "tag_prefix": "version/"}    GitHub releases (prereleases skipped)
//	{"changelog": raw URL, "section": regex}              one file, a section per version; the regex
//	                                                      matches the line that starts a section
//	{"pages": URL with {line}, "line": n, "lines": {...}}  one page per release line (n version parts,
//	                                                      e.g. 1 = per major); "lines" is a github
//	                                                      spec or "ha_blog" that lists the lines
//	{"link": URL}                                         no machine-readable notes: link only
//
// Add "all": true when the whole section/page is upgrade notes (no filtering), "version": regex with
// one group when the tag holds more than one version, "url" for a changelog's human-readable page. An
// image can have a list of sources (e.g. the app's changelog and its Docker image's). Regexes are Go
// (RE2) syntax: no lookbehind or backreferences.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"github.com/dcvdiego/homelab/internal/cli"
	"github.com/dcvdiego/homelab/internal/fnmatch"
	"github.com/dcvdiego/homelab/internal/imagelib"
	"github.com/dcvdiego/homelab/internal/policy"
	"github.com/dcvdiego/homelab/internal/pystr"
	rn "github.com/dcvdiego/homelab/internal/releasenotes"
)

// tags is {normalized repo: {"file:service": tag}}, both levels in insertion order.
type tags struct {
	repos []string
	by    map[string]*keyed
}

type keyed struct {
	keys []string
	tag  map[string]string // "" = no tag
}

func (t *tags) set(repo, key, tag string) {
	if t.by == nil {
		t.by = map[string]*keyed{}
	}
	k, ok := t.by[repo]
	if !ok {
		k = &keyed{tag: map[string]string{}}
		t.by[repo] = k
		t.repos = append(t.repos, repo)
	}
	if _, ok := k.tag[key]; !ok {
		k.keys = append(k.keys, key)
	}
	k.tag[key] = tag
}

func (t *tags) get(repo, key string) string {
	if k, ok := t.by[repo]; ok {
		return k.tag[key]
	}
	return ""
}

// currentTags lists the images Renovate updates the version of: ignored paths, images whose updates
// renovate.json switches off, and upstream-compose companions are left out.
func currentTags(root, rev string) *tags {
	ren := policy.LoadRenovate(filepath.Join(root, "renovate.json"))
	off := ren.Off()
	// companions follow their app's upstream compose (cmd/upstream-compose), not their own releases
	companions := policy.Load(filepath.Join(root, "scripts/image-policy.json")).Companions()
	tree := policy.Tree{Root: root, Rev: rev}
	out := &tags{}
	for _, rel := range tree.Files("docker-compose", true, false) {
		if !ren.Watched(rel) {
			continue
		}
		text := tree.Read(rel)
		name := rel[strings.LastIndex(rel, "/")+1:]
		type kr struct{ key, ref string }
		var refs []kr
		if policy.IsCompose(name) {
			for _, im := range imagelib.Services(text) {
				refs = append(refs, kr{rel + ":" + im.Service, im.Ref})
			}
		} else if strings.HasPrefix(name, "Dockerfile") {
			for _, img := range policy.FromAll(text) {
				refs = append(refs, kr{rel + ":FROM", img})
			}
		}
		for _, r := range refs {
			ref := imagelib.ParseRef(r.ref)
			svc := r.key[strings.LastIndex(r.key, ":")+1:]
			if companions[[2]string{strings.Split(rel, "/")[1], svc}] {
				continue
			}
			skip := false
			for _, o := range off {
				if anyMatch(rel, o[0], fnmatch.Match) && anyMatch(ref.Repo, o[1], policy.MatchPackage) {
					skip = true
				}
			}
			if !skip {
				out.set(imagelib.NormRepo(ref.Repo), r.key, ref.Tag)
			}
		}
	}
	return out
}

func anyMatch(s string, pats []string, match func(string, string) bool) bool {
	for _, p := range pats {
		if match(s, p) {
			return true
		}
	}
	return false
}

type update struct {
	Title, Branch, To, From string
	Pkgs                    []string
}

var (
	dashEntry = regexp.MustCompile(`<!--\s*[\w-]+-branch=(renovate/\S+)\s*-->\s*(.+)`)
	mdLink    = regexp.MustCompile(`\[([^\]]+)\]\([^)]*\)`)
	codeSpan  = regexp.MustCompile("`([^`]+)`")
	dockerTag = regexp.MustCompile(`^Update (\S+) Docker tag to v?(\S+)`)
	toVersion = regexp.MustCompile(`\bto v?(\d[\p{L}\p{N}_.\-]*)`)
)

func dashboardUpdates(f *rn.Fetcher, root string, issue int) []update {
	repo := os.Getenv("GITHUB_REPOSITORY")
	if repo == "" {
		cmd := exec.Command("gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner")
		cmd.Dir = root
		out, err := cmd.Output()
		cli.Check(err)
		repo = strings.TrimSpace(string(out))
	}
	body, ok, err := f.Get(fmt.Sprintf("https://api.github.com/repos/%s/issues/%d", repo, issue))
	cli.Check(err)
	if !ok {
		panic(fmt.Sprintf("issue %d not found in %s", issue, repo))
	}
	var is struct{ Body string }
	cli.Check(json.Unmarshal([]byte(body), &is))
	var updates []update
	seen := map[string]bool{}
	for _, m := range dashEntry.FindAllStringSubmatch(is.Body, -1) {
		branch, title := m[1], pystr.Strip(mdLink.ReplaceAllString(m[2], "$1"))
		if seen[branch] || strings.Contains(strings.ToLower(title), "digest") {
			continue
		}
		seen[branch] = true
		var pkgs []string
		for _, c := range codeSpan.FindAllStringSubmatch(title, -1) {
			pkgs = append(pkgs, c[1])
		}
		to := ""
		if t := dockerTag.FindStringSubmatch(title); t != nil {
			pkgs, to = []string{t[1]}, t[2]
		} else if t := toVersion.FindStringSubmatch(title); t != nil {
			to = t[1]
		}
		if len(pkgs) > 0 {
			updates = append(updates, update{Title: strings.SplitN(title, " (`", 2)[0], Branch: branch, Pkgs: pkgs, To: to})
		}
	}
	return updates
}

func prUpdates(root, base string) []update {
	before, after := currentTags(root, base), currentTags(root, "")
	var out []update
	index := map[[3]string]int{}
	for _, repo := range after.repos {
		k := after.by[repo]
		for _, key := range k.keys {
			tag, old := k.tag[key], before.get(repo, key)
			if old == "" || tag == "" || old == tag {
				continue
			}
			u := update{Title: fmt.Sprintf("%s %s → %s", repo, old, tag), Pkgs: []string{repo}, To: tag, From: old}
			id := [3]string{repo, old, tag} // one entry per repo and version change
			if i, ok := index[id]; ok {
				out[i] = u
			} else {
				index[id] = len(out)
				out = append(out, u)
			}
		}
	}
	return out
}

func plural(n int) string {
	if n > 1 {
		return "s"
	}
	return ""
}

// notesSafely is Notes with any failure (one broken source shouldn't hide the rest) as an error.
func notesSafely(f *rn.Fetcher, spec rn.Spec, cur, tgt rn.Version) (items []rn.Item, err error) {
	defer func() {
		if r := recover(); r != nil {
			err = fmt.Errorf("%v", r)
		}
	}()
	return f.Notes(spec, cur, tgt), nil
}

// render returns the comment bodies: the first has the header and the full summary table, the rest
// the quoted notes, packed under GitHub's comment size limit (one comment per chunk, each with its
// own marker).
func render(f *rn.Fetcher, updates []update, sources map[string][]rn.Spec, cur *tags, header, marker string) []string {
	var blocksAll, rows []string
	for _, u := range updates {
		var tgt rn.Version
		if u.To != "" {
			tgt = rn.Ver(u.To, "")
		}
		done := map[string]bool{}
		var blocks, missing []string
		found, read, links := 0, 0, 0
		for _, pkg := range u.Pkgs {
			repo := imagelib.NormRepo(pkg)
			specs, ok := sources[repo]
			if !ok {
				missing = append(missing, pkg)
				continue
			}
			currents := map[string]bool{}
			if u.From != "" {
				currents[u.From] = true
			} else if k, ok := cur.by[repo]; ok {
				for _, t := range k.tag {
					currents[t] = true
				}
			}
			var curTags []string
			for c := range currents {
				if c != "" {
					curTags = append(curTags, c)
				}
			}
			sort.Strings(curTags)
			for _, spec := range specs {
				for _, curTag := range curTags {
					id := spec.Key() + "\x00" + curTag
					if done[id] {
						continue
					}
					done[id] = true
					version, _ := spec["version"].(string)
					curV := rn.Ver(curTag, version)
					// the weekly batch is minor/patch only (renovate.json): stay in the running major
					upper := tgt
					if len(tgt) == 0 {
						upper = nil
						if len(curV) > 0 && strings.Contains(u.Branch, "weekly") {
							upper = rn.Version{curV[0]}
						}
					}
					items, err := notesSafely(f, spec, curV, upper)
					if err != nil {
						blocks = append(blocks, fmt.Sprintf("**%s**: couldn't read release notes (%s)", pkg, err))
						continue
					}
					if len(items) == 0 {
						continue
					}
					to := u.To
					if to == "" {
						to = "newest"
						if len(upper) > 0 {
							to = fmt.Sprintf("newest %d.x", curV[0])
						}
					}
					lines := []string{fmt.Sprintf("**%s** `%s` → `%s`", pkg, curTag, to)}
					var quiet []string
					for _, it := range items {
						switch {
						case it.Text == nil:
							links++
							lines = append(lines, fmt.Sprintf("- no machine-readable notes: read [%s](%s)", it.Label, it.URL))
						case *it.Text != "":
							found++
							q := strings.Split(rn.Cap(*it.Text, rn.PerRelease), "\n")
							for i := range q {
								q[i] = "  " + q[i]
							}
							lines = append(lines, fmt.Sprintf("- [%s](%s):\n\n", it.Label, it.URL)+strings.Join(q, "\n"))
						default:
							read++
							quiet = append(quiet, fmt.Sprintf("[%s](%s)", it.Label, it.URL))
						}
					}
					if len(quiet) > 0 {
						lines = append(lines, "- nothing marked breaking in "+strings.Join(quiet, ", "))
					}
					blocks = append(blocks, rn.Cap(strings.Join(lines, "\n"), rn.PerUpdate))
				}
			}
		}
		var status string
		switch {
		case found > 0:
			status = fmt.Sprintf("⚠️ upgrade notes in %d release%s", found, plural(found))
		case read > 0:
			status = fmt.Sprintf("nothing marked breaking (%d release%s read)", read, plural(read))
		case links > 0:
			status = "no machine-readable notes: read the link"
		default:
			status = "no releases found in range"
		}
		if len(missing) > 0 {
			status += "; no source for " + strings.Join(missing, ", ")
		}
		rows = append(rows, fmt.Sprintf("| %s | %s |", u.Title, status))
		if len(blocks) > 0 {
			blocksAll = append(blocksAll, fmt.Sprintf("<details><summary><b>%s</b> (%s)</summary>\n\n", u.Title, status)+
				strings.Join(blocks, "\n\n")+"\n\n</details>")
		}
	}
	mark := func(n int) string { return strings.ReplaceAll(marker, "{n}", strconv.Itoa(n)) }
	bodies := []string{mark(1) + "\n" + header + "\n\n| Update | Release notes |\n|---|---|\n" + strings.Join(rows, "\n")}
	for _, b := range blocksAll {
		if pystr.Len(bodies[len(bodies)-1])+pystr.Len(b)+2 > rn.Total {
			bodies = append(bodies, mark(len(bodies)+1))
		}
		bodies[len(bodies)-1] += "\n\n" + b
	}
	return bodies
}

func main() { cli.Main(run) }

func run() int {
	fs := flag.NewFlagSet("release-notes", flag.ExitOnError)
	dashboard := fs.Int("dashboard", 0, "Renovate dashboard issue number")
	base := fs.String("base", "", "git ref the PR is compared against, e.g. origin/main")
	outDir := fs.String("out-dir", "", "write one file per comment (1.md, 2.md, ...) instead of stdout")
	root := fs.String("root", ".", "repo checkout to read")
	cli.Parse(fs, os.Args[1:])
	if (*dashboard == 0) == (*base == "") {
		cli.Die("release-notes: give exactly one of --dashboard N or --base REF")
	}
	r, err := filepath.Abs(*root)
	cli.Check(err)
	*root = r

	pol := policy.Load(filepath.Join(*root, "scripts/image-policy.json"))
	sources := map[string][]rn.Spec{}
	for _, k := range policy.PublicKeys(pol.ReleaseNotes) {
		var v any
		pol.ReleaseNotes.MustGet(k, &v)
		var specs []rn.Spec
		switch x := v.(type) {
		case []any:
			for _, s := range x {
				specs = append(specs, rn.Spec(s.(map[string]any)))
			}
		case map[string]any:
			specs = []rn.Spec{rn.Spec(x)}
		}
		sources[imagelib.NormRepo(k)] = specs
	}
	f := rn.NewFetcher()
	cur := currentTags(*root, "")
	const marker = "<!-- release-notes-digest:{n} -->"
	var updates []update
	var header string
	if *dashboard != 0 {
		updates = dashboardUpdates(f, *root, *dashboard)
		header = "## Upgrade notes for the updates above\n" +
			"Quoted from each project's official release notes, for every release between what runs now " +
			"and the update (cmd/release-notes). Only the sections about breaking changes, upgrade " +
			"steps, deprecations and removals; follow the links for the rest. Rules and order per app: " +
			"docs/image-versions.md."
	} else {
		updates = prUpdates(*root, *base)
		header = "## Upgrade notes for this update\n" +
			"Quoted from the official release notes of every release this PR moves past " +
			"(cmd/release-notes). Only breaking changes, upgrade steps, deprecations and removals."
	}
	var bodies []string
	if len(updates) > 0 {
		bodies = render(f, updates, sources, cur, header, marker)
	} else {
		bodies = []string{strings.ReplaceAll(marker, "{n}", "1") + "\n" + header + "\n\nNo version changes."}
	}
	if *outDir != "" {
		cli.Check(os.MkdirAll(*outDir, 0o755))
		for i, b := range bodies {
			cli.Check(os.WriteFile(filepath.Join(*outDir, fmt.Sprintf("%d.md", i+1)), []byte(b), 0o644))
		}
	} else {
		fmt.Println(strings.Join(bodies, "\n\n---\n\n"))
	}
	return 0
}
