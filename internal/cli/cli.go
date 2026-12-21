// Package cli holds what every command here does the same way: flags mixed with positional
// arguments, and fatal errors that exit 1 (never Go's panic exit code 2, which upstream-compose uses
// to mean "upstream changed its services").
package cli

import (
	"flag"
	"fmt"
	"os"
)

// Parse parses args with fs, allowing flags after positional arguments (`post-comments 12 dir
// --skip-if x`), and returns the positional arguments.
func Parse(fs *flag.FlagSet, args []string) []string {
	var pos []string
	for {
		if err := fs.Parse(args); err != nil {
			os.Exit(1)
		}
		args = fs.Args()
		if len(args) == 0 {
			return pos
		}
		if args[0] == "--" {
			return append(pos, args[1:]...)
		}
		pos, args = append(pos, args[0]), args[1:]
	}
}

// Die prints the error and exits 1.
func Die(format string, a ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", a...)
	os.Exit(1)
}

// Main runs fn and turns a panic (a malformed config file, an unexpected API answer) into exit 1.
func Main(fn func() int) {
	defer func() {
		if r := recover(); r != nil {
			Die("error: %v", r)
		}
	}()
	os.Exit(fn())
}

// Check panics on err; Main turns it into exit 1.
func Check(err error) {
	if err != nil {
		panic(err)
	}
}
