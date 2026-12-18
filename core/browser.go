package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"siloai/core/internal/ociruntime"
	"siloai/core/internal/primitives"
	"siloai/core/internal/projecthome"
)

const (
	browserTreeLabel     = "io.siloai.browser.tree"
	browserProjectLabel  = "io.siloai.project"
	browserLauncherLabel = "io.siloai.browser.launcher"
	browserMCPURL        = "http://127.0.0.1:8931/mcp"
	browserCDPURL        = "http://127.0.0.1:9222"
)

var browserProxyVars = strings.Fields("http_proxy https_proxy ftp_proxy no_proxy HTTP_PROXY HTTPS_PROXY FTP_PROXY NO_PROXY")

type browserSidecar struct {
	runtime, tree string
	names         map[string]string
	enabled       bool
}

type browserContainer struct {
	ID     string
	Image  string
	Config struct {
		Labels   map[string]string
		Hostname string
		Env      []string
	}
	State struct {
		Running   bool
		StartedAt any
		Pid       any
	}
	Mounts     []struct{ Type, Name, Destination string }
	HostConfig struct {
		ReadonlyRootfs bool
		PortBindings   map[string]any
		NetworkMode    string
	}
	NetworkSettings struct {
		Networks map[string]struct{ NetworkID string }
	}
}

func runBrowser(args []string) error {
	if len(args) == 0 || !slices.Contains([]string{"init", "build", "up", "down", "status", "ensure"}, args[0]) {
		return errors.New("usage: silo browser init|build|up|down|status|ensure")
	}
	op, start, runtime := args[0], ".", os.Getenv("SILOAI_RUNTIME")
	if runtime == "" {
		runtime = "podman"
	}
	var noCache, volume bool
	if err := parseOptions("silo browser", args[1:], map[string]*string{"start": &start, "runtime": &runtime}, map[string]*bool{"no-cache": &noCache, "volume": &volume}); err != nil {
		return err
	}
	if op == "ensure" {
		return ensureBrowser(start, runtime)
	}
	return runBrowserOperation(start, runtime, func(sidecar browserSidecar) error {
		switch op {
		case "init":
			return sidecar.init()
		case "build":
			return sidecar.build(noCache)
		case "up":
			result, _, err := sidecar.up(false)
			if err == nil {
				fmt.Printf("siloai: browser: %s %s\n", sidecar.names["container"], result)
			}
			return err
		case "down":
			return sidecar.down(volume)
		default:
			return sidecar.status()
		}
	})
}

func runBrowserOperation(start, runtime string, operation func(browserSidecar) error) error {
	if runtime != "podman" && runtime != "docker" {
		return fmt.Errorf("siloai: browser: the browser sidecar supports podman and docker, not %s", runtime)
	}
	tree, settings, err := projecthome.LoadValidatedTree(start, true)
	if err == nil {
		err = operation(browserSidecar{runtime, tree, projecthome.BrowserNames(tree, settings), settings.Browser})
	}
	if err == nil {
		return nil
	}
	var status exitCodeError
	if errors.As(err, &status) {
		return err
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return exitCodeError{code: exit.ExitCode(), msg: fmt.Sprintf("siloai: browser: %s exited %d", runtime, exit.ExitCode())}
	}
	return fmt.Errorf("siloai: browser: %w", err)
}

func ensureBrowser(start, runtime string) error {
	return runBrowserOperation(start, runtime, func(sidecar browserSidecar) error {
		result, id, err := sidecar.up(true)
		if err != nil {
			return err
		}
		if result == "started" {
			fmt.Fprintf(os.Stderr, "siloai: browser: %s started\n", sidecar.names["container"])
		}
		fmt.Println(id)
		return nil
	})
}

func (b browserSidecar) init() error {
	target := filepath.Join(treeProject(b.tree).SiloDir, "browser")
	if primitives.IsSymlink(target) {
		return fmt.Errorf("%s must be a real directory, not a symlink", target)
	}
	filenames := []string{"Containerfile", "entrypoint.sh"}
	var existing []string
	for _, name := range filenames {
		if _, err := os.Lstat(filepath.Join(target, name)); err == nil {
			existing = append(existing, name)
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	if len(existing) > 0 {
		return fmt.Errorf("%s already has %s; edit them instead", target, strings.Join(existing, ", "))
	}
	lib := os.Getenv("SILOAI_CORE_LIB_DIR")
	if lib == "" {
		executable, err := os.Executable()
		if err != nil {
			return err
		}
		root := filepath.Dir(filepath.Dir(executable))
		if filepath.Base(root) == "bin" {
			root = filepath.Dir(root)
		}
		lib = filepath.Join(root, "lib")
	}
	for i, name := range filenames {
		content, err := os.ReadFile(filepath.Join(lib, "..", "templates", "browser", name))
		if err != nil {
			return err
		}
		path := filepath.Join(target, name)
		mode := []os.FileMode{0600, 0700}[i]
		created, err := primitives.CreateNew(path, content, mode)
		if err != nil {
			return err
		}
		if !created {
			return fmt.Errorf("%s appeared while initializing; edit it instead", path)
		}
	}
	root, err := primitives.Directory(target, false, false)
	if err != nil {
		return err
	}
	defer root.Close()
	if err := root.Chmod(".", 0700); err != nil {
		return err
	}
	for _, name := range filenames {
		fmt.Println("created", filepath.Join(target, name))
	}
	fmt.Println("next: add `browser: true` to .silo/silo.yaml, then run: silo browser build")
	return nil
}

func (b browserSidecar) build(noCache bool) error {
	contextDir := filepath.Join(treeProject(b.tree).SiloDir, "browser")
	file := filepath.Join(contextDir, "Containerfile")
	if info, err := os.Stat(file); primitives.IsSymlink(contextDir) || err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("%s is missing (add it with: silo browser init)", file)
	}
	builder, err := ociruntime.DockerBuilderArgs(b.runtime)
	if err != nil {
		return err
	}
	args := append(ociruntime.PodmanIsolationGlobals(b.runtime), "build")
	args = append(args, builder...)
	if noCache {
		args = append(args, "--no-cache")
	}
	args = append(args, "-f", file, "-t", b.names["image"], "--label", browserProjectLabel+"="+b.names["name"], contextDir)
	cmd := exec.Command(b.runtime, args...)
	cmd.Env = ociruntime.BuildEnv()
	cmd.Stdout, cmd.Stderr, cmd.Stdin = os.Stdout, os.Stderr, os.Stdin
	if err := cmd.Run(); err != nil {
		return err
	}
	fmt.Println("image:", b.names["image"])
	return nil
}

type browserRuntimeResult struct {
	stdout, stderr string
	ok             bool
	exit           *exec.ExitError
}

func (b browserSidecar) command(args ...string) (browserRuntimeResult, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, b.runtime, args...)
	cmd.WaitDelay = time.Second
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err := cmd.Run()
	if ctx.Err() != nil {
		return browserRuntimeResult{}, fmt.Errorf("%s %s timed out", b.runtime, args[0])
	}
	var exit *exec.ExitError
	if err != nil && !errors.As(err, &exit) {
		return browserRuntimeResult{}, err
	}
	return browserRuntimeResult{stdout.String(), stderr.String(), err == nil, exit}, nil
}

func (b browserSidecar) inspect(container string) (*browserContainer, error) {
	result, err := b.command("container", "inspect", container)
	if err != nil || !result.ok {
		return nil, err
	}
	var states []*browserContainer
	if err := json.Unmarshal([]byte(result.stdout), &states); err != nil || len(states) == 0 {
		return nil, nil
	}
	return states[0], nil
}

func browserRunning(state *browserContainer) bool { return state != nil && state.State.Running }

func (b browserSidecar) ownedContainer() (*browserContainer, error) {
	state, err := b.inspect(b.names["container"])
	if err != nil || state == nil {
		return state, err
	}
	owner := state.Config.Labels[browserTreeLabel]
	if owner != b.tree {
		return nil, fmt.Errorf("container %s belongs to %s, not %s; remove that container", b.names["container"], browserOwnerName(owner), b.tree)
	}
	if state.ID == "" || strings.HasPrefix(state.ID, "-") {
		return nil, fmt.Errorf("cannot read the ID of container %s", b.names["container"])
	}
	return state, nil
}

func browserOwnerName(owner string) string {
	if owner == "" {
		return "no silo tree"
	}
	return owner
}

func (b browserSidecar) imageEnv(image string) ([]string, error) {
	result, err := b.command("image", "inspect", "--format", "{{json .Config.Env}}", image)
	if err != nil {
		return nil, err
	}
	if !result.ok {
		return nil, fmt.Errorf("browser image %s is not built; run: silo browser build", image)
	}
	var entries []any
	if err := json.Unmarshal([]byte(result.stdout), &entries); err != nil {
		return nil, fmt.Errorf("cannot read the environment of image %s", image)
	}
	var env []string
	for _, entry := range entries {
		if text, ok := entry.(string); ok {
			env = append(env, text)
		}
	}
	return env, nil
}

func (b browserSidecar) runArgs(imageEnv []string) []string {
	globals := ociruntime.PodmanIsolationGlobals(b.runtime)
	args := append(globals, "run", "-d", "--name", b.names["container"], "--init", "--network="+b.names["network"])
	if b.runtime == "podman" {
		// WARN: use the isolation check here as well because remote podman rejects --env-host.
		if len(globals) != 0 {
			args = append(args, "--env-host=false")
		}
		args = append(args, "--http-proxy=false", "--unsetenv-all")
		for _, env := range imageEnv {
			args = append(args, "--env="+env)
		}
	} else {
		for _, proxy := range browserProxyVars {
			args = append(args, "--env="+proxy+"=")
		}
	}
	return append(args, "--label", browserTreeLabel+"="+b.tree, "--label", browserProjectLabel+"="+b.names["name"],
		"--label", browserLauncherLabel+"=silo", "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=1g",
		"--cap-drop=ALL", "--security-opt=no-new-privileges", "--pids-limit=1024", "--memory=2g",
		"-v", b.names["volume"]+":/data", b.names["image"])
}

func (b browserSidecar) volumeOwner() (bool, error) {
	volume := b.names["volume"]
	result, err := b.command("volume", "inspect", "--format", "{{index .Labels \""+browserTreeLabel+"\"}}", volume)
	if err != nil || !result.ok {
		return false, err
	}
	owner := strings.TrimSpace(result.stdout)
	if owner != b.tree {
		return false, fmt.Errorf("volume %s belongs to %s, not %s; it is neither used nor removed", volume, browserOwnerName(owner), b.tree)
	}
	return true, nil
}

func (b browserSidecar) networkOwner() (string, error) {
	network := b.names["network"]
	result, err := b.command("network", "inspect", network)
	if err != nil || !result.ok {
		return "", err
	}
	parseError := fmt.Errorf("cannot read network %s", network)
	raw := strings.TrimSpace(result.stdout)
	if strings.HasPrefix(raw, "[") {
		var array []json.RawMessage
		if err := json.Unmarshal([]byte(raw), &array); err != nil || len(array) == 0 {
			return "", parseError
		}
		raw = string(array[0])
	}
	var doc map[string]json.RawMessage
	if err := json.Unmarshal([]byte(raw), &doc); err != nil || doc == nil {
		return "", parseError
	}
	var labels map[string]string
	for _, key := range []string{"labels", "Labels"} {
		if value, ok := doc[key]; ok {
			if err := json.Unmarshal(value, &labels); err != nil {
				return "", parseError
			}
			if len(labels) != 0 {
				break
			}
		}
	}
	if owner := labels[browserTreeLabel]; owner != b.tree {
		return "", fmt.Errorf("network %s belongs to %s, not %s; it is neither used nor removed", network, browserOwnerName(owner), b.tree)
	}
	for _, key := range []string{"id", "Id", "ID"} {
		var id string
		if value, ok := doc[key]; ok && json.Unmarshal(value, &id) == nil && id != "" {
			if strings.HasPrefix(id, "-") {
				return "", parseError
			}
			return id, nil
		}
	}
	return "", nil
}

func (b browserSidecar) resourceExists(kind string) (bool, error) {
	if kind == "volume" {
		return b.volumeOwner()
	}
	id, err := b.networkOwner()
	return id != "", err
}

func (b browserSidecar) ensureResource(kind string) error {
	exists, err := b.resourceExists(kind)
	if err != nil || exists {
		return err
	}
	name := b.names[kind]
	created, err := b.command(kind, "create", "--label", browserTreeLabel+"="+b.tree, "--label", browserProjectLabel+"="+b.names["name"], name)
	if err != nil || created.ok {
		return err
	}
	exists, err = b.resourceExists(kind)
	if err != nil || exists {
		return err
	}
	return fmt.Errorf("creating %s %s failed: %s", kind, name, strings.TrimSpace(created.stderr))
}

func (b browserSidecar) remove(container string) error {
	result, err := b.command("rm", "-f", "-t", "5", container)
	if err != nil || result.ok {
		return err
	}
	state, err := b.inspect(container)
	if err != nil || state == nil {
		return err
	}
	if strings.Contains(result.stderr, "dependent containers") {
		return fmt.Errorf("%s is still used by agent containers that share its network; exit those agents first", container)
	}
	return fmt.Errorf("removing %s failed: %s", container, strings.TrimSpace(result.stderr))
}

func (b browserSidecar) checkSpec(state *browserContainer) error {
	var problems []string
	if state.Config.Labels[browserLauncherLabel] != "silo" {
		problems = append(problems, "not created by silo browser up")
	}
	volume, network := b.names["volume"], b.names["network"]
	if len(state.Mounts) != 1 || state.Mounts[0].Type != "volume" || state.Mounts[0].Name != volume || state.Mounts[0].Destination != "/data" {
		mounts := make([]string, 0, len(state.Mounts))
		for _, m := range state.Mounts {
			mounts = append(mounts, fmt.Sprintf("('%s', '%s', '%s')", m.Type, m.Name, m.Destination))
		}
		problems = append(problems, fmt.Sprintf("mounts [%s] instead of only volume %s at /data", strings.Join(mounts, ", "), volume))
	}
	host := state.HostConfig
	if !host.ReadonlyRootfs {
		problems = append(problems, "root filesystem is writable")
	}
	if len(host.PortBindings) != 0 {
		problems = append(problems, "ports are published")
	}
	var networkID string
	var imageEnv []string
	var netErr, envErr, volErr error
	var checks sync.WaitGroup
	checks.Go(func() { networkID, netErr = b.networkOwner() })
	checks.Go(func() { imageEnv, envErr = b.imageEnv(state.Image) })
	checks.Go(func() { _, volErr = b.volumeOwner() })
	checks.Wait()
	if netErr != nil {
		return netErr
	}
	attached := state.NetworkSettings.Networks
	if host.NetworkMode != "bridge" && host.NetworkMode != network {
		mode := host.NetworkMode
		if mode == "" {
			mode = "unknown"
		}
		problems = append(problems, fmt.Sprintf("network mode %s instead of network %s", mode, network))
	} else if len(attached) != 1 || networkID == "" || attached[network].NetworkID != networkID {
		var keys []string
		for key := range attached {
			keys = append(keys, key)
		}
		slices.Sort(keys)
		names := strings.Join(keys, " ")
		if names == "" {
			names = "none"
		}
		problems = append(problems, fmt.Sprintf("networks %s instead of only %s owned by this tree", names, network))
	}
	if state.Config.Hostname != state.ID[:min(12, len(state.ID))] {
		problems = append(problems, "hostname set instead of the runtime's default")
	}
	if envErr != nil {
		return envErr
	}
	allowed := map[string]bool{"HOSTNAME=" + state.Config.Hostname: true}
	for _, env := range imageEnv {
		allowed[env] = true
	}
	if b.runtime == "docker" {
		for _, proxy := range browserProxyVars {
			allowed[proxy+"="] = true
		}
	}
	var extra []string
	for _, env := range state.Config.Env {
		if !allowed[env] {
			name, _, _ := strings.Cut(env, "=")
			extra = append(extra, name)
		}
	}
	if len(extra) != 0 {
		slices.Sort(extra)
		problems = append(problems, "environment beyond the image's: "+strings.Join(slices.Compact(extra), " "))
	}
	if len(problems) != 0 {
		return fmt.Errorf("%s does not match the sidecar silo starts (%s); remove it and run: silo browser up", b.names["container"], strings.Join(problems, "; "))
	}
	return volErr
}

func (b browserSidecar) probe(container string) ([]string, error) {
	result, err := b.command("exec", container, "node", "--input-type=module", "-e", browserProbe)
	if err != nil {
		return nil, err
	}
	if !result.ok {
		return []string{"cdp", "playwright-mcp"}, nil
	}
	return strings.Fields(result.stdout), nil
}

func (b browserSidecar) waitReady(id string) error {
	timeout := 60.0
	if raw, set := os.LookupEnv("SILOAI_BROWSER_READY_TIMEOUT"); set {
		var err error
		timeout, err = strconv.ParseFloat(raw, 64)
		if err != nil {
			return err
		}
	}
	deadline := time.Now().Add(time.Duration(timeout * float64(time.Second)))
	for {
		missing, err := b.probe(id)
		if err != nil || len(missing) == 0 {
			return err
		}
		state, err := b.inspect(id)
		if err != nil {
			return err
		}
		if !browserRunning(state) || time.Now().After(deadline) {
			logs, err := b.command("logs", "--tail", "20", id)
			if err != nil {
				return err
			}
			tail := strings.TrimSpace(logs.stdout + logs.stderr)
			if tail != "" {
				tail = ":\n" + tail
			}
			return fmt.Errorf("%s is not ready (%s not answering correctly)%s", b.names["container"], strings.Join(missing, ", "), tail)
		}
		time.Sleep(time.Second)
	}
}

func (b browserSidecar) up(useStamp bool) (string, string, error) {
	if !b.enabled {
		return "", "", errors.New("browser is not enabled for this tree; add `browser: true` to .silo/silo.yaml")
	}
	state, err := b.ownedContainer()
	if err != nil {
		return "", "", err
	}
	result := "running"
	if !browserRunning(state) {
		for _, kind := range []string{"volume", "network"} {
			if _, err := b.resourceExists(kind); err != nil {
				return "", "", err
			}
		}
		env, err := b.imageEnv(b.names["image"])
		if err != nil {
			return "", "", err
		}
		for _, kind := range []string{"volume", "network"} {
			if err := b.ensureResource(kind); err != nil {
				return "", "", err
			}
		}
		if state != nil {
			// WHY: another launch may already have replaced this stopped container.
			if err := b.remove(state.ID); err != nil {
				return "", "", err
			}
		}
		started, err := b.command(b.runArgs(env)...)
		if err != nil {
			return "", "", err
		}
		state, err = b.ownedContainer()
		if err != nil {
			return "", "", err
		}
		if started.ok {
			result = "started"
		} else if !browserRunning(state) {
			return "", "", fmt.Errorf("starting %s failed: %s", b.names["container"], strings.TrimSpace(started.stderr))
		}
	}
	if state == nil {
		return "", "", fmt.Errorf("%s disappeared while starting", b.names["container"])
	}
	if err := b.checkSpec(state); err != nil {
		return "", "", err
	}
	if useStamp && result == "running" && b.readyStampValid(state, time.Now()) {
		return result, state.ID, nil
	}
	if err := b.waitReady(state.ID); err != nil {
		return "", "", errors.Join(err, b.clearReadyStamp())
	}
	if err := b.writeReadyStamp(state); err != nil {
		return "", "", err
	}
	return result, state.ID, nil
}

func (b browserSidecar) down(volume bool) error {
	state, err := b.ownedContainer()
	if err != nil {
		return err
	}
	if err := b.clearReadyStamp(); err != nil {
		return err
	}
	ownedVolume := false
	if volume {
		ownedVolume, err = b.volumeOwner()
		if err != nil {
			return err
		}
	}
	networkID, err := b.networkOwner()
	if err != nil {
		return err
	}
	var report []string
	if state != nil {
		if err := b.remove(state.ID); err != nil {
			return err
		}
		report = append(report, "removed "+b.names["container"])
	}
	if networkID != "" {
		removed, err := b.command("network", "rm", networkID)
		if err != nil {
			return err
		}
		if removed.ok {
			report = append(report, "removed network "+b.names["network"])
		} else {
			report = append(report, fmt.Sprintf("kept network %s: %s", b.names["network"], strings.TrimSpace(removed.stderr)))
		}
	}
	if ownedVolume {
		result, err := b.command("volume", "rm", b.names["volume"])
		if err != nil {
			return err
		}
		if result.exit != nil {
			return result.exit
		}
		report = append(report, "removed volume "+b.names["volume"])
	}
	if len(report) == 0 {
		report = append(report, b.names["container"]+" is not running")
	}
	fmt.Println(strings.Join(report, "\n"))
	return nil
}

func (b browserSidecar) status() error {
	state, err := b.ownedContainer()
	if err != nil {
		return err
	}
	lines := []string{fmt.Sprintf("enabled: %t", b.enabled), "container: " + b.names["container"], "image: " + b.names["image"], "volume: " + b.names["volume"], "network: " + b.names["network"]}
	if !browserRunning(state) {
		value := "absent"
		if state != nil {
			value = "stopped"
		}
		fmt.Println(strings.Join(append(lines, "state: "+value), "\n"))
		return exitCodeError{code: 3}
	}
	lines = append(lines, "state: running")
	if err := b.checkSpec(state); err != nil {
		fmt.Println(strings.Join(append(lines, "refused: "+err.Error()), "\n"))
		return exitCodeError{code: 1}
	}
	missing, err := b.probe(state.ID)
	if err != nil {
		return err
	}
	if len(missing) > 0 {
		if err := b.clearReadyStamp(); err != nil {
			return err
		}
	}
	for _, endpoint := range []struct{ name, url string }{{"playwright-mcp", browserMCPURL}, {"cdp", browserCDPURL}} {
		value := "ok"
		if slices.Contains(missing, endpoint.name) {
			value = "down"
		}
		lines = append(lines, fmt.Sprintf("%s: %s %s", endpoint.name, endpoint.url, value))
	}
	fmt.Println(strings.Join(lines, "\n"))
	if len(missing) != 0 {
		return exitCodeError{code: 1}
	}
	return nil
}
