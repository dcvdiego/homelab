package releasenotes

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/dcvdiego/homelab/internal/pystr"
)

// Spec is one release-notes source from scripts/image-policy.json "release_notes" (kinds in
// cmd/release-notes). Kept as decoded JSON: specs nest ("lines" is a github spec) and are compared
// as a whole.
type Spec map[string]any

func (s Spec) str(k string) string {
	v, _ := s[k].(string)
	return v
}

func (s Spec) has(k string) bool { _, ok := s[k]; return ok }

// truthy is Python's bool() for a JSON value.
func truthy(v any) bool {
	switch x := v.(type) {
	case nil:
		return false
	case bool:
		return x
	case float64:
		return x != 0
	case string:
		return x != ""
	case []any:
		return len(x) > 0
	case map[string]any:
		return len(x) > 0
	}
	return true
}

// Key identifies a spec for de-duplication.
func (s Spec) Key() string {
	b, _ := json.Marshal(map[string]any(s))
	return string(b)
}

// Fetcher gets URLs once per run: 404 is a missing page (""/false), any other HTTP error is an error.
type Fetcher struct {
	Token  string // sent to api.github.com only
	client *http.Client
	cache  map[string]*string
}

func NewFetcher() *Fetcher {
	tok := os.Getenv("GITHUB_TOKEN")
	if tok == "" {
		tok = os.Getenv("GH_TOKEN")
	}
	return &Fetcher{Token: tok, client: &http.Client{Timeout: 30 * time.Second}, cache: map[string]*string{}}
}

// Get returns the body, or ok=false for a 404.
func (f *Fetcher) Get(url string) (body string, ok bool, err error) {
	if b, hit := f.cache[url]; hit {
		if b == nil {
			return "", false, nil
		}
		return *b, true, nil
	}
	req, err := http.NewRequest("GET", url, nil)
	if err != nil {
		return "", false, err
	}
	req.Header.Set("User-Agent", "homelab-release-notes")
	if f.Token != "" && strings.HasPrefix(url, "https://api.github.com/") {
		req.Header.Set("Authorization", "Bearer "+f.Token)
	}
	r, err := f.client.Do(req)
	if err != nil {
		return "", false, err
	}
	defer r.Body.Close()
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		return "", false, err
	}
	if r.StatusCode == 404 {
		f.cache[url] = nil
		return "", false, nil
	}
	if r.StatusCode >= 300 {
		return "", false, fmt.Errorf("%s: HTTP %d", url, r.StatusCode)
	}
	s := strings.ToValidUTF8(string(raw), "�")
	f.cache[url] = &s
	return s, true, nil
}

func (f *Fetcher) must(url string) (string, bool) {
	body, ok, err := f.Get(url)
	if err != nil {
		panic(err)
	}
	return body, ok
}

// Item is one release (or release line) in range: a label, a link, and the quote. Text nil means
// "no machine-readable notes, read the link"; "" means "read, nothing marked breaking".
type Item struct {
	Label, URL string
	Text       *string
}

func text(s string) *string { return &s }

type release struct {
	v              Version
	tag, url, body string
}

func less(a, b release) bool {
	if !a.v.Equal(b.v) {
		return a.v.Less(b.v)
	}
	if a.tag != b.tag {
		return a.tag < b.tag
	}
	if a.url != b.url {
		return a.url < b.url
	}
	return a.body < b.body
}

func (f *Fetcher) ghReleases(spec Spec) []release {
	repo, prefix := spec.str("github"), spec.str("tag_prefix")
	var out []release
	for page := 1; page <= 5; page++ {
		body, ok := f.must(fmt.Sprintf("https://api.github.com/repos/%s/releases?per_page=100&page=%d", repo, page))
		var rels []struct {
			TagName    string `json:"tag_name"`
			Draft      bool
			Prerelease bool
			HTMLURL    string `json:"html_url"`
			Body       *string
		}
		if ok && body != "" {
			if err := json.Unmarshal([]byte(body), &rels); err != nil {
				panic(err)
			}
		}
		for _, r := range rels {
			tag := r.TagName
			if r.Draft || r.Prerelease || !strings.HasPrefix(tag, prefix) || PRE.MatchString(tag[len(prefix):]) {
				continue
			}
			if v := Ver(tag[len(prefix):], spec.str("version")); v != nil {
				b := ""
				if r.Body != nil {
					b = *r.Body
				}
				out = append(out, release{v, tag, r.HTMLURL, b})
			}
		}
		if len(rels) < 100 {
			break
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return less(out[i], out[j]) })
	return out
}

var haPost = regexp.MustCompile(`^(\d{4})-(\d\d)-(\d\d)-release-(\d{4})(\d{1,2})\.markdown$`)

type haLine struct{ raw, html string }

func (f *Fetcher) haBlogLines() map[string]haLine {
	body, ok := f.must("https://api.github.com/repos/home-assistant/home-assistant.io/git/trees/current:source/_posts")
	if !ok {
		body = `{"tree": []}`
	}
	var tree struct{ Tree []struct{ Path string } }
	if err := json.Unmarshal([]byte(body), &tree); err != nil {
		panic(err)
	}
	out := map[string]haLine{}
	for _, t := range tree.Tree {
		if m := haPost.FindStringSubmatch(t.Path); m != nil {
			y, mo, d, ry, rm := m[1], m[2], m[3], m[4], m[5]
			ryN, _ := strconv.Atoi(ry)
			rmN, _ := strconv.Atoi(rm)
			out[Version{ryN, rmN}.String()] = haLine{
				"https://raw.githubusercontent.com/home-assistant/home-assistant.io/current/source/_posts/" + t.Path,
				fmt.Sprintf("https://www.home-assistant.io/blog/%s/%s/%s/release-%s%s/", y, mo, d, ry, rm),
			}
		}
	}
	return out
}

func format(tpl string, fields map[string]string) string {
	for k, v := range fields {
		tpl = strings.ReplaceAll(tpl, "{"+k+"}", v)
	}
	return tpl
}

func sortVersions(vs []Version) {
	sort.Slice(vs, func(i, j int) bool { return vs[i].Less(vs[j]) })
}

// Notes lists every release (or release line) in (cur, tgt].
func (f *Fetcher) Notes(spec Spec, cur, tgt Version) []Item {
	everything := truthy(spec["all"])
	switch {
	case spec.has("link"):
		return []Item{{"release notes", spec.str("link"), nil}}
	case spec.has("github"):
		var rels []release
		for _, r := range f.ghReleases(spec) {
			if InRange(r.v, cur, tgt) {
				rels = append(rels, r)
			}
		}
		if len(cur) == 0 && len(rels) > 1 { // running tag isn't a version (e.g. a commit tag): newest release only
			rels = rels[len(rels)-1:]
		}
		var out []Item
		for _, r := range rels {
			out = append(out, Item{r.tag, r.url, text(Extract(r.body, everything))})
		}
		return out
	case spec.has("changelog"):
		body, _ := f.must(spec.str("changelog"))
		start := compile(`(?m)` + spec.str("section"))
		var marks []int
		for _, m := range start.FindAllStringIndex(body, -1) {
			marks = append(marks, m[0])
		}
		marks = append(marks, len(body))
		url := spec.str("changelog")
		if spec.has("url") {
			url = spec.str("url")
		}
		var out []Item
		for k := 0; k+1 < len(marks); k++ {
			section := body[marks[k]:marks[k+1]]
			first := strings.SplitN(section, "\n", 2)[0]
			if !InRange(Ver(first, spec.str("version")), cur, tgt) {
				continue
			}
			t := Extract(section, everything)
			if t == "" && BREAK.MatchString(first) {
				t = Cap(section, PerRelease)
			}
			out = append(out, Item{pystr.Strip(strings.Trim(first, "# ")), url, text(t)})
		}
		return out
	case spec.has("pages"):
		n := int(spec["line"].(float64))
		if spec["lines"] == "ha_blog" {
			blog := f.haBlogLines()
			var lines []Version
			for k := range blog {
				v := parseVersion(k)
				if InRange(v, cur.Head(n), tgt.Head(n)) {
					lines = append(lines, v)
				}
			}
			sortVersions(lines)
			if len(lines) == 0 && len(cur) > 0 && len(tgt) > 0 && cur.Head(n).Equal(tgt.Head(n)) {
				if b, ok := blog[cur.Head(n).String()]; ok {
					// patch release in the running line: HA only ships breaking changes in the monthly release
					return []Item{{cur.Head(n).String() + " patch releases", b.html, text("")}}
				}
			}
			var out []Item
			for _, v := range lines {
				b := blog[v.String()]
				page, _ := f.must(b.raw)
				out = append(out, Item{v.String(), b.html, text(Extract(page, everything))})
			}
			return out
		}
		linesSpec := Spec(spec["lines"].(map[string]any))
		seen := map[string]bool{}
		var lines []Version
		for _, r := range f.ghReleases(linesSpec) {
			if InRange(r.v, cur, tgt) && (len(cur) == 0 || cur.Head(n).Less(r.v.Head(n))) {
				h := r.v.Head(n)
				if !seen[h.String()] {
					seen[h.String()] = true
					lines = append(lines, h)
				}
			}
		}
		sortVersions(lines)
		if len(lines) == 0 { // patch update inside the running line: the line's upgrade page was read already
			return f.Notes(linesSpec, cur, tgt)
		}
		var out []Item
		for _, v := range lines {
			minor := 0
			if len(v) > 1 {
				minor = v[1]
			}
			fields := map[string]string{"line": v.String(), "major": strconv.Itoa(v[0]), "minor": strconv.Itoa(minor)}
			raw := format(spec.str("pages"), fields)
			html := raw
			if spec.has("html") {
				html = format(spec.str("html"), fields)
			}
			page, _ := f.must(raw)
			t := "(page not found)"
			if page != "" {
				t = Extract(page, everything)
			}
			out = append(out, Item{v.String(), html, text(t)})
		}
		return out
	}
	return nil
}

func parseVersion(s string) Version {
	var v Version
	for _, p := range strings.Split(s, ".") {
		n, _ := strconv.Atoi(p)
		v = append(v, n)
	}
	return v
}
