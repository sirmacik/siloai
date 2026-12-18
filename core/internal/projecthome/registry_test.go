package projecthome

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"siloai/core/internal/jsonout"
)

type registryFixture struct {
	base, home, registry, state, workspace string
}

func newRegistryFixture(t *testing.T) registryFixture {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	f := registryFixture{
		base:      base,
		home:      filepath.Join(base, "home"),
		registry:  filepath.Join(base, "home", ".config", "siloai", "projects"),
		state:     filepath.Join(base, "home", ".local", "state", "siloai", "projects"),
		workspace: filepath.Join(base, "home", "Projekty", "dyson"),
	}
	for _, dir := range []string{f.registry, filepath.Join(f.workspace, "src", "deep")} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	t.Setenv("HOME", f.home)
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("XDG_STATE_HOME", "")
	return f
}

func (f registryFixture) register(t *testing.T, name, body string) string {
	t.Helper()
	dir := filepath.Join(f.registry, name)
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ConfigName), []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	return dir
}

func inTree(t *testing.T, root, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(root, SiloDir), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, SiloDir, ConfigName), []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
}

func captureStderr(t *testing.T, fn func()) string {
	t.Helper()
	read, write, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stderr
	os.Stderr = write
	fn()
	os.Stderr = saved
	_ = write.Close()
	var buf bytes.Buffer
	_, _ = buf.ReadFrom(read)
	return buf.String()
}

func TestLocateRegisteredBeatsAncestorTree(t *testing.T) {
	f := newRegistryFixture(t)
	inTree(t, filepath.Dir(f.workspace), "version: 1\nworkspace: cwd\n")
	f.register(t, "dyson", "version: 1\nworkspace_path: ~/Projekty/dyson\n")
	project, ok, err := Locate(filepath.Join(f.workspace, "src", "deep"), "")
	if err != nil || !ok {
		t.Fatalf("Locate: %v %v", ok, err)
	}
	want := Project{Root: f.workspace, SiloDir: filepath.Join(f.registry, "dyson"), StateDir: filepath.Join(f.state, "dyson"), Name: "dyson"}
	if project != want {
		t.Fatalf("Locate = %+v, want %+v", project, want)
	}
	parent, _, err := Locate(filepath.Dir(f.workspace), "")
	if err != nil || parent.Registered() || parent.Root != filepath.Dir(f.workspace) {
		t.Fatalf("parent tree = %+v, %v", parent, err)
	}
	tree, settings, err := LoadValidatedTree(f.workspace, true)
	if err != nil || tree != f.workspace || settings.Name != "dyson" {
		t.Fatalf("LoadValidatedTree = %s %+v %v", tree, settings, err)
	}
	if image := BuildImage(f.workspace, settings); image != "" {
		t.Fatalf("no Containerfile yet, got image %s", image)
	}
	if err := os.WriteFile(filepath.Join(f.registry, "dyson", Containerfile), []byte("FROM x\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if image := BuildImage(f.workspace, settings); image != "silo-dyson-"+TreeID(f.workspace)+":latest" {
		t.Fatalf("BuildImage = %s", image)
	}
	home, err := HomePath(f.workspace, "per-agent", "codex", "", "shared")
	if err != nil || home != filepath.Join(f.state, "dyson", HomesDir, "agent-codex") {
		t.Fatalf("HomePath = %s %v", home, err)
	}
}

func TestLocateFailsClosedOnExactTies(t *testing.T) {
	f := newRegistryFixture(t)
	f.register(t, "dyson", "version: 1\nworkspace_path: ~/Projekty/dyson\n")
	inTree(t, f.workspace, "version: 1\n")
	_, _, err := Locate(filepath.Join(f.workspace, "src"), "")
	if err == nil || !strings.Contains(err.Error(), "registered project 'dyson'") || !strings.Contains(err.Error(), "in-tree "+filepath.Join(f.workspace, SiloDir, ConfigName)) {
		t.Fatalf("in-tree tie: %v", err)
	}
	if err := os.RemoveAll(filepath.Join(f.workspace, SiloDir)); err != nil {
		t.Fatal(err)
	}
	f.register(t, "dyson2", "version: 1\nworkspace_path: "+f.workspace+"\n")
	_, _, err = Locate(f.workspace, "")
	if err == nil || !strings.Contains(err.Error(), "'dyson'") || !strings.Contains(err.Error(), "'dyson2'") {
		t.Fatalf("registered tie: %v", err)
	}
}

func TestRegistryEntriesWarnOrFailClosed(t *testing.T) {
	f := newRegistryFixture(t)
	f.register(t, "dyson", "version: 1\nworkspace_path: ~/Projekty/dyson\n")
	f.register(t, "broken", "version: 1\nworkspace_path: /nonexistent-212\nbogus: [\n")
	f.register(t, "Bad_Name", "version: 1\n")
	var project Project
	var err error
	warnings := captureStderr(t, func() { project, _, err = Locate(f.workspace, "") })
	if err != nil || project.Name != "dyson" {
		t.Fatalf("unrelated broken entries must not break discovery: %+v %v", project, err)
	}
	for _, want := range []string{"ignoring registry entry " + filepath.Join(f.registry, "broken"), "the name must match"} {
		if !strings.Contains(warnings, want) {
			t.Errorf("warnings %q lack %q", warnings, want)
		}
	}
	f.register(t, "broken", "version: 1\nworkspace_path: ~/Projekty/dyson/src\nbogus: 1\n")
	_, _, err = Locate(filepath.Join(f.workspace, "src", "deep"), "")
	if err == nil || !strings.Contains(err.Error(), "registry entry 'broken' claims") {
		t.Fatalf("a broken entry claiming start must fail closed: %v", err)
	}
}

func TestRegistryOwnershipModesAndLinks(t *testing.T) {
	f := newRegistryFixture(t)
	other := filepath.Join(f.base, "elsewhere")
	if err := os.MkdirAll(other, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(other, ConfigName), []byte("version: 1\nworkspace_path: ~/Projekty/dyson\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, filepath.Join(f.registry, "linked")); err != nil {
		t.Fatal(err)
	}
	warnings := captureStderr(t, func() {
		if _, _, err := Locate(f.base, ""); err != nil {
			t.Errorf("Locate: %v", err)
		}
	})
	if !strings.Contains(warnings, "must be a real directory, not a symlink") {
		t.Fatalf("symlinked entry not refused: %q", warnings)
	}
	if _, _, err := Locate(f.workspace, ""); err == nil {
		t.Fatal("a symlinked entry claiming start must fail closed")
	}
	if err := os.Remove(filepath.Join(f.registry, "linked")); err != nil {
		t.Fatal(err)
	}
	dir := f.register(t, "dyson", "version: 1\nworkspace_path: ~/Projekty/dyson\n")
	if err := os.Chmod(filepath.Join(dir, ConfigName), 0620); err != nil {
		t.Fatal(err)
	}
	if _, _, err := LoadRegistered("dyson", "", ""); err == nil || !strings.Contains(err.Error(), "group/world writable") {
		t.Fatalf("group-writable silo.yaml: %v", err)
	}
	if err := os.Chmod(filepath.Join(dir, ConfigName), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0770); err != nil {
		t.Fatal(err)
	}
	if _, _, err := LoadRegistered("dyson", "", ""); err == nil || !strings.Contains(err.Error(), "registered project") {
		t.Fatalf("group-writable project dir: %v", err)
	}
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(f.registry, 0777); err != nil {
		t.Fatal(err)
	}
	if _, _, err := Locate(f.base, ""); err == nil || !strings.Contains(err.Error(), "project registry") {
		t.Fatalf("world-writable registry root must fail closed: %v", err)
	}
	if err := os.Chmod(f.registry, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(f.registry, f.registry+".real"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(f.registry+".real", f.registry); err != nil {
		t.Fatal(err)
	}
	if _, _, err := Locate(f.base, ""); err == nil || !strings.Contains(err.Error(), "not a symlink") {
		t.Fatalf("symlinked registry root must fail closed: %v", err)
	}
}

func TestResolveWorkspacePathRefusals(t *testing.T) {
	f := newRegistryFixture(t)
	silo, state := filepath.Join(f.registry, "x"), filepath.Join(f.state, "x")
	if err := os.MkdirAll(filepath.Join(f.home, ".ssh", "repo"), 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(f.home, "file")
	if err := os.WriteFile(file, nil, 0600); err != nil {
		t.Fatal(err)
	}
	for value, want := range map[string]string{
		"/":           "host home",
		f.home:        "host home",
		f.base:        "host home",
		"~/.ssh/repo": "private host directory",
		"~/.config":   "private host directory",
		"~/missing":   "does not exist",
		file:          "not a directory",
	} {
		_, err := ResolveWorkspacePath(value, f.home, silo, state, "test")
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: %v, want %q", value, err, want)
		}
	}
	if got, err := ResolveWorkspacePath("~/Projekty/dyson", f.home, silo, state, "test"); err != nil || got != f.workspace {
		t.Fatalf("valid workspace: %s %v", got, err)
	}
	outside := filepath.Join(f.base, "outside")
	if err := os.MkdirAll(filepath.Join(outside, "cfg"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := ResolveWorkspacePath(outside, f.home, filepath.Join(outside, "cfg", "x"), state, "test"); err == nil || !strings.Contains(err.Error(), "overlaps") {
		t.Fatalf("workspace containing the config dir: %v", err)
	}
	if _, err := ResolveWorkspacePath(filepath.Join(outside, "cfg"), f.home, silo, filepath.Join(outside, "cfg"), "test"); err == nil || !strings.Contains(err.Error(), "overlaps") {
		t.Fatalf("workspace equal to the state dir: %v", err)
	}
}

func TestWorkspacePathPlacement(t *testing.T) {
	f := newRegistryFixture(t)
	inTree(t, f.workspace, "version: 1\nworkspace: cwd\nworkspace_path: /tmp\n")
	if _, _, err := LoadValidatedTree(f.workspace, true); err == nil || !strings.Contains(err.Error(), "workspace_path is valid only in a registered project") {
		t.Fatalf("in-tree workspace_path: %v", err)
	}
	if err := os.RemoveAll(filepath.Join(f.workspace, SiloDir)); err != nil {
		t.Fatal(err)
	}
	f.register(t, "nopath", "version: 1\n")
	if _, _, err := LoadRegistered("nopath", "", ""); err == nil || !strings.Contains(err.Error(), "needs workspace_path") {
		t.Fatalf("registered without workspace_path: %v", err)
	}
}

func TestXDGOverridesAndRelativeValues(t *testing.T) {
	f := newRegistryFixture(t)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(f.base, "cfg"))
	t.Setenv("XDG_STATE_HOME", "relative/state")
	if got := RegistryRoot(); got != filepath.Join(f.base, "cfg", "siloai", "projects") {
		t.Fatalf("RegistryRoot = %s", got)
	}
	if got := StateRoot(); got != f.state {
		t.Fatalf("a relative XDG_STATE_HOME must be ignored: %s", got)
	}
}

func TestPlanRegistered(t *testing.T) {
	f := newRegistryFixture(t)
	parent := filepath.Dir(f.workspace)
	inTree(t, parent, "version: 1\nworkspace: cwd\n")
	if err := os.MkdirAll(filepath.Join(parent, HomeDir), 0700); err != nil {
		t.Fatal(err)
	}
	dir := f.register(t, "dyson", "version: 1\nworkspace: cwd\nhome_mode: shared\nvariants:\n  solo:\n    home: per-agent\n    harden: true\n    network: none\n")
	if err := os.WriteFile(filepath.Join(dir, ConfigName), []byte("version: 1\nworkspace: cwd\nworkspace_path: ~/Projekty/dyson\nvariants:\n  solo:\n    home: per-agent\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, Containerfile), []byte("FROM x\n"), 0600); err != nil {
		t.Fatal(err)
	}
	start := filepath.Join(f.workspace, "src", "deep")
	for _, variant := range []string{"", "solo"} {
		goMap, err := Plan(PlanOptions{Start: start, Home: f.home, Runtime: "podman", Agent: "codex", Variant: variant, CheckInputs: true})
		if err != nil {
			t.Fatalf("Plan(%q): %v", variant, err)
		}
		var goDecoded map[string]any
		if err := json.Unmarshal([]byte(jsonout.PythonASCII(goMap)), &goDecoded); err != nil {
			t.Fatal(err)
		}
		if goDecoded["silo_dir"] != dir || goDecoded["registry_name"] != "dyson" || goDecoded["tree"] != f.workspace {
			t.Fatalf("plan fields: %v", goDecoded)
		}
		if anc, _ := goDecoded["ancestor_homes"].([]any); len(anc) != 1 || anc[0] != filepath.Join(parent, HomeDir) {
			t.Fatalf("ancestor .silo-home overlay must walk the workspace's parents: %v", goDecoded["ancestor_homes"])
		}
	}
}

func TestPrepareRegistered(t *testing.T) {
	f := newRegistryFixture(t)
	f.register(t, "dyson", "version: 1\nworkspace_path: ~/Projekty/dyson\n")
	goReport, err := Prepare(f.workspace, "", true, true, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(goReport) == 0 || !strings.Contains(strings.Join(goReport, "\n"), HomeDir) {
		t.Fatalf("dry run omitted planned home: %v", goReport)
	}
	if _, err := os.Stat(filepath.Join(f.state, "dyson")); !os.IsNotExist(err) {
		t.Fatalf("dry run created the state dir: %v", err)
	}
	if _, err := Prepare(f.workspace, "", false, true, false); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{filepath.Join(f.state, "dyson"), filepath.Join(f.state, "dyson", HomeDir)} {
		info, err := os.Stat(dir)
		if err != nil || info.Mode().Perm() != 0700 {
			t.Fatalf("%s: %v %v", dir, info, err)
		}
	}
	if entries, _ := os.ReadDir(f.workspace); len(entries) != 1 {
		t.Fatalf("prepare wrote into the workspace: %v", entries)
	}
	seedState, err := piSeedStatePath(f.workspace, filepath.Join(f.state, "dyson", HomeDir))
	if err != nil || seedState != filepath.Join(f.registry, "dyson", PiSeedState) {
		t.Fatalf("pi seed state = %s %v", seedState, err)
	}
	privates := PrivateDirs(f.workspace)
	if len(privates) != 4 || privates[3] != filepath.Join(f.state, "dyson") {
		t.Fatalf("PrivateDirs = %v", privates)
	}
	goFind, err := FindTree(filepath.Join(f.workspace, "src"))
	if err != nil || goFind != f.workspace {
		t.Fatalf("find: %q (%v)", goFind, err)
	}
}
