// Package pystr has the few string rules the CI tools rely on, spelled the way Python spells them:
// what counts as whitespace (str.strip) and as a word character (regex \w), and lengths and slices
// in characters rather than bytes. The tools replaced Python scripts whose output (comment bodies,
// annotations) must stay the same.
package pystr

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// IsSpace is Python's str.isspace for one character: Go's unicode.IsSpace plus the four ASCII
// separators U+001C..U+001F.
func IsSpace(r rune) bool { return unicode.IsSpace(r) || (r >= 0x1c && r <= 0x1f) }

// IsWord is Python's regex \w on str: letters, numbers and the underscore, in any script.
func IsWord(r rune) bool { return r == '_' || unicode.IsLetter(r) || unicode.IsNumber(r) }

func Strip(s string) string  { return strings.TrimFunc(s, IsSpace) }
func LStrip(s string) string { return strings.TrimLeftFunc(s, IsSpace) }
func RStrip(s string) string { return strings.TrimRightFunc(s, IsSpace) }

// Indent is len(s) - len(s.lstrip()): leading whitespace, in characters.
func Indent(s string) int { return Len(s) - Len(LStrip(s)) }

// Len is len() of a Python str: characters, not bytes.
func Len(s string) int { return utf8.RuneCountInString(s) }

// Head is s[:n] in characters.
func Head(s string, n int) string {
	if n <= 0 {
		return ""
	}
	i := 0
	for k := range s {
		if i == n {
			return s[:k]
		}
		i++
	}
	return s
}

// RSplitFirst is s.rsplit(sep, 1)[0].
func RSplitFirst(s, sep string) string {
	if i := strings.LastIndex(s, sep); i >= 0 {
		return s[:i]
	}
	return s
}

// Text is a file's contents as Python's text mode reads them (read_text, subprocess text=True):
// "\r\n" and a lone "\r" both become "\n". Release notes quoted from upstream often use CRLF.
func Text(b []byte) string {
	return strings.ReplaceAll(strings.ReplaceAll(string(b), "\r\n", "\n"), "\r", "\n")
}
