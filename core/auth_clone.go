package main

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
	"siloai/core/internal/config"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

const authWarning = "WARNING: Cloning credentials copies live bearer/refresh tokens into the target silo.\n" +
	"  - Weakens isolation: compromising the target silo exposes the cloned account.\n" +
	"  - OAuth refresh rotation: refreshing in one silo may log out the other.\n"

var authScopeName = regexp.MustCompile(`^[0-9a-f]{64}$`)
var authScopePrefix = regexp.MustCompile(`^[0-9a-f]{8,64}$`)
var authAgentName = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,62}$`)

type authSilo struct {
	home, meta, provenance, label string
	stateDir                      string
	paths                         []string
}

type authOptions struct {
	operation, agent, identity, variant, sourceVariant string
	positionals, paths, dirs, scans                    []string
	yes, dryRun, safe                                  bool
}

func parseAuthOptions(args []string) (authOptions, error) {
	var o authOptions
	if len(args) == 0 || !slices.Contains([]string{"list", "status", "clone"}, args[0]) {
		return o, errors.New("usage: silo auth {list,status,clone,refresh}")
	}
	o.operation = args[0]
	args = args[1:]
	for len(args) != 0 {
		arg := args[0]
		args = args[1:]
		if arg == "--" {
			o.positionals = append(o.positionals, args...)
			break
		}
		if !strings.HasPrefix(arg, "-") {
			o.positionals = append(o.positionals, arg)
			continue
		}
		flag, value, attached := strings.Cut(arg, "=")
		switch {
		case o.operation == "clone" && !attached && slices.Contains([]string{"--yes", "--force", "-y", "-f"}, flag):
			o.yes = true
			continue
		case o.operation == "clone" && !attached && flag == "--safe":
			o.safe = true
			continue
		case o.operation == "clone" && !attached && (flag == "--dry-run" || flag == "-n"):
			o.dryRun = true
			continue
		}
		common := o.operation != "list" && slices.Contains([]string{"--agent", "--identity", "--variant"}, flag)
		clone := o.operation == "clone" && slices.Contains([]string{"--source-variant", "--path", "--agent-dir"}, flag)
		if !common && !clone && !(o.operation == "list" && flag == "--scan-dir") {
			return o, fmt.Errorf("unrecognized argument %q", arg)
		}
		if !attached {
			if len(args) == 0 || strings.HasPrefix(args[0], "-") {
				return o, fmt.Errorf("%s requires a value", flag)
			}
			value, args = args[0], args[1:]
		}
		switch flag {
		case "--agent":
			o.agent = value
		case "--identity":
			o.identity = value
		case "--variant":
			o.variant = value
		case "--source-variant":
			o.sourceVariant = value
		case "--path":
			o.paths = append(o.paths, value)
		case "--agent-dir":
			o.dirs = append(o.dirs, value)
		case "--scan-dir":
			o.scans = append(o.scans, value)
		}
	}
	count := len(o.positionals)
	if o.operation == "list" && count > 0 || o.operation == "status" && count > 1 || o.operation == "clone" && (count < 1 || count > 2) {
		return o, fmt.Errorf("invalid number of arguments for %s", o.operation)
	}
	return o, nil
}

func runAuthClone(args []string) error {
	if err := authCommand(args); err != nil {
		var status exitCodeError
		if errors.As(err, &status) {
			return status
		}
		return fmt.Errorf("silo auth: %w", err)
	}
	return nil
}

func authCommand(args []string) error {
	if len(args) > 0 && args[0] == "refresh" {
		return runAuthRefresh(args[1:])
	}
	o, err := parseAuthOptions(args)
	if err != nil {
		return err
	}
	hostHome, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	hostHome, err = primitives.ResolvePath(hostHome, false)
	if err != nil {
		return err
	}
	if o.operation == "list" {
		return listAuthSources(hostHome, o.scans)
	}
	agent, err := canonicalAuthAgent(o.agent, false)
	if err != nil {
		return err
	}
	projectAgent := agent
	if requested := os.Getenv("SILOAI_HOME_AGENT"); requested != "" {
		projectAgent, err = canonicalAuthAgent(requested, true)
		if err != nil || projectAgent == "shell" {
			return fmt.Errorf("SILOAI_HOME_AGENT must name an agent (claude, codex, pi, …), not '%s'", requested)
		}
		if agent != "" && agent != "shell" {
			return fmt.Errorf("SILOAI_HOME_AGENT applies to shell and plain commands, not to the agent '%s'", agent)
		}
	}
	if o.variant == "" {
		o.variant = os.Getenv("SILOAI_VARIANT")
	}
	targetSpec := "."
	var source authSilo
	if o.operation == "clone" {
		source, err = resolveAuthSilo(o.positionals[0], hostHome, agent, o.identity, o.sourceVariant, true, agent)
		if err != nil {
			return err
		}
		o.positionals = o.positionals[1:]
	}
	if len(o.positionals) == 1 {
		targetSpec = o.positionals[0]
	}
	target, err := resolveAuthSilo(targetSpec, hostHome, agent, o.identity, o.variant, false, projectAgent)
	if err != nil {
		return err
	}
	if o.operation == "status" {
		status, err := describeAuthStatus(target)
		if err == nil {
			fmt.Println(status)
		}
		return err
	}
	plan, err := planAuthClone(source, target, hostHome, o.paths, o.dirs, o.safe)
	if err != nil {
		return err
	}
	if len(plan.files) == 0 {
		// WHY: under --safe a source holding only rotating logins has nothing to clone; that is not a failure.
		fmt.Printf("nothing safe to clone from %s\n", source.label)
		plan.printSkipped()
		return nil
	}
	plan.print()
	if o.dryRun {
		fmt.Println("dry run: nothing written")
		return nil
	}
	if !o.yes {
		if !authIsTerminal(os.Stdin) || !authIsTerminal(os.Stdout) {
			return errors.New("refusing to clone credentials non-interactively without --yes")
		}
		_, _ = fmt.Fprint(os.Stderr, authWarning)
		_, _ = fmt.Fprintf(os.Stderr, "%s [y/N]: ", plan.prompt())
		reply, _ := bufio.NewReader(os.Stdin).ReadString('\n')
		if !slices.Contains([]string{"yes", "y"}, strings.ToLower(strings.TrimSpace(reply))) {
			return exitCodeError{code: 1, msg: "cancelled; target credentials left unchanged"}
		}
	}
	if err := executeAuthClone(plan); err != nil {
		return err
	}
	fmt.Printf("cloned %d auth file(s) from %s -> %s\n", len(plan.files), source.label, target.label)
	return nil
}

func authIsTerminal(file *os.File) bool {
	_, err := unix.IoctlGetWinsize(int(file.Fd()), unix.TIOCGWINSZ)
	return err == nil
}

func authLib() (string, error) {
	if lib := os.Getenv("SILOAI_CORE_LIB_DIR"); lib != "" {
		return lib, nil
	}
	if target, err := os.Executable(); err == nil {
		for path := filepath.Dir(target); ; path = filepath.Dir(path) {
			lib := filepath.Join(path, "lib")
			if info, err := os.Stat(filepath.Join(lib, "agents.sh")); err == nil && info.Mode().IsRegular() {
				return lib, nil
			}
			if path == filepath.Dir(path) {
				break
			}
		}
	}
	return "", errors.New("cannot locate siloai launcher libraries")
}

func canonicalAuthAgent(agent string, strict bool) (string, error) {
	if agent == "" {
		return "", nil
	}
	lib, err := authLib()
	if err != nil {
		return "", err
	}
	script := `. "$1" >/dev/null || exit 3; agent_resolve "$2"`
	if !strict {
		script += ` || printf '%s\n' "$2"`
	}
	out, err := exec.Command("bash", "-c", script, "_", filepath.Join(lib, "agents.sh"), agent).Output()
	if err != nil {
		return "", fmt.Errorf("cannot resolve agent '%s' through lib/agents.sh", agent)
	}
	resolved := strings.TrimSpace(string(out))
	if !authAgentName.MatchString(resolved) {
		return "", fmt.Errorf("agent name %q must match %s", resolved, authAgentName)
	}
	return resolved, nil
}

func authConfigPath(home string) string {
	if name := os.Getenv("SILOAI_CONFIG"); name != "" {
		return name
	}
	root := os.Getenv("XDG_CONFIG_HOME")
	if root == "" {
		root = filepath.Join(home, ".config")
	}
	return filepath.Join(root, "siloai", "config.toml")
}

func authLauncherSetting(home, agent, key string) (string, error) {
	lib, err := authLib()
	if err != nil {
		return "", err
	}
	script := `HERE="$1"; . "$HERE/lib/common.sh" >/dev/null && . "$HERE/lib/data-policy.sh" >/dev/null || exit 3; `
	if key == "data_identity" {
		script += `siloai_data_setting "$2" data_identity default`
	} else {
		script += `siloai_data_profile_setting "$2"; printf '%s\n' "$DATA_PROFILE"`
	}
	cmd := exec.Command("bash", "-c", script, "_", filepath.Dir(lib), agent)
	cmd.Env = append(os.Environ(), "HOME="+home)
	out, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("cannot read %s through lib/data-policy.sh", key)
	}
	return strings.TrimSuffix(string(out), "\n"), nil
}

func expandAuthHome(path, home string) string {
	if path == "~" {
		return home
	}
	if tail, ok := strings.CutPrefix(path, "~/"); ok {
		return filepath.Join(home, tail)
	}
	return path
}

func authScopeRoot(home string) string {
	root := os.Getenv("XDG_STATE_HOME")
	if root == "" {
		root = filepath.Join(home, ".local", "state")
	}
	return filepath.Join(expandAuthHome(root, home), "siloai", "scopes")
}

func scopedAuthSilo(scope string) authSilo {
	meta := filepath.Join(scope, "config")
	return authSilo{home: filepath.Join(scope, "home"), meta: meta, provenance: filepath.Join(meta, "auth-source.json"), label: "scoped:" + filepath.Base(scope)[:12]}
}

func scopeAuthFor(home, workspace, agent, identity string) (authSilo, error) {
	if identity == "" {
		identity = os.Getenv("SILOAI_DATA_IDENTITY")
		if identity == "" {
			var err error
			identity, err = authLauncherSetting(home, agent, "data_identity")
			if err != nil {
				return authSilo{}, err
			}
		}
	}
	plan, err := (policyOptions{home: home, project: workspace, agent: agent, identity: identity, storage: authScopeRoot(home),
		config: authConfigPath(home), adapter: "podman", network: "open", gh: "false", harden: "false"}).resolve()
	if err != nil {
		return authSilo{}, err
	}
	return scopedAuthSilo(filepath.Join(plan["state_root"].(string), plan["scope"].(string))), nil
}

func scopeAuthPrefix(home, prefix string) (authSilo, error) {
	root := authScopeRoot(home)
	var match string
	if authRealDir(root) {
		entries, err := os.ReadDir(root)
		if err != nil {
			return authSilo{}, err
		}
		for _, entry := range entries {
			if entry.IsDir() && authScopeName.MatchString(entry.Name()) && strings.HasPrefix(entry.Name(), prefix) {
				if match != "" {
					return authSilo{}, fmt.Errorf("ambiguous scoped id prefix '%s'", prefix)
				}
				match = entry.Name()
			}
		}
	}
	if match == "" {
		return authSilo{}, fmt.Errorf("no scoped silo matches '%s'", prefix)
	}
	return scopedAuthSilo(filepath.Join(root, match)), nil
}

func authTreeSettings(tree string) (*config.Project, error) {
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		return nil, err
	}
	if _, err := os.Stat(project.Config()); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	settings, err := projecthome.LoadProjectSettings(project, true, "")
	return &settings, err
}

func projectAuthSilo(tree, home string, settings *config.Project) authSilo {
	label, name := home, "auth-source.json"
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		project = projecthome.InTreeProject(tree)
	}
	shared := home == project.Shared()
	if !shared {
		name = "auth-source." + filepath.Base(home) + ".json"
	}
	if shared && (settings == nil || projecthome.EffectivePolicy(*settings, settings.DefaultVariant).Home == "shared") {
		label = tree
	}
	meta := project.SiloDir
	silo := authSilo{home: home, meta: meta, provenance: filepath.Join(meta, name), label: label}
	if project.Registered() {
		silo.stateDir = project.StateDir
	}
	if settings != nil {
		silo.paths = settings.AuthPaths
	}
	return silo
}

func resolveAuthSilo(spec, home, agent, identity, variant string, source bool, projectAgent string) (authSilo, error) {
	if rest, ok := strings.CutPrefix(spec, "scoped:"); ok {
		if authScopePrefix.MatchString(rest) {
			return scopeAuthPrefix(home, rest)
		}
		parts := strings.SplitN(rest, ":", 3)
		if len(parts) < 2 || parts[0] == "" || parts[1] == "" {
			return authSilo{}, errors.New("scoped spec must be scoped:<hash-prefix> (8-64 lowercase hex) or scoped:<workspace>:<agent>[:<identity>]")
		}
		agent, err := canonicalAuthAgent(parts[1], false)
		if err != nil {
			return authSilo{}, err
		}
		if len(parts) == 3 && parts[2] != "" {
			identity = parts[2]
		}
		return scopeAuthFor(home, parts[0], agent, identity)
	}
	resolved, err := primitives.ResolvePath(expandAuthHome(spec, home), true)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) && authScopePrefix.MatchString(spec) {
			return scopeAuthPrefix(home, spec)
		}
		if errors.Is(err, os.ErrNotExist) {
			return authSilo{}, fmt.Errorf("silo not found: %s", spec)
		}
		return authSilo{}, err
	}
	base, parent := filepath.Base(resolved), filepath.Dir(resolved)
	switch {
	case base == projecthome.HomeDir, filepath.Base(parent) == projecthome.HomesDir:
		tree := parent
		if filepath.Base(parent) == projecthome.HomesDir && base != projecthome.HomeDir {
			if err := projecthome.CheckHomeName(base); err != nil {
				return authSilo{}, err
			}
			tree = filepath.Dir(parent)
		}
		tree, err := projecthome.TreeOfState(tree)
		if err != nil {
			return authSilo{}, err
		}
		settings, err := authTreeSettings(tree)
		if err != nil {
			return authSilo{}, err
		}
		target := projectAuthSilo(tree, resolved, settings)
		if target.stateDir != "" && !primitives.Contains(target.stateDir, resolved) {
			return authSilo{}, fmt.Errorf("registered project home %s must be under %s", resolved, target.stateDir)
		}
		return target, nil
	case base == "home" && authScopeName.MatchString(filepath.Base(parent)):
		if info, err := os.Stat(filepath.Join(parent, "config")); err == nil && info.IsDir() {
			return scopedAuthSilo(parent), nil
		}
	}
	found, err := projecthome.FindTree(resolved)
	if err != nil {
		return authSilo{}, err
	}
	inTree := found != ""
	profile := os.Getenv("SILOAI_DATA_PROFILE")
	if profile == "" {
		if inTree {
			profile = "project"
		} else {
			profile, err = authLauncherSetting(home, agent, "data_profile")
			if err != nil {
				return authSilo{}, err
			}
			if !slices.Contains([]string{"legacy", "scoped", "project"}, profile) {
				return authSilo{}, errors.New("data_profile must be legacy, scoped or project")
			}
		}
	}
	if profile == "legacy" {
		direction := "into"
		if source {
			direction = "from"
		}
		return authSilo{}, fmt.Errorf("the legacy data profile mounts the host home itself; there is no silo home to clone %s (unset SILOAI_DATA_PROFILE / data_profile, use a project tree or name its .silo-home)", direction)
	}
	if profile == "project" {
		if !inTree {
			return authSilo{}, fmt.Errorf("SILOAI_DATA_PROFILE=project needs a .silo/ project tree or a registered project at or above %s", resolved)
		}
		tree, settings, err := projecthome.LoadValidatedTree(resolved, true)
		if err != nil {
			return authSilo{}, err
		}
		selected, err := projecthome.SelectVariant(settings, variant)
		if err != nil {
			return authSilo{}, err
		}
		policy := projecthome.EffectivePolicy(settings, selected)
		if policy.Home == "none" {
			return authSilo{}, fmt.Errorf("variant '%s' of %s has an ephemeral home (home: none); nothing to clone", selected, tree)
		}
		homePath, err := projecthome.HomePath(tree, policy.Home, projectAgent, selected, settings.HomeMode)
		if err != nil {
			if projectAgent == "" {
				return authSilo{}, fmt.Errorf("%s keeps one home per agent; pass --agent <name> (%w)", tree, err)
			}
			return authSilo{}, err
		}
		return projectAuthSilo(tree, homePath, &settings), nil
	}
	legacyProjectHome := filepath.Join(resolved, projecthome.HomeDir)
	if source && !inTree && os.Getenv("SILOAI_DATA_PROFILE") == "" && authRealDir(legacyProjectHome) {
		return projectAuthSilo(resolved, legacyProjectHome, nil), nil
	}
	if agent != "" {
		return scopeAuthFor(home, resolved, agent, identity)
	}
	return authSilo{}, fmt.Errorf("%s is not inside a .silo/ project tree or a scoped home (pass --agent <name> for the scoped home of this directory)", spec)
}
