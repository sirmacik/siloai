package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"siloai/core/internal/config"
	"siloai/core/internal/projecthome"
)

func TestBrowserCLIProcess(t *testing.T) {
	if os.Getenv("SILOAI_TEST_BROWSER_CLI") != "1" {
		return
	}
	index := slices.Index(os.Args, "--")
	if index == -1 || index+2 >= len(os.Args) {
		t.Fatal("missing test CLI command")
	}
	entry := runBrowser
	if os.Args[index+1] == "project_home" {
		entry = runProjectHome
	}
	if err := entry(os.Args[index+2:]); err != nil {
		var status exitCodeError
		if errors.As(err, &status) {
			if status.msg != "" {
				fmt.Fprintln(os.Stderr, status.msg)
			}
			os.Exit(status.code)
		}
		fmt.Fprintln(os.Stderr, err)
		os.Exit(2)
	}
	os.Exit(0)
}

func goBrowserCLI(t *testing.T, helper string, args ...string) ([]byte, error) {
	t.Helper()
	cmd := exec.Command(os.Args[0], append([]string{"-test.run=^TestBrowserCLIProcess$", "--", helper}, args...)...)
	lib, err := filepath.Abs("../lib")
	if err != nil {
		t.Fatal(err)
	}
	cmd.Env = append(os.Environ(), "SILOAI_TEST_BROWSER_CLI=1", "SILOAI_CORE_LIB_DIR="+lib)
	return cmd.CombinedOutput()
}

func browserFixture(t *testing.T) string {
	t.Helper()
	_, tree, _, _ := fixture(t)
	if err := os.Mkdir(filepath.Join(tree, ".silo"), 0700); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(tree, ".silo/silo.yaml"), "version: 1\nworkspace: cwd\nname: browser-test\nbrowser: true\n")
	return tree
}

func browserExitCode(err error) int {
	if err == nil {
		return 0
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return exit.ExitCode()
	}
	return -1
}

func TestBrowserCLILifecycle(t *testing.T) {
	tree := browserFixture(t)
	t.Setenv("BROWSER_FIXTURE", tree)
	t.Setenv("SILOAI_PODMAN_REMOTE", "0")
	t.Setenv("SYNTH_TOKEN", "test-token")
	t.Setenv("SILOAI_BROWSER_READY_TIMEOUT", "0")
	bin := t.TempDir()
	t.Setenv("PATH", bin+string(os.PathListSeparator)+os.Getenv("PATH"))
	fake := `#!/bin/bash
set -eu
cd "$BROWSER_FIXTURE"
case "${1-}" in --default-mounts-file=/dev/null) shift ;; esac
case "$1 ${2-}" in
  'container inspect') test -f running && cat state.json ;;
  'network inspect') test -f network && printf '[{"id":"network-id","labels":{"io.siloai.browser.tree":"%s"}}]\n' "$BROWSER_FIXTURE" ;;
  'volume inspect') test -f volume && echo "$BROWSER_FIXTURE" ;;
  'volume create') touch volume ;;
  'network create') touch network ;;
  'image inspect') echo '["PATH=/usr/bin"]' ;;
  'build '*) test -z "${SYNTH_TOKEN-}" && printf '%s\n' "$*" ;;
  'run '*) touch running ;;
  'exec '*) echo "$2" >> probes; if test -f missing; then cat missing; fi ;;
  'rm -f') rm -f running ;;
  'network rm') rm -f network ;;
  'volume rm') rm -f volume ;;
  *) exit 99 ;;
esac
`
	if err := os.WriteFile(filepath.Join(bin, "podman"), []byte(fake), 0700); err != nil {
		t.Fatal(err)
	}

	s := config.Project{Name: "browser-test"}
	names := projecthome.BrowserNames(tree, s)
	id := strings.Repeat("a", 64)
	state := fmt.Sprintf(`[{
		"Id":%q,"Image":"image-id","State":{"Running":true,"StartedAt":"now","Pid":42},
		"Config":{"Hostname":%q,"Labels":{"%s":%q,"%s":"silo"},"Env":["PATH=/usr/bin"]},
		"Mounts":[{"Type":"volume","Name":%q,"Destination":"/data"}],
		"HostConfig":{"ReadonlyRootfs":true,"PortBindings":{},"NetworkMode":"bridge"},
		"NetworkSettings":{"Networks":{%q:{"NetworkID":"network-id"}}}}]`,
		id, id[:12], browserTreeLabel, tree, browserLauncherLabel, names["volume"], names["network"])
	write(t, filepath.Join(tree, "state.json"), state)

	compare := func(op string, code int, reset func(), extra ...string) {
		t.Helper()
		args := append([]string{op, "--start", tree, "--runtime", "podman"}, extra...)
		if reset != nil {
			reset()
		}
		got, gotErr := goBrowserCLI(t, "browser", args...)
		if browserExitCode(gotErr) != code || bytes.Contains(got, []byte("private-value")) {
			t.Fatalf("%s: %q (%v), want status %d and redacted output", op, got, gotErr, code)
		}
	}
	remove := func(paths ...string) {
		t.Helper()
		for _, path := range paths {
			if err := os.Remove(filepath.Join(tree, path)); err != nil && !errors.Is(err, os.ErrNotExist) {
				t.Fatal(err)
			}
		}
	}
	compare("init", 0, nil)
	for _, name := range []string{"Containerfile", "entrypoint.sh"} {
		built, err := os.ReadFile(filepath.Join(tree, ".silo/browser", name))
		source, sourceErr := os.ReadFile(filepath.Join("../templates/browser", name))
		if err != nil || sourceErr != nil || !bytes.Equal(built, source) {
			t.Fatalf("template %s differs, errors %v %v", name, err, sourceErr)
		}
	}
	compare("init", 2, nil)
	compare("build", 0, nil, "--no-cache")
	compare("status", 3, nil)
	compare("up", 0, func() { remove("running", "volume", "network", "probes", ".silo/browser-ready.json") })
	compare("ensure", 0, nil)
	if raw, err := os.ReadFile(filepath.Join(tree, "probes")); err != nil || string(raw) != id+"\n" {
		t.Fatalf("expected a single probe of %s, got %q (%v)", id, raw, err)
	}
	compare("status", 0, nil)
	write(t, filepath.Join(tree, "missing"), "cdp\n")
	compare("status", 1, nil)
	remove("missing")
	write(t, filepath.Join(tree, "state.json"), strings.Replace(state, `"PATH=/usr/bin"`, `"SYNTH_TOKEN=private-value"`, 1))
	compare("status", 1, nil)
	write(t, filepath.Join(tree, "state.json"), state)
	compare("down", 0, func() {
		for _, file := range []string{"running", "volume", "network"} {
			write(t, filepath.Join(tree, file), "")
		}
	}, "--volume")
}

func TestBrowserSeedAndStamp(t *testing.T) {
	tree := browserFixture(t)
	seed := func(runner func(*testing.T, string, ...string) ([]byte, error)) {
		t.Helper()
		if out, err := runner(t, "project_home", "prepare", "--tree", tree, "--browser", "true"); err != nil {
			t.Fatalf("seed: %s (%v)", out, err)
		}
	}
	home := filepath.Join(tree, projecthome.HomeDir)
	if err := os.Mkdir(home, 0700); err != nil {
		t.Fatal(err)
	}
	claude := filepath.Join(home, ".claude.json")
	original := `{"keep": 9007199254740993, "mcpServers": {"playwright":{"url":"custom"}}}`
	write(t, claude, original)
	paths := []string{".claude.json", ".pi/agent/mcp.json", ".codex/config.toml"}
	readFiles := func() []string {
		t.Helper()
		var results []string
		for _, name := range paths {
			target := filepath.Join(home, name)
			data, err := os.ReadFile(target)
			if err != nil {
				t.Fatal(err)
			}
			if strings.HasSuffix(name, ".json") {
				var value any
				decoder := json.NewDecoder(bytes.NewReader(data))
				decoder.UseNumber()
				if err := decoder.Decode(&value); err != nil {
					t.Fatal(err)
				}
				data, err = json.Marshal(value)
				if err != nil {
					t.Fatal(err)
				}
			}
			results = append(results, string(data))
		}
		return results
	}
	if out, err := goBrowserCLI(t, "project_home", "prepare", "--tree", tree, "--browser", "true", "--dry-run"); err != nil ||
		!bytes.Contains(out, []byte("would add browser MCP server(s) chrome-devtools")) {
		t.Fatalf("dry run: %s (%v)", out, err)
	}
	seed(goBrowserCLI)
	got := readFiles()
	if !strings.Contains(got[0], `9007199254740993`) || !strings.Contains(got[0], `"url":"custom"`) ||
		!strings.Contains(got[1], "chrome-devtools") || !strings.Contains(got[2], "chrome-devtools") {
		t.Fatalf("seeded configs: %q", got)
	}
	statePath := browserSeedStatePath(tree, home)
	state, err := os.ReadFile(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(state, []byte(browserSeedDigest())) {
		t.Fatalf("invalid seed state: %s", state)
	}
	write(t, claude, original)
	seed(goBrowserCLI)
	if raw, err := os.ReadFile(claude); err != nil || string(raw) != original {
		t.Fatalf("reseed did not honor the applied stamp: %q (%v)", raw, err)
	}
}

func TestBrowserReadyStamp(t *testing.T) {
	b := browserSidecar{tree: browserFixture(t)}
	state := &browserContainer{ID: "container", Image: "image"}
	state.State.StartedAt = "started"
	state.State.Pid = float64(42)
	if err := b.writeReadyStamp(state); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	if !b.readyStampValid(state, now) || b.readyStampValid(state, now.Add(901*time.Second)) {
		t.Fatal("stamp did not expire after 900 seconds")
	}
	state.State.Pid = float64(43)
	if b.readyStampValid(state, now) {
		t.Fatal("stamp accepted a restarted browser")
	}
	state.State.Pid = float64(42)
	if err := os.Chmod(b.stampPath(), 0644); err != nil {
		t.Fatal(err)
	}
	if b.readyStampValid(state, now) {
		t.Fatal("stamp accepted a nonprivate file")
	}
	if got := fmt.Sprintf("%x", sha256.Sum256([]byte(browserProbe))); got != "c13e04b54a499d89541dd5f55fa8cd2d8fcc0776f0e9c03813be04679d6a3209" {
		t.Fatalf("probe digest: %s", got)
	}
}

func TestBrowserRunArgsRuntimeControls(t *testing.T) {
	tree := browserFixture(t)
	names := projecthome.BrowserNames(tree, config.Project{Name: "browser-test"})
	for _, tc := range []struct{ runtime, remote string }{
		{"podman", "0"},
		{"podman", "1"},
		{"docker", "0"},
	} {
		t.Run(tc.runtime+"-remote-"+tc.remote, func(t *testing.T) {
			t.Setenv("SILOAI_PODMAN_REMOTE", tc.remote)
			b := browserSidecar{runtime: tc.runtime, tree: tree, names: names}
			got := b.runArgs([]string{"PATH=/usr/bin", "HOME=/data"})
			want := []string{"run", "-d", "--name", names["container"], "--init", "--network=" + names["network"]}
			if tc.runtime == "podman" {
				if tc.remote == "0" {
					want = append([]string{"--default-mounts-file=/dev/null"}, want...)
					want = append(want, "--env-host=false")
				}
				want = append(want, "--http-proxy=false", "--unsetenv-all", "--env=PATH=/usr/bin", "--env=HOME=/data")
			} else {
				want = append(want, "--env=http_proxy=", "--env=https_proxy=", "--env=ftp_proxy=", "--env=no_proxy=",
					"--env=HTTP_PROXY=", "--env=HTTPS_PROXY=", "--env=FTP_PROXY=", "--env=NO_PROXY=")
			}
			want = append(want, "--label", "io.siloai.browser.tree="+tree, "--label", "io.siloai.project="+names["name"],
				"--label", "io.siloai.browser.launcher=silo", "--read-only", "--tmpfs", "/tmp:rw,nosuid,nodev,size=1g",
				"--cap-drop=ALL", "--security-opt=no-new-privileges", "--pids-limit=1024", "--memory=2g",
				"-v", names["volume"]+":/data", names["image"])
			if !slices.Equal(got, want) {
				t.Fatalf("sidecar arguments:\n%q\nwant:\n%q", got, want)
			}
		})
	}
}
