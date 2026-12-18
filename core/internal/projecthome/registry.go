package projecthome

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"syscall"

	"go.yaml.in/yaml/v4"
	"siloai/core/internal/config"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

var NamePattern = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,62}$`)

func init() {
	trusted.ProjectPrivateDirs = PrivateDirs
}

func PrivateDirs(tree string) []string {
	project, err := ProjectFor(tree)
	if err != nil {
		project = InTreeProject(tree)
	}
	dirs := []string{project.SiloDir, project.Shared(), project.Homes()}
	if project.Registered() {
		dirs = append(dirs, project.StateDir)
	}
	return dirs
}

type Project struct {
	Root     string
	SiloDir  string
	StateDir string
	Name     string
}

func (p Project) Registered() bool { return p.Name != "" }
func (p Project) Config() string   { return filepath.Join(p.SiloDir, ConfigName) }
func (p Project) Shared() string   { return filepath.Join(p.StateDir, HomeDir) }
func (p Project) Homes() string    { return filepath.Join(p.StateDir, HomesDir) }

func (p Project) Describe() string {
	if p.Name != "" {
		return fmt.Sprintf("registered project '%s' (%s)", p.Name, p.Config())
	}
	return "in-tree " + p.Config()
}

func InTreeProject(tree string) Project {
	return Project{Root: tree, SiloDir: filepath.Join(tree, SiloDir), StateDir: tree}
}

func HostHomeDir() string {
	if home := os.Getenv("HOME"); home != "" {
		return home
	}
	home, _ := os.UserHomeDir()
	return home
}

func xdgBase(variable string, fallback ...string) string {
	// WHY: the XDG Base Directory spec ignores relative values.
	if value := os.Getenv(variable); strings.HasPrefix(value, "/") {
		return value
	}
	return filepath.Join(append([]string{HostHomeDir()}, fallback...)...)
}

func realParent(base string) string {
	resolved, err := primitives.ResolvePath(filepath.Join(base, "siloai"), false)
	if err != nil {
		return filepath.Join(base, "siloai")
	}
	return resolved
}

func RegistryRoot() string {
	return filepath.Join(realParent(xdgBase("XDG_CONFIG_HOME", ".config")), "projects")
}

func StateRoot() string {
	return filepath.Join(realParent(xdgBase("XDG_STATE_HOME", ".local", "state")), "projects")
}

func CheckOwnedDir(path, what string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("%s %s must be a real directory, not a symlink", what, path)
	}
	if !info.IsDir() {
		return fmt.Errorf("%s %s is not a directory", what, path)
	}
	if int(info.Sys().(*syscall.Stat_t).Uid) != os.Getuid() || info.Mode().Perm()&0022 != 0 {
		return fmt.Errorf("%s %s must be owned by you and not writable by group/others (chmod go-w %s)", what, path, path)
	}
	return nil
}

func ResolveWorkspacePath(value, hostHome, siloDir, stateDir, source string) (string, error) {
	home, err := primitives.ResolvePath(hostHome, false)
	if err != nil {
		return "", err
	}
	path := value
	if strings.HasPrefix(value, "~/") {
		path = filepath.Join(home, value[2:])
	}
	resolved, err := primitives.ResolvePath(path, true)
	if err != nil {
		return "", fmt.Errorf("%s: workspace_path %s does not exist", source, value)
	}
	if info, err := os.Stat(resolved); err != nil || !info.IsDir() {
		return "", fmt.Errorf("%s: workspace_path %s is not a directory", source, resolved)
	}
	if resolved == "/" || primitives.Contains(resolved, home) {
		return "", fmt.Errorf("%s: workspace_path %s is or contains the host home; name a project directory", source, resolved)
	}
	for _, name := range trusted.PrivateHomeDirs {
		private, err := primitives.ResolvePath(filepath.Join(home, name), false)
		if err != nil {
			return "", err
		}
		if primitives.Contains(private, resolved) {
			return "", fmt.Errorf("%s: workspace_path %s is inside the private host directory %s", source, resolved, private)
		}
	}
	for _, managed := range []string{RegistryRoot(), StateRoot(), siloDir, stateDir} {
		managed, err = primitives.ResolvePath(managed, false)
		if err != nil {
			return "", err
		}
		if primitives.Overlaps(resolved, managed) {
			return "", fmt.Errorf("%s: workspace_path %s overlaps %s; the config and state directories must stay outside the workspace", source, resolved, managed)
		}
	}
	return resolved, nil
}

func LoadRegistered(name, root, hostHome string) (Project, config.Project, error) {
	if root == "" {
		root = RegistryRoot()
	}
	if hostHome == "" {
		hostHome = HostHomeDir()
	}
	if !NamePattern.MatchString(name) {
		return Project{}, config.Project{}, fmt.Errorf("registry entry %s: the name must match [a-z0-9][a-z0-9._-]{0,62}", filepath.Join(root, name))
	}
	if err := CheckOwnedDir(root, "project registry"); err != nil {
		return Project{}, config.Project{}, err
	}
	siloDir := filepath.Join(root, name)
	if err := CheckOwnedDir(siloDir, "registered project"); err != nil {
		return Project{}, config.Project{}, err
	}
	configPath := filepath.Join(siloDir, ConfigName)
	if _, err := os.Lstat(configPath); err != nil {
		return Project{}, config.Project{}, fmt.Errorf("%s is missing", configPath)
	}
	stateDir := filepath.Join(StateRoot(), name)
	if err := trusted.ValidatePolicy(configPath, stateDir, false); err != nil {
		return Project{}, config.Project{}, fmt.Errorf("%s: %w (fix with: chmod go-w %s)", configPath, err, configPath)
	}
	settings, err := config.ReadYAML(configPath)
	if err != nil {
		return Project{}, config.Project{}, err
	}
	if settings.WorkspacePath == "" {
		return Project{}, config.Project{}, fmt.Errorf("%s: a registered project needs workspace_path", configPath)
	}
	workspace, err := ResolveWorkspacePath(settings.WorkspacePath, hostHome, siloDir, stateDir, configPath)
	if err != nil {
		return Project{}, config.Project{}, err
	}
	if settings.Name == "" {
		settings.Name = name
	}
	return Project{Root: workspace, SiloDir: siloDir, StateDir: stateDir, Name: name}, settings, nil
}

func looseWorkspace(configPath, hostHome string) string {
	resolvedConfig, err := primitives.ResolvePath(configPath, true)
	if err != nil {
		return ""
	}
	data, _, err := primitives.ReadFile(resolvedConfig, config.MaxYAML)
	if err != nil {
		return ""
	}
	var document map[string]any
	if yaml.Unmarshal(data, &document) != nil {
		return ""
	}
	value, _ := document["workspace_path"].(string)
	if !strings.HasPrefix(value, "/") && !strings.HasPrefix(value, "~/") {
		return ""
	}
	if strings.HasPrefix(value, "~/") {
		home, err := primitives.ResolvePath(hostHome, false)
		if err != nil {
			return ""
		}
		value = filepath.Join(home, value[2:])
	}
	resolved, err := primitives.ResolvePath(value, false)
	if err != nil {
		return ""
	}
	return resolved
}

type RegisteredEntry struct {
	Project  Project
	Settings config.Project
}

// WHY: a typo in one registry entry must not break launches in unrelated directories, but an entry
// that claims start and cannot be loaded fails closed instead of silently falling back to another config.
func RegisteredProjects(start, hostHome string) ([]RegisteredEntry, error) {
	root := RegistryRoot()
	if _, err := os.Lstat(root); errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err := CheckOwnedDir(root, "project registry"); err != nil {
		return nil, err
	}
	if hostHome == "" {
		hostHome = HostHomeDir()
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil, err
	}
	names := make([]string, 0, len(entries))
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	slices.Sort(names)
	var found []RegisteredEntry
	for _, name := range names {
		if strings.HasPrefix(name, ".") {
			continue
		}
		project, settings, err := LoadRegistered(name, root, hostHome)
		if err != nil {
			claim := looseWorkspace(filepath.Join(root, name, ConfigName), hostHome)
			if start != "" && claim != "" && primitives.Contains(claim, start) {
				return nil, fmt.Errorf("registry entry '%s' claims %s but is invalid: %w", name, start, err)
			}
			Warn(fmt.Sprintf("ignoring registry entry %s: %v", filepath.Join(root, name), err))
			continue
		}
		found = append(found, RegisteredEntry{Project: project, Settings: settings})
	}
	return found, nil
}

func findInTree(start string) string {
	cur := start
	for {
		cfg := filepath.Join(cur, SiloDir, ConfigName)
		if info, err := os.Lstat(cfg); err == nil && (info.Mode()&os.ModeSymlink != 0 || info.Mode().IsRegular()) {
			return cur
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return ""
		}
		cur = parent
	}
}

func depth(path string) int {
	return len(strings.Split(strings.TrimSuffix(path, "/"), "/"))
}

func resolveStart(start string) (string, error) {
	cur, err := primitives.ResolvePath(start, true)
	if err != nil {
		return primitives.ResolvePath(start, false)
	}
	return cur, nil
}

func Locate(start, hostHome string) (Project, bool, error) {
	cur, err := resolveStart(start)
	if err != nil {
		return Project{}, false, nil
	}
	var candidates []Project
	if tree := findInTree(cur); tree != "" {
		candidates = append(candidates, InTreeProject(tree))
	}
	registered, err := RegisteredProjects(cur, hostHome)
	if err != nil {
		return Project{}, false, err
	}
	for _, entry := range registered {
		if primitives.Contains(entry.Project.Root, cur) {
			candidates = append(candidates, entry.Project)
		}
	}
	if len(candidates) == 0 {
		return Project{}, false, nil
	}
	best := 0
	for _, p := range candidates {
		best = max(best, depth(p.Root))
	}
	var deepest []Project
	for _, p := range candidates {
		if depth(p.Root) == best {
			deepest = append(deepest, p)
		}
	}
	if len(deepest) > 1 {
		return Project{}, false, fmt.Errorf("ambiguous project for %s: %s and %s both claim it; remove one of them",
			deepest[0].Root, deepest[0].Describe(), deepest[1].Describe())
	}
	return deepest[0], true, nil
}

func ProjectFor(tree string) (Project, error) {
	found, ok, err := Locate(tree, "")
	if err != nil {
		return Project{}, err
	}
	resolved, rerr := resolveStart(tree)
	if ok && rerr == nil && found.Root == resolved {
		return found, nil
	}
	return InTreeProject(tree), nil
}

func TreeOfState(stateDir string) (string, error) {
	if filepath.Dir(stateDir) == StateRoot() {
		project, _, err := LoadRegistered(filepath.Base(stateDir), "", "")
		if err != nil {
			return "", err
		}
		return project.Root, nil
	}
	return stateDir, nil
}

func NoProjectMessage(start string) string {
	abs, _ := primitives.ResolvePath(start, false)
	return fmt.Sprintf("no %s/%s or registered project found at or above %s (run: silo init, or silo init --register)", SiloDir, ConfigName, abs)
}

func LoadProjectSettings(project Project, checkLocation bool, hostHome string) (config.Project, error) {
	if checkLocation {
		if err := CheckTreeLocation(project.Root); err != nil {
			return config.Project{}, err
		}
	}
	if project.Registered() {
		_, settings, err := LoadRegistered(project.Name, filepath.Dir(project.SiloDir), hostHome)
		return settings, err
	}
	if primitives.IsSymlink(project.SiloDir) {
		return config.Project{}, fmt.Errorf("%s must be a real directory, not a symlink", project.SiloDir)
	}
	configPath := project.Config()
	if err := trusted.ValidatePolicy(configPath, project.Shared(), false); err != nil {
		return config.Project{}, fmt.Errorf("%s: %w (fix with: chmod go-w %s)", configPath, err, configPath)
	}
	settings, err := config.ReadYAML(configPath)
	if err != nil {
		return config.Project{}, err
	}
	if settings.WorkspacePath != "" {
		return config.Project{}, fmt.Errorf("%s: workspace_path is valid only in a registered project (%s/<name>/%s); an in-tree %s/ applies to its own tree",
			configPath, RegistryRoot(), ConfigName, SiloDir)
	}
	return settings, nil
}

func LoadValidatedProject(start string, checkLocation bool) (Project, config.Project, error) {
	project, ok, err := Locate(start, "")
	if err != nil {
		return Project{}, config.Project{}, err
	}
	if !ok {
		return Project{}, config.Project{}, errors.New(NoProjectMessage(start))
	}
	settings, err := LoadProjectSettings(project, checkLocation, "")
	if err != nil {
		return Project{}, config.Project{}, err
	}
	return project, settings, nil
}

func EnsureStateDir(project Project, dryRun bool, report *[]string) error {
	root := filepath.Dir(project.StateDir)
	for _, path := range []string{filepath.Dir(root), root} {
		if err := CheckOwnedDir(path, "project state registry"); err == nil {
			continue
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if !dryRun {
			if err := os.MkdirAll(path, 0700); err != nil {
				return err
			}
			if err := CheckOwnedDir(path, "project state registry"); err != nil {
				return err
			}
		}
	}
	if err := CheckOwnedDir(project.StateDir, "project state directory"); !errors.Is(err, os.ErrNotExist) {
		return err
	}
	return EnsurePrivateDir(project.StateDir, dryRun, report)
}
