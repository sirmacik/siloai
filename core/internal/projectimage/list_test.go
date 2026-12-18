package projectimage

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func fakeRuntime(t *testing.T, built map[string]string) string {
	t.Helper()
	var script strings.Builder
	script.WriteString("#!/bin/sh\nwhile case \"$1\" in --*) true ;; *) false ;; esac; do shift; done\nif [ \"$1\" = version ]; then exit 0; fi\nfor last; do :; done\nif [ \"$1\" = image ] && [ \"$2\" = inspect ]; then\n  case \"$last\" in\n")
	for image, distro := range built {
		label := distro
		if label == "" {
			label = "<no value>"
		}
		script.WriteString("    " + image + ") echo '" + label + "'; exit 0 ;;\n")
	}
	script.WriteString("  esac\n  exit 1\nfi\nexit 1\n")
	path := filepath.Join(t.TempDir(), "podman")
	if err := os.WriteFile(path, []byte(script.String()), 0755); err != nil {
		t.Fatal(err)
	}
	return path
}

func listFixture(t *testing.T) (home, libDir string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home = filepath.Join(base, "home")
	for _, dir := range []string{home, filepath.Join(home, ".config", "siloai", "projects"), filepath.Join(base, "repo", "lib")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("XDG_STATE_HOME", "")
	t.Setenv("SILOAI_STACKS_DIR", "")
	t.Setenv("SILOAI_PODMAN_REMOTE", "0")
	return home, filepath.Join(base, "repo", "lib")
}

func register(t *testing.T, home, name, config string, containerfile bool) string {
	t.Helper()
	dir := filepath.Join(home, ".config", "siloai", "projects", name)
	writeFixture(t, filepath.Join(dir, "silo.yaml"), config)
	if containerfile {
		writeFixture(t, filepath.Join(dir, "Containerfile"), "FROM siloai-debian:latest\n")
	}
	return dir
}

func TestListProjectsAndStacks(t *testing.T) {
	home, lib := listFixture(t)
	for _, name := range []string{"alpha", "beta", "gamma"} {
		if err := os.MkdirAll(filepath.Join(home, "ws", name), 0700); err != nil {
			t.Fatal(err)
		}
	}
	register(t, home, "beta", "version: 1\nworkspace_path: ~/ws/beta\nimage: example/beta:1\n", false)
	register(t, home, "alpha", "version: 1\nworkspace_path: ~/ws/alpha\ndistro: fedora\n", true)
	register(t, home, "gamma", "version: 1\nworkspace_path: ~/ws/gamma\n", false)
	register(t, home, "broken", "version: 1\nworkspace_path: ~/ws/missing\n", true)
	register(t, home, "BadName", "version: 1\nworkspace_path: ~/ws/alpha\n", false)
	writeFixture(t, filepath.Join(home, ".config", "siloai", "projects", "malformed", "silo.yaml"), "version: [\n")
	if err := os.Chmod(filepath.Join(home, ".config", "siloai", "projects", "malformed"), 0700); err != nil {
		t.Fatal(err)
	}
	writeFixture(t, filepath.Join(home, ".config", "silo", "stacks.d", "web.Containerfile"), "FROM siloai-debian:latest\n")
	writeFixture(t, filepath.Join(home, ".config", "silo", "stacks.d", "notes.txt"), "x")
	t.Setenv("SILOAI_STACKS_DIR", filepath.Join(home, "shipped"))
	writeFixture(t, filepath.Join(home, "shipped", "web.Containerfile"), "FROM siloai-debian:latest\n")
	writeFixture(t, filepath.Join(home, "shipped", "go.Containerfile"), "FROM siloai-debian:latest\n")

	register(t, home, "linked", "version: 1\nworkspace_path: ~/ws/gamma\n", false)
	if err := os.Symlink(filepath.Join(home, "shipped", "go.Containerfile"), filepath.Join(home, ".config", "siloai", "projects", "linked", "Containerfile")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(home, "shipped", "go.Containerfile"), filepath.Join(home, ".config", "silo", "stacks.d", "go.Containerfile")); err != nil {
		t.Fatal(err)
	}

	alphaTree := filepath.Join(home, "ws", "alpha")
	runtime := fakeRuntime(t, map[string]string{"example/beta:1": "", "siloai-stack-go:latest": "debian"})
	listing := List(ListOptions{Home: home, LibDir: lib, Runtime: runtime})
	if !listing.Runtime.Available {
		t.Fatalf("runtime should be available: %+v", listing.Runtime)
	}
	names := []string{}
	byName := map[string]ProjectEntry{}
	for _, p := range listing.Projects {
		names = append(names, p.Name)
		byName[p.Name] = p
	}
	if got := strings.Join(names, ","); got != "BadName,alpha,beta,broken,gamma,linked,malformed" {
		t.Fatalf("projects not sorted or incomplete: %s", got)
	}
	alpha := byName["alpha"]
	if alpha.Status != "ok" || alpha.Distro != "fedora" || alpha.WorkspacePath != alphaTree || alpha.Built != StatusNotBuilt ||
		!strings.HasPrefix(alpha.Image, "silo-alpha-") || !strings.HasSuffix(alpha.Image, ":latest") || len(alpha.Image) != len("silo-alpha-:latest")+64 {
		t.Fatalf("alpha: %+v", alpha)
	}
	if beta := byName["beta"]; beta.Image != "example/beta:1" || beta.Built != StatusBuilt || beta.Distro != "debian" {
		t.Fatalf("beta: %+v", beta)
	}
	if gamma := byName["gamma"]; gamma.Image != "-" || gamma.Built != "-" || gamma.Status != "ok" {
		t.Fatalf("gamma: %+v", gamma)
	}
	for _, bad := range []string{"broken", "BadName", "malformed"} {
		if p := byName[bad]; p.Status != "error" || p.Error == "" || p.Image != "-" || p.Distro != "-" {
			t.Fatalf("%s should be an inline error: %+v", bad, p)
		}
	}
	if !strings.Contains(byName["broken"].Error, "does not exist") {
		t.Fatalf("broken error: %s", byName["broken"].Error)
	}
	if linked := byName["linked"]; linked.Image != "-" {
		t.Fatalf("a symlinked Containerfile is not a managed image: %+v", linked)
	}
	if len(listing.Stacks) != 2 || listing.Stacks[0].Name != "go" || listing.Stacks[1].Name != "web" {
		t.Fatalf("stacks: %+v", listing.Stacks)
	}
	goStack, web := listing.Stacks[0], listing.Stacks[1]
	if len(goStack.Shadows) != 0 {
		t.Fatalf("a symlink to the same file must not shadow itself: %+v", goStack)
	}
	if goStack.Built != StatusBuilt || goStack.Distro != "debian" || goStack.Image != "siloai-stack-go:latest" {
		t.Fatalf("go stack: %+v", goStack)
	}
	if web.Built != StatusNotBuilt || web.Distro != "-" || !strings.HasPrefix(web.File, filepath.Join(home, ".config", "silo", "stacks.d")) ||
		len(web.Shadows) != 1 || web.Shadows[0] != filepath.Join(home, "shipped", "web.Containerfile") {
		t.Fatalf("web stack should shadow the shipped one: %+v", web)
	}

	var first, second, table bytes.Buffer
	if err := listing.WriteJSON(&first); err != nil {
		t.Fatal(err)
	}
	if err := List(ListOptions{Home: home, LibDir: lib, Runtime: runtime}).WriteJSON(&second); err != nil {
		t.Fatal(err)
	}
	if first.String() != second.String() {
		t.Fatal("JSON output is not deterministic")
	}
	if err := listing.WriteTable(&table); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"Registered projects", "Stacks", "! broken:", "(overrides " + filepath.Join(home, "shipped", "web.Containerfile") + ")", "NAME"} {
		if !strings.Contains(table.String(), want) {
			t.Fatalf("table lacks %q:\n%s", want, table.String())
		}
	}
}

func TestListWithoutRuntimeReportsUnknown(t *testing.T) {
	home, lib := listFixture(t)
	if err := os.MkdirAll(filepath.Join(home, "ws"), 0700); err != nil {
		t.Fatal(err)
	}
	register(t, home, "alpha", "version: 1\nworkspace_path: ~/ws\n", true)
	writeFixture(t, filepath.Join(home, ".config", "silo", "stacks.d", "web.Containerfile"), "FROM siloai-debian:latest\n")
	listing := List(ListOptions{Home: home, LibDir: lib, Runtime: filepath.Join(home, "no-such-runtime")})
	if listing.Runtime.Available || listing.Projects[0].Built != StatusUnknown || listing.Stacks[0].Built != StatusUnknown {
		t.Fatalf("expected unknown built status: %+v", listing)
	}
	apple := List(ListOptions{Home: home, LibDir: lib, Runtime: "container"})
	if apple.Runtime.Available {
		t.Fatal("only podman and docker count as available runtimes")
	}
}

func TestListEmptyAndUnsafeRegistry(t *testing.T) {
	home, lib := listFixture(t)
	if err := os.Remove(filepath.Join(home, ".config", "siloai", "projects")); err != nil {
		t.Fatal(err)
	}
	listing := List(ListOptions{Home: home, LibDir: lib, Runtime: "none"})
	if len(listing.Projects) != 0 || listing.RegistryError != "" || listing.Stacks == nil {
		t.Fatalf("empty registry: %+v", listing)
	}
	if err := os.Mkdir(filepath.Join(home, ".config", "siloai", "projects"), 0777); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(home, ".config", "siloai", "projects"), 0777); err != nil {
		t.Fatal(err)
	}
	listing = List(ListOptions{Home: home, LibDir: lib, Runtime: "none"})
	if !strings.Contains(listing.RegistryError, "not writable by group/others") {
		t.Fatalf("unsafe registry must be reported inline: %q", listing.RegistryError)
	}
}
