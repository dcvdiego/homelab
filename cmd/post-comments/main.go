// post-comments keeps a set of bot comments on an issue or PR in sync with files 1.md, 2.md, ... in a
// directory.
//
// Used by .github/workflows/release-notes.yml for the output of cmd/release-notes. Each file starts
// with a marker line `<!-- <prefix>:<n> -->`; the comment with the same marker is edited in place,
// missing ones are created, and leftover ones (from a longer digest) are deleted. Only comments by
// the token's own bot (github-actions[bot]) are touched.
//
//	post-comments <issue or PR number> <dir> [--prefix release-notes-digest] [--skip-if "text"]
//
// --skip-if: when the first file contains this text and no comment exists yet, post nothing (a PR
// without version changes gets no comment). Needs GITHUB_TOKEN and GITHUB_REPOSITORY.
//
// Bodies quote upstream release notes, so every body is defanged before posting (internal/defang):
// @mentions, issue/PR references and issue/PR URLs outside code are wrapped in inline code.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/dcvdiego/homelab/internal/cli"
	"github.com/dcvdiego/homelab/internal/defang"
	"github.com/dcvdiego/homelab/internal/pystr"
)

const bot = "github-actions[bot]"

var (
	api    = "https://api.github.com"
	client = &http.Client{Timeout: 30 * time.Second}
	next   = regexp.MustCompile(`<https://api\.github\.com([^>]+)>;\s*rel="next"`)
)

func call(method, path string, body any) (any, string) {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		cli.Check(err)
		rd = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, api+path, rd)
	cli.Check(err)
	req.Header.Set("Authorization", "Bearer "+os.Getenv("GITHUB_TOKEN"))
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "homelab-post-comments")
	req.Header.Set("Content-Type", "application/json")
	r, err := client.Do(req)
	cli.Check(err)
	defer r.Body.Close()
	data, err := io.ReadAll(r.Body)
	cli.Check(err)
	if r.StatusCode >= 300 {
		panic(fmt.Sprintf("%s %s: HTTP %d: %s", method, path, r.StatusCode, bytes.TrimSpace(data[:min(len(data), 300)])))
	}
	var out any
	if len(data) > 0 {
		cli.Check(json.Unmarshal(data, &out))
	}
	return out, r.Header.Get("Link")
}

func main() { cli.Main(run) }

func run() int {
	fs := flag.NewFlagSet("post-comments", flag.ExitOnError)
	prefix := fs.String("prefix", "release-notes-digest", "marker prefix")
	skipIf := fs.String("skip-if", "", "post nothing when the first file contains this and no comment exists")
	if v := os.Getenv("POST_COMMENTS_API"); v != "" { // tests only: a fake GitHub API
		api = v
	}
	args := cli.Parse(fs, os.Args[1:])
	if len(args) != 2 {
		cli.Die("usage: post-comments <issue or PR number> <dir> [--prefix p] [--skip-if text]")
	}
	number, err := strconv.Atoi(args[0])
	cli.Check(err)
	repo := os.Getenv("GITHUB_REPOSITORY")
	if repo == "" || os.Getenv("GITHUB_TOKEN") == "" {
		cli.Die("post-comments: needs GITHUB_TOKEN and GITHUB_REPOSITORY")
	}

	marker := regexp.MustCompile(`^<!-- ` + regexp.QuoteMeta(*prefix) + `:(\d+) -->`)
	files, err := filepath.Glob(filepath.Join(args[1], "*.md"))
	cli.Check(err)
	bodies := map[int]string{}
	var nums []int
	for _, f := range files {
		n, err := strconv.Atoi(strings.TrimSuffix(filepath.Base(f), ".md"))
		cli.Check(err)
		b, err := os.ReadFile(f)
		cli.Check(err)
		bodies[n] = defang.Body(pystr.Text(b))
		nums = append(nums, n)
	}
	sort.Ints(nums)

	existing := map[int]float64{}
	page := fmt.Sprintf("/repos/%s/issues/%d/comments?per_page=100", repo, number)
	for page != "" {
		comments, link := call("GET", page, nil)
		for _, c := range comments.([]any) {
			c := c.(map[string]any)
			body, _ := c["body"].(string)
			user, _ := c["user"].(map[string]any)
			if m := marker.FindStringSubmatch(body); m != nil && user != nil && user["login"] == bot {
				n, _ := strconv.Atoi(m[1])
				existing[n] = c["id"].(float64)
			}
		}
		page = ""
		if m := next.FindStringSubmatch(link); m != nil {
			page = m[1]
		}
	}

	if *skipIf != "" && len(existing) == 0 && strings.Contains(bodies[1], *skipIf) {
		fmt.Println("nothing to post")
		return 0
	}
	for _, n := range nums {
		if id, ok := existing[n]; ok {
			call("PATCH", fmt.Sprintf("/repos/%s/issues/comments/%.0f", repo, id), map[string]string{"body": bodies[n]})
			fmt.Printf("updated comment %d\n", n)
		} else {
			call("POST", fmt.Sprintf("/repos/%s/issues/%d/comments", repo, number), map[string]string{"body": bodies[n]})
			fmt.Printf("created comment %d\n", n)
		}
	}
	var old []int
	for n := range existing {
		if _, ok := bodies[n]; !ok {
			old = append(old, n)
		}
	}
	sort.Ints(old)
	for _, n := range old {
		call("DELETE", fmt.Sprintf("/repos/%s/issues/comments/%.0f", repo, existing[n]), nil)
		fmt.Printf("deleted comment %d\n", n)
	}
	return 0
}
