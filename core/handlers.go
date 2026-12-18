package main

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/llmmounts"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

func runLLMMounts(args []string) error {
	roots := llmmounts.DefaultRoots
	if len(args) >= 2 && args[0] == "--config" {
		var err error
		roots, err = llmmounts.ConfiguredRoots(args[1])
		if err != nil {
			return fmt.Errorf("siloai: llm mounts: %w", err)
		}
		args = args[2:]
	}
	if len(args) < 2 {
		return errors.New("siloai: llm mounts: usage: llm_mounts [--config FILE] HOME POLICY [MOUNT...]")
	}
	mounts, err := llmmounts.Plan(args[0], args[1], args[2:], roots)
	if err != nil {
		return fmt.Errorf("siloai: llm mounts: %w", err)
	}
	fmt.Println(strings.Join(mounts, "\n"))
	return nil
}

func runProjectHome(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: project_home plan|prepare [options]")
	}
	op := args[0]
	rest := args[1:]
	switch op {
	case "plan":
		opts := projecthome.PlanOptions{
			Start:   ".",
			Runtime: "podman",
		}
		var envNamesRaw, requiredRaw, ghRaw string
		ghRaw = "false"
		err := parseOptions("project_home plan", rest, map[string]*string{
			"start":             &opts.Start,
			"home":              &opts.Home,
			"runtime":           &opts.Runtime,
			"config":            &opts.Config,
			"env-names":         &envNamesRaw,
			"gh":                &ghRaw,
			"required":          &requiredRaw,
			"agent":             &opts.Agent,
			"variant":           &opts.Variant,
			"gateway-socket":    &opts.GatewaySocket,
			"configured-socket": &opts.ConfiguredSocket,
		}, map[string]*bool{
			"check-inputs": &opts.CheckInputs,
		}, "home")
		if err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		if ghRaw != "true" && ghRaw != "false" {
			return errors.New("siloai: project home: --gh requires true or false")
		}
		opts.GH = ghRaw == "true"
		opts.EnvNames = sortedWords(envNamesRaw)
		opts.Required = sortedWords(requiredRaw)
		result, err := projecthome.Plan(opts)
		if err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		fmt.Println(jsonout.PythonASCII(result))
		return nil

	case "prepare":
		var tree, projectHome, inheritRaw, seedRaw, browserRaw, runtimeName string
		inheritRaw = "true"
		seedRaw = "false"
		browserRaw = "false"
		runtimeName = "podman"
		var dryRun, browserEnsure bool
		err := parseOptions("project_home prepare", rest, map[string]*string{
			"tree":         &tree,
			"project-home": &projectHome,
			"inherit":      &inheritRaw,
			"seed":         &seedRaw,
			"browser":      &browserRaw,
			"runtime":      &runtimeName,
		}, map[string]*bool{
			"dry-run":        &dryRun,
			"browser-ensure": &browserEnsure,
		}, "tree")
		if err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		if (inheritRaw != "true" && inheritRaw != "false") ||
			(seedRaw != "true" && seedRaw != "false") ||
			(browserRaw != "true" && browserRaw != "false") {
			return errors.New("siloai: project home: --inherit, --seed and --browser require true or false")
		}
		report, err := projecthome.Prepare(tree, projectHome, dryRun, inheritRaw == "true", seedRaw == "true")
		if err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		if browserRaw == "true" {
			resolvedTree, err := primitives.ResolvePath(tree, true)
			if err != nil {
				return fmt.Errorf("siloai: project home: %w", err)
			}
			if projectHome == "" {
				projectHome = treeProject(resolvedTree).Shared()
			}
			seedReport, err := browserSeedMCP(resolvedTree, projectHome, dryRun)
			if err != nil {
				return fmt.Errorf("siloai: project home: %w", err)
			}
			report = append(report, seedReport...)
		}
		verbose := dryRun || os.Getenv("SILOAI_VERBOSE") == "1"
		copied := 0
		for _, line := range report {
			if strings.HasPrefix(line, "overlay ") && !verbose {
				if strings.HasPrefix(line, "overlay copied:") {
					copied++
				}
			} else if dryRun || !strings.HasPrefix(line, "overlay keep") {
				projecthome.Warn(line)
			}
		}
		if copied > 0 {
			projecthome.Warn(fmt.Sprintf("overlay: copied %d file(s) from ancestor homes (SILOAI_VERBOSE=1 lists them)", copied))
		}
		if browserEnsure && !dryRun {
			return ensureBrowser(tree, runtimeName)
		}
		return nil

	case "find":
		start := "."
		if err := parseOptions("project_home find", rest, map[string]*string{"start": &start}, nil); err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		tree, err := projecthome.FindTree(start)
		if err != nil {
			return fmt.Errorf("siloai: project home: %w", err)
		}
		if tree == "" {
			return exitCodeError{code: 1}
		}
		fmt.Println(tree)
		return nil

	default:
		return fmt.Errorf("usage: project_home find|plan|prepare [options] (got %q)", op)
	}
}
