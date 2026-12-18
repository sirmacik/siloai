package main

import (
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
	"siloai/core/internal/projectimage"
)

func projectImageLibDir() (string, error) {
	if value := os.Getenv("SILOAI_CORE_LIB_DIR"); value != "" {
		return primitives.ResolvePath(value, true)
	}
	executable, err := os.Executable()
	if err != nil {
		return "", err
	}
	dir := filepath.Dir(executable)
	if filepath.Base(filepath.Dir(dir)) == "bin" {
		dir = filepath.Dir(dir)
	}
	return primitives.ResolvePath(filepath.Join(filepath.Dir(dir), "lib"), true)
}

func runProjectImage(args []string) error {
	if len(args) == 2 && args[0] == "--check-org-context" {
		return projectimage.CheckOrgContext(args[1])
	}
	o := projectimage.Options{
		Start: ".", Home: os.Getenv("HOME"), Runtime: os.Getenv("SILOAI_RUNTIME"),
		Stdout: os.Stdout, Stderr: os.Stderr,
	}
	if o.Runtime == "" {
		o.Runtime = "podman"
	}
	parser := flag.NewFlagSet("silo build", flag.ContinueOnError)
	parser.Usage = func() {
		fmt.Fprintln(parser.Output(), "usage: silo build [-h] [--start START] [--runtime RUNTIME] [--no-cache] [--context-only]")
	}
	parser.StringVar(&o.Start, "start", o.Start, "")
	parser.StringVar(&o.Runtime, "runtime", o.Runtime, "")
	parser.StringVar(&o.CandidateManifest, "candidate-manifest", "", "")
	parser.BoolVar(&o.NoCache, "no-cache", false, "")
	parser.BoolVar(&o.ContextOnly, "context-only", false, "")
	var flags []string
	var promoteManifest, verifiedID string
	promote := false
	for i := 0; i < len(args); i++ {
		name, value, assigned := strings.Cut(args[i], "=")
		if name == "--promote-candidate" {
			if !assigned {
				i++
				if i >= len(args) {
					return fmt.Errorf("siloai: build: --promote-candidate requires MANIFEST IMAGE_ID")
				}
				value = args[i]
			}
			i++
			if i >= len(args) {
				return fmt.Errorf("siloai: build: --promote-candidate requires MANIFEST IMAGE_ID")
			}
			promote, promoteManifest, verifiedID = true, value, args[i]
		} else {
			flags = append(flags, args[i])
			if !assigned && (name == "--runtime" || name == "--start" || name == "--candidate-manifest") && i+1 < len(args) {
				i++
				flags = append(flags, args[i])
			}
		}
	}
	if err := parser.Parse(flags); errors.Is(err, flag.ErrHelp) {
		return nil
	} else if err != nil {
		return exitCodeError{code: 2}
	}
	if parser.NArg() != 0 {
		return fmt.Errorf("siloai: build: unexpected argument %q", parser.Arg(0))
	}
	switch filepath.Base(o.Runtime) {
	case "container":
		return fmt.Errorf("siloai: build: %s", projecthome.AppleContainerRefusal)
	case "podman", "docker":
	default:
		return fmt.Errorf("siloai: build: silo build supports podman and docker, not %s", o.Runtime)
	}
	run := func() error {
		if promote {
			return projectimage.Promote(o.Start, o.Runtime, promoteManifest, verifiedID)
		}
		var err error
		o.LibDir, err = projectImageLibDir()
		if err != nil {
			return err
		}
		if o.Home == "" {
			o.Home, err = os.UserHomeDir()
			if err != nil {
				return err
			}
		}
		result, err := projectimage.Build(o)
		if err != nil {
			return err
		}
		fmt.Println("context:", result.Context)
		for _, stack := range result.Stacks {
			fmt.Println("stack:", stack.Image, stack.File)
		}
		if result.ID != "" {
			fmt.Println("image:", result.Image, result.ID)
		} else {
			fmt.Println("image:", result.Image, "(not built: --context-only)")
		}
		return nil
	}
	if err := run(); err != nil {
		var status *exec.ExitError
		if errors.As(err, &status) {
			code := status.ExitCode()
			if code <= 0 {
				code = 1
			}
			return exitCodeError{code: code, msg: fmt.Sprintf("siloai: build: %s exited %d", o.Runtime, code)}
		}
		return fmt.Errorf("siloai: build: %w", err)
	}
	return nil
}
