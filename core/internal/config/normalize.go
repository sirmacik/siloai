package config

import (
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"unicode/utf8"

	"siloai/core/internal/primitives"
)

var (
	namePattern    = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,62}$`)
	imagePattern   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._/:@-]{0,254}$`)
	variantPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,31}$`)
	envPattern     = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)
)

func normalizeProject(raw map[string]any) (Project, error) {
	if raw["version"] != 1 {
		return Project{}, fmt.Errorf("version must be 1")
	}
	r := fields{values: raw}
	project := Project{
		Version:   1,
		Name:      r.optionalString("name", namePattern),
		Image:     r.optionalImage("image"),
		HomeMode:  r.choice("home_mode", "shared", "per-agent"),
		Inherit:   r.boolean("inherit", true),
		Browser:   r.boolean("browser", false),
		Workspace: r.choice("workspace", "git-root", "cwd"),
		Distro:    r.distro(),
		Variants:  make(map[string]Variant),
	}
	if raw["auth_paths"] == nil {
		project.AuthPaths = []string{}
	} else {
		project.AuthPaths = r.list("auth_paths", 512, func(value string) (string, bool) {
			value = strings.TrimPrefix(value, "~/")
			return value, primitives.NormalizedRelative(value)
		})
	}
	if value, exists := raw["workspace_path"]; exists {
		text, _ := value.(string)
		if !validWorkspacePath(text) {
			r.fail("workspace_path", "must be a normalized absolute path or ~/path")
		}
		project.WorkspacePath = text
	}
	project.Build.PiACPHarness = "~/Projekty/pi-acp-harness"
	if value := raw["build"]; value != nil {
		b := fields{values: value.(map[string]any), prefix: "build."}
		if _, exists := b.values["pi_acp_harness"]; exists {
			value, _ := b.values["pi_acp_harness"].(string)
			var ok bool
			project.Build.PiACPHarness, ok = rootPath(value)
			if !ok {
				b.fail("pi_acp_harness", "must be a normalized path")
			}
		}
		if b.err != nil {
			return Project{}, b.err
		}
	}
	if r.err != nil {
		return Project{}, r.err
	}
	var err error
	if project.Snapshot, err = normalizeSnapshot(raw["snapshot"]); err != nil {
		return Project{}, err
	}
	if project.Variants, err = normalizeVariants(raw["variants"], project); err != nil {
		return Project{}, err
	}
	if value := raw["default_variant"]; value != nil {
		name, ok := value.(string)
		if _, exists := project.Variants[name]; !ok || !exists {
			return Project{}, fmt.Errorf("default_variant must name a variant defined under variants")
		}
		project.DefaultVariant = name
	}
	return project, nil
}

func normalizeVariants(raw any, project Project) (map[string]Variant, error) {
	variants := make(map[string]Variant)
	if raw == nil {
		return variants, nil
	}
	var onNames, offNames []string
	if project.HomeMode == "per-agent" {
		onNames = append(onNames, "(project default)=true")
	}
	entries := raw.(map[string]any)
	names := make([]string, 0, len(entries))
	for name := range entries {
		names = append(names, name)
	}
	slices.Sort(names)
	for _, name := range names {
		value := entries[name]
		if !variantPattern.MatchString(name) || name == "default" || strings.HasPrefix(name, "agent-") {
			return nil, fmt.Errorf("variant name '%s' must match [a-z0-9][a-z0-9-]{0,31}, must not be 'default' and must not start with 'agent-'", name)
		}
		body, ok := value.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("variants.%s must be a mapping", name)
		}
		r := fields{values: body, prefix: "variants." + name + "."}
		home := r.choice("home", project.HomeMode, "shared", "per-agent", "isolated", "none")
		netVal := r.choice("network", "open", "none", "gateway")
		if r.err != nil && strings.Contains(r.err.Error(), "network ") {
			r.err = errors.New("unsupported data network mode")
		}
		v := Variant{
			Home:             home,
			Image:            r.optionalImage("image"),
			Harden:           r.boolean("harden", false),
			Network:          netVal,
			Snapshot:         r.boolean("snapshot", home != "none"),
			Browser:          r.boolean("browser", project.Browser),
			Workspace:        r.choice("workspace", "live", "live", "snapshot"),
			WorkspaceExclude: []string{},
		}
		if v.Home == "shared" && project.HomeMode == "per-agent" {
			r.fail("home", "shared would widen home_mode: per-agent")
		}
		if v.Network != "open" && !v.Harden {
			return nil, fmt.Errorf("variants.%s: constrained networking requires runtime hardening", name)
		}
		if v.Snapshot && home == "none" {
			return nil, fmt.Errorf("variants.%s: snapshot: true needs a persistent home; home: none has none", name)
		}
		if !v.Snapshot && home == "shared" {
			return nil, fmt.Errorf("variants.%s: snapshot: false is unsupported for home: shared; silo home sync always seeds the shared home", name)
		}
		if v.Browser && !project.Browser {
			return nil, fmt.Errorf("variants.%s.browser: true would widen the project default browser: false", name)
		}
		if body["workspace_exclude"] != nil {
			if v.Workspace != "snapshot" {
				r.fail("workspace_exclude", "needs workspace: snapshot")
			}
			v.WorkspaceExclude = r.list("workspace_exclude", 100, func(value string) (string, bool) {
				return value, utf8.RuneCountInString(value) <= 512 && primitives.NormalizedRelative(value) &&
					!strings.ContainsFunc(value, func(r rune) bool { return r < 32 || r == 127 })
			})
			if r.err != nil && strings.Contains(r.err.Error(), "must be a normalized path inside ~") {
				r.err = fmt.Errorf("variants.%s.workspace_exclude entries must be a normalized workspace-relative pattern", name)
			}
		}
		if value, exists := body["data_gh"]; exists {
			if value != false {
				r.fail("data_gh", "must be false")
			}
			disabled := false
			v.DataGH = &disabled
		}
		if _, exists := body["data_env"]; exists {
			v.DataEnv = r.list("data_env", 100, func(value string) (string, bool) {
				return value, envPattern.MatchString(value)
			})
			if r.err != nil && strings.Contains(r.err.Error(), "must be a normalized path inside ~") {
				if rawList, ok := body["data_env"].([]any); ok {
					for _, item := range rawList {
						if s, ok := item.(string); ok && !envPattern.MatchString(s) {
							r.err = fmt.Errorf("variants.%s.data_env entry '%s' must be an environment variable name", name, s)
							break
						}
					}
				}
			}
			slices.Sort(v.DataEnv)
			v.DataEnv = slices.Compact(v.DataEnv)
		}
		if r.err != nil {
			return nil, r.err
		}
		variants[name] = v
		if home == "per-agent" {
			if v.Snapshot {
				onNames = append(onNames, name+"=true")
			} else {
				offNames = append(offNames, name+"=false")
			}
		}
	}
	if len(onNames) > 0 && len(offNames) > 0 {
		combined := append(onNames, offNames...)
		return nil, fmt.Errorf("policies sharing per-agent homes disagree on snapshot (%s)", strings.Join(combined, ", "))
	}
	return variants, nil
}

func normalizeSnapshot(raw any) (*Snapshot, error) {
	if raw == nil {
		return nil, nil
	}
	r := fields{values: raw.(map[string]any), prefix: "snapshot."}
	snapshot := &Snapshot{
		Roots:       r.list("roots", 512, rootPath),
		Paths:       r.list("paths", 512, homePath),
		Exclude:     r.list("exclude", 512, homePath),
		GitIdentity: r.boolean("git_identity", false),
		Vibe:        r.boolean("vibe", true),
	}
	for _, p := range snapshot.Paths {
		if strings.ContainsAny(primitives.Parent(p), "*?[") {
			r.fail("paths", fmt.Sprintf("entry '%s' may use * ? [ only in its last component", p))
			break
		}
	}
	if len(snapshot.Paths) != 0 && len(snapshot.Roots) == 0 {
		r.fail("paths", "needs at least one snapshot.roots entry")
	}
	if snapshot.GitIdentity && slices.Contains(snapshot.Paths, ".gitconfig") {
		r.fail("git_identity", "generates .gitconfig; do not also list it in snapshot.paths")
	}
	if snapshot.Vibe && slices.Contains(snapshot.Paths, ".vibe/config.toml") {
		r.fail("vibe", "generates .vibe/config.toml; do not also list it in snapshot.paths")
	}
	return snapshot, r.err
}

func homePath(value string) (string, bool) {
	for _, prefix := range []string{"~/", "$HOME/", "${HOME}/"} {
		if rest, ok := strings.CutPrefix(value, prefix); ok {
			value = rest
			break
		}
	}
	value = strings.TrimRight(value, "/")
	return value, primitives.NormalizedRelative(value) && !strings.ContainsAny(value, "\n\r\x00")
}

func rootPath(value string) (string, bool) {
	trimmed := strings.TrimRight(value, "/")
	switch trimmed {
	case "~", "$HOME", "${HOME}":
		return "~/", true
	}
	if strings.HasPrefix(value, "/") {
		if trimmed == "" {
			return "/", true
		}
		return trimmed, primitives.NormalizedRelative(strings.TrimPrefix(trimmed, "/"))
	}
	path, ok := homePath(value)
	return "~/" + path, ok
}

func validWorkspacePath(value string) bool {
	var rest string
	switch {
	case strings.HasPrefix(value, "~/"):
		rest = value[2:]
	case strings.HasPrefix(value, "/") && value != "/":
		rest = value[1:]
	default:
		return false
	}
	for _, c := range rest {
		if c < 32 || c == 127 {
			return false
		}
	}
	if !primitives.NormalizedRelative(rest) {
		return false
	}
	for _, part := range strings.Split(rest, "/") {
		if part == ".." {
			return false
		}
	}
	return true
}

type fields struct {
	values map[string]any
	prefix string
	err    error
}

func (f *fields) fail(name, message string) {
	if f.err == nil {
		f.err = fmt.Errorf("%s%s %s", f.prefix, name, message)
	}
}

func (f *fields) boolean(name string, fallback bool) bool {
	value, exists := f.values[name]
	if !exists {
		return fallback
	}
	result, ok := value.(bool)
	if !ok {
		f.fail(name, "must be true or false")
	}
	return result
}

func (f *fields) distro() string {
	value, exists := f.values["distro"]
	if !exists {
		return "debian"
	}
	switch value {
	case "debian", "fedora", "tumbleweed":
		return value.(string)
	default:
		f.fail("distro", "must be one of debian, fedora, tumbleweed (default debian)")
		return ""
	}
}

func (f *fields) choice(name, fallback string, options ...string) string {
	value, exists := f.values[name]
	if !exists {
		return fallback
	}
	result, ok := value.(string)
	if !ok || (result != fallback && !slices.Contains(options, result)) {
		valid := []string{fallback}
		for _, opt := range options {
			if !slices.Contains(valid, opt) {
				valid = append(valid, opt)
			}
		}
		if len(valid) == 2 {
			f.fail(name, fmt.Sprintf("must be %s or %s", valid[0], valid[1]))
		} else {
			f.fail(name, fmt.Sprintf("must be one of %s", strings.Join(valid, ", ")))
		}
	}
	return result
}

func (f *fields) optionalImage(name string) string {
	value := f.values[name]
	if value == nil {
		return ""
	}
	result, ok := value.(string)
	if !ok || !imagePattern.MatchString(result) {
		f.fail(name, "must be a container image reference")
	}
	return result
}

func (f *fields) optionalString(name string, pattern *regexp.Regexp) string {
	value := f.values[name]
	if value == nil {
		return ""
	}
	result, ok := value.(string)
	if !ok || !pattern.MatchString(result) {
		f.fail(name, "has an invalid value")
	}
	return result
}

func (f *fields) list(name string, limit int, normalize func(string) (string, bool)) []string {
	result := []string{}
	value, exists := f.values[name]
	if !exists {
		return result
	}
	items, ok := value.([]any)
	if !ok || len(items) > limit {
		f.fail(name, fmt.Sprintf("must be a list of at most %d entries", limit))
		return result
	}
	for _, item := range items {
		text, ok := item.(string)
		if !ok {
			f.fail(name, "must contain only strings")
			break
		}
		normalized, ok := normalize(text)
		if !ok {
			f.fail(name, fmt.Sprintf("entry %q must be a normalized path inside ~", text))
			break
		}
		result = append(result, normalized)
	}
	return result
}
