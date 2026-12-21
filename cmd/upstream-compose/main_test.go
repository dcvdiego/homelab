package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// --fix rewrites a drifting companion to upstream's tag@digest, and leaves the file alone (exit 2)
// when upstream pins the companion without a tag.
func TestFix(t *testing.T) {
	a, b := "sha256:"+strings.Repeat("a", 64), "sha256:"+strings.Repeat("b", 64)
	compose := func(redis string) string {
		return "services:\n  app:\n    image: example/app:1.0@" + a + "\n  redis:\n    image: " + redis + "\n"
	}
	ours := compose("redis:7@" + a)
	for _, c := range []struct {
		upstream, want string
		code           int
	}{
		{"redis:8@" + b, compose("redis:8@" + b), 0},
		{"redis@" + b, ours, 2},
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, compose(c.upstream))
		}))
		root := t.TempDir()
		file := filepath.Join(root, "docker-compose/s/docker-compose.yml")
		pol := filepath.Join(root, "policy.json")
		if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
			t.Fatal(err)
		}
		for path, text := range map[string]string{file: ours, pol: `{"upstream_compose": {"s": {
			"app": {"service": "app", "image": "example/app"}, "docs": "", "urls": ["` + srv.URL + `/{version}"],
			"companions": {"redis": "redis"}}}}`} {
			if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		os.Args = []string{"upstream-compose", "--fix", "--root", root, "--policy", pol}
		code := run()
		srv.Close()
		got, _ := os.ReadFile(file)
		if code != c.code || string(got) != c.want {
			t.Errorf("upstream %s: exit %d (want %d), file:\n%s", c.upstream, code, c.code, got)
		}
	}
}
