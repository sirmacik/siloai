package projectimage

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"

	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

const (
	containerfile   = "Containerfile"
	legacyBase      = "siloai-custom:latest"
	agentBuildStage = "siloai-agent-build:latest"
	stackMaxDepth   = 8
	maxStackFile    = 256 * 1024
)

var (
	fromLine    = regexp.MustCompile(`(?im)^[ \t]*FROM[ \t]+(?:--platform=\S+[ \t]+)?(\S+)`)
	fromStage   = regexp.MustCompile(`(?im)^[ \t]*FROM[ \t]+(?:--platform=\S+[ \t]+)?\S+(?:[ \t]+AS[ \t]+(\S+))?`)
	globalArg   = regexp.MustCompile(`(?im)^[ \t]*ARG[ \t]+([A-Za-z_][A-Za-z0-9_]*)=(\S+)[ \t]*$`)
	siloBase    = regexp.MustCompile(`^(?:localhost/)?siloai-(?:custom-|org-([a-z][a-z0-9-]{1,30})-)?(debian|fedora|tumbleweed)(?::latest)?$`)
	siloStage   = regexp.MustCompile(`^(?:localhost/)?siloai-(?:(debian|fedora|tumbleweed)-tools|agent-build)(?::latest)?$`)
	legacyStage = regexp.MustCompile(`^(?:localhost/)?siloai-(?:debian|fedora|tumbleweed|\${?SILO_DISTRO}?)-agent-build(?::latest)?$`)
	distroArg   = regexp.MustCompile(`(?m)^[ \t]*(?i:ARG)[ \t]+SILO_DISTRO(?:[ \t]*=.*)?[ \t\r]*$`)
	stackImage  = regexp.MustCompile(`^(?:localhost/)?siloai-stack-([a-z0-9][a-z0-9_.-]{0,62})(?::latest)?$`)
)

type resolvedContainerfile struct {
	content     string
	base        string
	baseArg     string
	stageImages []string
	images      []string
	notes       []string
}

func resolveContainerfile(content, distro string) (resolvedContainerfile, error) {
	out := resolvedContainerfile{stageImages: []string{}}
	matches := fromLine.FindAllStringSubmatchIndex(content, -1)
	if len(matches) == 0 {
		return out, fmt.Errorf("%s has no FROM instruction", containerfile)
	}
	for i := len(matches) - 1; i >= 0; i-- {
		start, end := matches[i][2], matches[i][3]
		image := content[start:end]
		switch {
		case image == legacyBase:
			replacement := "siloai-custom-" + distro + ":latest"
			content = content[:start] + replacement + content[end:]
			out.notes = append(out.notes, fmt.Sprintf("%s: FROM %s builds FROM %s (silo.yaml distro: %s)", containerfile, image, replacement, distro))
		case legacyStage.MatchString(image):
			content = content[:start] + agentBuildStage + content[end:]
			out.notes = append(out.notes, fmt.Sprintf("%s: FROM %s builds FROM %s (the agent builder is distro-neutral since ticket-132)", containerfile, image, agentBuildStage))
		}
	}
	out.content = content
	defaults := map[string]string{}
	var names []string
	for _, m := range globalArg.FindAllStringSubmatch(content[:matches[0][0]], -1) {
		if _, ok := defaults[m[1]]; !ok {
			names = append(names, m[1])
		}
		defaults[m[1]] = m[2]
	}
	expand := func(image string) string {
		for _, name := range names {
			if name != "SILO_DISTRO" {
				image = strings.ReplaceAll(image, "${"+name+"}", defaults[name])
				image = strings.ReplaceAll(image, "$"+name, defaults[name])
			}
		}
		image = strings.ReplaceAll(image, "${SILO_DISTRO}", distro)
		return strings.ReplaceAll(image, "$SILO_DISTRO", distro)
	}
	for _, m := range fromLine.FindAllStringSubmatch(content, -1) {
		out.images = append(out.images, expand(strings.ToValidUTF8(m[1], "\ufffd")))
	}
	out.base = out.images[len(out.images)-1]
	if strings.Contains(out.base, "${SILO_ORG}") || strings.Contains(out.base, "$SILO_ORG") {
		return out, fmt.Errorf("%s: FROM %s still names ${SILO_ORG}; replace it with the organisation name (silo init writes it when [defaults] layer = \"org\")", containerfile, out.base)
	}
	if named := siloBase.FindStringSubmatch(out.base); named != nil && named[2] != distro {
		return out, fmt.Errorf("%s: FROM %s is a %s image, but silo.yaml selects distro: %s (set distro: %s or change the FROM line)", containerfile, out.base, named[2], distro, named[2])
	}
	for _, image := range out.images[:len(out.images)-1] {
		if siloStage.MatchString(image) {
			out.stageImages = append(out.stageImages, image)
		}
	}
	out.baseArg = expand(defaults["BASE_IMAGE"])
	return out, nil
}

type Stack struct {
	BaseImageArg string   `json:"base_image_arg"`
	File         string   `json:"file"`
	Image        string   `json:"image"`
	Inputs       []string `json:"inputs"`
	Name         string   `json:"name"`
	Parent       string   `json:"parent"`
	SHA256       string   `json:"sha256"`
}

func stackDirs(hostHome, libDir string) []string {
	dirs := []string{filepath.Join(hostHome, ".config", "silo", "stacks.d")}
	if configured := os.Getenv("SILOAI_STACKS_DIR"); configured != "" {
		return append(dirs, trusted.ExpandRoot(configured, hostHome))
	}
	repo := filepath.Dir(libDir)
	if filepath.Base(filepath.Dir(repo)) == "src" {
		dirs = append(dirs, filepath.Join(filepath.Dir(filepath.Dir(repo)), "stacks.d"))
	}
	return append(dirs, filepath.Join(repo, "stacks.d"))
}

func findStack(name string, dirs []string) (string, error) {
	for _, folder := range dirs {
		candidate := filepath.Join(folder, name+".Containerfile")
		if info, err := os.Stat(candidate); err == nil && info.Mode().IsRegular() {
			return primitives.ResolvePath(candidate, true)
		}
	}
	return "", fmt.Errorf("siloai-stack-%s:latest has no %s.Containerfile (searched: %s)", name, name, strings.Join(dirs, ", "))
}

func stackInputs(resolved resolvedContainerfile) (string, []string) {
	stages := fromStage.FindAllStringSubmatch(resolved.content, -1)
	defined := map[string]string{}
	var inputs []string
	parent := ""
	for i, image := range resolved.images {
		parent = defined[strings.ToLower(image)]
		if parent == "" {
			parent = image
			if !slices.Contains(inputs, image) {
				inputs = append(inputs, image)
			}
		}
		if stage := stages[i][1]; stage != "" {
			defined[strings.ToLower(stage)] = parent
		}
	}
	return parent, inputs
}

func resolveStacks(images []string, distro string, dirs []string) ([]Stack, error) {
	found := []Stack{}
	seen := map[string]bool{}
	var visit func(image string, chain []string) error
	visit = func(image string, chain []string) error {
		named := stackImage.FindStringSubmatch(image)
		if named == nil {
			return nil
		}
		name := named[1]
		next := append(slices.Clone(chain), name)
		if slices.Contains(chain, name) {
			return fmt.Errorf("stack cycle: %s", strings.Join(next, " -> "))
		}
		if len(chain) >= stackMaxDepth {
			return fmt.Errorf("stack chain %s is deeper than %d", strings.Join(next, " -> "), stackMaxDepth)
		}
		path, err := findStack(name, dirs)
		if err != nil {
			return err
		}
		content, _, err := primitives.ReadFile(path, maxStackFile)
		if err != nil {
			return err
		}
		resolved, err := resolveContainerfile(string(content), distro)
		if err != nil {
			return fmt.Errorf("%s: %s", path, strings.TrimPrefix(err.Error(), containerfile+": "))
		}
		parent, inputs := stackInputs(resolved)
		for _, input := range inputs {
			if err := visit(input, next); err != nil {
				return err
			}
		}
		if !seen[name] {
			found = append(found, Stack{
				BaseImageArg: resolved.baseArg, File: path, Image: "siloai-stack-" + name + ":latest",
				Inputs: inputs, Name: name, Parent: parent, SHA256: digest(content),
			})
			seen[name] = true
		}
		return nil
	}
	for _, image := range images {
		if err := visit(image, nil); err != nil {
			return nil, err
		}
	}
	return found, nil
}

func stackRoot(base string, stacks []Stack) string {
	for i := 0; i <= stackMaxDepth; i++ {
		match := stackImage.FindStringSubmatch(base)
		if match == nil {
			break
		}
		index := slices.IndexFunc(stacks, func(stack Stack) bool { return stack.Name == match[1] })
		if index < 0 {
			break
		}
		base = stacks[index].Parent
	}
	return base
}

// WHY: a build arg the Containerfile never declares makes podman warn that it was not consumed.
func declaresDistroArg(content string) bool {
	return distroArg.MatchString(content)
}
