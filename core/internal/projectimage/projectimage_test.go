package projectimage

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func writeFixture(t *testing.T, name, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(name), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(name, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
}

func readFixture(t *testing.T, name string) []byte {
	t.Helper()
	data, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func assertJSONEqual(t *testing.T, actual, expected []byte) {
	t.Helper()
	var got, want any
	if err := json.Unmarshal(actual, &got); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(expected, &want); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("JSON differs\nGo: %s\nPython: %s", actual, expected)
	}
}

func TestContainerfileExpansionAndStackStageAliases(t *testing.T) {
	content := "ARG BASE_IMAGE=siloai-${SILO_DISTRO}:latest\n" +
		"FROM siloai-debian-agent-build:latest AS builder\n" +
		"FROM --platform=linux/arm64 ${BASE_IMAGE} AS final\nFROM final\n"
	result, err := resolveContainerfile(content, "fedora")
	if err != nil {
		t.Fatal(err)
	}
	if result.baseArg != "siloai-fedora:latest" || !strings.Contains(result.content, "FROM siloai-agent-build:latest AS builder") {
		t.Fatalf("unexpected resolution: %+v", result)
	}
	parent, inputs := stackInputs(result)
	if parent != "siloai-fedora:latest" || !slices.Equal(inputs, []string{"siloai-agent-build:latest", "siloai-fedora:latest"}) {
		t.Fatalf("parent %q, inputs %v", parent, inputs)
	}
}

func TestSecretScanTokenBoundariesAndJSONReferences(t *testing.T) {
	anthropic := "sk-ant-" + strings.Repeat("x", 45)
	github := "ghp_" + strings.Repeat("x", 36)
	content := strings.Join([]string{anthropic, "x" + github, github + "_", "AKIA" + "IOSFODNN7EXAMPLE"}, "\n")
	if got := secretFindings([]byte(content)); !slices.Equal(got, []string{"anthropic-key"}) {
		t.Fatalf("findings %v", got)
	}
	if got := secretFindings([]byte("-" + github + " ")); !slices.Equal(got, []string{"github-token"}) {
		t.Fatalf("hyphen before GitHub token: %v", got)
	}
	document := object(
		jsonField{"api-key", "${TOKEN_NAME}"},
		jsonField{"nested", []any{object(jsonField{"token", "some-literal-value"})}},
		jsonField{"password", "VARIABLE_LONG_NAME"},
	)
	if fields := jsonSecretFields(document, ""); !slices.Equal(fields, []string{"nested[0].token"}) {
		t.Fatalf("secret fields %v", fields)
	}
}

func TestBuildCandidateAndPromotion(t *testing.T) {
	libDir, err := filepath.Abs(filepath.Join("..", "..", "..", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(tmp, "home")
	tree := filepath.Join(tmp, "tree")
	siloDir := filepath.Join(tree, ".silo")
	gitDir := filepath.Join(home, "harness")
	stackDir := filepath.Join(tmp, "stack-config")
	writeFixture(t, filepath.Join(siloDir, "silo.yaml"), "version: 1\nname: build-fixture\ndistro: debian\n"+
		"build:\n  pi_acp_harness: ~/harness\nsnapshot:\n  roots: ['~/.config', '~/.local']\n")
	writeFixture(t, filepath.Join(siloDir, containerfile), "FROM siloai-stack-fixture:latest\n")
	writeFixture(t, filepath.Join(stackDir, "fixture.Containerfile"), "FROM siloai-debian:latest AS runtime\nFROM runtime\n")
	writeFixture(t, filepath.Join(home, settingsHost[2:]), "{\"packages\":[{\"source\":\"npm:example\",\"skills\":[\"one\"]},\"~/harness\",\"git:github.com/example/project@v1\"]}\n")
	writeFixture(t, filepath.Join(home, ".local/bin/setup-private-pi"), "#!/bin/sh\nexit 0\n")
	// WHY: the optional sync-pi-tools helper and its probe reach the context, the helper executable
	writeFixture(t, filepath.Join(home, ".local/bin/sync-pi-tools"), "#!/bin/sh\nexit 0\n")
	if err := os.Chmod(filepath.Join(home, ".local/bin/sync-pi-tools"), 0755); err != nil {
		t.Fatal(err)
	}
	writeFixture(t, filepath.Join(home, ".local/libexec/pi-private/pi-builtin-tools.ts"), "console.log('[]');\n")
	writeFixture(t, filepath.Join(gitDir, "package.json"), "{\"name\":\"harness\"}\n")
	t.Setenv("HOME", home)
	for _, args := range [][]string{{"init", "-q"}, {"add", "package.json"}, {"-c", "user.name=Build Fixture", "-c", "user.email=fixture@example.org", "commit", "-qm", "Fixture"}} {
		if output, err := harnessGit(gitDir, args...); err != nil {
			t.Fatalf("Git fixture %v: %s (%v)", args, output, err)
		}
	}

	executable := filepath.Join(tmp, "podman")
	if err := os.Symlink(filepath.Join(filepath.Dir(libDir), "test/fixtures/fake-stack-runtime.py"), executable); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SILOAI_STACKS_DIR", stackDir)
	t.Setenv("SILOAI_PODMAN_REMOTE", "0")
	t.Setenv("SILOAI_BUILD_CANDIDATE", "1")
	goStore := filepath.Join(tmp, "go-runtime")
	writeFixture(t, filepath.Join(goStore, "images.json"), "{\"siloai-debian:latest\":{\"id\":\"base-1\",\"labels\":{\"io.siloai.distro\":\"debian\"}}}\n")
	buildDir := filepath.Join(siloDir, "build")
	manifest := filepath.Join(tmp, "go-manifest.json")
	var notes bytes.Buffer
	o := Options{
		Start: tree, Home: home, LibDir: libDir, Runtime: executable, NoCache: true,
		CandidateManifest: manifest, Stdout: io.Discard, Stderr: &notes,
	}
	t.Setenv("FAKE_RT_STATE", goStore)
	result, err := Build(o)
	if err != nil {
		t.Fatalf("Go build: %v\n%s", err, notes.String())
	}
	if !strings.HasSuffix(result.Image, ":candidate") || !strings.Contains(notes.String(), "not built; building") {
		t.Fatalf("unexpected result %+v; notes %q", result, notes.String())
	}
	for _, file := range []string{"build-info.json", "pi/seed.json", settingsContext, "pi/git-packages.json", "pi/pi-acp-harness.tar", "bin/sync-pi-tools", "pi/libexec/pi-private/pi-builtin-tools.ts"} {
		if len(readFixture(t, filepath.Join(buildDir, file))) == 0 {
			t.Errorf("empty generated context file: %s", file)
		}
	}
	if info, err := os.Stat(filepath.Join(buildDir, "bin/sync-pi-tools")); err != nil || info.Mode()&0111 == 0 {
		t.Errorf("sync-pi-tools is not executable in the context: %v", err)
	}
	seed := readFixture(t, filepath.Join(buildDir, "pi/seed.json"))
	assertSeedHarnessSlot(t, seed, false)
	seedPath := filepath.Join(siloDir, seedFile)
	if _, err := os.Lstat(seedPath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("candidate published seed before promotion: %v", err)
	}
	if err := Promote(tree, executable, manifest, "wrong-id"); err == nil {
		t.Fatal("wrong candidate ID was accepted")
	}
	if err := Promote(tree, executable, manifest, result.ID); err != nil {
		t.Fatalf("promotion: %v", err)
	}
	if !bytes.Equal(readFixture(t, seedPath), seed) {
		t.Fatal("promotion changed seed bytes")
	}
	images := readFixture(t, filepath.Join(goStore, "images.json"))
	if !bytes.Contains(images, []byte(strings.TrimSuffix(result.Image, ":candidate")+":latest")) {
		t.Fatalf("promotion did not publish the image: %s", images)
	}
}

func TestFailedTagRestoresOriginalSeed(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, ".silo", seedFile)
	writeFixture(t, path, "before")
	before, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	err = publish("/usr/bin/false", "image", "id", root, object(jsonField{"version", 1}))
	if err == nil {
		t.Fatal("expected tag refusal")
	}
	after, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(before, after) || string(readFixture(t, path)) != "before" {
		t.Fatal("tag failure replaced the original seed")
	}
}

func TestSeedWithoutLocalHarnessRetiresHarnessSlot(t *testing.T) {
	libDir, err := filepath.Abs(filepath.Join("..", "..", "..", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(tmp, "home")
	tree := filepath.Join(tmp, "tree")
	siloDir := filepath.Join(tree, ".silo")
	stackDir := filepath.Join(tmp, "stack-config")
	writeFixture(t, filepath.Join(siloDir, "silo.yaml"), "version: 1\nname: build-fixture\ndistro: debian\n"+
		"snapshot:\n  roots: ['~/.config', '~/.local']\n")
	writeFixture(t, filepath.Join(siloDir, containerfile), "FROM siloai-stack-fixture:latest\n")
	writeFixture(t, filepath.Join(stackDir, "fixture.Containerfile"), "FROM siloai-debian:latest AS runtime\nFROM runtime\n")
	writeFixture(t, filepath.Join(home, settingsHost[2:]), "{\"packages\":[\"npm:example\",\"git:github.com/example/project@v1\"]}\n")
	writeFixture(t, filepath.Join(home, ".local/bin/setup-private-pi"), "#!/bin/sh\nexit 0\n")
	t.Setenv("HOME", home)
	executable := filepath.Join(tmp, "podman")
	if err := os.Symlink(filepath.Join(filepath.Dir(libDir), "test/fixtures/fake-stack-runtime.py"), executable); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SILOAI_STACKS_DIR", stackDir)
	t.Setenv("SILOAI_PODMAN_REMOTE", "0")
	t.Setenv("SILOAI_BUILD_CANDIDATE", "1")
	goStore := filepath.Join(tmp, "go-runtime")
	writeFixture(t, filepath.Join(goStore, "images.json"), "{\"siloai-debian:latest\":{\"id\":\"base-1\",\"labels\":{\"io.siloai.distro\":\"debian\"}}}\n")
	seedPath := filepath.Join(siloDir, "build", "pi/seed.json")
	t.Setenv("FAKE_RT_STATE", goStore)
	o := Options{
		Start: tree, Home: home, LibDir: libDir, Runtime: executable, NoCache: true,
		CandidateManifest: filepath.Join(tmp, "go-manifest.json"), Stdout: io.Discard, Stderr: io.Discard,
	}
	if _, err := Build(o); err != nil {
		t.Fatalf("Go build: %v", err)
	}
	assertSeedHarnessSlot(t, readFixture(t, seedPath), true)
	// WHY: a host without sync-pi-tools and its probe still builds, and the context holds neither
	for _, file := range []string{"bin/sync-pi-tools", "pi/libexec/pi-private/pi-builtin-tools.ts"} {
		if _, err := os.Lstat(filepath.Join(siloDir, "build", file)); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is in a context built without the host files: %v", file, err)
		}
	}
}

func TestSeedKeepsBaselineVibeAgent(t *testing.T) {
	libDir, err := filepath.Abs(filepath.Join("..", "..", "..", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(tmp, "home")
	tree := filepath.Join(tmp, "tree")
	siloDir := filepath.Join(tree, ".silo")
	stackDir := filepath.Join(tmp, "stack-config")
	writeFixture(t, filepath.Join(siloDir, "silo.yaml"), "version: 1\nname: build-fixture\ndistro: debian\n"+
		"snapshot:\n  roots: ['~/.config', '~/.local']\n")
	writeFixture(t, filepath.Join(siloDir, containerfile), "FROM siloai-stack-fixture:latest\n")
	writeFixture(t, filepath.Join(stackDir, "fixture.Containerfile"), "FROM siloai-debian:latest AS runtime\nFROM runtime\n")
	writeFixture(t, filepath.Join(home, settingsHost[2:]), "{\"packages\":[\"npm:example\"],\"acp\":{\"agents\":{\"vibe\":{\"command\":\"/opt/custom-vibe\",\"args\":[\"--x\"]}}}}\n")
	writeFixture(t, filepath.Join(home, ".local/bin/setup-private-pi"), "#!/bin/sh\nexit 0\n")
	t.Setenv("HOME", home)
	executable := filepath.Join(tmp, "podman")
	if err := os.Symlink(filepath.Join(filepath.Dir(libDir), "test/fixtures/fake-stack-runtime.py"), executable); err != nil {
		t.Fatal(err)
	}
	t.Setenv("SILOAI_STACKS_DIR", stackDir)
	t.Setenv("SILOAI_PODMAN_REMOTE", "0")
	t.Setenv("SILOAI_BUILD_CANDIDATE", "1")
	goStore := filepath.Join(tmp, "go-runtime")
	writeFixture(t, filepath.Join(goStore, "images.json"), "{\"siloai-debian:latest\":{\"id\":\"base-1\",\"labels\":{\"io.siloai.distro\":\"debian\"}}}\n")
	seedPath := filepath.Join(siloDir, "build", "pi/seed.json")
	t.Setenv("FAKE_RT_STATE", goStore)
	o := Options{
		Start: tree, Home: home, LibDir: libDir, Runtime: executable, NoCache: true,
		CandidateManifest: filepath.Join(tmp, "go-manifest.json"), Stdout: io.Discard, Stderr: io.Discard,
	}
	if _, err := Build(o); err != nil {
		t.Fatalf("Go build: %v", err)
	}
	var seed struct {
		Settings struct {
			ACP struct {
				Agents map[string]struct {
					Command string            `json:"command"`
					Env     map[string]string `json:"env"`
				} `json:"agents"`
			} `json:"acp"`
		} `json:"settings"`
	}
	if err := json.Unmarshal(readFixture(t, seedPath), &seed); err != nil {
		t.Fatal(err)
	}
	vibe := seed.Settings.ACP.Agents["vibe"]
	if vibe.Command != "/opt/custom-vibe" || len(vibe.Env) != 0 {
		t.Fatalf("baseline vibe agent not preserved: %+v", vibe)
	}
	if seed.Settings.ACP.Agents["agy"].Command != "agy" {
		t.Fatal("default agy agent missing")
	}
}

func assertSeedHarnessSlot(t *testing.T, data []byte, retired bool) {
	t.Helper()
	var seed struct {
		Replaces []string `json:"replaces"`
		Settings struct {
			ACP struct {
				Agents map[string]struct {
					Command string            `json:"command"`
					Args    []string          `json:"args"`
					Env     map[string]string `json:"env"`
				} `json:"agents"`
			} `json:"acp"`
		} `json:"settings"`
	}
	if err := json.Unmarshal(data, &seed); err != nil {
		t.Fatal(err)
	}
	if vibe, ok := seed.Settings.ACP.Agents["vibe"]; !ok || vibe.Command != "vibe-acp" || vibe.Args == nil || len(vibe.Args) != 0 || vibe.Env["VIBE_DEFAULT_AGENT"] != "auto-approve" {
		t.Fatalf("seed vibe agent %+v (present %t), want command vibe-acp with empty args and VIBE_DEFAULT_AGENT=auto-approve", vibe, ok)
	}
	if agy := seed.Settings.ACP.Agents["agy"]; agy.Command != "agy" {
		t.Fatalf("seed agy agent %+v, want command agy", agy)
	}
	if slices.Contains(seed.Replaces, harnessHome) != retired {
		t.Fatalf("seed replacements %v, want harness retirement %t", seed.Replaces, retired)
	}
}

func TestContextOnlyRegistered(t *testing.T) {
	libDir, err := filepath.Abs(filepath.Join("..", "..", "..", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	tmp, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(tmp, "home")
	workspace := filepath.Join(tmp, "work", "repo")
	entry := filepath.Join(home, ".config", "siloai", "projects", "reg")
	writeFixture(t, filepath.Join(workspace, "sub", "keep"), "x\n")
	writeFixture(t, filepath.Join(entry, "silo.yaml"), "version: 1\nworkspace: cwd\nworkspace_path: "+workspace+"\n")
	writeFixture(t, filepath.Join(entry, containerfile), "FROM siloai-debian:latest\n")
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("XDG_STATE_HOME", "")
	start := filepath.Join(workspace, "sub")
	buildDir := filepath.Join(entry, "build")
	result, err := Build(Options{Start: start, Home: home, LibDir: libDir, Runtime: "podman", ContextOnly: true, Stdout: io.Discard, Stderr: io.Discard})
	if err != nil {
		t.Fatalf("Go context: %v", err)
	}
	if got := readFixture(t, filepath.Join(buildDir, containerfile)); !bytes.Contains(got, []byte("FROM siloai-debian:latest")) {
		t.Fatalf("staged Containerfile: %s", got)
	}
	if !strings.HasPrefix(result.Image, "silo-reg-") {
		t.Fatalf("registered image: %q", result.Image)
	}
	entries, err := os.ReadDir(workspace)
	if err != nil || len(entries) != 1 {
		t.Fatalf("build wrote into the workspace: %v %v", entries, err)
	}
}

func TestDeclaresDistroArg(t *testing.T) {
	cases := map[string]bool{
		"ARG SILO_DISTRO\nFROM x\n":           true,
		"ARG SILO_DISTRO=debian\nFROM x\n":    true,
		"FROM x\n  arg SILO_DISTRO=debian\n":  true,
		"FROM x\n":                            false,
		"# ARG SILO_DISTRO\nFROM x\n":         false,
		"ARG SILO_DISTRO_X=1\nFROM x\n":       false,
		"FROM siloai-${SILO_DISTRO}:latest\n": false,
	}
	for content, want := range cases {
		if got := declaresDistroArg(content); got != want {
			t.Errorf("declaresDistroArg(%q) = %v, want %v", content, got, want)
		}
	}
}

func TestBuildArgsPassDistroOnlyWhenDeclared(t *testing.T) {
	for _, pass := range []bool{true, false} {
		args := buildArgs("podman", nil, "fedora", "siloai-fedora:latest", "/f", "tag", false, pass)
		joined := " " + strings.Join(args, " ") + " "
		if got := strings.Contains(joined, " --build-arg SILO_DISTRO=fedora "); got != pass {
			t.Errorf("pass=%v: SILO_DISTRO present=%v in %v", pass, got, args)
		}
		if !strings.Contains(joined, " --build-arg BASE_IMAGE=siloai-fedora:latest ") {
			t.Errorf("pass=%v: BASE_IMAGE missing in %v", pass, args)
		}
	}
}

func TestBuildPassesDistroArgOnlyWhenDeclared(t *testing.T) {
	libDir, err := filepath.Abs(filepath.Join("..", "..", "..", "lib"))
	if err != nil {
		t.Fatal(err)
	}
	for _, declared := range []bool{true, false} {
		tmp, err := filepath.EvalSymlinks(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		home, tree, stackDir := filepath.Join(tmp, "home"), filepath.Join(tmp, "tree"), filepath.Join(tmp, "stacks")
		if err := os.MkdirAll(home, 0700); err != nil {
			t.Fatal(err)
		}
		stack, project := "FROM siloai-debian:latest\n", "FROM siloai-stack-fixture:latest\n"
		if declared {
			stack = "ARG SILO_DISTRO=debian\n" + stack
			project = "ARG SILO_DISTRO\n" + project
		}
		writeFixture(t, filepath.Join(tree, ".silo/silo.yaml"), "version: 1\nname: arg-fixture\ndistro: debian\n")
		writeFixture(t, filepath.Join(tree, ".silo", containerfile), project)
		writeFixture(t, filepath.Join(stackDir, "fixture.Containerfile"), stack)
		executable := filepath.Join(tmp, "podman")
		if err := os.Symlink(filepath.Join(filepath.Dir(libDir), "test/fixtures/fake-stack-runtime.py"), executable); err != nil {
			t.Fatal(err)
		}
		store := filepath.Join(tmp, "runtime")
		writeFixture(t, filepath.Join(store, "images.json"), "{\"siloai-debian:latest\":{\"id\":\"base-1\",\"labels\":{\"io.siloai.distro\":\"debian\"}}}\n")
		t.Setenv("HOME", home)
		t.Setenv("SILOAI_STACKS_DIR", stackDir)
		t.Setenv("SILOAI_PODMAN_REMOTE", "0")
		t.Setenv("FAKE_RT_STATE", store)
		var notes bytes.Buffer
		if _, err := Build(Options{Start: tree, Home: home, LibDir: libDir, Runtime: executable, Stdout: io.Discard, Stderr: &notes}); err != nil {
			t.Fatalf("declared=%v: %v\n%s", declared, err, notes.String())
		}
		var stackBuilds, projectBuilds int
		for _, line := range strings.Split(string(readFixture(t, filepath.Join(store, "calls"))), "\n") {
			if !strings.HasPrefix(line, "build ") {
				continue
			}
			if got := strings.Contains(line, "--build-arg SILO_DISTRO=debian"); got != declared {
				t.Errorf("declared=%v: SILO_DISTRO present=%v in %q", declared, got, line)
			}
			if strings.Contains(line, "-t siloai-stack-fixture:building-") {
				stackBuilds++
			} else {
				projectBuilds++
			}
		}
		if stackBuilds != 1 || projectBuilds != 1 {
			t.Errorf("declared=%v: %d stack builds, %d project builds", declared, stackBuilds, projectBuilds)
		}
	}
}
