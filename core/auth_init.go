package main

import (
	"bufio"
	"fmt"
	"io"
	"os"
	"slices"
	"strconv"
	"strings"

	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

type nothingSafeError struct {
	label   string
	skipped []string
}

func (e *nothingSafeError) Error() string { return "nothing safe to clone from " + e.label }

func (e *nothingSafeError) print(w io.Writer) {
	fmt.Fprintf(w, "siloai: init: --safe: %s holds only rotating OAuth logins; nothing cloned\n", e.label)
	fmt.Fprintf(w, "safe mode: skipped %d rotating OAuth file(s) (cloning them would log out the source silo):\n", len(e.skipped))
	for _, rel := range e.skipped {
		fmt.Fprintf(w, "  %s\n", rel)
	}
	fmt.Fprint(w, safeAuthAdvice)
}

func initAuthSource(spec, home string, containerfile, yes, safe bool) (*authSilo, error) {
	if spec == "" {
		return nil, nil
	}
	if containerfile {
		return nil, fmt.Errorf("--auth-from clones into a new tree; it cannot be combined with --containerfile")
	}
	if !yes && (!authIsTerminal(os.Stdin) || !authIsTerminal(os.Stdout)) {
		return nil, fmt.Errorf("refusing to clone credentials non-interactively without --yes")
	}
	home, err := primitives.ResolvePath(home, false)
	if err != nil {
		return nil, err
	}
	source, err := resolveAuthSilo(spec, home, "", "", "", true, "")
	if err != nil {
		return nil, err
	}
	paths, err := authConfigPaths(home)
	if err != nil {
		return nil, err
	}
	files, err := findAuthFiles(source, paths, nil, nil)
	if err != nil {
		return nil, err
	}
	if len(files) == 0 {
		return nil, fmt.Errorf("no auth files found in %s", source.label)
	}
	if safe && !slices.ContainsFunc(files, func(rel string) bool { return !slices.Contains(rotatingAuthFiles, rel) }) {
		return nil, &nothingSafeError{label: source.label, skipped: files}
	}
	return &source, nil
}

func offerInitAuth(target, home string, source *authSilo, yes, safe bool) error {
	home, err := primitives.ResolvePath(home, false)
	if err != nil {
		return err
	}
	reader := bufio.NewReader(os.Stdin)
	readChoice := func() string {
		line, _ := reader.ReadString('\n')
		return strings.ToLower(strings.TrimSpace(line))
	}
	separate := func() {
		fmt.Fprintln(os.Stderr, "siloai: init: provisioning separate credentials")
	}
	interactive := source == nil
	if interactive {
		project, err := projecthome.ProjectFor(target)
		if err != nil {
			return err
		}
		sources, err := discoverAuthSources(home, nil, project.Shared())
		if err != nil || len(sources) == 0 {
			return err
		}
		fmt.Fprintln(os.Stderr, "Existing silo credentials detected:")
		for i, candidate := range sources {
			fmt.Fprintf(os.Stderr, "  [%d] %s (%s)\n", i+1, candidate.silo.label, strings.Join(candidate.files, ", "))
		}
		fmt.Fprint(os.Stderr, authWarning)
		fmt.Fprint(os.Stderr, "Clone credentials from an existing silo? [number/N] (default: separate credentials): ")
		choice := readChoice()
		if choice == "" || choice == "n" || choice == "no" {
			separate()
			return nil
		}
		index, err := strconv.Atoi(choice)
		if err != nil || index < 1 || index > len(sources) {
			fmt.Fprintln(os.Stderr, "siloai: init: invalid selection; provisioning separate credentials")
			return nil
		}
		source = &sources[index-1].silo
	}
	targetSilo, err := resolveAuthSilo(target, home, "", "", "", false, "")
	if err == nil {
		var plan authClonePlan
		plan, err = planAuthClone(*source, targetSilo, home, nil, nil, safe)
		if err == nil && len(plan.files) == 0 {
			// WHY: a safe plan can end up with only rotating files (interactive pick, or a source that changed after the check); executing it would dereference no files.
			(&nothingSafeError{label: source.label, skipped: plan.skipped}).print(os.Stderr)
			return nil
		}
		if err == nil {
			plan.print()
			if interactive || !yes {
				if interactive {
					fmt.Fprintf(os.Stderr, "Confirm cloning credentials from '%s' into '%s'? [y/N]: ", source.label, target)
				} else {
					fmt.Fprint(os.Stderr, authWarning)
					fmt.Fprintf(os.Stderr, "%s [y/N]: ", plan.prompt())
				}
				if choice := readChoice(); choice != "y" && choice != "yes" {
					separate()
					return nil
				}
			}
			err = executeAuthClone(plan)
			if err == nil {
				fmt.Printf("cloned %d auth file(s) from %s\n", len(plan.files), source.label)
				return nil
			}
		}
	}
	flag := ""
	if safe {
		flag = " --safe"
	}
	return fmt.Errorf("%w\n  %s was initialized. Check silo auth status, then retry with: silo auth clone%s '%s' '%s' (or keep separate credentials)", err, target, flag, source.label, target)
}
