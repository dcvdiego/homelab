// Package imagelib reads image references from compose files and asks registries about them, for
// cmd/check-images, cmd/upstream-compose, cmd/release-notes and cmd/image-digest.
//
// Compose files here are plain YAML with a top-level `services:` block, so a line parser is enough
// and keeps the tools free of dependencies.
package imagelib

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/dcvdiego/homelab/internal/pystr"
)

// ImageLine matches an `image:` line: indent, the reference, and the rest (a comment).
var ImageLine = regexp.MustCompile(`^(\s*)image:\s*([^\s#]+)(.*)$`)

// Image is one `image:` under a service.
type Image struct {
	Service string
	Line    int // 1-based
	Ref     string
}

// Services lists every `image:` under the top-level services block, in file order.
func Services(text string) []Image {
	var out []Image
	inServices, svcIndent, svc := false, -1, ""
	for n, line := range strings.Split(text, "\n") {
		if pystr.Strip(line) == "" || strings.HasPrefix(pystr.LStrip(line), "#") {
			continue
		}
		indent := pystr.Indent(line)
		if indent == 0 {
			inServices = pystr.RStrip(line) == "services:"
			svcIndent, svc = -1, ""
			continue
		}
		if !inServices {
			continue
		}
		if svcIndent == -1 {
			svcIndent = indent
		}
		if indent == svcIndent && strings.HasSuffix(pystr.RStrip(line), ":") {
			s := pystr.Strip(line)
			svc = strings.Trim(s[:len(s)-1], `"'`)
			continue
		}
		if m := ImageLine.FindStringSubmatch(line); m != nil && svc != "" {
			out = append(out, Image{svc, n + 1, strings.Trim(m[2], `"'`)})
		}
	}
	return out
}

// Ref is a parsed image reference. HasTag/HasDigest tell an empty tag from none ("repo:" vs "repo").
type Ref struct {
	Repo, Tag, Digest string
	HasTag, HasDigest bool
}

// ParseRef splits "repo:tag@sha256:x".
func ParseRef(ref string) Ref {
	var r Ref
	if i := strings.Index(ref, "@"); i >= 0 {
		ref, r.Digest, r.HasDigest = ref[:i], ref[i+1:], true
	}
	slash, colon := strings.LastIndex(ref, "/"), strings.LastIndex(ref, ":")
	if colon > slash {
		ref, r.Tag, r.HasTag = ref[:colon], ref[colon+1:], true
	}
	r.Repo = ref
	return r
}

// TagOrNone is the tag as Python printed it: "None" when the reference has none.
func (r Ref) TagOrNone() string {
	if !r.HasTag {
		return "None"
	}
	return r.Tag
}

// NormRepo makes Docker Hub spellings compare equal: docker.io/library/postgres == postgres.
func NormRepo(repo string) string {
	for _, p := range []string{"index.docker.io/", "docker.io/", "registry-1.docker.io/"} {
		repo = strings.TrimPrefix(repo, p)
	}
	return strings.TrimPrefix(repo, "library/")
}

func registry(repo string) (host, path string) {
	repo = NormRepo(repo)
	first := strings.SplitN(repo, "/", 2)[0]
	if strings.ContainsAny(first, ".:") {
		host = first
		if len(repo) > len(first) {
			path = repo[len(first)+1:]
		}
	} else {
		host = "registry-1.docker.io"
		path = repo
		if !strings.Contains(repo, "/") {
			path = "library/" + repo
		}
	}
	if host == "lscr.io" {
		host = "ghcr.io"
	}
	return host, path
}

var (
	tokensMu sync.Mutex
	tokens   = map[[2]string]string{}
	client   = &http.Client{Timeout: 30 * time.Second}
	params   = regexp.MustCompile(`(\w+)="([^"]*)"`)
	linkURL  = regexp.MustCompile(`<([^>]+)>`)
)

const accept = "application/vnd.oci.image.index.v1+json, " +
	"application/vnd.docker.distribution.manifest.list.v2+json, " +
	"application/vnd.oci.image.manifest.v1+json, " +
	"application/vnd.docker.distribution.manifest.v2+json"

// request is an anonymous registry request that answers the Bearer token challenge once.
func request(method, url, host, path, acceptHdr string) (*http.Response, error) {
	key := [2]string{host, path}
	req, err := http.NewRequest(method, url, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", acceptHdr)
	tokensMu.Lock()
	tok, haveTok := tokens[key]
	tokensMu.Unlock()
	if haveTok {
		req.Header.Set("Authorization", "Bearer "+tok)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 300 {
		return resp, nil
	}
	resp.Body.Close()
	challenge := resp.Header.Get("WWW-Authenticate")
	if resp.StatusCode != 401 || !strings.HasPrefix(challenge, "Bearer ") || haveTok {
		return nil, fmt.Errorf("%s %s: HTTP %d", method, url, resp.StatusCode)
	}
	p := map[string]string{}
	for _, m := range params.FindAllStringSubmatch(challenge, -1) {
		p[m[1]] = m[2]
	}
	tr, err := client.Get(fmt.Sprintf("%s?service=%s&scope=repository:%s:pull", p["realm"], p["service"], path))
	if err != nil {
		return nil, err
	}
	defer tr.Body.Close()
	if tr.StatusCode >= 300 {
		return nil, fmt.Errorf("token for %s/%s: HTTP %d", host, path, tr.StatusCode)
	}
	var t struct{ Token string }
	if err := json.NewDecoder(tr.Body).Decode(&t); err != nil {
		return nil, err
	}
	tokensMu.Lock()
	tokens[key] = t.Token
	tokensMu.Unlock()
	return request(method, url, host, path, acceptHdr)
}

// DigestOf is the current manifest (index) digest of repo:tag. HEAD requests don't count against
// Docker Hub's pull limit.
func DigestOf(repo, tag string) (string, error) {
	host, path := registry(repo)
	r, err := request("HEAD", fmt.Sprintf("https://%s/v2/%s/manifests/%s", host, path, tag), host, path, accept)
	if err != nil {
		return "", err
	}
	r.Body.Close()
	d := r.Header.Get("Docker-Content-Digest")
	if d == "" {
		return "", fmt.Errorf("%s:%s: registry sent no Docker-Content-Digest", repo, tag)
	}
	return d, nil
}

// TagsOf lists every tag of repo, following the registry's pagination.
func TagsOf(repo string) ([]string, error) {
	host, path := registry(repo)
	var out []string
	url := fmt.Sprintf("https://%s/v2/%s/tags/list?n=1000", host, path)
	for url != "" {
		r, err := request("GET", url, host, path, "application/json")
		if err != nil {
			return nil, err
		}
		body, err := io.ReadAll(r.Body)
		r.Body.Close()
		if err != nil {
			return nil, err
		}
		var page struct{ Tags []string }
		if err := json.Unmarshal(body, &page); err != nil {
			return nil, err
		}
		out = append(out, page.Tags...)
		url = ""
		if link := r.Header.Get("Link"); link != "" {
			m := linkURL.FindStringSubmatch(link)
			if m == nil {
				return nil, fmt.Errorf("unreadable Link header: %s", link)
			}
			url = "https://" + host + m[1]
		}
	}
	return out, nil
}
