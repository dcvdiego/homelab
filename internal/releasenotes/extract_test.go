package releasenotes

import (
	"encoding/json"
	"os"
	"testing"
)

// testdata/oracle.json is scripts/release-notes.py's own output (extract and ver) for real release
// notes from the sources in scripts/image-policy.json, recorded when the script was ported. The Go
// version must agree with it. RN_CORPUS=<file> runs a bigger corpus in the same format.
type oracle struct {
	Extract []struct {
		Src        string
		Everything bool
		Text, Out  string
	}
	Ver []struct {
		S string
		V []int
	}
}

func load(t *testing.T, path string) oracle {
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var o oracle
	if err := json.Unmarshal(b, &o); err != nil {
		t.Fatal(err)
	}
	return o
}

func check(t *testing.T, o oracle) {
	for _, c := range o.Extract {
		if got := Extract(c.Text, c.Everything); got != c.Out {
			t.Errorf("Extract(%s, everything=%v):\n--- got\n%s\n--- want\n%s", c.Src, c.Everything, got, c.Out)
		}
	}
	for _, c := range o.Ver {
		got := Ver(c.S, "")
		if (got == nil) != (c.V == nil) || (got != nil && !got.Equal(c.V)) {
			t.Errorf("Ver(%q) = %v, want %v", c.S, got, c.V)
		}
	}
}

func TestOracle(t *testing.T) { check(t, load(t, "testdata/oracle.json")) }

func TestCorpus(t *testing.T) {
	path := os.Getenv("RN_CORPUS")
	if path == "" {
		t.Skip("RN_CORPUS not set")
	}
	check(t, load(t, path))
}

func TestInRange(t *testing.T) {
	for _, c := range []struct {
		v, cur, tgt Version
		want        bool
	}{
		{Version{1, 2}, Version{1, 1}, Version{1, 2}, true},
		{Version{1, 2}, Version{1, 2}, Version{1, 3}, false},
		{Version{2025, 3, 1}, Version{2024, 12}, Version{2025}, true}, // tgt shorter: anything in 2025
		{Version{2026, 1}, Version{2024, 12}, Version{2025}, false},
		{Version{3}, nil, nil, true},
		{nil, nil, nil, false},
	} {
		if got := InRange(c.v, c.cur, c.tgt); got != c.want {
			t.Errorf("InRange(%v, %v, %v) = %v", c.v, c.cur, c.tgt, got)
		}
	}
}
