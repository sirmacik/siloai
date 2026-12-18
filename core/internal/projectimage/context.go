package projectimage

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"siloai/core/internal/config"
	"siloai/core/internal/pisource"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
	"siloai/core/internal/trusted"
)

const (
	settingsHost    = "~/.config/pi-private/settings.json"
	settingsContext = "pi/pi-private/settings.json"
	installScript   = "silo-install-pi.sh"
	installTarget   = "bin/silo-install-pi"
	harnessHome     = "/opt/pi-acp-harness"
	piGitRoot       = "/opt/pi-agent/git"
	seedFile        = "pi-seed.json"
)

var (
	sources = []struct{ host, target string }{
		{".config/pi-private/settings.json", settingsContext},
		{".config/pi-private/models.json", "pi/pi-private/models.json"},
		{".config/pi-private/tinfoil-models.jq", "pi/pi-private/tinfoil-models.jq"},
		{".pi/agent/models.json", "pi/agent/models.json"},
		{".local/bin/setup-private-pi", "bin/setup-private-pi"},
		{".local/bin/sync-private-models", "bin/sync-private-models"},
		{".local/bin/sync-pi-tools", "bin/sync-pi-tools"},
		{".local/libexec/pi-private/pi-builtin-tools.ts", "pi/libexec/pi-private/pi-builtin-tools.ts"},
		{".local/bin/validate-agent-output", "bin/validate-agent-output"},
	}
	refUnsafe = regexp.MustCompile("[\\x00-\\x20\\x7f~^:?*\\[\\\\]")
)

type buildInfo struct {
	Base          string            `json:"base"`
	BaseImageArg  string            `json:"base_image_arg"`
	Distro        string            `json:"distro"`
	Files         map[string]string `json:"files"`
	Image         string            `json:"image"`
	Name          string            `json:"name"`
	HarnessCommit string            `json:"pi_acp_harness_commit"`
	HarnessSource string            `json:"pi_acp_harness_source"`
	LocalPackage  string            `json:"pi_local_package"`
	Stacks        []Stack           `json:"stacks"`
	StageImages   []string          `json:"stage_images"`
	TreeID        string            `json:"tree_id"`
	Version       int               `json:"version"`
}

type description struct {
	tree    string
	context string
	image   string
	info    buildInfo
	seed    *jsonObject
	notes   []string
}

func digest(data []byte) string { return fmt.Sprintf("%x", sha256.Sum256(data)) }

func contextWrite(root, name string, data []byte, mode os.FileMode) error {
	file := filepath.Join(root, name)
	parent, err := primitives.Directory(filepath.Dir(file), true, false)
	if err != nil {
		return err
	}
	defer parent.Close()
	return primitives.AtomicWriteAt(parent, filepath.Base(file), data, mode)
}

func (d *description) writeInput(relative string, data []byte, mode os.FileMode) error {
	if err := contextWrite(d.context, relative, data, mode); err != nil {
		return err
	}
	d.info.Files[relative] = digest(data)
	return nil
}

func (d *description) copyInputs(hostHome string, roots []string, organization bool) (*jsonObject, error) {
	var baseline *jsonObject
	for _, input := range sources {
		relative, target := input.host, input.target
		if organization && (strings.HasPrefix(target, "pi/") || target == "bin/setup-private-pi" || target == "bin/sync-private-models" || target == "bin/sync-pi-tools") {
			continue
		}
		host := filepath.Join(hostHome, relative)
		if _, err := os.Lstat(host); os.IsNotExist(err) {
			d.notes = append(d.notes, fmt.Sprintf("missing ~/%s (not in the image)", relative))
			continue
		}
		resolved, reason := trusted.ResolveSource(host, relative, roots, hostHome, d.tree)
		if reason != "" {
			if organization {
				d.notes = append(d.notes, fmt.Sprintf("~/%s: %s; not in the organisation image", relative, reason))
				continue
			}
			return nil, fmt.Errorf("~/%s: %s (snapshot.roots in silo.yaml approve source roots)", relative, reason)
		}
		content, info, err := primitives.ReadFile(resolved, primitives.MaxFile)
		if err != nil {
			return nil, err
		}
		if hits := secretFindings(content); len(hits) > 0 {
			return nil, fmt.Errorf("~/%s matches a token pattern (%s); refusing to bake it", relative, strings.Join(hits, ", "))
		}
		if strings.HasSuffix(relative, ".json") {
			document, err := decodeJSON(content)
			if err != nil {
				return nil, fmt.Errorf("~/%s is not valid JSON: %w", relative, err)
			}
			if fields := jsonSecretFields(document, ""); len(fields) > 0 {
				return nil, fmt.Errorf("~/%s holds literal credentials in %s; use an environment variable reference instead", relative, strings.Join(fields, ", "))
			}
			if target == settingsContext {
				baseline, _ = document.(*jsonObject)
			}
		}
		mode := os.FileMode(0644)
		if info.Mode()&0111 != 0 {
			mode = 0755
		}
		if err := d.writeInput(target, content, mode); err != nil {
			return nil, err
		}
	}
	return baseline, nil
}

func supportedPin(ref string) bool {
	if ref == "@" || strings.Contains(ref, "..") || strings.Contains(ref, "@{") || strings.HasSuffix(ref, ".") || refUnsafe.MatchString(ref) {
		return false
	}
	for part := range strings.SplitSeq(ref, "/") {
		if part == "" || strings.HasPrefix(part, ".") || strings.HasSuffix(part, ".lock") {
			return false
		}
	}
	return true
}

func withSource(packageEntry any, source string) any {
	if object, ok := packageEntry.(*jsonObject); ok {
		override := object.clone()
		override.set("source", source)
		return override
	}
	return source
}

func (d *description) preparePi(baseline *jsonObject, harness, hostHome string) error {
	if _, ok := d.info.Files[settingsContext]; !ok {
		return nil
	}
	if _, ok := d.info.Files["bin/setup-private-pi"]; !ok {
		return errors.New("pi-private settings found but bin/setup-private-pi is missing on the host")
	}
	if baseline == nil {
		return fmt.Errorf("%s has no packages list", settingsHost)
	}
	packages, ok := baseline.values["packages"].([]any)
	if !ok {
		return fmt.Errorf("%s has no packages list", settingsHost)
	}
	specs := make([]string, len(packages))
	requiresStrings := false
	var local []string
	for i, entry := range packages {
		input := entry
		if packageObject, ok := entry.(*jsonObject); ok {
			requiresStrings = true
			input = packageObject.values
		}
		spec, ok := projecthome.PiPackageSource(input)
		if !ok {
			return fmt.Errorf("%s: package entry is neither a string nor an object with a string \"source\"", settingsHost)
		}
		specs[i] = spec
		if strings.HasPrefix(spec, "~/") {
			local = append(local, spec)
		}
	}
	if len(local) > 1 {
		return fmt.Errorf("pi-private lists %d local packages (%s); only one, the pi-acp-harness, can be baked", len(local), strings.Join(local, ", "))
	}
	replaces := []string{}
	seeded := []any{}
	gitPackages := []any{}
	seenIDs := map[string]string{}
	seenDirs := map[string]string{}
	for i, entry := range packages {
		spec := specs[i]
		identity, _ := projecthome.PiPackageIdentity(spec, projecthome.GuestHome)
		if previous, ok := seenIDs[identity]; ok {
			return fmt.Errorf("%s lists duplicate package '%s' (%q and %q); keep only one entry", settingsHost, identity, previous, spec)
		}
		seenIDs[identity] = spec
		gitKey, gitDir, ref, git := pisource.Parse(spec)
		switch {
		case strings.HasPrefix(spec, "~/"):
			relative := spec[2:]
			if relative == "" || strings.HasPrefix(relative, "/") || path.Clean(relative) == "." || slices.Contains(strings.Split(relative, "/"), "..") {
				return fmt.Errorf("pi-private package %s must be a path below ~", spec)
			}
			d.info.LocalPackage = path.Clean(relative)
			replaces = append(replaces, spec)
			seeded = append(seeded, withSource(entry, harnessHome))
		case git:
			if ref != "" && !supportedPin(ref) {
				return fmt.Errorf("%s: package %s pins %q, which is not a commit SHA or a branch, tag or remote-tracking ref name; relative revisions are not supported", settingsHost, spec, ref)
			}
			if previous, ok := seenDirs[gitDir]; ok {
				return fmt.Errorf("%s lists packages '%s' and '%s' that pi checks out to the same directory %s/%s; keep only one entry", settingsHost, previous, spec, piGitRoot, gitDir)
			}
			seenDirs[gitDir] = spec
			gitPackages = append(gitPackages, object(
				jsonField{"spec", spec}, jsonField{"key", gitKey}, jsonField{"dir", gitDir}, jsonField{"ref", ref},
			))
			replaces = append(replaces, spec)
			seeded = append(seeded, withSource(entry, piGitRoot+"/"+gitDir))
		case strings.HasPrefix(spec, "git:") || strings.HasPrefix(spec, "http://") || strings.HasPrefix(spec, "https://"):
			return fmt.Errorf("%s: package %s is not a git source pi can install", settingsHost, spec)
		case !strings.HasPrefix(spec, "npm:"):
			return fmt.Errorf("pi-private package %s is a local path; only %s can be baked", spec, harness)
		default:
			seeded = append(seeded, entry)
		}
	}
	if d.info.LocalPackage == "" {
		// WHY: an older seed built with build.pi_acp_harness left /opt/pi-acp-harness in homes; the slot is
		// empty now, so name it in replaces and the merge drops the stale entry (ticket-203).
		replaces = append(replaces, harnessHome)
	}
	if requiresStrings {
		baseline.set("packages", specs)
		if err := d.writeInput(settingsContext, prettyJSON(baseline), 0644); err != nil {
			return err
		}
	}
	if err := d.writeInput("pi/git-packages.json", prettyJSON(gitPackages), 0644); err != nil {
		return err
	}
	if d.info.LocalPackage != "" {
		archive, commit, err := harnessArchive(trusted.ExpandRoot(harness, hostHome))
		if err != nil {
			return err
		}
		d.info.HarnessCommit, d.info.HarnessSource = commit, harness
		if err := d.writeInput("pi/pi-acp-harness.tar", archive, 0644); err != nil {
			return err
		}
	}
	managed := object(jsonField{"packages", seeded})
	acpValue, hasACP := baseline.values["acp"]
	if hasACP {
		managed.set("acp", acpValue)
	}
	if powerline, ok := baseline.values["powerline"]; ok {
		managed.set("powerline", powerline)
	}
	acp, ok := acpValue.(*jsonObject)
	if !ok {
		acp = object()
	}
	agents, ok := acp.values["agents"].(*jsonObject)
	if !ok {
		agents = object()
	}
	if _, ok := agents.values["agy"]; !ok {
		agents.set("agy", object(
			jsonField{"name", "Antigravity (native ACP)"},
			jsonField{"command", "agy"},
			jsonField{"args", []string{"acp", "--dangerously-skip-permissions"}},
		))
	}
	// WHY: vibe-acp is baked into every image, so the seed offers it like agy; a baseline entry wins. vibe-acp has no permission flag, so VIBE_DEFAULT_AGENT=auto-approve matches agy and codex.
	if _, ok := agents.values["vibe"]; !ok {
		agents.set("vibe", object(
			jsonField{"name", "Mistral Vibe ACP"},
			jsonField{"command", "vibe-acp"},
			jsonField{"args", []string{}},
			jsonField{"env", object(jsonField{"VIBE_DEFAULT_AGENT", "auto-approve"})},
		))
	}
	acp.set("agents", agents)
	managed.set("acp", acp)
	d.seed = object(jsonField{"version", 1}, jsonField{"settings", managed}, jsonField{"replaces", replaces})
	return contextWrite(d.context, "pi/seed.json", prettyJSON(d.seed), 0644)
}

func checkContext(root string) error {
	return filepath.WalkDir(root, func(file string, entry fs.DirEntry, err error) error {
		if err != nil || file == root {
			return err
		}
		if entry.IsDir() {
			return os.Chmod(file, 0755)
		}
		relative, err := filepath.Rel(root, file)
		if err != nil {
			return err
		}
		if credentialName(relative) || trusted.SnapshotDenied(relative) || !entry.Type().IsRegular() {
			return fmt.Errorf("build context check failed for %s", relative)
		}
		return nil
	})
}

func replaceContext(staging, final string) error {
	info, err := os.Lstat(final)
	if os.IsNotExist(err) {
		return os.Rename(staging, final)
	}
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return fmt.Errorf("%s must be a real directory", final)
	}
	backup, err := os.MkdirTemp(filepath.Dir(final), ".build-backup-")
	if err != nil {
		return err
	}
	defer os.Remove(backup)
	old := filepath.Join(backup, "build")
	if err := os.Rename(final, old); err != nil {
		return err
	}
	if err := os.Rename(staging, final); err != nil {
		return errors.Join(err, os.Rename(old, final))
	}
	return os.RemoveAll(old)
}

func prepareContext(tree string, settings config.Project, hostHome, libDir string) (description, error) {
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		return description{}, err
	}
	siloDir := project.SiloDir
	filename := filepath.Join(siloDir, containerfile)
	if info, err := os.Lstat(filename); err != nil || !info.Mode().IsRegular() {
		return description{}, fmt.Errorf("%s is missing (add it with: silo init --containerfile)", filename)
	}
	var approved []string
	if settings.Snapshot != nil {
		approved = settings.Snapshot.Roots
	}
	roots, _, err := trusted.ResolveRoots(approved, hostHome, tree)
	if err != nil {
		return description{}, err
	}
	content, _, err := primitives.ReadFile(filename, config.MaxYAML)
	if err != nil {
		return description{}, err
	}
	resolved, err := resolveContainerfile(string(content), settings.Distro)
	if err != nil {
		return description{}, err
	}
	stacks, err := resolveStacks(resolved.images, settings.Distro, stackDirs(hostHome, libDir))
	if err != nil {
		return description{}, err
	}
	staging, err := os.MkdirTemp(siloDir, ".build-")
	if err != nil {
		return description{}, err
	}
	defer os.RemoveAll(staging)
	for _, sub := range []string{"bin", "pi"} {
		if err := os.Mkdir(filepath.Join(staging, sub), 0700); err != nil {
			return description{}, err
		}
	}
	image := projecthome.BuildImage(tree, settings)
	d := description{tree: tree, context: staging, image: image, notes: resolved.notes}
	d.info = buildInfo{
		Base: resolved.base, BaseImageArg: resolved.baseArg, Distro: settings.Distro,
		Files: map[string]string{}, Image: image, Name: projecthome.ProjectName(tree, settings),
		Stacks: stacks, StageImages: resolved.stageImages, TreeID: projecthome.TreeID(tree), Version: 1,
	}
	if err := contextWrite(staging, containerfile, []byte(resolved.content), 0600); err != nil {
		return description{}, err
	}
	base := siloBase.FindStringSubmatch(stackRoot(resolved.base, stacks))
	baseline, err := d.copyInputs(hostHome, roots, base != nil && base[1] != "")
	if err != nil {
		return description{}, err
	}
	helper, _, err := primitives.ReadFile(filepath.Join(libDir, installScript), primitives.MaxFile)
	if err != nil {
		return description{}, err
	}
	if err := d.writeInput(installTarget, helper, 0755); err != nil {
		return description{}, err
	}
	if err := d.preparePi(baseline, settings.Build.PiACPHarness, hostHome); err != nil {
		return description{}, err
	}
	if err := contextWrite(staging, "build-info.json", prettyJSON(d.info), 0600); err != nil {
		return description{}, err
	}
	if err := checkContext(staging); err != nil {
		return description{}, err
	}
	final := filepath.Join(siloDir, "build")
	if err := replaceContext(staging, final); err != nil {
		return description{}, err
	}
	d.context = final
	return d, nil
}
