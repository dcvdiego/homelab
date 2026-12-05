// check-compose-komodo fails on compose settings that only break when Komodo deploys the stack.
//
// Komodo runs `docker compose` inside the periphery container, which sees the stack's git checkout and
// /etc/komodo, not the rest of the host. Anything compose itself reads is resolved in there; bind
// mounts (volumes, file secrets) are resolved by the Docker daemon on the host and are fine.
//
//	env_file  outside the checkout or /etc/komodo: compose can't read it. With `required: false` it is
//	          dropped without an error (pve-exporter, PR #75); without it the deploy fails.
//
// Each stack is rendered with `docker compose config --no-env-resolution --no-interpolate`, which keeps
// the declared env_file paths as absolute paths and needs no secrets.
//
//	go run ./cmd/check-compose-komodo [--root .] [docker-compose/<stack>/docker-compose.yml ...]   (default: all)
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"

	"github.com/dcvdiego/homelab/internal/cli"
)

func visible(p string, bases []string) bool {
	for _, b := range bases {
		if p == b || strings.HasPrefix(p, b+string(filepath.Separator)) {
			return true
		}
	}
	return false
}

// resolve is pathlib's resolve(): absolute, cleaned, symlinks followed where they exist.
func resolve(p string) string {
	p, err := filepath.Abs(p)
	cli.Check(err)
	if r, err := filepath.EvalSymlinks(p); err == nil {
		return r
	}
	return p
}

func check(root, f string, bases []string) []string {
	rel, _ := filepath.Rel(root, f)
	cmd := exec.Command("docker", "compose", "-f", f, "config", "--no-env-resolution", "--no-interpolate", "--format", "json")
	cmd.Dir = filepath.Dir(f)
	var stderr strings.Builder
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return []string{fmt.Sprintf("%s: docker compose config failed: %s", rel, strings.TrimSpace(stderr.String()))}
	}
	var cfg struct {
		Services map[string]struct {
			EnvFile []json.RawMessage `json:"env_file"`
		}
	}
	cli.Check(json.Unmarshal(out, &cfg))
	names := make([]string, 0, len(cfg.Services))
	for n := range cfg.Services {
		names = append(names, n)
	}
	sort.Strings(names)
	var errs []string
	for _, name := range names {
		for _, raw := range cfg.Services[name].EnvFile {
			var path string
			quiet := false
			if json.Unmarshal(raw, &path) != nil {
				var e struct {
					Path     string
					Required *bool
				}
				cli.Check(json.Unmarshal(raw, &e))
				path, quiet = e.Path, e.Required != nil && !*e.Required
			}
			if !filepath.IsAbs(path) {
				path = resolve(filepath.Join(filepath.Dir(f), path))
			}
			if visible(path, bases) {
				continue
			}
			why := " and the deploy fails"
			if quiet {
				why = " and compose drops it silently (required: false)"
			}
			errs = append(errs, fmt.Sprintf("%s: service %s: env_file %s is outside the stack's checkout "+
				"and /etc/komodo, so Komodo's periphery can't read it%s. Put non-secret values in `environment:`, "+
				"and mount secrets as files (e.g. <VAR>_FILE or `secrets: file:`), which the host's Docker daemon resolves.",
				rel, name, path, why))
		}
	}
	return errs
}

func main() { cli.Main(run) }

func run() int {
	fs := flag.NewFlagSet("check-compose-komodo", flag.ExitOnError)
	rootFlag := fs.String("root", ".", "repo checkout (the stack's checkout as Komodo sees it)")
	args := cli.Parse(fs, os.Args[1:])
	root := resolve(*rootFlag)
	bases := []string{root, "/etc/komodo"}

	var files []string
	for _, a := range args {
		files = append(files, resolve(a))
	}
	if len(files) == 0 {
		m, err := filepath.Glob(filepath.Join(root, "docker-compose/*/docker-compose.yml"))
		cli.Check(err)
		sort.Strings(m)
		files = m
	}
	var errs []string
	for _, f := range files {
		if _, err := os.Stat(f); err != nil {
			errs = append(errs, f+": no such compose file")
		}
	}
	for _, f := range files {
		if _, err := os.Stat(f); err == nil {
			errs = append(errs, check(root, f, bases)...)
		}
	}
	for _, e := range errs { // a workflow command is one line
		fmt.Println("::error::" + strings.NewReplacer("%", "%25", "\r", "%0D", "\n", "%0A").Replace(e))
	}
	fmt.Printf("%d compose file(s) checked, %d problem(s)\n", len(files), len(errs))
	if len(errs) > 0 {
		return 1
	}
	return 0
}
