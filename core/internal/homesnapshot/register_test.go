package homesnapshot

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"siloai/core/internal/projecthome"
)

func registerFixture(t *testing.T) (string, string, string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home := filepath.Join(base, "home")
	repo := filepath.Join(home, "Projekty", "My Repo")
	if err := os.MkdirAll(filepath.Join(repo, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command("git", "-C", repo, "init", "-q").CombinedOutput(); err != nil {
		t.Fatalf("git init: %v %s", err, out)
	}
	t.Setenv("HOME", home)
	t.Setenv("XDG_CONFIG_HOME", "")
	t.Setenv("XDG_STATE_HOME", "")
	here, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	return here, home, repo
}

func TestRegisterArguments(t *testing.T) {
	for _, c := range []struct {
		in         []string
		name, dir  string
		shouldFail bool
	}{
		{nil, "", "", false},
		{[]string{"dyson"}, "dyson", "", false},
		{[]string{"./dyson"}, "", "./dyson", false},
		{[]string{"."}, "", ".", false},
		{[]string{"~"}, "", "~", false},
		{[]string{"dyson", "/srv/dyson"}, "dyson", "/srv/dyson", false},
		{[]string{"a", "b", "c"}, "", "", true},
	} {
		name, dir, err := RegisterArguments(c.in)
		if (err != nil) != c.shouldFail || name != c.name || dir != c.dir {
			t.Errorf("%v: %q %q %v", c.in, name, dir, err)
		}
	}
	if RegistryName("/x/My Repo!") != "my-repo" || RegistryName("/x/...") != "project" {
		t.Fatal("RegistryName folding")
	}
}

func TestInitRegisteredLeavesTheRepoAlone(t *testing.T) {
	here, home, repo := registerFixture(t)
	registry := filepath.Join(home, ".config", "siloai", "projects")
	created, err := InitRegistered(here, "", "", filepath.Join(repo, "sub"), home, "", "fedora", "base")
	if err != nil {
		t.Fatalf("InitRegistered: %v", err)
	}
	state := filepath.Join(home, ".local", "state", "siloai", "projects", "my-repo")
	if created[len(created)-1] != filepath.Join(state, projecthome.HomeDir) {
		t.Fatalf("created = %v", created)
	}
	goYAML, _ := os.ReadFile(filepath.Join(registry, "my-repo", "silo.yaml"))
	goCF, _ := os.ReadFile(filepath.Join(registry, "my-repo", "Containerfile"))
	wantCF, err := TemplateBytes(here, "", "base")
	if err != nil || string(goCF) != string(wantCF) {
		t.Fatalf("registered Containerfile: %s (%v)", goCF, err)
	}
	if !strings.Contains(string(goYAML), "workspace_path: \""+repo+"\"") || strings.Contains(string(goYAML), "workspace: cwd") {
		t.Fatalf("scaffold:\n%s", goYAML)
	}
	for _, dir := range []string{filepath.Join(registry, "my-repo"), state, filepath.Join(state, projecthome.HomeDir)} {
		if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0700 {
			t.Fatalf("%s: %v %v", dir, info, err)
		}
	}
	if out, _ := exec.Command("git", "-C", repo, "status", "--porcelain", "--ignored").Output(); len(out) != 0 {
		t.Fatalf("init --register touched the repo: %s", out)
	}
	if _, err := InitRegistered(here, "", "", repo, home, "", "", "base"); err == nil || !strings.Contains(err.Error(), "already exists") {
		t.Fatalf("second registration: %v", err)
	}
	if _, err := InitRegistered(here, "other", repo, repo, home, "", "", "base"); err == nil || !strings.Contains(err.Error(), "already claimed") {
		t.Fatalf("second claim: %v", err)
	}
	if _, err := InitRegistered(here, "Bad", repo, repo, home, "", "", "base"); err == nil {
		t.Fatal("invalid name accepted")
	}
	if _, err := InitRegistered(here, "homeproj", home, repo, home, "", "", "base"); err == nil || !strings.Contains(err.Error(), "host home") {
		t.Fatalf("host home accepted: %v", err)
	}
	if _, err := Init(here, repo, repo, home, "", "", "base"); err == nil || !strings.Contains(err.Error(), "already claimed") {
		t.Fatalf("in-tree init over a registered workspace: %v", err)
	}
}

func TestSyncRegisteredWritesStateHomeAndRegistryManifest(t *testing.T) {
	here, home, repo := registerFixture(t)
	dots := filepath.Join(home, "dotfiles-common")
	if err := os.MkdirAll(filepath.Join(dots, "kak"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dots, "kak", "kakrc"), []byte("set x\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := InitRegistered(here, "repo", repo, repo, home, "", "", "base"); err != nil {
		t.Fatal(err)
	}
	config := filepath.Join(home, ".config", "siloai", "projects", "repo", "silo.yaml")
	body := "version: 1\nworkspace_path: \"" + repo + "\"\nsnapshot:\n  roots: [~/dotfiles-common]\n  paths: [~/dotfiles-common/kak/]\n  vibe: false\n"
	if err := os.WriteFile(config, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	tree, reports, err := Sync(filepath.Join(repo, "sub"), home, false)
	if err != nil {
		t.Fatalf("Sync: %v", err)
	}
	state := filepath.Join(home, ".local", "state", "siloai", "projects", "repo")
	if tree != repo || reports[0].Home != filepath.Join(state, projecthome.HomeDir) {
		t.Fatalf("Sync = %s %+v", tree, reports)
	}
	if got, err := os.ReadFile(filepath.Join(state, projecthome.HomeDir, "dotfiles-common", "kak", "kakrc")); err != nil || string(got) != "set x\n" {
		t.Fatalf("synced file: %q %v", got, err)
	}
	if _, err := os.Stat(filepath.Join(home, ".config", "siloai", "projects", "repo", ManifestName)); err != nil {
		t.Fatalf("manifest not in the registry entry: %v", err)
	}
	if _, err := os.Stat(filepath.Join(repo, projecthome.HomeDir)); !os.IsNotExist(err) {
		t.Fatalf("sync wrote a home into the workspace: %v", err)
	}
	if _, err := InitContainerfile(here, "", filepath.Join(repo, "sub"), "", "base"); err == nil || !strings.Contains(err.Error(), "already exists") {
		t.Fatalf("init --containerfile must find the registered Containerfile: %v", err)
	}
}

func TestInitRegisteredUsesExplicitHostHome(t *testing.T) {
	here, home, repo := registerFixture(t)
	t.Setenv("HOME", filepath.Join(filepath.Dir(home), "other"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(home, ".config"))
	t.Setenv("XDG_STATE_HOME", filepath.Join(home, ".local", "state"))
	if _, err := InitRegistered(here, "first", "~/Projekty/My Repo", repo, home, "", "", "base"); err != nil {
		t.Fatal(err)
	}
	configPath := filepath.Join(projecthome.RegistryRoot(), "first", "silo.yaml")
	if err := os.WriteFile(configPath, []byte("version: 1\nworkspace_path: ~/Projekty/My Repo\n"), 0600); err != nil {
		t.Fatal(err)
	}
	_, err := InitRegistered(here, "duplicate", "~/Projekty/My Repo", repo, home, "", "", "base")
	if err == nil || !strings.Contains(err.Error(), "already claimed by registered project 'first'") {
		t.Fatalf("duplicate registration: %v", err)
	}
	if _, err := os.Lstat(filepath.Join(projecthome.RegistryRoot(), "duplicate")); !os.IsNotExist(err) {
		t.Fatalf("rejected registration wrote config: %v", err)
	}
}
