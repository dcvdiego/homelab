// image-digest prints the current manifest digest of an image tag, without pulling it (a HEAD
// request, which doesn't count against Docker Hub's pull limit). For pinning images as
// repo:<version>@sha256:<digest> (AGENTS.md, "Adding or updating a stack").
//
//	go run ./cmd/image-digest <repo> <tag>
package main

import (
	"fmt"
	"os"

	"github.com/dcvdiego/homelab/internal/cli"
	"github.com/dcvdiego/homelab/internal/imagelib"
)

func main() {
	if len(os.Args) != 3 {
		cli.Die("usage: image-digest <repo> <tag>   e.g. image-digest postgres 16.4-alpine")
	}
	d, err := imagelib.DigestOf(os.Args[1], os.Args[2])
	if err != nil {
		cli.Die("%v", err)
	}
	fmt.Println(d)
}
