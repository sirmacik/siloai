package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"siloai/core/internal/config"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
	"siloai/core/internal/trusted"
)

var authSkipDirs = strings.Fields(".cache cache .npm .local/share/Trash .git node_modules .venv __pycache__ tmp")
var authSidecars = []string{"-wal", "-shm", "-journal"}
var authCredentialNames = append(slices.Clone(trusted.LoginFileNames), strings.Fields("mcp-auth.json api-key oauth_creds.json google_accounts.json hosts.yml .env .netrc .npmrc id_rsa id_ed25519 antigravity-oauth-token plugin-secrets.json credential-user-scope secrets.json token.json tokens.json session.json")...)

func authWarn(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "silo auth: warning: "+format+"\n", args...)
}

func authRealDir(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.IsDir()
}

func authConfigPaths(home string) ([]string, error) {
	path := authConfigPath(home)
	path, err := primitives.ResolvePath(path, true)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	data, _, err := primitives.ReadFile(path, primitives.MaxFile)
	if err != nil {
		return nil, err
	}
	document, err := config.DecodeTOML(data)
	if err != nil {
		fmt.Fprintf(os.Stderr, "siloai: auth: %s is not valid TOML; leaving auth settings unchanged\n", path)
		return nil, nil
	}
	names, sections := []string{"defaults"}, []any{document["defaults"]}
	if agents, ok := document["agent"].(map[string]any); ok {
		for _, name := range slices.Sorted(maps.Keys(agents)) {
			names = append(names, "agent."+name)
			sections = append(sections, agents[name])
		}
	}
	var paths []string
	for i, body := range sections {
		section, ok := body.(map[string]any)
		if !ok {
			continue
		}
		value, ok := section["auth_paths"]
		if !ok {
			continue
		}
		var candidates []string
		invalid := fmt.Errorf("config.toml [%s].auth_paths must be a list of home-relative paths", names[i])
		switch items := value.(type) {
		case string:
			for _, item := range strings.Split(items, ",") {
				if trimmed := strings.TrimSpace(item); trimmed != "" {
					candidates = append(candidates, trimmed)
				}
			}
		case []any:
			for _, item := range items {
				text, ok := item.(string)
				if !ok {
					return nil, invalid
				}
				candidates = append(candidates, text)
			}
		default:
			return nil, invalid
		}
		for _, candidate := range candidates {
			relative := strings.TrimPrefix(candidate, "~/")
			if !primitives.NormalizedRelative(relative) {
				authWarn("config.toml [%s].auth_paths: auth path '%s' must be a normalized path relative to ~; ignored", names[i], candidate)
				continue
			}
			paths = append(paths, relative)
		}
	}
	return paths, nil
}

func openAuthSource(path string) (*os.File, os.FileInfo, error) {
	parent, err := primitives.Directory(filepath.Dir(path), false, false)
	if err != nil {
		return nil, nil, err
	}
	defer parent.Close()
	file, stat, err := primitives.OpenRegular(parent, filepath.Base(path), os.O_RDONLY)
	if err != nil {
		return nil, nil, err
	}
	if stat.Size() > primitives.MaxFile {
		file.Close()
		return nil, nil, fmt.Errorf("source %s exceeds the %d-byte limit", path, primitives.MaxFile)
	}
	return file, stat, nil
}

func safeAuthSource(path string) bool {
	file, _, err := openAuthSource(path)
	if err != nil {
		return false
	}
	file.Close()
	return true
}

func authSidecarName(name string) bool {
	for _, suffix := range authSidecars {
		if strings.HasSuffix(name, suffix) {
			return true
		}
	}
	return false
}

func walkAuthFiles(home, root string, credentials bool, accept func(string)) {
	if !authRealDir(filepath.Join(home, root)) {
		return
	}
	_ = filepath.WalkDir(filepath.Join(home, root), func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		rel, _ := filepath.Rel(home, path)
		name := entry.Name()
		if entry.IsDir() {
			if rel != root && (slices.Contains(authSkipDirs, name) || credentials &&
				(slices.Contains(authSkipDirs, rel) || strings.Count(rel, "/")-strings.Count(root, "/") > 3)) {
				return filepath.SkipDir
			}
			return nil
		}
		if slices.Contains(trusted.HistoryFileNames, name) || entry.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if credentials && slices.Contains(authCredentialNames, name) {
			if safeAuthSource(path) {
				accept(rel)
			} else {
				authWarn("skipping %s: not a single-link regular file within the size limit", path)
			}
		}
		if !credentials && !authSidecarName(name) && entry.Type().IsRegular() {
			accept(rel)
		}
		return nil
	})
}

func findAuthFiles(source authSilo, configPaths, extra, dirs []string) ([]string, error) {
	files := make(map[string]bool)
	for _, entry := range [][]string{trusted.AgentLoginFiles, configPaths, source.paths} {
		for _, rel := range entry {
			if safeAuthSource(filepath.Join(source.home, rel)) {
				files[rel] = true
			}
		}
	}
	if authRealDir(source.home) {
		var roots []string
		roots = append(roots, ".config")
		if !primitives.IsSymlink(filepath.Join(source.home, ".local")) {
			roots = append(roots, ".local/share", ".local/state")
		}
		entries, _ := os.ReadDir(source.home)
		for _, entry := range entries {
			name := entry.Name()
			if entry.IsDir() && strings.HasPrefix(name, ".") && name != ".config" && name != ".local" && !slices.Contains(authSkipDirs, name) {
				roots = append(roots, name)
			}
		}
		for _, root := range roots {
			walkAuthFiles(source.home, root, true, func(rel string) { files[rel] = true })
		}
	}
	for _, rel := range extra {
		if !primitives.NormalizedRelative(rel) {
			return nil, fmt.Errorf("invalid --path '%s'", rel)
		}
		if !safeAuthSource(filepath.Join(source.home, rel)) {
			return nil, fmt.Errorf("requested --path not found or unsafe in source: %s", rel)
		}
		files[rel] = true
	}
	for _, name := range dirs {
		if name == "" || name == "." || name == ".." || strings.Contains(name, "/") {
			return nil, fmt.Errorf("invalid agent dir name: %s", name)
		}
		match := false
		for _, root := range []string{".config/" + name, ".local/share/" + name, ".local/state/" + name, "." + name} {
			walkAuthFiles(source.home, root, false, func(rel string) {
				match = true
				files[rel] = true
			})
		}
		if !match {
			return nil, fmt.Errorf("no files found for --agent-dir '%s' in source", name)
		}
	}
	return slices.Sorted(maps.Keys(files)), nil
}

func addProjectHomes(root, state string, settings *config.Project, add func(authSilo)) {
	many := filepath.Join(state, projecthome.HomesDir)
	shared := filepath.Join(state, projecthome.HomeDir)
	if authRealDir(shared) {
		add(projectAuthSilo(root, shared, settings))
	}
	if authRealDir(many) {
		entries, _ := os.ReadDir(many)
		for _, entry := range entries {
			if entry.IsDir() && projecthome.CheckHomeName(entry.Name()) == nil {
				add(projectAuthSilo(root, filepath.Join(many, entry.Name()), settings))
			}
		}
	}
}

func scanAuthProject(root string, depth int, add func(authSilo)) {
	many := filepath.Join(root, projecthome.HomesDir)
	shared := filepath.Join(root, projecthome.HomeDir)
	if authRealDir(shared) || authRealDir(many) {
		project, err := projecthome.ProjectFor(root)
		if err != nil {
			projecthome.Warn(err.Error())
		} else if !project.Registered() {
			settings, _ := authTreeSettings(root)
			addProjectHomes(root, root, settings, add)
		}
	}
	if depth > 0 {
		entries, _ := os.ReadDir(root)
		for _, entry := range entries {
			if entry.IsDir() && !strings.HasPrefix(entry.Name(), ".") && !slices.Contains(authSkipDirs, entry.Name()) {
				scanAuthProject(filepath.Join(root, entry.Name()), depth-1, add)
			}
		}
	}
}

type authSource struct {
	silo  authSilo
	files []string
}

func discoverAuthSources(home string, scan []string, exclude string) ([]authSource, error) {
	paths, err := authConfigPaths(home)
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	var sources []authSource
	add := func(silo authSilo) {
		if !authRealDir(silo.home) {
			return
		}
		key, err := primitives.ResolvePath(silo.home, true)
		if err != nil || key == exclude || seen[key] {
			return
		}
		seen[key] = true
		files, err := findAuthFiles(silo, paths, nil, nil)
		if err == nil && len(files) > 0 {
			sources = append(sources, authSource{silo, files})
		}
	}
	root := authScopeRoot(home)
	if authRealDir(root) {
		entries, err := os.ReadDir(root)
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if entry.IsDir() && authScopeName.MatchString(entry.Name()) {
				add(scopedAuthSilo(filepath.Join(root, entry.Name())))
			}
		}
	}
	registered, err := projecthome.RegisteredProjects("", home)
	if err != nil {
		projecthome.Warn(fmt.Sprintf("skipping the project registry: %v", err))
	}
	for _, entry := range registered {
		project, err := projecthome.ProjectFor(entry.Project.Root)
		if err != nil {
			projecthome.Warn(err.Error())
			continue
		}
		if project != entry.Project || primitives.IsSymlink(project.StateDir) {
			continue
		}
		settings := entry.Settings
		addProjectHomes(entry.Project.Root, entry.Project.StateDir, &settings, add)
	}
	roots := slices.Clone(scan)
	if env := os.Getenv("SILOAI_AUTH_SCAN_ROOTS"); env != "" {
		roots = append(roots, filepath.SplitList(env)...)
	} else {
		for _, name := range []string{"Projects", "Projekty", "Documents", "src", "work"} {
			roots = append(roots, filepath.Join(home, name))
		}
	}
	for _, path := range roots {
		root := expandAuthHome(path, home)
		if root != "" && authRealDir(root) {
			scanAuthProject(root, 2, add)
		}
	}
	return sources, nil
}

func listAuthSources(home string, scan []string) error {
	sources, err := discoverAuthSources(home, scan, "")
	if err != nil {
		return err
	}
	for _, source := range sources {
		fmt.Printf("%s\t%s\n", source.silo.label, strings.Join(source.files, ", "))
	}
	if len(sources) == 0 {
		fmt.Println("no silos with detected auth files")
	}
	return nil
}

type authProvenance struct {
	ClonedAt   string   `json:"cloned_at"`
	ClonedFrom string   `json:"cloned_from"`
	Files      []string `json:"files"`
	Mode       string   `json:"mode"`
	State      string   `json:"state"`
	Version    int      `json:"version"`
}

func decodeAuthProvenance(path string, data []byte) (authProvenance, error) {
	record := authProvenance{State: "complete"}
	if err := json.Unmarshal(data, &record); err != nil {
		return record, fmt.Errorf("%s: not valid auth provenance JSON", path)
	}
	if record.Version != 1 || (record.Mode != "copy" && record.Mode != "host-refresh") || record.ClonedAt == "" || record.ClonedFrom == "" || record.Files == nil ||
		(record.State != "complete" && record.State != "in-progress") {
		return record, fmt.Errorf("%s: invalid auth provenance", path)
	}
	return record, nil
}

func describeAuthStatus(target authSilo) (string, error) {
	data, _, err := primitives.ReadFile(target.provenance, primitives.MaxFile)
	if errors.Is(err, os.ErrNotExist) && !primitives.IsSymlink(target.provenance) {
		return target.label + ": separate credentials (no cloned auth source)", nil
	}
	if err != nil {
		return "", err
	}
	record, err := decodeAuthProvenance(target.provenance, data)
	if err != nil {
		return "", err
	}
	if record.State == "in-progress" && record.Mode == "host-refresh" {
		return fmt.Sprintf("%s: in-progress refresh from the host home started at %s (%d files) did not finish; credentials may be partial — re-run silo auth refresh",
			target.label, record.ClonedAt, len(record.Files)), nil
	}
	if record.State == "in-progress" {
		return fmt.Sprintf("%s: in-progress clone from %s started at %s (%d files) did not finish; credentials may be partial — re-run silo auth clone",
			target.label, record.ClonedFrom, record.ClonedAt, len(record.Files)), nil
	}
	if record.Mode == "host-refresh" {
		return fmt.Sprintf("%s: refreshed from the host home at %s (%d files)", target.label, record.ClonedAt, len(record.Files)), nil
	}
	return fmt.Sprintf("%s: cloned from %s at %s (%d files)", target.label, record.ClonedFrom, record.ClonedAt, len(record.Files)), nil
}
