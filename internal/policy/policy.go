// Package policy reads renovate.json and scripts/image-policy.json, and lists the images the
// compose files and Dockerfiles in a checkout (or at a git revision) use.
package policy

import (
	"encoding/json"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"

	"github.com/dcvdiego/homelab/internal/fnmatch"
	"github.com/dcvdiego/homelab/internal/imagelib"
	"github.com/dcvdiego/homelab/internal/ojson"
	"github.com/dcvdiego/homelab/internal/pystr"
)

// Policy is scripts/image-policy.json.
type Policy struct {
	UpstreamCompose ojson.Object `json:"upstream_compose"` // stack -> Upstream
	Sequential      ojson.Object // repo -> Sequential
	ReleaseNotes    ojson.Object `json:"release_notes"` // repo -> source spec, or a list of them
}

// Upstream is one "upstream_compose" entry.
type Upstream struct {
	App         struct{ Service, Image string }
	Docs        string
	URLs        []string     `json:"urls"`
	Companions  ojson.Object // our service -> upstream service (strings)
	SameVersion []string     `json:"same_version"`
	AllowDrift  ojson.Object `json:"allow_drift"` // service -> reason
	Omitted     ojson.Object // upstream service -> reason
}

// Sequential is one "sequential" entry: images whose docs forbid skipping a release line.
type Sequential struct{ Line, Docs string }

// Seq is the "sequential" rule for repo, if any.
func (p *Policy) Seq(repo string) (Sequential, bool) {
	var s Sequential
	if strings.HasPrefix(repo, "_") || !p.Sequential.Has(repo) {
		return s, false
	}
	p.Sequential.MustGet(repo, &s)
	return s, true
}

// Stacks lists the "upstream_compose" entries in file order, without "_comment"-style keys.
func (p *Policy) Stacks() []string { return public(p.UpstreamCompose.Keys) }

// Stack decodes one "upstream_compose" entry.
func (p *Policy) Stack(name string) Upstream {
	var u Upstream
	p.UpstreamCompose.MustGet(name, &u)
	return u
}

// Companions is the set of (stack, service) pairs that copy their app's upstream compose.
func (p *Policy) Companions() map[[2]string]bool {
	out := map[[2]string]bool{}
	for _, stack := range p.Stacks() {
		for _, svc := range p.Stack(stack).Companions.Keys {
			out[[2]string{stack, svc}] = true
		}
	}
	return out
}

// String decodes a string value of an ojson.Object.
func String(o ojson.Object, key string) string {
	var s string
	o.MustGet(key, &s)
	return s
}

func public(keys []string) []string {
	var out []string
	for _, k := range keys {
		if !strings.HasPrefix(k, "_") {
			out = append(out, k)
		}
	}
	return out
}

// PublicKeys lists an object's keys without "_comment"-style ones.
func PublicKeys(o ojson.Object) []string { return public(o.Keys) }

// Load reads scripts/image-policy.json at path.
func Load(path string) *Policy {
	var p Policy
	readJSON(path, &p)
	return &p
}

// Renovate is the part of renovate.json the checks read.
type Renovate struct {
	IgnorePaths  []string `json:"ignorePaths"`
	PackageRules []Rule   `json:"packageRules"`
}

// Rule is one packageRule. Keys lists every key the rule has, for "is this rule only a switch-off".
type Rule struct {
	MatchPackageNames []string `json:"matchPackageNames"`
	MatchFileNames    []string `json:"matchFileNames"`
	Enabled           *bool    `json:"enabled"`
	Keys              []string `json:"-"`
}

func (r *Rule) UnmarshalJSON(b []byte) error {
	type plain Rule
	if err := json.Unmarshal(b, (*plain)(r)); err != nil {
		return err
	}
	var o ojson.Object
	if err := json.Unmarshal(b, &o); err != nil {
		return err
	}
	r.Keys = o.Keys
	return nil
}

// LoadRenovate reads renovate.json at path.
func LoadRenovate(path string) *Renovate {
	var r Renovate
	readJSON(path, &r)
	return &r
}

var rxCache sync.Map

// MatchPackage is Renovate's matchPackageNames test as the Python checks did it: /regex/ or a glob.
func MatchPackage(name, pattern string) bool {
	if len(pattern) >= 2 && strings.HasPrefix(pattern, "/") && strings.HasSuffix(pattern, "/") {
		re, ok := rxCache.Load(pattern)
		if !ok {
			re, _ = rxCache.LoadOrStore(pattern, regexp.MustCompile(pattern[1:len(pattern)-1]))
		}
		return re.(*regexp.Regexp).MatchString(name)
	}
	return fnmatch.Match(name, pattern)
}

// HasRule reports whether any packageRule names repo.
func (r *Renovate) HasRule(repo string) bool {
	for _, rule := range r.PackageRules {
		for _, p := range rule.MatchPackageNames {
			if MatchPackage(repo, p) {
				return true
			}
		}
	}
	return false
}

// Watched reports whether Renovate looks at the file (not under ignorePaths).
func (r *Renovate) Watched(rel string) bool {
	for _, g := range r.IgnorePaths {
		if fnmatch.Match(rel, g) {
			return false
		}
	}
	return true
}

// Off lists the rules that only switch updates off: (file globs, package patterns).
func (r *Renovate) Off() (out [][2][]string) {
	allowed := map[string]bool{"description": true, "matchFileNames": true, "matchPackageNames": true, "enabled": true}
	for _, rule := range r.PackageRules {
		if rule.Enabled == nil || *rule.Enabled {
			continue
		}
		only := true
		for _, k := range rule.Keys {
			only = only && allowed[k]
		}
		if !only {
			continue
		}
		files := rule.MatchFileNames
		if files == nil {
			files = []string{"**"}
		}
		out = append(out, [2][]string{files, rule.MatchPackageNames})
	}
	return out
}

func readJSON(path string, v any) {
	b, err := os.ReadFile(path)
	if err != nil {
		panic(err)
	}
	if err := json.Unmarshal(b, v); err != nil {
		panic(path + ": " + err.Error())
	}
}

// Tree reads files from a checkout's work tree, or from a git revision of it.
type Tree struct {
	Root string
	Rev  string // "" = the work tree
}

// Files lists the files under dir: at Rev with git ls-tree, else ls-files (tracked) when tracked is
// true, else every file on disk. Sorted when sorted is true.
func (t Tree) Files(dir string, tracked, sorted bool) []string {
	var out []string
	switch {
	case t.Rev != "":
		out = strings.Fields(t.git(true, "ls-tree", "-r", "--name-only", t.Rev, dir))
	case tracked:
		out = strings.Fields(t.git(true, "ls-files", dir))
	default:
		base := filepath.Join(t.Root, dir)
		err := filepath.WalkDir(base, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() {
				rel, _ := filepath.Rel(t.Root, p)
				out = append(out, filepath.ToSlash(rel))
			}
			return nil
		})
		if err != nil {
			panic(err)
		}
	}
	if sorted {
		sort.Strings(out)
	}
	return out
}

// Read returns a file's text; at a revision, a file git can't show reads as "".
func (t Tree) Read(rel string) string {
	if t.Rev != "" {
		return pystr.Text([]byte(t.git(false, "show", t.Rev+":"+rel)))
	}
	b, err := os.ReadFile(filepath.Join(t.Root, rel))
	if err != nil {
		panic(err)
	}
	return pystr.Text(b)
}

func (t Tree) git(check bool, args ...string) string {
	cmd := exec.Command("git", append([]string{"-C", t.Root}, args...)...)
	out, err := cmd.Output()
	if err != nil && check {
		panic("git " + strings.Join(args, " ") + ": " + err.Error())
	}
	return string(out)
}

var (
	composeName = regexp.MustCompile(`^(docker-)?compose[^/]*\.ya?ml$`)
	fromLine    = regexp.MustCompile(`(?i)^\s*FROM\s+(?:--\S+\s+)*(\S+)`)
	fromLines   = regexp.MustCompile(`(?im)^\s*FROM\s+(?:--\S+\s+)*(\S+)`)
)

// IsCompose reports whether a file name is a compose file.
func IsCompose(name string) bool { return composeName.MatchString(name) }

// FromLine matches a Dockerfile FROM line and returns its image.
func FromLine(line string) (string, bool) {
	if m := fromLine.FindStringSubmatch(line); m != nil {
		return m[1], true
	}
	return "", false
}

// FromAll returns every FROM image of a Dockerfile.
func FromAll(text string) []string {
	var out []string
	for _, m := range fromLines.FindAllStringSubmatch(text, -1) {
		out = append(out, m[1])
	}
	return out
}

// Services re-exports imagelib.Services for callers that only import policy.
var Services = imagelib.Services
