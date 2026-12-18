package ociruntime

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
)

var (
	builderName      = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$`)
	sensitiveEnvName = regexp.MustCompile(`(?i)KEY|TOKEN|SECRET|PASSWORD|CREDENTIAL|AUTH`)
)

func PodmanIsolationGlobals(adapter string) []string {
	if filepath.Base(adapter) != "podman" {
		return nil
	}
	remote := os.Getenv("SILOAI_PODMAN_REMOTE")
	if remote == "1" || (remote != "0" && (runtime.GOOS == "darwin" || os.Getenv("CONTAINER_HOST") != "" || os.Getenv("CONTAINER_CONNECTION") != "")) {
		return nil
	}
	return []string{"--default-mounts-file=/dev/null"}
}

func DockerBuilderArgs(adapter string) ([]string, error) {
	if filepath.Base(adapter) != "docker" {
		return nil, nil
	}
	name := os.Getenv("SILOAI_DOCKER_BUILDER")
	args := []string{"buildx", "inspect"}
	if name != "" {
		if !builderName.MatchString(name) {
			return nil, fmt.Errorf("SILOAI_DOCKER_BUILDER '%s' is not a builder name", name)
		}
		args = append(args, name)
	}
	output, err := exec.Command(adapter, args...).Output()
	driver := "unknown"
	if err == nil {
		for line := range strings.SplitSeq(string(output), "\n") {
			if fields := strings.Fields(line); strings.HasPrefix(line, "Driver:") && len(fields) > 1 {
				driver = fields[1]
				break
			}
		}
	}
	if driver != "docker" {
		label := name
		if label == "" {
			label = "(current)"
		}
		return nil, fmt.Errorf("the Docker builder %s uses the '%s' driver; silo builds need the 'docker' driver (it loads images into the local store). Select one for silo only with SILOAI_DOCKER_BUILDER=desktop-linux (or 'default'); see 'docker buildx ls'", label, driver)
	}
	if name == "" {
		return nil, nil
	}
	return []string{"--builder", name}, nil
}

func BuildEnv() []string {
	env := make([]string, 0)
	for _, entry := range os.Environ() {
		name, _, _ := strings.Cut(entry, "=")
		if !sensitiveEnvName.MatchString(name) {
			env = append(env, entry)
		}
	}
	return env
}
