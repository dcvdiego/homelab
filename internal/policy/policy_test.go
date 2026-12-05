package policy

import (
	"encoding/json"
	"os"
	"regexp"
	"testing"
)

// Every regex in scripts/image-policy.json must compile as Go (RE2) syntax: no lookbehind or
// backreferences. Keys holding regexes: "line" (sequential), "section" and "version" (release_notes).
func TestPolicyRegexes(t *testing.T) {
	b, err := os.ReadFile("../../scripts/image-policy.json")
	if err != nil {
		t.Fatal(err)
	}
	var doc any
	if err := json.Unmarshal(b, &doc); err != nil {
		t.Fatal(err)
	}
	n := 0
	var walk func(path string, v any)
	walk = func(path string, v any) {
		switch x := v.(type) {
		case map[string]any:
			for k, c := range x {
				if s, ok := c.(string); ok && (k == "line" || k == "section" || k == "version") {
					n++
					if _, err := regexp.Compile(s); err != nil {
						t.Errorf("%s.%s: %v", path, k, err)
					}
				}
				walk(path+"."+k, c)
			}
		case []any:
			for _, c := range x {
				walk(path+"[]", c)
			}
		}
	}
	walk("", doc)
	if n == 0 {
		t.Fatal("found no regexes: did the policy's keys change?")
	}
	t.Logf("%d regexes compile", n)
}
