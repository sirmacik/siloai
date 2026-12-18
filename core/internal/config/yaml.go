package config

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
	"unicode/utf8"

	"go.yaml.in/yaml/v4"
	"siloai/core/internal/primitives"
)

const MaxYAML = 64 * 1024

type Project struct {
	Version        int                `json:"version"`
	Name           string             `json:"name"`
	Image          string             `json:"image"`
	Build          Build              `json:"build"`
	HomeMode       string             `json:"home_mode"`
	Inherit        bool               `json:"inherit"`
	Variants       map[string]Variant `json:"variants"`
	Browser        bool               `json:"browser"`
	DefaultVariant string             `json:"default_variant"`
	Workspace      string             `json:"workspace"`
	Snapshot       *Snapshot          `json:"snapshot"`
	Distro         string             `json:"distro"`
	AuthPaths      []string           `json:"auth_paths"`
	WorkspacePath  string             `json:"workspace_path"`
}

type Variant struct {
	Image            string   `json:"image"`
	Home             string   `json:"home"`
	Harden           bool     `json:"harden"`
	Network          string   `json:"network"`
	Snapshot         bool     `json:"snapshot"`
	Browser          bool     `json:"browser"`
	Workspace        string   `json:"workspace"`
	WorkspaceExclude []string `json:"workspace_exclude"`
	DataGH           *bool    `json:"data_gh"`
	DataEnv          []string `json:"data_env"`
}

type Snapshot struct {
	Roots       []string `json:"roots"`
	Paths       []string `json:"paths"`
	Exclude     []string `json:"exclude"`
	GitIdentity bool     `json:"git_identity"`
	Vibe        bool     `json:"vibe"`
}

type Build struct {
	PiACPHarness string `json:"pi_acp_harness"`
}

type projectKeys struct {
	Version        any
	Name           any
	Image          any
	Build          *buildKeys
	HomeMode       any `yaml:"home_mode"`
	Inherit        any
	Variants       map[string]*variantKeys
	Browser        any
	DefaultVariant any `yaml:"default_variant"`
	Workspace      any
	Snapshot       *snapshotKeys
	Distro         any
	AuthPaths      any `yaml:"auth_paths"`
	WorkspacePath  any `yaml:"workspace_path"`
}

type variantKeys struct {
	Image            any
	Home             any
	Harden           any
	Network          any
	Snapshot         any
	Browser          any
	Workspace        any
	WorkspaceExclude any `yaml:"workspace_exclude"`
	DataGH           any `yaml:"data_gh"`
	DataEnv          any `yaml:"data_env"`
}

type snapshotKeys struct {
	Roots, Paths, Exclude any
	GitIdentity           any `yaml:"git_identity"`
	Vibe                  any `yaml:"vibe"`
}

type buildKeys struct {
	PiACPHarness any `yaml:"pi_acp_harness"`
}

func ReadYAML(path string) (Project, error) {
	data, _, err := primitives.ReadFile(path, MaxYAML)
	if err != nil {
		return Project{}, err
	}
	project, err := DecodeYAML(data)
	if err != nil {
		return Project{}, fmt.Errorf("%s: %w", path, err)
	}
	return project, nil
}

func DecodeYAML(data []byte) (Project, error) {
	if len(data) > MaxYAML || !utf8.Valid(data) {
		return Project{}, errors.New("invalid or oversized UTF-8 YAML")
	}
	var node yaml.Node
	if err := yaml.Load(data, &node, yaml.WithKnownFields(), yaml.WithUniqueKeys()); err != nil {
		return Project{}, formatYAMLError(err)
	}
	if len(node.Content) != 1 || node.Content[0].Kind != yaml.MappingNode {
		return Project{}, errors.New("must be a mapping with at least 'version: 1'")
	}
	if err := resolveLegacyScalars(&node); err != nil {
		return Project{}, err
	}
	top := node.Content[0]
	for i := 0; i < len(top.Content); i += 2 {
		key, value := top.Content[i], top.Content[i+1]
		if key.Value == "variants" {
			resolved := value
			if value.Kind == yaml.AliasNode {
				resolved = value.Alias
			}
			if resolved.Kind == yaml.SequenceNode && len(resolved.Content) == 0 {
				top.Content[i+1] = &yaml.Node{Kind: yaml.MappingNode, Tag: "!!map"}
			}
		}
	}
	var keys projectKeys
	if err := node.Load(&keys, yaml.WithKnownFields(), yaml.WithUniqueKeys()); err != nil {
		return Project{}, formatKeysError(&node, err)
	}
	var raw map[string]any
	if err := node.Load(&raw, yaml.WithUniqueKeys()); err != nil {
		return Project{}, formatYAMLError(err)
	}
	return normalizeProject(raw)
}

var (
	yaml11Bool             = regexp.MustCompile(`^(?:yes|Yes|YES|no|No|NO|true|True|TRUE|false|False|FALSE|on|On|ON|off|Off|OFF)$`)
	unknownSnapshotFieldRe = regexp.MustCompile(`field (\S+) not found in type config\.snapshotKeys`)
	unknownProjectFieldRe  = regexp.MustCompile(`field (\S+) not found in type config\.projectKeys`)
	unknownVariantFieldRe  = regexp.MustCompile(`field (\S+) not found in type config\.variantKeys`)
	duplicateKeyRe         = regexp.MustCompile(`mapping key "([^"]+)" already defined`)
	removedNixHint         = "in-container Nix devShells were removed (adr-012); delete the key and put project tools in .silo/Containerfile, a stacks.d stack or mise.toml"
)

func isNixKey(k string) bool {
	return k == "nix" || k == "nix_cache" || k == "nix_source" || k == "nix_inputs"
}

func formatYAMLError(err error) error {
	msg := err.Error()
	if m := duplicateKeyRe.FindStringSubmatch(msg); len(m) == 2 {
		return fmt.Errorf("invalid YAML: duplicate key '%s'", m[1])
	}
	return fmt.Errorf("invalid YAML: %w", err)
}

func formatKeysError(node *yaml.Node, err error) error {
	msg := err.Error()
	if m := duplicateKeyRe.FindStringSubmatch(msg); len(m) == 2 {
		return fmt.Errorf("invalid YAML: duplicate key '%s'", m[1])
	}
	if m := unknownSnapshotFieldRe.FindStringSubmatch(msg); len(m) == 2 {
		return fmt.Errorf("unknown snapshot key(s): %s", m[1])
	}
	if m := unknownProjectFieldRe.FindStringSubmatch(msg); len(m) == 2 {
		if isNixKey(m[1]) {
			return fmt.Errorf("%s: %s", m[1], removedNixHint)
		}
		return fmt.Errorf("unknown key(s): %s", m[1])
	}
	if m := unknownVariantFieldRe.FindStringSubmatch(msg); len(m) == 2 {
		vName := findVariantWithKey(node, m[1])
		prefix := "variants"
		if vName != "" {
			prefix = "variants." + vName
		}
		if isNixKey(m[1]) {
			return fmt.Errorf("%s: %s: %s", prefix, m[1], removedNixHint)
		}
		return fmt.Errorf("unknown %s key(s): %s", prefix, m[1])
	}
	if strings.Contains(msg, "into map[string]*config.variantKeys") {
		return errors.New("variants must be a mapping of variant name to settings")
	}
	if strings.Contains(msg, "into config.variantKeys") {
		vName := findNonMappingVariant(node)
		if vName != "" {
			return fmt.Errorf("variants.%s must be a mapping", vName)
		}
		return errors.New("variants entry must be a mapping")
	}
	return err
}

func findVariantWithKey(node *yaml.Node, targetKey string) string {
	if len(node.Content) == 0 {
		return ""
	}
	top := node.Content[0]
	for i := 0; i+1 < len(top.Content); i += 2 {
		if top.Content[i].Value != "variants" {
			continue
		}
		vMap := top.Content[i+1]
		for j := 0; j+1 < len(vMap.Content); j += 2 {
			body := vMap.Content[j+1]
			for k := 0; k+1 < len(body.Content); k += 2 {
				if body.Content[k].Value == targetKey {
					return vMap.Content[j].Value
				}
			}
		}
	}
	return ""
}

func findNonMappingVariant(node *yaml.Node) string {
	if len(node.Content) == 0 {
		return ""
	}
	top := node.Content[0]
	for i := 0; i+1 < len(top.Content); i += 2 {
		if top.Content[i].Value != "variants" {
			continue
		}
		vMap := top.Content[i+1]
		for j := 0; j+1 < len(vMap.Content); j += 2 {
			if vMap.Content[j+1].Kind != yaml.MappingNode {
				return vMap.Content[j].Value
			}
		}
	}
	return ""
}

var (
	yaml11Int   = regexp.MustCompile(`^[-+]?(?:0b[01_]+|0[0-7_]+|0|[1-9][0-9_]*|0x[0-9a-fA-F_]+|[1-9][0-9_]*(?::[0-5]?[0-9])+)$`)
	yaml11Float = regexp.MustCompile(`^(?:[-+]?[0-9][0-9_]*\.[0-9_]*(?:[eE][-+][0-9]+)?|\.[0-9][0-9_]*(?:[eE][-+][0-9]+)?|[-+]?[0-9][0-9_]*(?::[0-5]?[0-9])+\.[0-9_]*|[-+]?\.(?:inf|Inf|INF)|\.(?:nan|NaN|NAN))$`)
)

func resolveLegacyScalars(node *yaml.Node) error {
	switch node.Kind {
	case yaml.ScalarNode:
		tag := node.ShortTag()
		if node.Style&yaml.TaggedStyle == 0 && node.Style&(yaml.SingleQuotedStyle|yaml.DoubleQuotedStyle|yaml.LiteralStyle|yaml.FoldedStyle) == 0 {
			switch {
			case yaml11Bool.MatchString(node.Value):
				tag = "!!bool"
			case tag == "!!int" && !yaml11Int.MatchString(node.Value):
				tag = "!!str"
			case tag == "!!float" && !yaml11Float.MatchString(node.Value):
				tag = "!!str"
			case yaml11Int.MatchString(node.Value):
				tag = "!!int"
			case yaml11Float.MatchString(node.Value):
				tag = "!!float"
			}
		}
		switch tag {
		case "!!bool":
			if !yaml11Bool.MatchString(node.Value) {
				return fmt.Errorf("line %d: invalid YAML 1.1 boolean", node.Line)
			}
			switch strings.ToLower(node.Value) {
			case "yes", "on", "true":
				node.Value = "true"
			default:
				node.Value = "false"
			}
		case "!!str", "!!null", "!!int", "!!float", "!!timestamp":
		default:
			return fmt.Errorf("line %d: unsupported YAML tag %s", node.Line, tag)
		}
		node.Tag = tag
	case yaml.MappingNode:
		for i := 0; i < len(node.Content); i += 2 {
			key := node.Content[i]
			if key.Kind == yaml.AliasNode {
				key = key.Alias
			}
			if key.Kind != yaml.ScalarNode {
				return fmt.Errorf("line %d: expected a string key", key.Line)
			}
		}
		if node.ShortTag() != "!!map" {
			return fmt.Errorf("line %d: expected a YAML mapping", node.Line)
		}
	case yaml.SequenceNode:
		if node.ShortTag() != "!!seq" {
			return fmt.Errorf("line %d: expected a YAML sequence", node.Line)
		}
	}
	for _, child := range node.Content {
		if err := resolveLegacyScalars(child); err != nil {
			return err
		}
	}
	if node.Kind == yaml.MappingNode {
		for i := 0; i < len(node.Content); i += 2 {
			key := node.Content[i]
			if key.Kind == yaml.AliasNode {
				key = key.Alias
			}
			if key.ShortTag() != "!!str" {
				return fmt.Errorf("line %d: expected a string key", key.Line)
			}
		}
	}
	return nil
}
