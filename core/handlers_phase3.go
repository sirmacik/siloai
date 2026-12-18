package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"siloai/core/internal/diagnostics"
	"siloai/core/internal/homesnapshot"
	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
	"siloai/core/internal/projectsnapshot"
	"siloai/core/internal/workspace"
)

type exitCodeError struct {
	code int
	msg  string
}

func (e exitCodeError) Error() string { return e.msg }

func runDiagnostics(args []string) error {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
		return exitCodeError{code: 2}
	}
	op := args[0]
	rest := args[1:]
	switch op {
	case "report":
		var policyPath string
		if err := parseOptions("diagnostics report", rest, map[string]*string{"policy": &policyPath}, nil, "policy"); err != nil {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		var raw []byte
		var err error
		if policyPath == "-" {
			raw, err = io.ReadAll(io.LimitReader(os.Stdin, 65537))
		} else {
			raw, _, err = primitives.ReadFile(policyPath, 65536)
		}
		if err != nil || len(raw) > 65536 {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		var policy map[string]any
		if err := json.Unmarshal(raw, &policy); err != nil {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		res, err := diagnostics.ProtectionReport(policy, nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		fmt.Println(jsonout.PythonASCII(res))
		return nil

	case "scan":
		var useStdin bool
		var rootPath string
		if err := parseOptions("diagnostics scan", rest, map[string]*string{"root": &rootPath}, map[string]*bool{"stdin": &useStdin}); err != nil {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		if useStdin == (rootPath != "") {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		var res map[string]any
		var err error
		if useStdin {
			raw, rerr := io.ReadAll(io.LimitReader(os.Stdin, diagnostics.MaxScan+1))
			if rerr != nil {
				fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
				return exitCodeError{code: 2}
			}
			res, err = diagnostics.ScanBytes(raw, diagnostics.MaxScan)
		} else {
			res, err = diagnostics.ScanTree(rootPath, diagnostics.MaxScan, diagnostics.MaxFile, diagnostics.MaxFiles)
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
			return exitCodeError{code: 2}
		}
		fmt.Println(jsonout.PythonASCII(res))
		if res["coverage"] == "incomplete" {
			return exitCodeError{code: 3}
		}
		if detected, _ := res["detected"].(bool); detected {
			return exitCodeError{code: 1}
		}
		return nil

	default:
		fmt.Fprintln(os.Stderr, diagnostics.InvalidInputJSON())
		return exitCodeError{code: 2}
	}
}

func runProjectSnapshot(args []string) error {
	if len(args) == 0 {
		return errors.New("siloai: workspace snapshot refused: missing operation")
	}
	op := args[0]
	rest := args[1:]
	parser := flag.NewFlagSet("project_snapshot "+op, flag.ContinueOnError)
	start := parser.String("start", ".", "")
	agent := parser.String("agent", "", "")
	dryRun := parser.Bool("dry-run", false, "")
	_ = dryRun
	// Allow positional run_id before or after flags (matching argparse).
	var pos []string
	var flagArgs []string
	for i := 0; i < len(rest); i++ {
		if strings.HasPrefix(rest[i], "-") {
			flagArgs = append(flagArgs, rest[i])
			if (rest[i] == "--start" || rest[i] == "--agent") && i+1 < len(rest) {
				i++
				flagArgs = append(flagArgs, rest[i])
			}
		} else {
			pos = append(pos, rest[i])
		}
	}
	if err := parser.Parse(flagArgs); err != nil {
		return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
	}
	pos = append(pos, parser.Args()...)

	switch op {
	case "plan", "create":
		raw, err := io.ReadAll(io.LimitReader(os.Stdin, workspace.MaxFile))
		if err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		var plan map[string]any
		if err := json.Unmarshal(raw, &plan); err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		if op == "plan" {
			variant, _ := plan["variant"].(string)
			run, guest, err := projectsnapshot.Planned(plan, projectsnapshot.NewRunID(variant))
			if err != nil {
				return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
			}
			fmt.Println(jsonout.PythonASCII(map[string]any{"run": run, "workspace": guest}))
			return nil
		}
		runID, guest, err := projectsnapshot.Create(plan, *agent)
		if err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		fmt.Println(jsonout.PythonASCII(map[string]any{"run": runID, "workspace": guest}))
		return nil

	case "list":
		tree, err := projectsnapshot.CurrentTree(*start)
		if err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		found, err := projectsnapshot.Runs(tree)
		if err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		if len(found) == 0 {
			fmt.Printf("no workspace snapshots for %s\n", tree)
			return nil
		}
		fmt.Printf("workspace snapshots for %s (in %s):\n", tree, projectsnapshot.TreeDir(tree))
		for _, item := range found {
			fmt.Printf("  %s  agent=%s  created=%s  %s\n",
				item.Record["run_id"], item.Record["agent"], item.Record["created"], item.Status)
		}
		return nil

	case "review", "diff", "drop":
		if len(pos) < 1 {
			return fmt.Errorf("%s needs a run id (see: silo snapshot list)", op)
		}
		runID := pos[0]
		tree, err := projectsnapshot.CurrentTree(*start)
		if err != nil {
			return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
		}
		switch op {
		case "review":
			res, report, err := projectsnapshot.Review(tree, runID)
			if err != nil {
				return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
			}
			counts := map[string]int{}
			if rawChanges, ok := report["changes"].([]any); ok {
				for _, ch := range rawChanges {
					if m, ok := ch.(map[string]any); ok {
						if d, ok := m["disposition"].(string); ok {
							counts[d]++
						}
					}
				}
			}
			var keys []string
			for k := range counts {
				keys = append(keys, k)
			}
			slices.Sort(keys)
			var parts []string
			for _, k := range keys {
				parts = append(parts, fmt.Sprintf("%d %s", counts[k], k))
			}
			changeStr := "none"
			if len(parts) > 0 {
				changeStr = strings.Join(parts, ", ")
			}
			fmt.Printf("review tree: %s\n", res["review_path"])
			fmt.Printf("report:      %s\n", res["report_path"])
			fmt.Printf("changes:     %s\n", changeStr)
			if confs, ok := res["conflicts"].([]any); ok {
				for _, c := range confs {
					fmt.Printf("conflict:    %s (guest candidate under %s/guest-conflicts/)\n", c, filepath.Dir(res["review_path"].(string)))
				}
			}
			patchPath := filepath.Join(filepath.Dir(filepath.Dir(res["report_path"].(string))), projectsnapshot.PatchFile)
			fmt.Printf("The live project was not modified. Export a patch with: silo snapshot diff %s > %s\n", runID, shellQuote(patchPath))
			return nil

		case "diff":
			patch, binary, conflicts, err := projectsnapshot.Diff(tree, runID)
			if err != nil {
				return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
			}
			_, _ = os.Stdout.Write(patch)
			for _, name := range binary {
				projectsnapshot.Warn("binary change not in the patch, copy it from the review tree yourself: " + name)
			}
			for _, name := range conflicts {
				projectsnapshot.Warn("conflict not in the patch, resolve it by hand: " + name)
			}
			if len(patch) == 0 {
				projectsnapshot.Warn("no applicable guest changes")
			}
			return nil

		case "drop":
			removed, err := projectsnapshot.Drop(tree, runID)
			if err != nil {
				return fmt.Errorf("siloai: workspace snapshot refused: %w", err)
			}
			fmt.Printf("removed %s\n", removed)
			return nil
		}
	}
	return fmt.Errorf("siloai: workspace snapshot refused: unknown operation %q", op)
}

func shellQuote(s string) string {
	if s != "" && !strings.ContainsAny(s, " \t\n'\"\\$`!*?()[]{}|&;<>~") {
		return s
	}
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func runHomeSnapshot(args []string) error {
	if len(args) == 0 {
		return errors.New("siloai: home: usage: home_snapshot init|sync|default-init-dir|git-root [options]")
	}
	op := args[0]
	rest := args[1:]
	switch op {
	case "default-init-dir":
		start := "."
		if err := parseOptions("home_snapshot default-init-dir", rest, map[string]*string{"start": &start}, nil); err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		dir, err := homesnapshot.DefaultInitDir(start)
		if err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		fmt.Println(dir)
		return nil

	case "git-root":
		start := "."
		if err := parseOptions("home_snapshot git-root", rest, map[string]*string{"start": &start}, nil); err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		root, err := projecthome.GitRoot(start)
		if err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		fmt.Println(root)
		return nil

	case "sync":
		start := "."
		var dryRun, verbose bool
		// Support -v alias for --verbose.
		norm := make([]string, len(rest))
		for i, a := range rest {
			if a == "-v" {
				norm[i] = "--verbose"
			} else {
				norm[i] = a
			}
		}
		if err := parseOptions("home_snapshot sync", norm, map[string]*string{"start": &start}, map[string]*bool{"dry-run": &dryRun, "verbose": &verbose}); err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		hostHome := os.Getenv("HOME")
		if hostHome == "" {
			hostHome, _ = os.UserHomeDir()
		}
		tree, results, err := homesnapshot.Sync(start, hostHome, dryRun)
		if err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		verbs := map[string]string{}
		if dryRun {
			verbs = map[string]string{"added": "would add", "changed": "would change", "removed": "would remove", "kept": "would keep"}
		}
		for _, hr := range results {
			counts := map[string]int{}
			prefix := ""
			if project, err := projecthome.ProjectFor(tree); err == nil && hr.Home != project.Shared() {
				prefix = filepath.Base(hr.Home) + ": "
			}
			for _, e := range hr.Entries {
				counts[e.Action]++
				if e.Action == "unchanged" && !verbose {
					continue
				}
				suffix := ""
				if e.Action == "refused" || e.Action == "missing" || e.Action == "kept" || e.Detail == "generated" {
					suffix = " (" + e.Detail + ")"
				}
				v := e.Action
				if alt, ok := verbs[e.Action]; ok {
					v = alt
				}
				out := os.Stdout
				if e.Action == "refused" || e.Action == "missing" {
					out = os.Stderr
				}
				fmt.Fprintf(out, "%s%s %s%s\n", prefix, v, e.Relative, suffix)
			}
			var sumParts []string
			for _, a := range []string{"added", "changed", "removed", "unchanged", "kept", "refused", "missing"} {
				if counts[a] > 0 || slices.Contains([]string{"added", "changed", "removed", "unchanged"}, a) {
					sumParts = append(sumParts, fmt.Sprintf("%d %s", counts[a], a))
				}
			}
			dryPrefix := ""
			if dryRun {
				dryPrefix = "dry run: "
			}
			fmt.Printf("%s%s: %s\n", dryPrefix, hr.Home, strings.Join(sumParts, ", "))
		}
		return nil

	case "init":
		parser := flag.NewFlagSet("home_snapshot init", flag.ContinueOnError)
		start := parser.String("start", ".", "")
		containerfile := parser.Bool("containerfile", false, "")
		org := parser.String("org", "", "")
		distro := parser.String("distro", "", "")
		layer := parser.String("layer", "", "")
		authFrom := parser.String("auth-from", "", "")
		yes := parser.Bool("yes", false, "")
		safe := parser.Bool("safe", false, "")
		noAuthPrompt := parser.Bool("no-auth-prompt", false, "")
		register := parser.Bool("register", false, "")
		var pos []string
		var flagArgs []string
		for i := 0; i < len(rest); i++ {
			a := rest[i]
			if a == "--" {
				pos = append(pos, rest[i+1:]...)
				break
			}
			if a == "-y" {
				a = "--yes"
			}
			if strings.HasPrefix(a, "-") {
				flagArgs = append(flagArgs, a)
				if (a == "--start" || a == "--org" || a == "--distro" || a == "--layer" || a == "--auth-from") && i+1 < len(rest) {
					i++
					flagArgs = append(flagArgs, rest[i])
				}
			} else {
				pos = append(pos, a)
			}
		}
		if err := parser.Parse(flagArgs); err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		pos = append(pos, parser.Args()...)
		dirArg, name := "", ""
		if *register {
			if *containerfile {
				return errors.New("siloai: home: --register always writes a Containerfile; it cannot be combined with --containerfile")
			}
			var err error
			if name, dirArg, err = homesnapshot.RegisterArguments(pos); err != nil {
				return fmt.Errorf("siloai: home: %w", err)
			}
		} else {
			if len(pos) > 1 {
				return errors.New("siloai: home: silo init takes at most one DIR (use --register NAME DIR for a registered project)")
			}
			if len(pos) > 0 {
				dirArg = pos[0]
			}
		}
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		// Resolve <repo>/src/siloai from bin/<os>-<arch>/silo-core or dist/silo-core.
		exeDir := filepath.Dir(exe)
		here := filepath.Dir(exeDir)
		if filepath.Base(filepath.Dir(exeDir)) == "bin" {
			here = filepath.Dir(filepath.Dir(exeDir))
		}
		hostHome := os.Getenv("HOME")
		if hostHome == "" {
			hostHome, _ = os.UserHomeDir()
		}
		source, err := initAuthSource(*authFrom, hostHome, *containerfile, *yes, *safe)
		var nothingSafe *nothingSafeError
		if errors.As(err, &nothingSafe) {
			// WHY: --safe leaves only rotating logins in this source; still initialize the tree, without cloning or prompting.
			nothingSafe.print(os.Stderr)
			*noAuthPrompt = true
		} else if err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		var created []string
		if *register {
			created, err = homesnapshot.InitRegistered(here, name, dirArg, *start, hostHome, *org, *distro, *layer)
		} else if *containerfile {
			created, err = homesnapshot.InitContainerfile(here, dirArg, *start, *org, *layer)
		} else {
			created, err = homesnapshot.Init(here, dirArg, *start, hostHome, *org, *distro, *layer)
		}
		if err != nil {
			return fmt.Errorf("siloai: home: %w", err)
		}
		for _, p := range created {
			fmt.Printf("created %s\n", p)
		}
		if !*containerfile && (source != nil || !*noAuthPrompt && authIsTerminal(os.Stdin) && authIsTerminal(os.Stdout)) {
			target := dirArg
			switch {
			case *register:
				target, err = homesnapshot.RegisteredDirDefault(dirArg, *start, hostHome)
			case dirArg == "":
				target, err = homesnapshot.DefaultInitDir(*start)
			default:
				target, err = primitives.ResolvePath(dirArg, true)
			}
			if err == nil {
				err = offerInitAuth(target, hostHome, source, *yes, *safe)
			}
			if err != nil {
				return fmt.Errorf("siloai: home: %w", err)
			}
		}
		return nil

	default:
		return fmt.Errorf("siloai: home: unknown operation %q", op)
	}
}

func runWorkspace(args []string) error {
	if len(args) == 0 {
		return errors.New("siloai: workspace operation refused; missing operation")
	}
	op := args[0]
	rest := args[1:]
	parser := flag.NewFlagSet("workspace "+op, flag.ContinueOnError)
	project := parser.String("project", "", "")
	dest := parser.String("destination", "", "")
	snap := parser.String("snapshot", "", "")
	guest := parser.String("guest", "", "")
	var excludes []string
	parser.Func("exclude", "", func(v string) error {
		excludes = append(excludes, v)
		return nil
	})
	if err := parser.Parse(rest); err != nil || *project == "" || *dest == "" {
		return errors.New("siloai: workspace operation refused; unsafe, changing or unsupported input")
	}
	var res map[string]any
	var err error
	if op == "create" {
		res, err = workspace.CreateSnapshot(*project, *dest, excludes)
	} else if op == "import" {
		if *snap == "" || *guest == "" {
			return errors.New("siloai: workspace operation refused; import requires --snapshot and --guest")
		}
		res, err = workspace.PrepareImport(*snap, *guest, *project, *dest)
	} else {
		return errors.New("siloai: workspace operation refused; unknown operation")
	}
	if err != nil {
		return errors.New("siloai: workspace operation refused; unsafe, changing or unsupported input")
	}
	fmt.Println(jsonout.PythonASCII(res))
	return nil
}
