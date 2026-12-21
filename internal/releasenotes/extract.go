// Package releasenotes finds the parts of a project's release notes an admin has to act on
// (breaking changes, upgrade steps, deprecations, removals) for cmd/release-notes.
//
// Ported from scripts/release-notes.py; testdata/ holds that script's own output for real release
// notes, and the tests hold this package to it. Go's regexp has no lookbehind or backreferences, so
// the version-number and reStructuredText-underline patterns are matched by hand below.
package releasenotes

import (
	"regexp"
	"strconv"
	"strings"
	"unicode"

	"github.com/dcvdiego/homelab/internal/pystr"
)

// Sizes, in characters: one release's quote, one update's block, one GitHub comment.
const (
	PerRelease = 1500
	PerUpdate  = 6000
	Total      = 60000
)

var (
	// PRE marks a pre-release tag.
	PRE = regexp.MustCompile(`(?i)alpha|beta|\brc|-rc|\.rc|dev\b|nightly|preview|\d+b\d+$`)
	// BREAK: headings worth quoting, what an admin has to act on before or after upgrading.
	BREAK = regexp.MustCompile(`(?i)breaking|backward[- ]?incompatible|upgrade notes|migrat|deprecat|` +
		`remov|important|action required|before (?:you )?upgrad|known issues|attention|caution|` +
		`\bnotes? for\b|must read`)
	// BREAK_LINE: single bullets or paragraphs worth quoting outside such a section. Not "fixed X
	// breaking Y" or "removed unused code": those are bug fixes and cleanups, the full notes are one
	// click away.
	breakLine = regexp.MustCompile(`(?i)\bbreaking[ -]changes?\b|⚠|\[CHANGE\]|backward[- ]?incompatible|` +
		`no longer (?:supported|works?|available|possible)|\bdeprecated\b|` +
		`\*\*(?:removed|breaking|changed)\*\*|manual (?:action|step|migration)|back ?up (?:your|before)`)
	breakWord = regexp.MustCompile(`\bBREAKING\b`) // conventional-commit style, upper case only
	mdHead    = regexp.MustCompile(`^(#{1,6})\s+(.*)$`)
	bullet    = regexp.MustCompile(`^\s*[-*+]\s`)
	toc       = regexp.MustCompile(`^\s*[-*+]\s*\[[^\]]*\]\(#`) // table-of-contents link to an anchor
	boldHead  = regexp.MustCompile(`^\*\*([^*]+)\*\*:?\s*$`)

	htmlComment = regexp.MustCompile(`(?s)<!--.*?-->`)
	frontMatter = regexp.MustCompile(`(?s)\A---\n.*?\n---\n`)
	shortcode   = regexp.MustCompile(`(?m)^\s*\{\{[<%].*?[>%]\}\}\s*$`)
	haTerm      = regexp.MustCompile(`\{%\s*term\s+"([^"]*)"(?:\s+"([^"]*)")?\s*%\}`)
	haDetails   = regexp.MustCompile(`\{%\s*details\s+"([^"]+)"`)
)

// Version is a release's numbers; nil means "no version".
type Version []int

// Less is Python's tuple comparison.
func (v Version) Less(w Version) bool {
	for i := 0; i < len(v) && i < len(w); i++ {
		if v[i] != w[i] {
			return v[i] < w[i]
		}
	}
	return len(v) < len(w)
}

func (v Version) Equal(w Version) bool { return !v.Less(w) && !w.Less(v) }

// Head is v[:n].
func (v Version) Head(n int) Version {
	if v == nil {
		return nil
	}
	if n > len(v) {
		n = len(v)
	}
	return v[:n]
}

func (v Version) String() string {
	s := make([]string, len(v))
	for i, x := range v {
		s[i] = strconv.Itoa(x)
	}
	return strings.Join(s, ".")
}

// findVersion is Python's (?<![\w.])v?(\d+(?:\.\d+)*)(?![0-9A-Za-z]) search: a version number, not
// digits inside a word or a commit hash (sha-57d556f has none). Returns the number part.
func findVersion(s string) (string, bool) {
	rs := []rune(s)
	digit := func(i int) bool { return i < len(rs) && rs[i] >= '0' && rs[i] <= '9' }
	alnum := func(r rune) bool { return r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) }
	for st := 0; st < len(rs); st++ {
		if st > 0 && (pystr.IsWord(rs[st-1]) || rs[st-1] == '.') {
			continue
		}
		starts := []int{st}
		if rs[st] == 'v' {
			starts = []int{st + 1, st} // v? is greedy: with the v first
		}
		for _, ds := range starts {
			if !digit(ds) {
				continue
			}
			// The ends a backtracking match tries, longest first: the end of each digit run.
			var ends []int
			i := ds
			for digit(i) {
				i++
			}
			ends = append(ends, i)
			for i < len(rs) && rs[i] == '.' && digit(i+1) {
				i++
				for digit(i) {
					i++
				}
				ends = append(ends, i)
			}
			for k := len(ends) - 1; k >= 0; k-- {
				e := ends[k]
				if e == len(rs) || !alnum(rs[e]) {
					return string(rs[ds:e]), true
				}
			}
		}
	}
	return "", false
}

var rxCache = map[string]*regexp.Regexp{}

func compile(rx string) *regexp.Regexp {
	re, ok := rxCache[rx]
	if !ok {
		re = regexp.MustCompile(rx)
		rxCache[rx] = re
	}
	return re
}

// Ver is the version in a tag or heading; rx (a spec's "version", one group) picks it when the tag
// holds two.
func Ver(s, rx string) Version {
	var num string
	if rx != "" {
		m := compile(rx).FindStringSubmatch(s)
		if m == nil {
			return nil
		}
		num = m[1]
	} else {
		var ok bool
		if num, ok = findVersion(s); !ok {
			return nil
		}
	}
	var v Version
	for _, p := range strings.Split(num, ".") {
		n, err := strconv.Atoi(p)
		if err != nil {
			panic("version " + strconv.Quote(num) + " isn't numeric")
		}
		v = append(v, n)
	}
	return v
}

// InRange is cur < v <= tgt. tgt may be shorter (v2025 = anything in 2025); v may be a release line.
func InRange(v, cur, tgt Version) bool {
	if len(v) == 0 || (len(cur) > 0 && !cur.Less(v)) {
		return false
	}
	return tgt == nil || !tgt.Less(v.Head(len(tgt)))
}

// isRSTRule is ^([=\-~^"'`#*+])\1{2,}\s*$: a reStructuredText underline.
func isRSTRule(line string) bool {
	s := pystr.RStrip(line)
	if pystr.Len(s) < 3 || !strings.ContainsRune("=-~^\"'`#*+", rune(s[0])) {
		return false
	}
	return strings.Count(s, s[:1]) == len(s)
}

type heading struct {
	i, level int
	title    string
}

// headings lists Markdown, bold-line and reStructuredText headings.
func headings(lines []string) []heading {
	var out []heading
	var rstLevels []byte
	for i, line := range lines {
		if m := mdHead.FindStringSubmatch(line); m != nil {
			out = append(out, heading{i, len(m[1]), pystr.Strip(m[2])})
		} else if m := boldHead.FindStringSubmatch(pystr.Strip(line)); m != nil && (i == 0 || pystr.Strip(lines[i-1]) == "") {
			out = append(out, heading{i, 7, pystr.Strip(m[1])})
		} else if i+1 < len(lines) && pystr.Strip(line) != "" && isRSTRule(lines[i+1]) &&
			pystr.Len(pystr.Strip(lines[i+1])) >= pystr.Len(pystr.Strip(line)) && !isRSTRule(line) {
			ch := pystr.Strip(lines[i+1])[0]
			lv := -1
			for k, c := range rstLevels {
				if c == ch {
					lv = k
				}
			}
			if lv < 0 {
				rstLevels = append(rstLevels, ch)
				lv = len(rstLevels) - 1
			}
			out = append(out, heading{i, lv + 1, pystr.Strip(line)})
		}
	}
	return out
}

// Cap shortens text to n characters at a line break, marking the cut with "…".
func Cap(text string, n int) string {
	text = pystr.Strip(text)
	if pystr.Len(text) <= n {
		return text
	}
	return pystr.RSplitFirst(pystr.Head(text, n), "\n") + "\n…"
}

// haDetailsSummary: Home Assistant posts put each backward-incompatible change in one
// {% details "Integration" %}.
func haDetailsSummary(text string) string {
	var names []string
	for _, m := range haDetails.FindAllStringSubmatch(text, -1) {
		names = append(names, m[1])
	}
	if names == nil {
		return ""
	}
	return "Affected integrations/features: " + strings.Join(names, ", ")
}

// Extract returns the parts of one release's notes that matter for an upgrade, or "" if none.
// everything: the whole text is upgrade notes (a spec's "all").
func Extract(text string, everything bool) string {
	text = pystr.Strip(htmlComment.ReplaceAllString(text, ""))
	text = frontMatter.ReplaceAllString(text, "")                    // docs front matter
	text = shortcode.ReplaceAllString(text, "")                      // docs-site shortcodes
	text = haTerm.ReplaceAllStringFunc(text, func(s string) string { // HA glossary tags
		m := haTerm.FindStringSubmatch(s)
		if m[2] != "" {
			return m[2]
		}
		return m[1]
	})
	if pystr.Strip(text) == "" {
		return ""
	}
	lines := strings.Split(text, "\n")
	heads := headings(lines)
	if everything {
		if len(heads) > 3 { // long upgrade page: list its sections, first line of each
			var out []string
			for k, h := range heads {
				end := len(lines)
				if k+1 < len(heads) {
					end = heads[k+1].i
				}
				first := ""
				for _, ln := range lines[h.i+1 : end] {
					if pystr.Strip(ln) != "" && !isRSTRule(ln) {
						first = pystr.Strip(ln)
						break
					}
				}
				l := "- **" + h.title + "**"
				if first != "" && !mdHead.MatchString(first) {
					l += ": " + first
				}
				out = append(out, l)
			}
			return strings.Join(out, "\n")
		}
		return text
	}

	var keep []string
	used := map[int]bool{}
	for k, h := range heads {
		if used[h.i] || !BREAK.MatchString(h.title) { // nested in a section already quoted
			continue
		}
		end := len(lines)
		for _, n := range heads[k+1:] {
			if n.level <= h.level {
				end = n.i
				break
			}
		}
		section := pystr.Strip(strings.Join(lines[h.i:end], "\n"))
		if !strings.Contains(section, "\n") { // heading with nothing under it
			continue
		}
		if s := haDetailsSummary(section); s != "" {
			keep = append(keep, s)
		} else {
			keep = append(keep, section)
		}
		for j := h.i; j < end; j++ {
			used[j] = true
		}
	}

	plain := func(k int) bool {
		return pystr.Strip(lines[k]) != "" && !bullet.MatchString(lines[k]) && !mdHead.MatchString(lines[k]) &&
			!strings.HasPrefix(pystr.LStrip(lines[k]), "```")
	}
	fence := false
	for i, line := range lines {
		if strings.HasPrefix(pystr.LStrip(line), "```") {
			fence = !fence
			continue
		}
		if fence || used[i] || !(breakLine.MatchString(line) || breakWord.MatchString(line)) || toc.MatchString(line) ||
			mdHead.MatchString(line) {
			continue
		}
		var start, j int
		if bullet.MatchString(line) {
			// the whole bullet: its wrapped continuation lines too
			start, j = i, i+1
			indent := pystr.Indent(line)
			for j < len(lines) && pystr.Strip(lines[j]) != "" && !bullet.MatchString(lines[j]) && pystr.Indent(lines[j]) > indent {
				j++
			}
		} else {
			// a plain paragraph (e.g. Tandoor 2.6.1's "⚠️ if you did not have ALLOWED_HOSTS set ..."):
			// the whole paragraph, up to blank lines, bullets or headings on either side
			start, j = i, i+1
			for start > 0 && plain(start-1) && !used[start-1] {
				start--
			}
			for j < len(lines) && plain(j) {
				j++
			}
			if strings.HasSuffix(pystr.RStrip(lines[j-1]), ":") { // "... are no longer available:" + the list after it
				for j < len(lines) && pystr.Strip(lines[j]) == "" {
					j++
				}
				for j < len(lines) && (bullet.MatchString(lines[j]) || (pystr.Strip(lines[j]) != "" && strings.HasPrefix(lines[j], " "))) {
					j++
				}
			}
		}
		part := lines[start:j]
		anyBullet := false
		for _, ln := range part {
			anyBullet = anyBullet || bullet.MatchString(ln)
		}
		if bullet.MatchString(line) || !anyBullet {
			s := make([]string, len(part))
			for k, ln := range part {
				s[k] = pystr.Strip(ln)
			}
			keep = append(keep, strings.Join(s, " "))
		} else { // paragraph + its list: keep the list's lines
			var para []string
			for _, ln := range part {
				if pystr.Strip(ln) != "" && !bullet.MatchString(ln) && !strings.HasPrefix(ln, " ") {
					para = append(para, pystr.Strip(ln))
				}
			}
			var list []string
			for _, ln := range part[len(para):] {
				if pystr.Strip(ln) != "" {
					list = append(list, pystr.RStrip(ln))
				}
			}
			keep = append(keep, strings.Join(para, " ")+"\n"+strings.Join(list, "\n"))
		}
		for k := start; k < j; k++ {
			used[k] = true
		}
	}
	return strings.Join(keep, "\n")
}
