package defang

import (
	"encoding/json"
	"os"
	"testing"
)

// testdata/oracle.json is scripts/post-comments.py's defang() output for hand-made edge cases and
// real release notes, recorded when it was ported. DEFANG_CORPUS=<file> runs a bigger set.
func check(t *testing.T, path string) {
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct{ In, Out string }
	if err := json.Unmarshal(b, &cases); err != nil {
		t.Fatal(err)
	}
	for _, c := range cases {
		if got := Body(c.In); got != c.Out {
			t.Errorf("Body(%.80q):\n--- got\n%s\n--- want\n%s", c.In, got, c.Out)
		}
	}
}

func TestOracle(t *testing.T) { check(t, "testdata/oracle.json") }

func TestCorpus(t *testing.T) {
	if p := os.Getenv("DEFANG_CORPUS"); p != "" {
		check(t, p)
	} else {
		t.Skip("DEFANG_CORPUS not set")
	}
}
