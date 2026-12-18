package homesnapshot

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

var registryFold = regexp.MustCompile(`[^a-z0-9._-]+`)

func RegisteredDirDefault(dirArg, cwd, hostHome string) (string, error) {
	if dirArg != "" {
		if strings.HasPrefix(dirArg, "~/") || dirArg == "~" {
			dirArg = filepath.Join(hostHome, strings.TrimPrefix(dirArg, "~"))
		}
		return primitives.ResolvePath(dirArg, true)
	}
	resolved, err := primitives.ResolvePath(cwd, true)
	if err != nil {
		return "", err
	}
	if primitives.GitRevParse(resolved, "--show-toplevel") != "" {
		return projecthome.GitRoot(resolved)
	}
	return resolved, nil
}

func RegistryName(directory string) string {
	folded := strings.Trim(registryFold.ReplaceAllString(strings.ToLower(filepath.Base(directory)), "-"), "-._")
	if len(folded) > 63 {
		folded = folded[:63]
	}
	if folded == "" {
		return "project"
	}
	return folded
}

func RegisterArguments(values []string) (string, string, error) {
	switch len(values) {
	case 0:
		return "", "", nil
	case 1:
		if strings.Contains(values[0], "/") || values[0] == "." || values[0] == ".." || values[0] == "~" {
			return "", values[0], nil
		}
		return values[0], "", nil
	case 2:
		return values[0], values[1], nil
	}
	return "", "", errors.New("usage: silo init --register [NAME] [DIR]")
}

func ScaffoldRegistered(workspace, org, distro string, gitRootWorkspace bool) (string, error) {
	text, err := Scaffold(org, distro)
	if err != nil {
		return "", err
	}
	var quoted bytes.Buffer
	encoder := json.NewEncoder(&quoted)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(workspace); err != nil {
		return "", err
	}
	lines := []string{
		"# Registered project (adr-015): this config applies to workspace_path and below; it is never mounted.",
		"workspace_path: " + strings.TrimSuffix(quoted.String(), "\n"),
	}
	if !gitRootWorkspace {
		lines = append(lines, "workspace: cwd             # workspace_path is not the root of a Git work tree")
	}
	return strings.Replace(text, "version: 1\n", "version: 1\n"+strings.Join(lines, "\n")+"\n", 1), nil
}

func privateMkdir(path string) (bool, error) {
	created := false
	if _, err := os.Lstat(path); errors.Is(err, os.ErrNotExist) {
		if err := os.Mkdir(path, 0700); err != nil {
			return false, err
		}
		if err := os.Chmod(path, 0700); err != nil {
			return false, err
		}
		created = true
	}
	return created, projecthome.CheckOwnedDir(path, "directory")
}

func lexists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

// WHY: registration keeps owner-controlled files outside the writable workspace.
func InitRegistered(here, name, dirArg, cwd, hostHome, org, distro, layer string) ([]string, error) {
	workspace, err := RegisteredDirDefault(dirArg, cwd, hostHome)
	if err != nil {
		return nil, err
	}
	if name == "" {
		name = RegistryName(workspace)
	}
	if !projecthome.NamePattern.MatchString(name) {
		return nil, fmt.Errorf("registry name '%s' must match [a-z0-9][a-z0-9._-]{0,62}", name)
	}
	registry, states := projecthome.RegistryRoot(), projecthome.StateRoot()
	siloDir, stateDir := filepath.Join(registry, name), filepath.Join(states, name)
	workspace, err = projecthome.ResolveWorkspacePath(workspace, hostHome, siloDir, stateDir, "--register")
	if err != nil {
		return nil, err
	}
	if err := projecthome.CheckTreeLocation(workspace); err != nil {
		return nil, err
	}
	if lexists(siloDir) {
		return nil, fmt.Errorf("%s already exists; edit %s instead", siloDir, filepath.Join(siloDir, projecthome.ConfigName))
	}
	if lexists(stateDir) {
		return nil, fmt.Errorf("%s already exists; remove it or choose another name", stateDir)
	}
	existing, ok, err := projecthome.Locate(workspace, hostHome)
	if err != nil {
		return nil, err
	}
	if ok && existing.Root == workspace {
		return nil, fmt.Errorf("%s is already claimed by %s; a second config for the same directory would be ambiguous", workspace, existing.Describe())
	}
	if org != "" {
		if _, err := CheckOrg(org); err != nil {
			return nil, err
		}
	}
	if _, err := TemplateBytes(here, org, layer); err != nil {
		return nil, err
	}
	inGitRoot := false
	if primitives.GitRevParse(workspace, "--show-toplevel") != "" {
		root, err := projecthome.GitRoot(workspace)
		inGitRoot = err == nil && root == workspace
	}
	text, err := ScaffoldRegistered(workspace, org, distro, inGitRoot)
	if err != nil {
		return nil, err
	}
	project := projecthome.Project{Root: workspace, SiloDir: siloDir, StateDir: stateDir, Name: name}
	if err := projecthome.EnsureStateDir(project, true, nil); err != nil {
		return nil, err
	}
	var created []string
	if err := os.MkdirAll(filepath.Dir(filepath.Dir(registry)), 0700); err != nil {
		return nil, err
	}
	for _, path := range []string{filepath.Dir(registry), registry, siloDir} {
		made, err := privateMkdir(path)
		if err != nil {
			return nil, err
		}
		if made {
			created = append(created, path)
		}
	}
	cfgPath := filepath.Join(siloDir, projecthome.ConfigName)
	wrote, err := primitives.CreateNew(cfgPath, []byte(text), 0600)
	if err != nil {
		return nil, err
	}
	if !wrote {
		return nil, fmt.Errorf("%s already exists; edit it instead", cfgPath)
	}
	created = append(created, cfgPath)
	cf, err := addContainerfile(here, siloDir, org, layer)
	if err != nil {
		return nil, err
	}
	created = append(created, cf)
	if err := projecthome.EnsureStateDir(project, false, nil); err != nil {
		return nil, err
	}
	if err := checkHome(project.Shared(), true); err != nil {
		return nil, err
	}
	return append(created, stateDir, project.Shared()), nil
}
