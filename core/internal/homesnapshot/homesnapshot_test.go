package homesnapshot

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestInitAndSync(t *testing.T) {
	tmp := t.TempDir()
	hostHome := filepath.Join(tmp, "host")
	dotCommon := filepath.Join(hostHome, "dotfiles-common", "kak")
	projDir := filepath.Join(tmp, "proj")
	for _, d := range []string{dotCommon, filepath.Join(hostHome, ".config", "kak"), projDir} {
		if err := os.MkdirAll(d, 0700); err != nil {
			t.Fatal(err)
		}
	}
	srcFile := filepath.Join(dotCommon, "kakrc")
	if err := os.WriteFile(srcFile, []byte("colorscheme default\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(srcFile, filepath.Join(hostHome, ".config", "kak", "kakrc")); err != nil {
		t.Fatal(err)
	}

	here, err := filepath.Abs(filepath.Join("..", "..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	created, err := Init(here, projDir, projDir, hostHome, "", "debian", "base")
	if err != nil {
		t.Fatalf("Init: %v", err)
	}
	if len(created) < 4 {
		t.Fatalf("expected 4 created paths, got %v", created)
	}

	tree, reports, err := Sync(projDir, hostHome, false)
	if err != nil {
		t.Fatalf("Sync: %v", err)
	}
	if tree != projDir || len(reports) == 0 {
		t.Fatalf("unexpected Sync output: tree=%s reports=%d", tree, len(reports))
	}
	got, err := os.ReadFile(filepath.Join(projDir, ".silo-home", ".config", "kak", "kakrc"))
	if err != nil || string(got) != "colorscheme default\n" {
		t.Fatalf("synced file = %q, err=%v", got, err)
	}

	// Re-sync should be unchanged and idempotent
	_, reports2, err := Sync(projDir, hostHome, false)
	if err != nil {
		t.Fatalf("Sync 2: %v", err)
	}
	foundUnchanged := false
	for _, e := range reports2[0].Entries {
		if e.Action == "unchanged" && e.Relative == ".config/kak/kakrc" {
			foundUnchanged = true
		}
	}
	if !foundUnchanged {
		t.Errorf("expected unchanged entry on re-sync, got %+v", reports2[0].Entries)
	}
}

func TestDifferentialInitScaffold(t *testing.T) {
	goScaffold, err := Scaffold("acme", "fedora")
	if err != nil {
		t.Fatal(err)
	}
	want, err := os.ReadFile("testdata/scaffold-fedora.yaml")
	if err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(goScaffold) != strings.TrimSpace(string(want)) {
		t.Errorf("scaffold mismatch:\n%s", goScaffold)
	}
}
