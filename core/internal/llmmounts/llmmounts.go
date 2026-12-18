package llmmounts

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"

	"siloai/core/internal/config"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

const (
	Target   = "/home/dev/.config/llm"
	KeyName  = "keys.json"
	RootsKey = "llm_roots"
)

var (
	ConfigFiles = []string{
		"default_model.txt",
		"default_embedding_model.txt",
		"aliases.json",
		"model_options.json",
		"extra-openai-models.yaml",
		"mistral_models.json",
		"logs-off",
	}
	DefaultRoots = []string{"~/dotfiles-common", "~/dotfiles-prv"}
)

func ConfiguredRoots(configPath string) ([]string, error) {
	data, _, err := primitives.ReadFile(configPath, primitives.MaxFile)
	if errors.Is(err, os.ErrNotExist) {
		return append([]string(nil), DefaultRoots...), nil
	}
	if err != nil {
		return nil, err
	}
	document, err := config.DecodeTOML(data)
	if err != nil {
		if strings.Contains(string(data), RootsKey) {
			return nil, fmt.Errorf("%s: cannot read %s: %w", configPath, RootsKey, err)
		}
		return append([]string(nil), DefaultRoots...), nil
	}
	defaultsRaw, ok := document["defaults"]
	if !ok {
		return append([]string(nil), DefaultRoots...), nil
	}
	defaults, ok := defaultsRaw.(map[string]any)
	if !ok {
		return append([]string(nil), DefaultRoots...), nil
	}
	rootsRaw, ok := defaults[RootsKey]
	if !ok {
		return append([]string(nil), DefaultRoots...), nil
	}
	items, ok := rootsRaw.([]any)
	if !ok {
		return nil, fmt.Errorf("%s: [defaults].%s must be a list of non-empty strings", configPath, RootsKey)
	}
	roots := make([]string, 0, len(items))
	for _, item := range items {
		s, ok := item.(string)
		if !ok || s == "" {
			return nil, fmt.Errorf("%s: [defaults].%s must be a list of non-empty strings", configPath, RootsKey)
		}
		roots = append(roots, s)
	}
	return roots, nil
}

func normalizeRootValue(value string) (string, error) {
	if value == "" {
		return "", fmt.Errorf("snapshot.roots entries must be non-empty strings")
	}
	trimmed := strings.TrimRight(value, "/")
	if trimmed == "~" || trimmed == "$HOME" || trimmed == "${HOME}" {
		return "~/", nil
	}
	if strings.HasPrefix(value, "/") {
		clean := filepath.Clean(trimmed)
		if clean == "" {
			clean = "/"
		}
		if clean != trimmed || strings.Contains(clean, "..") {
			return "", fmt.Errorf("snapshot.roots entry '%s' must be a normalized path", value)
		}
		return clean, nil
	}
	v := value
	for _, prefix := range []string{"~/", "$HOME/", "${HOME}/"} {
		if strings.HasPrefix(v, prefix) {
			v = v[len(prefix):]
			break
		}
	}
	v = strings.TrimRight(v, "/")
	if !primitives.NormalizedRelative(v) || v == "." || v == ".." {
		return "", fmt.Errorf("snapshot.roots entry '%s' must be a normalized path inside ~", value)
	}
	return "~/" + v, nil
}

type fileID struct {
	dev uint64
	ino uint64
}

func identity(path string) (fileID, bool) {
	info, err := os.Stat(path)
	if err != nil {
		return fileID{}, false
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok {
		return fileID{}, false
	}
	return fileID{dev: uint64(st.Dev), ino: uint64(st.Ino)}, true
}

func privateTargets(root, key string) map[string]struct{} {
	targets := map[string]struct{}{}
	if resolved, err := primitives.ResolvePath(key, false); err == nil {
		targets[resolved] = struct{}{}
	} else {
		targets[key] = struct{}{}
	}
	entries, err := os.ReadDir(root)
	if err != nil {
		return targets
	}
	for _, entry := range entries {
		name := entry.Name()
		if trusted.SnapshotDenied(".config/llm/" + name) {
			p := filepath.Join(root, name)
			if resolved, err := primitives.ResolvePath(p, false); err == nil {
				targets[resolved] = struct{}{}
			} else {
				targets[p] = struct{}{}
			}
		}
	}
	return targets
}

func sourceFor(path, root string, roots []string, hostHome string) (string, error) {
	rel, err := filepath.Rel(root, path)
	if err != nil {
		return "", err
	}
	relSlash := filepath.ToSlash(rel)
	resolved, err := primitives.ResolvePath(path, true)
	if err == nil && resolved == path {
		info, err := os.Stat(path)
		if err != nil || !info.Mode().IsRegular() || info.Sys().(*syscall.Stat_t).Nlink != 1 {
			return "", errors.New("selected llm files must be regular files without hard links")
		}
		return path, nil
	}
	if filepath.Base(path) == KeyName {
		return "", errors.New("llm keys.json must not be a symlink")
	}
	out, reason := trusted.ResolveSource(path, ".config/llm/"+relSlash, roots, hostHome, "")
	if reason != "" {
		rootsDesc := "none"
		if len(roots) > 0 {
			rootsDesc = strings.Join(roots, ", ")
		}
		return "", fmt.Errorf("llm file %s refused: %s (%s: %s)", relSlash, reason, RootsKey, rootsDesc)
	}
	return out, nil
}

func Plan(home, policy string, mounts, roots []string) ([]string, error) {
	if policy != "ro" && policy != "rw" && policy != "none" {
		return nil, errors.New("invalid llm credential policy")
	}
	hostHome, err := primitives.ResolvePath(home, false)
	if err != nil {
		return nil, err
	}
	literal := filepath.Join(hostHome, ".config", "llm")
	root, err := primitives.ResolvePath(literal, false)
	if err != nil {
		return nil, err
	}
	linked := root != literal
	key := filepath.Join(root, KeyName)
	private := privateTargets(root, key)

	for _, source := range mounts {
		parts := strings.Split(source, ":")
		resolved, err := primitives.ResolvePath(parts[0], false)
		if err != nil {
			return nil, err
		}
		if len(parts) > 1 {
			dest := parts[1]
			if primitives.Contains(dest, Target) || primitives.Contains(Target, dest) {
				return nil, errors.New("a mount shadows the managed llm destination")
			}
		}
		if primitives.Contains(resolved, root) || primitives.Contains(root, resolved) {
			return nil, errors.New("a workspace or shared mount overlaps llm private data; select a narrower workspace or remove that mount")
		}
		for t := range private {
			if primitives.Contains(resolved, t) || primitives.Contains(t, resolved) {
				return nil, errors.New("a workspace or shared mount overlaps llm private data; select a narrower workspace or remove that mount")
			}
		}
	}

	rootInfo, err := os.Stat(root)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	if !rootInfo.IsDir() {
		return nil, errors.New("llm configuration must be a directory")
	}

	normRoots := make([]string, 0, len(roots))
	for _, r := range roots {
		nr, err := normalizeRootValue(r)
		if err != nil {
			return nil, err
		}
		normRoots = append(normRoots, nr)
	}
	approved, _, err := trusted.ResolveRoots(normRoots, hostHome, "")
	if err != nil {
		return nil, err
	}
	if linked {
		ok := false
		for _, r := range approved {
			if primitives.Contains(r, root) {
				ok = true
				break
			}
		}
		if !ok {
			desc := "none"
			if len(approved) > 0 {
				desc = strings.Join(approved, ", ")
			}
			return nil, fmt.Errorf("~/.config/llm links to %s, outside the approved %s (%s); add its root to [defaults] %s in config.toml",
				root, RootsKey, desc, RootsKey)
		}
	}

	type selection struct {
		path string
		mode string
	}
	var selected []selection
	for _, name := range ConfigFiles {
		selected = append(selected, selection{path: filepath.Join(root, name), mode: "ro"})
	}
	templates := filepath.Join(root, "templates")
	if tInfo, err := os.Lstat(templates); err == nil && tInfo.Mode()&os.ModeSymlink != 0 {
		tResolved, err := primitives.ResolvePath(templates, true)
		inside := false
		if err == nil {
			for _, r := range approved {
				if primitives.Contains(r, tResolved) {
					inside = true
					break
				}
			}
		}
		if !inside {
			return nil, fmt.Errorf("llm templates link resolves outside the approved %s", RootsKey)
		}
	}
	if tInfo, err := os.Stat(templates); err == nil {
		if !tInfo.IsDir() {
			return nil, errors.New("llm templates must be a directory")
		}
		entries, err := os.ReadDir(templates)
		if err != nil {
			return nil, err
		}
		var yamlFiles []string
		for _, entry := range entries {
			if strings.HasSuffix(entry.Name(), ".yaml") {
				yamlFiles = append(yamlFiles, filepath.Join(templates, entry.Name()))
			}
		}
		sort.Strings(yamlFiles)
		for _, p := range yamlFiles {
			selected = append(selected, selection{path: p, mode: "ro"})
		}
	}

	if policy != "none" {
		if linked {
			if _, err := os.Lstat(key); err == nil {
				return nil, errors.New("llm keys.json must not be a symlink or inside a linked ~/.config/llm")
			}
		}
		selected = append(selected, selection{path: key, mode: policy})
	}

	privateIDs := map[fileID]struct{}{}
	for t := range private {
		if id, ok := identity(t); ok {
			privateIDs[id] = struct{}{}
		}
	}

	var result []string
	for _, item := range selected {
		if _, err := os.Stat(item.path); err != nil {
			continue
		}
		src, err := sourceFor(item.path, root, approved, hostHome)
		if err != nil {
			return nil, err
		}
		if item.path != key {
			if id, ok := identity(src); ok {
				if _, aliases := privateIDs[id]; aliases {
					rel, _ := filepath.Rel(root, item.path)
					return nil, fmt.Errorf("llm file %s aliases llm keys or history; refusing to mount it", filepath.ToSlash(rel))
				}
			}
		}
		if strings.ContainsAny(src+item.path, ":\n\r") {
			return nil, errors.New("llm mount path contains unsupported separators")
		}
		rel, err := filepath.Rel(root, item.path)
		if err != nil {
			return nil, err
		}
		result = append(result, fmt.Sprintf("%s:%s/%s:%s", src, Target, filepath.ToSlash(rel), item.mode))
	}
	return result, nil
}
