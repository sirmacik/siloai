package projecthome

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"siloai/core/internal/config"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

const (
	Profile               = "project"
	SiloDir               = ".silo"
	ConfigName            = "silo.yaml"
	HomeDir               = ".silo-home"
	HomesDir              = ".silo-homes"
	GuestHome             = "/home/dev"
	Containerfile         = "Containerfile"
	AgentHomePrefix       = "agent-"
	VariantAgentSeparator = "."
	NoVariant             = "default"
	MaxHomeName           = 63
	AppleContainerRefusal = "the Apple 'container' runtime is not supported yet; use Docker or podman. Why, and what it needs: src/siloai/docs/docker-and-apple-container.md#apple-container-not-supported-yet"
)

var (
	agentPattern    = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,62}$`)
	homeNamePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]*$`)
	foldPattern     = regexp.MustCompile(`[^a-z0-9._-]+`)
)

func Warn(message string) {
	fmt.Fprintf(os.Stderr, "siloai: project: %s\n", message)
}

func FindTree(start string) (string, error) {
	project, ok, err := Locate(start, "")
	if err != nil || !ok {
		return "", err
	}
	return project.Root, nil
}

func ProjectName(tree string, settings config.Project) string {
	if settings.Name != "" {
		return settings.Name
	}
	folded := foldPattern.ReplaceAllString(strings.ToLower(filepath.Base(tree)), "-")
	folded = strings.Trim(folded, "-._")
	if len(folded) > 63 {
		folded = folded[:63]
	}
	if folded == "" {
		return "project"
	}
	return folded
}

func TreeID(tree string) string {
	resolved, err := primitives.ResolvePath(tree, true)
	if err != nil {
		resolved = tree
	}
	sum := sha256.Sum256([]byte(resolved))
	return fmt.Sprintf("%x", sum)
}

func TreeKey(tree string, settings config.Project) string {
	return ProjectName(tree, settings) + "-" + TreeID(tree)[:10]
}

func BrowserNames(tree string, settings config.Project) map[string]string {
	name := ProjectName(tree, settings)
	key := TreeKey(tree, settings)
	return map[string]string{
		"name":      name,
		"key":       key,
		"container": "silo-browser-" + key,
		"image":     "localhost/silo-browser/" + key + ":latest",
		"volume":    "silo-browser-" + key + "-data",
		"network":   "silo-browser-" + key + "-net",
	}
}

func BuildImage(tree string, settings config.Project) string {
	project, err := ProjectFor(tree)
	if err != nil {
		return ""
	}
	return project.buildImage(settings)
}

func (project Project) buildImage(settings config.Project) string {
	cf := filepath.Join(project.SiloDir, Containerfile)
	if info, err := os.Stat(cf); err == nil && info.Mode().IsRegular() {
		return fmt.Sprintf("silo-%s-%s:latest", ProjectName(project.Root, settings), TreeID(project.Root))
	}
	return ""
}

func ProjectImage(tree string, settings config.Project) string {
	if settings.Image != "" {
		return settings.Image
	}
	return BuildImage(tree, settings)
}

func GitRoot(start string) (string, error) {
	top := primitives.GitRevParse(start, "--show-toplevel")
	if top == "" {
		return "", fmt.Errorf("workspace: git-root, but %s is not inside a Git repository (set workspace: cwd)", start)
	}
	for {
		parent := primitives.GitRevParse(top, "--show-superproject-working-tree")
		if parent == "" {
			return primitives.ResolvePath(top, true)
		}
		top = parent
	}
}

func SelectVariant(settings config.Project, requested string) (string, error) {
	if requested == "" {
		return settings.DefaultVariant, nil
	}
	if requested == NoVariant {
		return "", nil
	}
	if _, ok := settings.Variants[requested]; !ok {
		defined := make([]string, 0, len(settings.Variants))
		for k := range settings.Variants {
			defined = append(defined, k)
		}
		slices.Sort(defined)
		defStr := "none"
		if len(defined) > 0 {
			defStr = strings.Join(defined, ", ")
		}
		return "", fmt.Errorf("unknown variant '%s' (defined in silo.yaml: %s; '%s' selects the project default)", requested, defStr, NoVariant)
	}
	return requested, nil
}

type Effective struct {
	Variant          string
	Home             string
	Image            string
	Harden           bool
	Network          string
	Snapshot         bool
	Browser          bool
	Workspace        string
	WorkspaceExclude []string
	DataGH           *bool
	DataEnv          []string
}

func EffectivePolicy(settings config.Project, variant string) Effective {
	if variant == "" {
		return Effective{
			Home:             settings.HomeMode,
			Image:            settings.Image,
			Harden:           false,
			Network:          "open",
			Snapshot:         true,
			Browser:          settings.Browser,
			Workspace:        "live",
			WorkspaceExclude: []string{},
		}
	}
	v := settings.Variants[variant]
	excl := v.WorkspaceExclude
	if excl == nil {
		excl = []string{}
	}
	return Effective{
		Variant:          variant,
		Home:             v.Home,
		Image:            v.Image,
		Harden:           v.Harden,
		Network:          v.Network,
		Snapshot:         v.Snapshot,
		Browser:          v.Browser,
		Workspace:        v.Workspace,
		WorkspaceExclude: excl,
		DataGH:           v.DataGH,
		DataEnv:          v.DataEnv,
	}
}

func CheckHomeName(name string) error {
	if !homeNamePattern.MatchString(name) {
		return fmt.Errorf("home directory name %q must match ^[a-z0-9][a-z0-9._-]*$", name)
	}
	if len(name) > MaxHomeName {
		return fmt.Errorf("home directory name %q is %d characters, over the %d-character limit; shorten the variant or agent name", name, len(name), MaxHomeName)
	}
	return nil
}

func HomePath(tree, kind, agent, variant, homeMode string) (string, error) {
	project, err := ProjectFor(tree)
	if err != nil {
		return "", err
	}
	return project.homePath(kind, agent, variant, homeMode)
}

func (project Project) homePath(kind, agent, variant, homeMode string) (string, error) {
	if kind == "shared" {
		return project.Shared(), nil
	}
	if kind == "none" {
		return "", nil
	}
	perAgent := kind == "per-agent" || homeMode == "per-agent"
	if perAgent && !agentPattern.MatchString(agent) {
		return "", fmt.Errorf("per-agent homes need a simple agent name, not %q", agent)
	}
	var name string
	if kind == "per-agent" {
		name = AgentHomePrefix + agent
	} else if perAgent {
		name = variant + VariantAgentSeparator + AgentHomePrefix + agent
	} else {
		name = variant
	}
	if err := CheckHomeName(name); err != nil {
		return "", err
	}
	return filepath.Join(project.Homes(), name), nil
}

func CheckTreeLocation(tree string) error {
	managed := []string{HomeDir, HomesDir, SiloDir}
	if slices.Contains(managed, filepath.Base(tree)) {
		return fmt.Errorf("project tree %s is a managed %s directory of %s; a tree's homes must not nest inside another home or .silo",
			tree, filepath.Base(tree), filepath.Dir(tree))
	}
	cur := filepath.Dir(tree)
	for cur != filepath.Dir(cur) {
		base := filepath.Base(cur)
		if slices.Contains(managed, base) {
			return fmt.Errorf("project tree %s is inside %s, a managed %s directory of %s; a tree's homes must not nest inside another home or .silo",
				tree, cur, base, filepath.Dir(cur))
		}
		cur = filepath.Dir(cur)
	}
	return nil
}

func AncestorHomes(tree string, inherit bool) []string {
	if !inherit {
		return nil
	}
	var homes []string
	cur := filepath.Dir(tree)
	for {
		candidate := filepath.Join(cur, HomeDir)
		linfo, err := os.Lstat(candidate)
		if err == nil && linfo.Mode()&os.ModeSymlink == 0 && linfo.IsDir() {
			if err := primitives.CheckPrivate(candidate); err != nil {
				Warn(fmt.Sprintf("ignoring ancestor home %s: not owned by you or writable by others", candidate))
			} else {
				homes = append(homes, candidate)
			}
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	return homes
}

func LoadValidatedTree(start string, checkLocation bool) (string, config.Project, error) {
	project, settings, err := LoadValidatedProject(start, checkLocation)
	if err != nil {
		return "", config.Project{}, err
	}
	return project.Root, settings, nil
}

type PlanOptions struct {
	Start            string
	Home             string
	Runtime          string
	Config           string
	EnvNames         []string
	GH               bool
	Required         []string
	Agent            string
	Variant          string
	GatewaySocket    string
	ConfiguredSocket string
	CheckInputs      bool
}

func Plan(opts PlanOptions) (map[string]any, error) {
	if opts.Runtime == "container" {
		return nil, errors.New(AppleContainerRefusal)
	}
	if !slices.Contains([]string{"podman", "docker", "vm"}, opts.Runtime) {
		return nil, errors.New("unsupported project runtime")
	}
	cwd, err := primitives.ResolvePath(opts.Start, true)
	if err != nil {
		return nil, err
	}
	project, ok, err := Locate(cwd, opts.Home)
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, fmt.Errorf("no %s/%s or registered project found at or above %s", SiloDir, ConfigName, cwd)
	}
	tree := project.Root
	siloDir, shared, homes, configPath := project.SiloDir, project.Shared(), project.Homes(), project.Config()
	// WHY: owner, mode and link checks precede parsing and git_root.
	settings, err := LoadProjectSettings(project, false, opts.Home)
	if err != nil {
		return nil, err
	}
	var stateLinks []string
	if project.Registered() {
		if err := EnsureStateDir(project, true, nil); err != nil {
			return nil, err
		}
		stateLinks = []string{project.StateDir}
	}
	selected, err := SelectVariant(settings, opts.Variant)
	if err != nil {
		return nil, err
	}
	chosen := EffectivePolicy(settings, selected)
	if err := CheckTreeLocation(tree); err != nil {
		return nil, err
	}
	home, err := project.homePath(chosen.Home, opts.Agent, selected, settings.HomeMode)
	if err != nil {
		return nil, err
	}
	links := append([]string{siloDir, shared, homes, home}, stateLinks...)
	if slices.ContainsFunc(links, func(p string) bool { return p != "" && primitives.IsSymlink(p) }) {
		return nil, fmt.Errorf("%s, %s, %s and the selected home must be real directories, not symlinks", siloDir, shared, homes)
	}
	for _, p := range append([]string{shared, homes, home}, stateLinks...) {
		if p == "" {
			continue
		}
		if info, err := os.Stat(p); err == nil && !info.IsDir() {
			return nil, fmt.Errorf("%s exists and is not a directory", p)
		}
	}
	workspace := cwd
	if settings.Workspace != "cwd" {
		workspace, err = GitRoot(cwd)
		if err != nil {
			return nil, err
		}
	}
	if project.Registered() && !primitives.Contains(tree, workspace) {
		return nil, fmt.Errorf("workspace %s is outside registered workspace_path %s; use workspace: cwd", workspace, tree)
	}
	for _, priv := range append([]string{RegistryRoot(), StateRoot(), siloDir, shared, homes}, stateLinks...) {
		priv, err = primitives.ResolvePath(priv, false)
		if err != nil {
			return nil, err
		}
		if primitives.Contains(workspace, priv) {
			return nil, fmt.Errorf("workspace %s contains %s; it must not be mounted writable (use workspace: cwd or move the project into a subdirectory of %s)", workspace, priv, tree)
		}
		if primitives.Contains(priv, workspace) {
			return nil, fmt.Errorf("workspace %s is inside %s; launch from the project, not the silo directories", workspace, priv)
		}
	}
	hostHome, err := primitives.ResolvePath(opts.Home, false)
	if err != nil {
		return nil, err
	}
	if primitives.Contains(workspace, hostHome) {
		return nil, fmt.Errorf("workspace %s contains the host home %s", workspace, hostHome)
	}
	type labeledPath struct {
		path  string
		label string
	}
	mounted := []labeledPath{{path: workspace, label: "workspace"}}
	if home != "" {
		mounted = append(mounted, labeledPath{path: home, label: filepath.Base(home)})
	}
	for _, item := range mounted[1:] {
		if primitives.Contains(item.path, hostHome) {
			return nil, fmt.Errorf("%s must not contain the host home %s", item.path, hostHome)
		}
	}
	// WHY: a registered project's homes live in the managed siloai state directory, by default under
	// ~/.local/state; only that state directory is exempt, the workspace never is.
	var checked []labeledPath
	for _, item := range mounted {
		if !(project.Registered() && primitives.Contains(project.StateDir, item.path)) {
			checked = append(checked, item)
		}
	}
	for _, privName := range trusted.PrivateHomeDirs {
		priv, err := primitives.ResolvePath(filepath.Join(hostHome, privName), false)
		if err != nil {
			return nil, err
		}
		for _, item := range checked {
			if primitives.Contains(priv, item.path) {
				return nil, fmt.Errorf("%s %s is inside the private host directory %s", item.label, item.path, priv)
			}
		}
	}
	if primitives.Contains(workspace, GuestHome) || primitives.Contains(GuestHome, workspace) {
		return nil, errors.New("workspace shadows the managed guest home")
	}
	for _, item := range mounted {
		if strings.ContainsAny(item.path, ":\n\r") {
			return nil, errors.New("project paths contain unsupported mount separators")
		}
	}
	gwSocket := opts.GatewaySocket
	if gwSocket == "" && chosen.Network == "gateway" {
		gwSocket = opts.ConfiguredSocket
	}
	sandbox, err := trusted.SandboxCapabilities(chosen.Harden, chosen.Network, gwSocket, opts.Runtime, false)
	if err != nil {
		label := "the project default"
		if selected != "" {
			label = fmt.Sprintf("variant '%s'", selected)
		}
		return nil, fmt.Errorf("%s: %w", label, err)
	}
	browser := ""
	if chosen.Browser {
		label := "the project default"
		if selected != "" {
			label = fmt.Sprintf("variant '%s'", selected)
		}
		if !slices.Contains([]string{"podman", "docker", "vm"}, opts.Runtime) {
			return nil, fmt.Errorf("%s: browser: true needs the podman, docker or vm runtime (the agent joins the sidecar's network namespace or reaches it over ssh)", label)
		}
		if chosen.Network != "open" {
			return nil, fmt.Errorf("%s: browser: true needs network: open, not network: %s; the browser sidecar has ordinary egress (set browser: false for this variant)", label, chosen.Network)
		}
		if chosen.Home == "none" {
			return nil, fmt.Errorf("%s: browser: true needs a persistent home; home: none cannot hold the agents' MCP configuration (set browser: false for this variant)", label)
		}
		browser = BrowserNames(tree, settings)["container"]
	}
	for _, check := range []struct {
		policy string
		follow bool
	}{
		{configPath, false},
		{opts.Config, true},
	} {
		if check.policy == "" {
			continue
		}
		if err := trusted.ValidatePolicy(check.policy, workspace, check.follow); err != nil {
			return nil, fmt.Errorf("%s: %w (fix with: chmod go-w %s)", check.policy, err, check.policy)
		}
	}
	names := append([]string(nil), opts.EnvNames...)
	slices.Sort(names)
	names = slices.Compact(names)
	if err := trusted.ValidateEnvNames(names); err != nil {
		return nil, err
	}
	withheldEnv := []string{}
	if chosen.DataEnv != nil {
		kept := make([]string, 0, len(names))
		for _, n := range names {
			if slices.Contains(chosen.DataEnv, n) {
				kept = append(kept, n)
			} else {
				withheldEnv = append(withheldEnv, n)
			}
		}
		names = kept
	}
	if names == nil {
		names = []string{}
	}
	ghWithheld := opts.GH && chosen.DataGH != nil && !*chosen.DataGH
	gh := opts.GH && !ghWithheld

	caps := append([]string{"explicit-env", "no-ambient-auth", "project-home"}, sandbox...)
	slices.Sort(caps)
	caps = slices.Compact(caps)

	required := append([]string(nil), opts.Required...)
	slices.Sort(required)
	required = slices.Compact(required)
	if required == nil {
		required = []string{}
	}
	var missing []string
	for _, r := range required {
		if !slices.Contains(caps, r) {
			missing = append(missing, r)
		}
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("unsupported required data capability: %s", strings.Join(missing, ", "))
	}
	inherit := settings.Inherit && home != ""
	ancestors := []string{}
	if inherit {
		if found := AncestorHomes(tree, true); len(found) > 0 {
			ancestors = found
		}
	}
	tag := project.buildImage(settings)
	image := chosen.Image
	if image == "" {
		image = settings.Image
	}
	if image == "" {
		image = tag
	}
	derivedImage := tag
	if primitives.IsSymlink(filepath.Join(siloDir, Containerfile)) {
		derivedImage = ""
	}
	planMap := map[string]any{
		"version":           1,
		"profile":           Profile,
		"tree":              tree,
		"home":              home,
		"silo_dir":          siloDir,
		"state_dir":         project.StateDir,
		"registry_name":     project.Name,
		"workspace":         workspace,
		"workdir":           cwd,
		"image":             image,
		"derived_image":     derivedImage,
		"tree_id":           TreeID(tree),
		"home_mode":         chosen.Home,
		"workspace_mode":    settings.Workspace,
		"variant":           selected,
		"harden":            chosen.Harden,
		"network":           chosen.Network,
		"gateway_socket":    gwSocket,
		"snapshot":          chosen.Snapshot,
		"inherit":           inherit,
		"browser":           browser,
		"workspace_source":  chosen.Workspace,
		"workspace_exclude": chosen.WorkspaceExclude,
		"distro":            settings.Distro,
		"runtime":           opts.Runtime,
		"env_names":         names,
		"gh":                gh,
		"withheld_env":      withheldEnv,
		"gh_withheld":       ghWithheld,
		"ancestor_homes":    ancestors,
		"capabilities":      caps,
		"required":          required,
	}
	if opts.CheckInputs {
		if chosen.Network == "gateway" {
			gwHome := home
			if gwHome == "" {
				gwHome = shared
			}
			if !trusted.ValidGateway(gwSocket, workspace, gwHome) {
				return nil, errors.New("siloai: gateway transport unavailable")
			}
		}
		checkHome := home
		if checkHome == "" {
			checkHome = workspace
		}
		masks, err := trusted.CheckInputs(opts.Config, workspace, checkHome, siloDir)
		if err != nil {
			return nil, fmt.Errorf("siloai: trusted inputs: %w", err)
		}
		if masks == nil {
			masks = []string{}
		}
		planMap["home_masks"] = masks
	}
	return planMap, nil
}
