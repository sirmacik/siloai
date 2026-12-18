package main

import (
	"flag"
	"fmt"
	"os"

	"siloai/core/internal/projectimage"
)

func runImages(args []string) error {
	parser := flag.NewFlagSet("silo images", flag.ContinueOnError)
	parser.Usage = func() { fmt.Fprintln(parser.Output(), "usage: silo images [-h] [--json]") }
	asJSON := parser.Bool("json", false, "")
	runtime := parser.String("runtime", os.Getenv("SILOAI_RUNTIME"), "")
	if err := parser.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return nil
		}
		return exitCodeError{code: 2}
	}
	if parser.NArg() != 0 {
		return fmt.Errorf("siloai: images: unexpected argument %q", parser.Arg(0))
	}
	if *runtime == "" {
		*runtime = "podman"
	}
	libDir, err := projectImageLibDir()
	if err != nil {
		return fmt.Errorf("siloai: images: %w", err)
	}
	listing := projectimage.List(projectimage.ListOptions{Home: os.Getenv("HOME"), LibDir: libDir, Runtime: *runtime})
	if *asJSON {
		return listing.WriteJSON(os.Stdout)
	}
	return listing.WriteTable(os.Stdout)
}
