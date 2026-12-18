package projectimage

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"text/tabwriter"

	"siloai/core/internal/ociruntime"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

const (
	StatusBuilt    = "built"
	StatusNotBuilt = "not-built"
	StatusUnknown  = "unknown"
	StatusNone     = "-"
)

type ListOptions struct {
	Home    string
	LibDir  string
	Runtime string
}

type RuntimeInfo struct {
	Name      string `json:"name"`
	Available bool   `json:"available"`
}

type ProjectEntry struct {
	Name          string `json:"name"`
	Image         string `json:"image"`
	Distro        string `json:"distro"`
	Built         string `json:"built"`
	WorkspacePath string `json:"workspace_path"`
	Status        string `json:"status"`
	Error         string `json:"error,omitempty"`
}

type StackEntry struct {
	Name    string   `json:"name"`
	Image   string   `json:"image"`
	Built   string   `json:"built"`
	Distro  string   `json:"distro"`
	File    string   `json:"file"`
	Shadows []string `json:"shadows"`
}

type Listing struct {
	Runtime       RuntimeInfo    `json:"runtime"`
	RegistryError string         `json:"registry_error,omitempty"`
	Projects      []ProjectEntry `json:"projects"`
	Stacks        []StackEntry   `json:"stacks"`
}

type imageProbe struct {
	runtime   string
	available bool
}

func newProbe(runtime string) imageProbe {
	p := imageProbe{runtime: runtime}
	switch filepath.Base(runtime) {
	case "podman", "docker":
		if _, err := exec.LookPath(runtime); err == nil {
			args := append(ociruntime.PodmanIsolationGlobals(runtime), "version")
			p.available = exec.Command(runtime, args...).Run() == nil
		}
	}
	return p
}

func (p imageProbe) lookup(image string) (string, string) {
	if !p.available {
		return StatusUnknown, ""
	}
	format := labelFormat(distroLabel)
	args := append(ociruntime.PodmanIsolationGlobals(p.runtime), "image", "inspect", "--format", format, image)
	output, err := exec.Command(p.runtime, args...).Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return StatusNotBuilt, ""
		}
		return StatusUnknown, ""
	}
	label := strings.TrimSpace(string(output))
	if label == "<no value>" {
		label = ""
	}
	return StatusBuilt, label
}

func registeredProject(name, root, hostHome string, probe imageProbe) ProjectEntry {
	entry := ProjectEntry{Name: name, Distro: StatusNone, Image: StatusNone, Built: StatusNone, WorkspacePath: StatusNone, Status: "ok"}
	project, settings, err := projecthome.LoadRegistered(name, root, hostHome)
	if err != nil {
		entry.Status, entry.Error = "error", err.Error()
		return entry
	}
	entry.Distro, entry.WorkspacePath = settings.Distro, project.Root
	cf := filepath.Join(project.SiloDir, containerfile)
	switch info, err := os.Lstat(cf); {
	case err == nil && info.Mode().IsRegular():
		entry.Image = fmt.Sprintf("silo-%s-%s:latest", projecthome.ProjectName(project.Root, settings), projecthome.TreeID(project.Root))
	case settings.Image != "":
		entry.Image = settings.Image
	}
	if entry.Image != StatusNone {
		entry.Built, _ = probe.lookup(entry.Image)
	}
	return entry
}

func listProjects(hostHome string, probe imageProbe) ([]ProjectEntry, string) {
	projects := []ProjectEntry{}
	root := projecthome.RegistryRoot()
	if _, err := os.Lstat(root); errors.Is(err, os.ErrNotExist) {
		return projects, ""
	}
	if err := projecthome.CheckOwnedDir(root, "project registry"); err != nil {
		return projects, err.Error()
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return projects, err.Error()
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		projects = append(projects, registeredProject(entry.Name(), root, hostHome, probe))
	}
	slices.SortFunc(projects, func(a, b ProjectEntry) int { return strings.Compare(a.Name, b.Name) })
	return projects, ""
}

func listStacks(hostHome, libDir string, probe imageProbe) []StackEntry {
	byName := map[string]*StackEntry{}
	seenDirs := map[string]bool{}
	for _, dir := range stackDirs(hostHome, libDir) {
		resolved, err := primitives.ResolvePath(dir, true)
		if err != nil || seenDirs[resolved] {
			continue
		}
		seenDirs[resolved] = true
		files, err := os.ReadDir(resolved)
		if err != nil {
			continue
		}
		for _, file := range files {
			name, ok := strings.CutSuffix(file.Name(), ".Containerfile")
			if !ok || !projecthome.NamePattern.MatchString(name) {
				continue
			}
			path, err := primitives.ResolvePath(filepath.Join(resolved, file.Name()), true)
			if err != nil {
				continue
			}
			if info, err := os.Stat(path); err != nil || !info.Mode().IsRegular() {
				continue
			}
			if existing := byName[name]; existing != nil {
				if existing.File != path {
					existing.Shadows = append(existing.Shadows, path)
				}
				continue
			}
			image := "siloai-stack-" + name + ":latest"
			built, distro := probe.lookup(image)
			byName[name] = &StackEntry{Name: name, Image: image, Built: built, Distro: distro, File: path, Shadows: []string{}}
		}
	}
	stacks := make([]StackEntry, 0, len(byName))
	for _, stack := range byName {
		if stack.Distro == "" {
			stack.Distro = StatusNone
		}
		stacks = append(stacks, *stack)
	}
	slices.SortFunc(stacks, func(a, b StackEntry) int { return strings.Compare(a.Name, b.Name) })
	return stacks
}

func List(o ListOptions) Listing {
	probe := newProbe(o.Runtime)
	hostHome := o.Home
	if hostHome == "" {
		hostHome = projecthome.HostHomeDir()
	}
	listing := Listing{Runtime: RuntimeInfo{Name: o.Runtime, Available: probe.available}}
	listing.Projects, listing.RegistryError = listProjects(hostHome, probe)
	listing.Stacks = listStacks(hostHome, o.LibDir, probe)
	return listing
}

func (l Listing) WriteJSON(w io.Writer) error {
	encoder := json.NewEncoder(w)
	encoder.SetEscapeHTML(false)
	encoder.SetIndent("", "  ")
	return encoder.Encode(l)
}

func (l Listing) WriteTable(w io.Writer) error {
	runtimeState := "available"
	if !l.Runtime.Available {
		runtimeState = "unavailable (built status is unknown)"
	}
	fmt.Fprintf(w, "Runtime: %s, %s\n\nRegistered projects\n", l.Runtime.Name, runtimeState)
	if l.RegistryError != "" {
		fmt.Fprintf(w, "  ! project registry: %s\n", l.RegistryError)
	}
	if len(l.Projects) == 0 && l.RegistryError == "" {
		fmt.Fprintln(w, "  (none)")
	}
	table := tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	if len(l.Projects) > 0 {
		fmt.Fprintln(table, "  NAME\tIMAGE\tDISTRO\tBUILT\tWORKSPACE")
	}
	var problems []string
	for _, p := range l.Projects {
		distro := p.Distro
		built := p.Built
		if p.Status != "ok" {
			built = "error"
			problems = append(problems, fmt.Sprintf("  ! %s: %s", p.Name, p.Error))
		}
		fmt.Fprintf(table, "  %s\t%s\t%s\t%s\t%s\n", p.Name, p.Image, distro, built, p.WorkspacePath)
	}
	if err := table.Flush(); err != nil {
		return err
	}
	for _, problem := range problems {
		fmt.Fprintln(w, problem)
	}
	fmt.Fprintln(w, "\nStacks")
	if len(l.Stacks) == 0 {
		fmt.Fprintln(w, "  (none)")
		return nil
	}
	table = tabwriter.NewWriter(w, 0, 0, 2, ' ', 0)
	fmt.Fprintln(table, "  NAME\tIMAGE\tBUILT\tDISTRO\tSOURCE")
	for _, s := range l.Stacks {
		source := s.File
		if len(s.Shadows) > 0 {
			source += " (overrides " + strings.Join(s.Shadows, ", ") + ")"
		}
		fmt.Fprintf(table, "  %s\t%s\t%s\t%s\t%s\n", s.Name, s.Image, s.Built, s.Distro, source)
	}
	return table.Flush()
}
