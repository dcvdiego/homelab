// Package fnmatch matches names against shell-style patterns the way Python's fnmatch.fnmatchcase
// does: `*` matches anything, `/` included (unlike path.Match), so renovate.json globs such as
// "docker-compose/immich/**" mean what they meant to the Python checks.
package fnmatch

import (
	"regexp"
	"strings"
	"sync"
)

var cache sync.Map // pattern -> *regexp.Regexp

// Match reports whether name matches pat, case-sensitively.
func Match(name, pat string) bool {
	re, ok := cache.Load(pat)
	if !ok {
		re, _ = cache.LoadOrStore(pat, regexp.MustCompile(translate(pat)))
	}
	return re.(*regexp.Regexp).MatchString(name)
}

// translate follows CPython's fnmatch.translate: *, ?, [seq], [!seq]; anything else is literal.
func translate(pat string) string {
	var b strings.Builder
	b.WriteString(`(?s:`)
	rs := []rune(pat)
	for i := 0; i < len(rs); {
		c := rs[i]
		i++
		switch c {
		case '*':
			for i < len(rs) && rs[i] == '*' {
				i++
			}
			b.WriteString(`.*`)
		case '?':
			b.WriteString(`.`)
		case '[':
			j := i
			if j < len(rs) && rs[j] == '!' {
				j++
			}
			if j < len(rs) && rs[j] == ']' {
				j++
			}
			for j < len(rs) && rs[j] != ']' {
				j++
			}
			if j >= len(rs) {
				b.WriteString(`\[`)
				continue
			}
			stuff := string(rs[i:j])
			i = j + 1
			neg := strings.HasPrefix(stuff, "!")
			if neg {
				stuff = stuff[1:]
			}
			// Inside a class only \, ] and ^ need care; ranges (a-z) pass through as in Python.
			stuff = strings.NewReplacer(`\`, `\\`, `^`, `\^`, `[`, `\[`).Replace(stuff)
			if neg {
				b.WriteString(`[^` + stuff + `]`)
			} else {
				b.WriteString(`[` + stuff + `]`)
			}
		default:
			b.WriteString(regexp.QuoteMeta(string(c)))
		}
	}
	b.WriteString(`)\z`)
	return `\A` + b.String()
}
