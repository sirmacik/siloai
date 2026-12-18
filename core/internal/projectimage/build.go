package projectimage

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
	"siloai/core/internal/ociruntime"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

const (
	distroLabel      = "io.siloai.distro"
	stackHashLabel   = "io.siloai.stack.hash"
	stackParentLabel = "io.siloai.stack.parent"
	stackInputsLabel = "io.siloai.stack.inputs"
)

type Options struct {
	Start             string
	Home              string
	LibDir            string
	Runtime           string
	NoCache           bool
	ContextOnly       bool
	CandidateManifest string
	Stdout            io.Writer
	Stderr            io.Writer
}

type Result struct {
	Context string
	Image   string
	ID      string
	Stacks  []Stack
}

type candidate struct {
	Image  string          `json:"image"`
	Distro string          `json:"distro"`
	ID     string          `json:"id"`
	Seed   json.RawMessage `json:"seed"`
}

func inspect(runtime, image, format string) (string, bool) {
	output, err := exec.Command(runtime, "image", "inspect", "--format", format, image).Output()
	return strings.TrimSpace(string(output)), err == nil
}

func labelFormat(label string) string { return fmt.Sprintf("{{index .Config.Labels %q}}", label) }

func checkBase(runtime, base, distro string, stages []string) error {
	label, found := inspect(runtime, base, labelFormat(distroLabel))
	if !found {
		named := siloBase.FindStringSubmatch(base)
		if named == nil {
			return nil
		}
		if named[1] != "" {
			return fmt.Errorf("base image %s is not built (build it with siloai/org/build.sh --org %s --distro %s)", base, named[1], named[2])
		}
		script := "siloai/build.sh"
		if strings.Contains(base, "custom-") {
			script = "siloai-custom/build.sh"
		}
		return fmt.Errorf("base image %s is not built (build it with %s --distro %s)", base, script, named[2])
	}
	if label != "" && label != "<no value>" && label != distro {
		return fmt.Errorf("base image %s is labelled %s=%s, but silo.yaml selects distro: %s", base, distroLabel, label, distro)
	}
	for _, stage := range stages {
		if _, ok := inspect(runtime, stage, "{{.Id}}"); !ok {
			selected := siloStage.FindStringSubmatch(stage)[1]
			if selected == "" {
				selected = distro
			}
			return fmt.Errorf("stage image %s is not built (build it with siloai/build.sh --distro %s)", stage, selected)
		}
	}
	return nil
}

func buildArgs(runtime string, builder []string, distro, baseArg, filename, tag string, noCache, passDistro bool) []string {
	args := append(ociruntime.PodmanIsolationGlobals(runtime), "build")
	args = append(args, builder...)
	if filepath.Base(runtime) == "podman" {
		args = append(args, "--pull=never")
	}
	if noCache {
		args = append(args, "--no-cache")
	}
	args = append(args, "-f", filename, "-t", tag)
	if passDistro {
		args = append(args, "--build-arg", "SILO_DISTRO="+distro)
	}
	if baseArg != "" {
		args = append(args, "--build-arg", "BASE_IMAGE="+baseArg)
	}
	return args
}

func (o Options) runBuild(env []string, args ...string) error {
	cmd := exec.Command(o.Runtime, args...)
	cmd.Env = env
	cmd.Stdin = os.Stdin
	cmd.Stdout = o.Stdout
	cmd.Stderr = o.Stderr
	return cmd.Run()
}

func builtDistro(runtime, image string) (string, error) {
	args := append(ociruntime.PodmanIsolationGlobals(runtime), "run", "--rm", "--network=none",
		"--entrypoint", "cat", image, "/etc/os-release")
	output, err := exec.Command(runtime, args...).Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return "", fmt.Errorf("cannot read /etc/os-release from the built image (%s run exited %d)", runtime, exit.ExitCode())
		}
		return "", err
	}
	for line := range strings.SplitSeq(string(output), "\n") {
		if value, ok := strings.CutPrefix(line, "ID="); ok {
			osID := strings.Trim(strings.TrimSpace(value), "\"'")
			switch osID {
			case "opensuse-tumbleweed":
				return "tumbleweed", nil
			case "":
				return "unknown", nil
			default:
				return osID, nil
			}
		}
	}
	return "unknown", nil
}

func stackInputIDs(runtime string, stack Stack) (parent, checksum string, err error) {
	ids := make(map[string]string, len(stack.Inputs))
	for _, image := range stack.Inputs {
		id, _ := inspect(runtime, image, "{{.Id}}")
		if id == "" {
			return "", "", fmt.Errorf("stack %s: input image %s is not built", stack.Name, image)
		}
		ids[image] = id
	}
	images := slices.Clone(stack.Inputs)
	slices.Sort(images)
	var material strings.Builder
	for _, image := range images {
		fmt.Fprintf(&material, "%s=%s\n", image, ids[image])
	}
	return ids[stack.Parent], digest([]byte(material.String())), nil
}

func stackLabels(runtime, image string) ([3]string, bool) {
	labels := []string{labelFormat(stackHashLabel), labelFormat(stackParentLabel), labelFormat(stackInputsLabel)}
	value, found := inspect(runtime, image, strings.Join(labels, "|"))
	var fields [3]string
	copy(fields[:], strings.Split(value, "|"))
	return fields, found
}

func imageStem(image string) string {
	if i := strings.LastIndexByte(image, ':'); i >= 0 {
		return image[:i]
	}
	return image
}

func randomTag() string {
	var token [6]byte
	rand.Read(token[:])
	return hex.EncodeToString(token[:])
}

func (o Options) buildStack(stack Stack, distro, parentID, inputHash string, builder, env []string) error {
	scratch, err := os.MkdirTemp("", "silo-stack-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(scratch)
	empty := filepath.Join(scratch, "context")
	if err := os.Mkdir(empty, 0755); err != nil {
		return err
	}
	content, _, err := primitives.ReadFile(stack.File, maxStackFile)
	if err != nil {
		return err
	}
	if digest(content) != stack.SHA256 {
		return fmt.Errorf("%s changed during silo build; run silo build again", stack.File)
	}
	resolved, err := resolveContainerfile(string(content), distro)
	if err != nil {
		return err
	}
	filename := filepath.Join(scratch, containerfile)
	if err := os.WriteFile(filename, []byte(resolved.content), 0600); err != nil {
		return err
	}
	staging := imageStem(stack.Image) + ":building-" + randomTag()
	args := buildArgs(o.Runtime, builder, distro, stack.BaseImageArg, filename, staging, false, declaresDistroArg(resolved.content))
	args = append(args, "--label", "io.siloai.stack.name="+stack.Name, "--label", stackHashLabel+"="+stack.SHA256,
		"--label", stackParentLabel+"="+parentID, "--label", stackInputsLabel+"="+inputHash, empty)
	defer exec.Command(o.Runtime, "rmi", "--no-prune", staging).Run()
	if err := o.runBuild(env, args...); err != nil {
		return err
	}
	found, err := builtDistro(o.Runtime, staging)
	if err != nil {
		return err
	}
	if found != distro {
		return fmt.Errorf("stack %s: the built stack runs %s (/etc/os-release), but silo.yaml selects distro: %s; %s was left unchanged", stack.Name, found, distro, stack.Image)
	}
	labels, present := stackLabels(o.Runtime, staging)
	currentParent, currentHash, err := stackInputIDs(o.Runtime, stack)
	if err != nil {
		return err
	}
	if !present || labels != [3]string{stack.SHA256, parentID, inputHash} || currentParent != parentID || currentHash != inputHash {
		return fmt.Errorf("stack %s: an input image changed during the build; %s was left unchanged (run silo build again)", stack.Name, stack.Image)
	}
	return exec.Command(o.Runtime, "tag", staging, stack.Image).Run()
}

func (o Options) ensureStacks(info buildInfo, builder, env []string) error {
	for _, stack := range info.Stacks {
		for _, image := range stack.Inputs {
			if err := checkBase(o.Runtime, image, info.Distro, nil); err != nil {
				return err
			}
		}
		parentID, inputHash, err := stackInputIDs(o.Runtime, stack)
		if err != nil {
			return err
		}
		labels, built := stackLabels(o.Runtime, stack.Image)
		reason := ""
		switch {
		case !built:
			reason = "not built"
		case labels[0] != stack.SHA256:
			reason = filepath.Base(stack.File) + " changed"
		case labels[1] != parentID:
			reason = "parent " + stack.Parent + " changed"
		case labels[2] != inputHash:
			reason = "an input image changed"
		}
		if reason != "" {
			fmt.Fprintf(o.Stderr, "siloai: build: stack %s: %s; building %s\n", stack.Name, reason, stack.Image)
			if err := o.buildStack(stack, info.Distro, parentID, inputHash, builder, env); err != nil {
				return err
			}
		}
	}
	return nil
}

func withBuildLock(tree string, action func() error) error {
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		return err
	}
	siloDir := project.SiloDir
	parent, err := primitives.Directory(siloDir, false, false)
	if err != nil {
		return err
	}
	defer parent.Close()
	lock, _, err := primitives.OpenRegular(parent, "build.lock", os.O_CREATE|os.O_RDWR)
	if err != nil {
		return err
	}
	defer lock.Close()
	for {
		err := unix.Flock(int(lock.Fd()), unix.LOCK_EX)
		if !errors.Is(err, unix.EINTR) {
			if err != nil {
				return err
			}
			break
		}
	}
	return action()
}

func publish(runtime, image, id, tree string, seed *jsonObject) error {
	project, err := projecthome.ProjectFor(tree)
	if err != nil {
		return err
	}
	dir := project.SiloDir
	seedPath := filepath.Join(dir, seedFile)
	temp, err := os.MkdirTemp(dir, ".silo-publish-")
	if err != nil {
		return err
	}
	defer os.Remove(temp)
	backup := filepath.Join(temp, seedFile)
	_, err = os.Lstat(seedPath)
	hadSeed := err == nil
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	if hadSeed {
		if err := os.Link(seedPath, backup); err != nil {
			return err
		}
	}
	if seed != nil {
		if err := primitives.AtomicWrite(seedPath, prettyJSON(seed), 0600, false); err != nil {
			os.Remove(backup)
			return err
		}
	} else if hadSeed {
		if err := os.Remove(seedPath); err != nil {
			os.Remove(backup)
			return err
		}
	}
	if err := exec.Command(runtime, "tag", id, image).Run(); err != nil {
		// WHY: restore the original inode if moving the image tag fails.
		switch {
		case hadSeed:
			return errors.Join(err, os.Rename(backup, seedPath))
		case seed != nil:
			return errors.Join(err, os.Remove(seedPath))
		default:
			return err
		}
	}
	if hadSeed {
		return os.Remove(backup)
	}
	return nil
}

func Promote(start, runtime, manifest, verifiedID string) error {
	tree, _, err := projecthome.LoadValidatedTree(start, false)
	if err != nil {
		return err
	}
	return withBuildLock(tree, func() error {
		_, settings, err := projecthome.LoadValidatedTree(tree, false)
		if err != nil {
			return err
		}
		image := projecthome.BuildImage(tree, settings)
		data, _, err := primitives.ReadFile(manifest, primitives.MaxFile)
		if err != nil {
			return err
		}
		var verified candidate
		if err := json.Unmarshal(data, &verified); err != nil {
			return err
		}
		if image == "" || verified.Image != image || verified.Distro != settings.Distro || verified.ID != verifiedID {
			return errors.New("the verified candidate does not match this project's current build settings")
		}
		document, err := decodeJSON(verified.Seed)
		if err != nil {
			return err
		}
		seed, isObject := document.(*jsonObject)
		if !isObject && document != nil {
			return errors.New("invalid Pi seed in candidate manifest")
		}
		return publish(runtime, image, verifiedID, tree, seed)
	})
}

func (o Options) buildProject(d description, builder, env []string) (string, string, error) {
	info := d.info
	image := d.image
	if os.Getenv("SILOAI_BUILD_CANDIDATE") == "1" {
		image = imageStem(image) + ":candidate"
	}
	staging := imageStem(image) + ":building-" + randomTag()
	file := filepath.Join(d.context, containerfile)
	source, err := os.ReadFile(file)
	if err != nil {
		return "", "", err
	}
	args := buildArgs(o.Runtime, builder, info.Distro, info.BaseImageArg, file, staging, o.NoCache, declaresDistroArg(string(source)))
	args = append(args, "--label", "io.siloai.project="+info.Name, "--label", "io.siloai.project.tree="+info.TreeID,
		"--label", distroLabel+"="+info.Distro)
	if info.HarnessCommit != "" {
		args = append(args, "--label", "io.siloai.pi-acp-harness.commit="+info.HarnessCommit,
			"--build-arg", "PI_LOCAL_PACKAGE="+info.LocalPackage)
	}
	// WARN: pruning dangling parent images can remove paths that other projects use by ID.
	defer exec.Command(o.Runtime, "rmi", "--no-prune", staging).Run()
	if err := o.runBuild(env, append(args, d.context)...); err != nil {
		return "", "", err
	}
	found, err := builtDistro(o.Runtime, staging)
	if err != nil {
		return "", "", err
	}
	if found != info.Distro {
		return "", "", fmt.Errorf("the built image runs %s (/etc/os-release), but silo.yaml selects distro: %s; %s was left unchanged", found, info.Distro, image)
	}
	id, _ := inspect(o.Runtime, staging, "{{.Id}}")
	if id == "" {
		return "", "", fmt.Errorf("cannot read the image ID of %s", staging)
	}
	if strings.HasSuffix(image, ":candidate") {
		if o.CandidateManifest != "" {
			data := compactJSON(object(
				jsonField{"image", info.Image}, jsonField{"distro", info.Distro},
				jsonField{"id", id}, jsonField{"seed", d.seed},
			))
			if err := primitives.AtomicWrite(o.CandidateManifest, data, 0600, false); err != nil {
				return "", "", err
			}
		}
		err = exec.Command(o.Runtime, "tag", id, image).Run()
	} else {
		err = publish(o.Runtime, image, id, d.tree, d.seed)
	}
	return image, id, err
}

func Build(o Options) (Result, error) {
	tree, _, err := projecthome.LoadValidatedTree(o.Start, false)
	if err != nil {
		return Result{}, err
	}
	var result Result
	err = withBuildLock(tree, func() error {
		_, settings, err := projecthome.LoadValidatedTree(tree, false)
		if err != nil {
			return err
		}
		hostHome, err := primitives.ResolvePath(o.Home, true)
		if err != nil {
			return err
		}
		d, err := prepareContext(tree, settings, hostHome, o.LibDir)
		if err != nil {
			return err
		}
		for _, note := range d.notes {
			fmt.Fprintf(o.Stderr, "siloai: build: %s\n", note)
		}
		result = Result{Context: d.context, Image: d.image, Stacks: d.info.Stacks}
		if o.ContextOnly {
			return nil
		}
		if len(d.info.Stacks) == 0 {
			if err := checkBase(o.Runtime, d.info.Base, d.info.Distro, d.info.StageImages); err != nil {
				return err
			}
		}
		builder, err := ociruntime.DockerBuilderArgs(o.Runtime)
		if err != nil {
			return err
		}
		env := ociruntime.BuildEnv()
		if len(d.info.Stacks) != 0 {
			if err := o.ensureStacks(d.info, builder, env); err != nil {
				return err
			}
			if err := checkBase(o.Runtime, d.info.Base, d.info.Distro, d.info.StageImages); err != nil {
				return err
			}
		}
		result.Image, result.ID, err = o.buildProject(d, builder, env)
		return err
	})
	return result, err
}
