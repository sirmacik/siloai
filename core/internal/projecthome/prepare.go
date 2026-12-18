package projecthome

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"regexp"
	"strings"

	"siloai/core/internal/config"
	"siloai/core/internal/pisource"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

const (
	MaxOverlayEntries  = 10000
	CodexConfig        = ".codex/config.toml"
	CodexStoreLine     = "cli_auth_credentials_store = \"file\"\n"
	CodexStoreKey      = "cli_auth_credentials_store"
	PiSeed             = "pi-seed.json"
	PiSeedState        = "pi-seed.applied"
	PiSeedStates       = "pi-seed-applied"
	PiSeedStateVersion = 2
	PiSettings         = ".pi/agent/settings.json"
)

var (
	xdgDirs       = []string{".config", ".local/share", ".local/state", ".cache"}
	piManagedKeys = []string{"acp", "powerline"}
	npmVerPattern = regexp.MustCompile(`@[^@/]+$`)
	schemePattern = regexp.MustCompile(`^[a-z]+:`)
)

func EnsurePrivateDir(dirPath string, dryRun bool, report *[]string) error {
	if primitives.IsSymlink(dirPath) {
		return fmt.Errorf("%s must be a real directory, not a symlink", dirPath)
	}
	_, err := os.Stat(dirPath)
	exists := err == nil
	if !exists {
		if !os.IsNotExist(err) {
			return err
		}
		if report != nil {
			if dryRun {
				*report = append(*report, "would create "+dirPath)
			} else {
				*report = append(*report, "created "+dirPath)
			}
		}
		if !dryRun {
			if err := os.Mkdir(dirPath, 0700); err != nil {
				return err
			}
			if err := os.Chmod(dirPath, 0700); err != nil {
				return err
			}
		}
		exists = !dryRun
	}
	if exists {
		return primitives.CheckPrivate(dirPath)
	}
	return nil
}

func targetExists(target string) bool {
	parent, err := primitives.Directory(filepath.Dir(target), false, false)
	if err != nil {
		return false
	}
	defer parent.Close()
	_, err = parent.Lstat(filepath.Base(target))
	return err == nil
}

type OverlayAction struct {
	Action string
	Source string
	Target string
}

func Overlay(tree, home string, dryRun, inherit bool) ([]OverlayAction, error) {
	var actions []OverlayAction
	seen := map[string]struct{}{}
	type stackFrame struct {
		dir    string
		relDir string
	}
	for _, sourceHome := range AncestorHomes(tree, inherit) {
		count := 0
		stack := []stackFrame{{dir: sourceHome, relDir: ""}}
		for len(stack) > 0 {
			frame := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			entries, err := os.ReadDir(frame.dir)
			if err != nil {
				continue
			}
			var subdirs []stackFrame
			for _, entry := range entries {
				name := entry.Name()
				rel := name
				if frame.relDir != "" {
					rel = frame.relDir + "/" + name
				}
				entryPath := filepath.Join(frame.dir, name)
				if entry.Type()&os.ModeSymlink != 0 {
					info, err := os.Stat(entryPath)
					if err == nil && info.IsDir() {
						continue
					}
					count++
					if count > MaxOverlayEntries {
						return nil, fmt.Errorf("ancestor home %s exceeds %d files", sourceHome, MaxOverlayEntries)
					}
					target := filepath.Join(home, filepath.FromSlash(rel))
					if _, ok := seen[rel]; ok {
						continue
					}
					if trusted.OverlayDenied(rel) {
						actions = append(actions, OverlayAction{Action: "deny", Source: entryPath, Target: target})
					}
					continue
				}
				if entry.IsDir() {
					if trusted.OverlayDenied(rel) {
						if dryRun {
							actions = append(actions, OverlayAction{Action: "deny", Source: entryPath, Target: filepath.Join(home, filepath.FromSlash(rel))})
						}
						continue
					}
					subdirs = append(subdirs, stackFrame{dir: entryPath, relDir: rel})
					continue
				}
				count++
				if count > MaxOverlayEntries {
					return nil, fmt.Errorf("ancestor home %s exceeds %d files", sourceHome, MaxOverlayEntries)
				}
				target := filepath.Join(home, filepath.FromSlash(rel))
				if _, ok := seen[rel]; ok {
					continue
				}
				if trusted.OverlayDenied(rel) {
					actions = append(actions, OverlayAction{Action: "deny", Source: entryPath, Target: target})
					continue
				}
				if !entry.Type().IsRegular() {
					continue
				}
				seen[rel] = struct{}{}
				if targetExists(target) {
					actions = append(actions, OverlayAction{Action: "keep", Source: entryPath, Target: target})
					continue
				}
				if dryRun {
					actions = append(actions, OverlayAction{Action: "copy", Source: entryPath, Target: target})
					continue
				}
				content, info, err := primitives.ReadFile(entryPath, primitives.MaxFile)
				if err != nil {
					Warn(fmt.Sprintf("overlay skipped %s: %v", entryPath, err))
					continue
				}
				mode := os.FileMode(0600) | (info.Mode().Perm() & 0100)
				copied, err := primitives.CreateNew(target, content, mode)
				if err != nil {
					Warn(fmt.Sprintf("overlay skipped %s: %v", entryPath, err))
					continue
				}
				act := "keep"
				if copied {
					act = "copy"
				}
				actions = append(actions, OverlayAction{Action: act, Source: entryPath, Target: target})
			}
			for i := len(subdirs) - 1; i >= 0; i-- {
				stack = append(stack, subdirs[i])
			}
		}
	}
	return actions, nil
}

func EnsureCodexFileStore(home string, dryRun bool) (string, error) {
	target := filepath.Join(home, filepath.FromSlash(CodexConfig))
	if _, err := os.Lstat(target); os.IsNotExist(err) {
		if dryRun {
			return "create", nil
		}
		created, err := primitives.CreateNew(target, []byte(CodexStoreLine), 0600)
		if err != nil {
			return "", err
		}
		if created {
			return "create", nil
		}
		return "keep", nil
	}
	if primitives.IsSymlink(target) {
		Warn(fmt.Sprintf("%s is a symlink; leaving the Codex credential store unchanged", target))
		return "skip", nil
	}
	data, _, err := primitives.ReadFile(target, primitives.MaxFile)
	if err != nil {
		Warn(fmt.Sprintf("%s cannot be read (%v); leaving the Codex credential store unchanged", target, err))
		return "skip", nil
	}
	doc, err := config.DecodeTOML(data)
	if err != nil {
		Warn(fmt.Sprintf("%s is not valid TOML (%v); leaving the Codex credential store unchanged", target, err))
		return "skip", nil
	}
	if _, ok := doc[CodexStoreKey]; ok {
		return "keep", nil
	}
	if !dryRun {
		if err := primitives.AtomicWrite(target, append([]byte(CodexStoreLine), data...), 0600, false); err != nil {
			return "", err
		}
	}
	return "update", nil
}

func PiPackageSource(entry any) (string, bool) {
	switch v := entry.(type) {
	case string:
		return v, true
	case map[string]any:
		if s, ok := v["source"].(string); ok {
			return s, true
		}
	}
	return "", false
}

func checkPiPackages(entries []any, where string) error {
	for _, entry := range entries {
		if _, ok := PiPackageSource(entry); !ok {
			return fmt.Errorf("%s: package entry %v is neither a string nor an object with a string \"source\"", where, entry)
		}
	}
	return nil
}

func PiPackageIdentity(entry any, home string) (string, bool) {
	source, ok := PiPackageSource(entry)
	if !ok {
		return "", false
	}
	if strings.HasPrefix(source, "npm:") {
		return npmVerPattern.ReplaceAllString(source, ""), true
	}
	if ident, _, _, ok := pisource.Parse(source); ok {
		return ident, true
	}
	if schemePattern.MatchString(source) {
		return source, true
	}
	var p string
	if strings.HasPrefix(source, "~/") {
		p = home + "/" + source[2:]
	} else if strings.HasPrefix(source, "/") {
		p = source
	} else {
		p = home + "/.pi/agent/" + source
	}
	var parts []string
	for _, part := range strings.Split(p, "/") {
		switch part {
		case "..":
			if len(parts) > 0 {
				parts = parts[:len(parts)-1]
			}
		case "", ".":
		default:
			parts = append(parts, part)
		}
	}
	return "/" + strings.Join(parts, "/"), true
}

func deepMerge(base, override any) any {
	bMap, bOK := base.(map[string]any)
	oMap, oOK := override.(map[string]any)
	if !bOK || !oOK {
		return override
	}
	merged := make(map[string]any, len(bMap))
	for k, v := range bMap {
		merged[k] = v
	}
	for k, v := range oMap {
		if existing, ok := bMap[k]; ok {
			merged[k] = deepMerge(existing, v)
		} else {
			merged[k] = v
		}
	}
	return merged
}

func MergePiSettings(current, seed map[string]any, previous []any) map[string]any {
	managed, _ := seed["settings"].(map[string]any)
	managedPackages, _ := managed["packages"].([]any)
	replaces, _ := seed["replaces"].([]any)

	owned := map[string]struct{}{}
	for _, p := range append(append([]any(nil), managedPackages...), replaces...) {
		if ident, ok := PiPackageIdentity(p, GuestHome); ok {
			owned[ident] = struct{}{}
		}
	}
	retired := map[string][]any{}
	for _, entry := range previous {
		if ident, ok := PiPackageIdentity(entry, GuestHome); ok {
			retired[ident] = append(retired[ident], entry)
		}
	}
	existing, _ := current["packages"].([]any)
	var kept []any
	seen := map[string]struct{}{}
	for _, entry := range existing {
		ident, ok := PiPackageIdentity(entry, GuestHome)
		if ok {
			if _, isOwned := owned[ident]; isOwned {
				continue
			}
			if _, isSeen := seen[ident]; isSeen {
				continue
			}
			isRetired := false
			for _, prevEntry := range retired[ident] {
				if reflect.DeepEqual(entry, prevEntry) {
					isRetired = true
					break
				}
			}
			if isRetired {
				continue
			}
			seen[ident] = struct{}{}
		}
		kept = append(kept, entry)
	}
	merged := make(map[string]any, len(current)+3)
	for k, v := range current {
		merged[k] = v
	}
	pkgs := make([]any, 0, len(kept)+len(managedPackages))
	pkgs = append(pkgs, kept...)
	pkgs = append(pkgs, managedPackages...)
	merged["packages"] = pkgs
	for _, key := range piManagedKeys {
		if val, ok := managed[key]; ok {
			base, ok := current[key].(map[string]any)
			if !ok {
				base = map[string]any{}
			}
			merged[key] = deepMerge(base, val)
		}
	}
	return merged
}

func piSeedStatePath(tree, home string) (string, error) {
	project, err := ProjectFor(tree)
	if err != nil {
		return "", err
	}
	if home == project.Shared() {
		return filepath.Join(project.SiloDir, PiSeedState), nil
	}
	return filepath.Join(project.SiloDir, PiSeedStates, filepath.Base(home)), nil
}

func loadPiSeed(seedPath string) (map[string]any, string, error) {
	content, _, err := primitives.ReadFile(seedPath, config.MaxYAML)
	if err != nil {
		return nil, "", err
	}
	var seed map[string]any
	if err := json.Unmarshal(content, &seed); err != nil {
		return nil, "", fmt.Errorf("%s: invalid pi seed (rerun: silo build)", seedPath)
	}
	ver, verOK := seed["version"].(float64)
	settings, setOK := seed["settings"].(map[string]any)
	pkgs, pkgOK := []any(nil), false
	if setOK {
		pkgs, pkgOK = settings["packages"].([]any)
	}
	replaces := []any{}
	if rawRep, exists := seed["replaces"]; exists {
		rep, ok := rawRep.([]any)
		if !ok {
			return nil, "", fmt.Errorf("%s: invalid pi seed (rerun: silo build)", seedPath)
		}
		replaces = rep
	}
	if !verOK || ver != 1 || !setOK || !pkgOK {
		return nil, "", fmt.Errorf("%s: invalid pi seed (rerun: silo build)", seedPath)
	}
	combined := append(append([]any(nil), pkgs...), replaces...)
	if err := checkPiPackages(combined, seedPath); err != nil {
		return nil, "", fmt.Errorf("%w (rerun: silo build)", err)
	}
	sum := sha256.Sum256(content)
	return seed, fmt.Sprintf("%x", sum), nil
}

func readPiSeedState(statePath string) (string, []any) {
	info, err := os.Lstat(statePath)
	if err != nil || info.Mode()&os.ModeSymlink != 0 || !info.Mode().IsRegular() {
		return "", nil
	}
	content, _, err := primitives.ReadFile(statePath, config.MaxYAML)
	if err != nil {
		return "", nil
	}
	var state map[string]any
	if err := json.Unmarshal(content, &state); err != nil {
		return "", nil
	}
	ver, verOK := state["version"].(float64)
	dig, digOK := state["digest"].(string)
	managed, manOK := state["managed"].([]any)
	if !verOK || int(ver) != PiSeedStateVersion || !digOK || !manOK {
		return "", nil
	}
	var filtered []any
	for _, p := range managed {
		if _, ok := PiPackageSource(p); ok {
			filtered = append(filtered, p)
		}
	}
	return dig, filtered
}

func InvalidatePiSeedState(tree, home string) {
	p, err := piSeedStatePath(tree, home)
	if err != nil {
		return
	}
	if _, err := os.Lstat(p); err == nil {
		_ = os.Remove(p)
	}
}

func ApplyPiSeed(tree, home string, dryRun bool) (string, error) {
	project, err := ProjectFor(tree)
	if err != nil {
		return "", err
	}
	seedPath := filepath.Join(project.SiloDir, PiSeed)
	statePath, err := piSeedStatePath(tree, home)
	if err != nil {
		return "", err
	}

	var seed map[string]any
	digest := ""
	if info, err := os.Lstat(seedPath); err == nil && info.Mode()&os.ModeSymlink == 0 && info.Mode().IsRegular() {
		var err error
		seed, digest, err = loadPiSeed(seedPath)
		if err != nil {
			return "", err
		}
	} else {
		if _, err := os.Lstat(statePath); err != nil {
			return "", nil
		}
	}

	target := filepath.Join(home, filepath.FromSlash(PiSettings))
	if primitives.IsSymlink(target) {
		Warn(fmt.Sprintf("%s is a symlink; leaving the pi settings unchanged", target))
		return "skip", nil
	}
	appliedDigest, previous := readPiSeedState(statePath)
	_, err = os.Stat(target)
	exists := err == nil
	if seed != nil && exists && appliedDigest == digest {
		return "keep", nil
	}
	if seed == nil && !(exists && len(previous) > 0) {
		if !dryRun {
			InvalidatePiSeedState(tree, home)
		}
		return "", nil
	}
	current := map[string]any{}
	mode := fs.FileMode(0600)
	var rawContent []byte
	if exists {
		var info os.FileInfo
		rawContent, info, err = primitives.ReadFile(target, primitives.MaxFile)
		if err != nil {
			Warn(fmt.Sprintf("%s cannot be read (%v); leaving the pi settings unchanged", target, err))
			return "skip", nil
		}
		mode = info.Mode().Perm()
		if err := json.Unmarshal(rawContent, &current); err != nil {
			Warn(fmt.Sprintf("%s is not valid JSON (%v); leaving the pi settings unchanged", target, err))
			return "skip", nil
		}
		if current == nil {
			Warn(fmt.Sprintf("%s is not a JSON object; leaving the pi settings unchanged", target))
			return "skip", nil
		}
	}
	if dryRun {
		if seed == nil {
			return "retire", nil
		}
		if exists {
			return "update", nil
		}
		return "create", nil
	}
	effectiveSeed := seed
	if effectiveSeed == nil {
		effectiveSeed = map[string]any{"settings": map[string]any{"packages": []any{}}}
	}
	merged := MergePiSettings(current, effectiveSeed, previous)
	if exists && !reflect.DeepEqual(merged, current) {
		bak := filepath.Join(filepath.Dir(target), "settings.json.bak")
		if err := primitives.AtomicWrite(bak, rawContent, 0600, false); err != nil {
			return "", err
		}
	}
	if !reflect.DeepEqual(merged, current) || !exists {
		encoded, err := json.MarshalIndent(merged, "", "  ")
		if err != nil {
			return "", err
		}
		encoded = append(encoded, '\n')
		if err := primitives.AtomicWrite(target, encoded, mode&0777, false); err != nil {
			return "", err
		}
	}
	if seed == nil {
		InvalidatePiSeedState(tree, home)
		return "retire", nil
	}
	managedPkgs := seed["settings"].(map[string]any)["packages"]
	state := map[string]any{
		"version": PiSeedStateVersion,
		"digest":  digest,
		"managed": managedPkgs,
	}
	stateBytes, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return "", err
	}
	stateBytes = append(stateBytes, '\n')
	if err := primitives.AtomicWrite(statePath, stateBytes, 0600, false); err != nil {
		return "", err
	}
	if exists {
		return "update", nil
	}
	return "create", nil
}

func Prepare(tree, home string, dryRun, inherit, seed bool) ([]string, error) {
	resolvedTree, err := primitives.ResolvePath(tree, true)
	if err != nil {
		return nil, err
	}
	if err := CheckTreeLocation(resolvedTree); err != nil {
		return nil, err
	}
	project, err := ProjectFor(resolvedTree)
	if err != nil {
		return nil, err
	}
	if home == "" {
		home = project.Shared()
	}
	if home != project.Shared() {
		if filepath.Dir(home) != project.Homes() {
			return nil, fmt.Errorf("%s is not %s or a home directly inside %s", home, project.Shared(), project.Homes())
		}
		if err := CheckHomeName(filepath.Base(home)); err != nil {
			return nil, err
		}
	}
	var report []string
	if project.Registered() {
		if err := EnsureStateDir(project, dryRun, &report); err != nil {
			return nil, err
		}
	}
	if filepath.Dir(home) == project.Homes() {
		if err := EnsurePrivateDir(filepath.Dir(home), dryRun, &report); err != nil {
			return nil, err
		}
	}
	_, err = os.Stat(home)
	created := os.IsNotExist(err)
	if err := EnsurePrivateDir(home, dryRun, &report); err != nil {
		return nil, err
	}
	if created && seed && home != project.Shared() {
		cfg, err := LoadProjectSettings(project, false, "")
		if err != nil {
			return nil, err
		}
		if cfg.Snapshot != nil {
			report = append(report, fmt.Sprintf("%s starts without the snapshot; run `silo home sync` to seed it", filepath.Base(home)))
		}
	}
	if !dryRun {
		for _, rel := range xdgDirs {
			root, err := primitives.Directory(filepath.Join(home, filepath.FromSlash(rel)), true, false)
			if err != nil {
				return nil, err
			}
			_ = root.Close()
		}
	}
	actions, err := Overlay(resolvedTree, home, dryRun, inherit)
	if err != nil {
		return nil, err
	}
	for _, a := range actions {
		verb := map[string]string{
			"copy": "copied",
			"keep": "keep existing",
			"deny": "deny-listed, not copied",
		}[a.Action]
		if a.Action == "copy" && dryRun {
			verb = "would copy"
		}
		report = append(report, fmt.Sprintf("overlay %s: %s -> %s", verb, a.Source, a.Target))
	}
	codex, err := EnsureCodexFileStore(home, dryRun)
	if err != nil {
		return nil, err
	}
	if codex == "create" || codex == "update" {
		verb := "set"
		if dryRun {
			verb = "would set"
		}
		report = append(report, fmt.Sprintf("%s cli_auth_credentials_store = \"file\" in %s", verb, filepath.Join(home, filepath.FromSlash(CodexConfig))))
	}
	pi, err := ApplyPiSeed(resolvedTree, home, dryRun)
	if err != nil {
		return nil, err
	}
	switch pi {
	case "create", "update":
		verb := "merged"
		if dryRun {
			verb = "would merge"
		}
		report = append(report, fmt.Sprintf("%s the baked pi baseline into %s", verb, filepath.Join(home, filepath.FromSlash(PiSettings))))
	case "retire":
		verb := "removed"
		if dryRun {
			verb = "would remove"
		}
		report = append(report, fmt.Sprintf("%s the retired pi baseline packages from %s", verb, filepath.Join(home, filepath.FromSlash(PiSettings))))
	}
	return report, nil
}
