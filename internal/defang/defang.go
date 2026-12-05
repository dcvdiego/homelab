// Package defang wraps GitHub pings in inline code: @mentions, issue/PR references and issue/PR
// URLs. Bodies that quote upstream release notes would otherwise notify the people credited in them
// and add "mentioned this" links to the upstream issues (#26: a maintainer asked us to stop).
//
// It matches what scripts/post-comments.py's single regex did. That regex used lookbehind, which
// Go's regexp lacks, so each alternative is tried by hand at each position, in the same order.
package defang

import (
	"regexp"
	"strings"
	"unicode/utf8"

	"github.com/dcvdiego/homelab/internal/pystr"
)

// word is Python's \w (any script), plus the extra characters each pattern allows.
const (
	w        = `\p{L}\p{N}_`
	issueURL = `https?://github\.com/[` + w + `.-]+/[` + w + `.-]+/(?:issues|pull|discussions)/\p{Nd}+[^\s)\]>]*`
)

var (
	code     = regexp.MustCompile("(?s)(```.*?```|`[^`\n]*`)")
	linkAt   = regexp.MustCompile(`^\[([^\]\n]*)\]\((` + issueURL + `)\)`) // [text](issue url)
	urlAt    = regexp.MustCompile(`^(` + issueURL + `)`)                   // bare issue url, maybe in <>
	repoRef  = regexp.MustCompile(`^([` + w + `.-]+/[` + w + `.-]+)(#\p{Nd}+)`)
	hashRef  = regexp.MustCompile(`^(#\p{Nd}+)`)
	mention  = regexp.MustCompile(`^(@[A-Za-z0-9][A-Za-z0-9-]*(?:/[` + w + `.-]+)?)`)
	shortRef = regexp.MustCompile(`^https?://github\.com/([` + w + `.-]+/[` + w + `.-]+)/[` + w + `]+/(\p{Nd}+)`)
)

// Body wraps pings outside code in inline code; text already in code is left alone.
func Body(body string) string {
	var b strings.Builder
	last := 0
	for _, m := range code.FindAllStringIndex(body, -1) {
		b.WriteString(Text(body[last:m[0]]))
		b.WriteString(body[m[0]:m[1]])
		last = m[1]
	}
	b.WriteString(Text(body[last:]))
	return b.String()
}

func prevRune(s string, i int) (rune, bool) {
	if i == 0 {
		return 0, false
	}
	r, _ := utf8.DecodeLastRuneInString(s[:i])
	return r, true
}

// boundaryAt is Python's \b after a word character: at the end, or before a non-word character.
func boundaryAt(s string, i int) bool {
	if i >= len(s) {
		return true
	}
	r, _ := utf8.DecodeRuneInString(s[i:])
	return !pystr.IsWord(r)
}

// Text defangs text that has no code in it.
func Text(s string) string {
	var b strings.Builder
	for i := 0; i < len(s); {
		rest := s[i:]
		prev, hasPrev := prevRune(s, i)
		// [text](issue url)
		if m := linkAt.FindStringSubmatch(rest); m != nil {
			b.WriteString(link(m[1], m[2]))
			i += len(m[0])
			continue
		}
		// <?issue url>?
		if strings.HasPrefix(rest, "<") {
			if m := urlAt.FindStringSubmatch(rest[1:]); m != nil {
				n := 1 + len(m[0])
				if strings.HasPrefix(rest[n:], ">") {
					n++
				}
				b.WriteString("`" + m[1] + "`")
				i += n
				continue
			}
		} else if m := urlAt.FindStringSubmatch(rest); m != nil {
			n := len(m[0])
			if strings.HasPrefix(rest[n:], ">") {
				n++
			}
			b.WriteString("`" + m[1] + "`")
			i += n
			continue
		}
		// owner/repo#N, #N: not after a word character or `/.@&-
		if !hasPrev || !(pystr.IsWord(prev) || strings.ContainsRune("`/.@&-", prev)) {
			if m := repoRef.FindStringSubmatch(rest); m != nil && boundaryAt(rest, len(m[0])) {
				b.WriteString("`" + m[1] + m[2] + "`")
				i += len(m[0])
				continue
			}
			if m := hashRef.FindStringSubmatch(rest); m != nil && boundaryAt(rest, len(m[0])) {
				b.WriteString("`" + m[1] + "`")
				i += len(m[0])
				continue
			}
		}
		// @user, @org/team: not after a word character or `/.@-
		if !hasPrev || !(pystr.IsWord(prev) || strings.ContainsRune("`/.@-", prev)) {
			if m := mention.FindStringSubmatch(rest); m != nil {
				b.WriteString("`" + m[1] + "`")
				i += len(m[0])
				continue
			}
		}
		_, size := utf8.DecodeRuneInString(rest)
		b.WriteString(rest[:size])
		i += size
	}
	return b.String()
}

// link turns [text](issue url) into `owner/repo#N`, or "text (`owner/repo#N`)" when the text says
// something else.
func link(label, url string) string {
	ref := shortRef.FindStringSubmatch(url)
	short := ref[1] + "#" + ref[2]
	text := Text(label)
	if t := strings.Trim(text, "`"); t == "#"+ref[2] || t == short {
		return "`" + short + "`"
	}
	return text + " (`" + short + "`)"
}
