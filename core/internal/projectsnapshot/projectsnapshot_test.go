package projectsnapshot

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestCreateReviewDiffAndDrop(t *testing.T) {
	tmp := t.TempDir()
	stateDir := filepath.Join(tmp, "state")
	if err := os.MkdirAll(stateDir, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("XDG_STATE_HOME", stateDir)

	tree := filepath.Join(tmp, "tree")
	ws := filepath.Join(tree, "work")
	if err := os.MkdirAll(filepath.Join(tree, ".silo"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(ws, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tree, ".silo", "silo.yaml"), []byte("version: 1\nworkspace: cwd\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "hello.txt"), []byte("line1\n"), 0600); err != nil {
		t.Fatal(err)
	}

	plan := map[string]any{
		"tree":              tree,
		"workspace":         ws,
		"workdir":           ws,
		"variant":           "snap",
		"workspace_source":  "snapshot",
		"workspace_exclude": []any{},
	}
	runID, guestWS, err := Create(plan, "claude")
	if err != nil {
		t.Fatalf("Create: %v", err)
	}
	if err := os.WriteFile(filepath.Join(guestWS, "hello.txt"), []byte("line1\nline2\n"), 0600); err != nil {
		t.Fatal(err)
	}

	res, _, err := Review(tree, runID)
	if err != nil {
		t.Fatalf("Review: %v", err)
	}
	if len(res["conflicts"].([]any)) != 0 {
		t.Fatalf("unexpected conflicts: %v", res["conflicts"])
	}

	patch, binary, conflicts, err := Diff(tree, runID)
	if err != nil {
		t.Fatalf("Diff: %v", err)
	}
	if len(binary) != 0 || len(conflicts) != 0 {
		t.Fatalf("unexpected binary/conflicts: %v %v", binary, conflicts)
	}
	if !strings.Contains(string(patch), "+line2") {
		t.Fatalf("patch missing +line2:\n%s", patch)
	}

	patchPath := filepath.Join(tmp, "out.patch")
	if err := os.WriteFile(patchPath, patch, 0600); err != nil {
		t.Fatal(err)
	}
	apply := exec.Command("git", "-C", ws, "apply", patchPath)
	if out, err := apply.CombinedOutput(); err != nil {
		t.Fatalf("git apply failed: %v\n%s", err, out)
	}
	got, _ := os.ReadFile(filepath.Join(ws, "hello.txt"))
	if string(got) != "line1\nline2\n" {
		t.Fatalf("after git apply: %q", got)
	}

	if _, err := Drop(tree, runID); err != nil {
		t.Fatalf("Drop: %v", err)
	}
	runsList, err := Runs(tree)
	if err != nil || len(runsList) != 0 {
		t.Fatalf("expected 0 runs after Drop, got %d (err=%v)", len(runsList), err)
	}
}

func TestCheckLocationProtectsRegisteredConfigAndState(t *testing.T) {
	tmp := t.TempDir()
	plan := map[string]any{"tree": filepath.Join(tmp, "ws"), "workspace": filepath.Join(tmp, "ws"),
		"silo_dir": filepath.Join(tmp, "cfg", "siloai", "projects", "x"), "state_dir": filepath.Join(tmp, "st", "siloai", "projects", "x")}
	for _, root := range []string{filepath.Join(tmp, "cfg", "siloai", "projects", "x", "snap"), filepath.Join(tmp, "st", "siloai", "projects")} {
		if err := CheckLocation(root, plan); err == nil || !strings.Contains(err.Error(), "overlaps") {
			t.Errorf("%s: %v", root, err)
		}
	}
	if err := CheckLocation(filepath.Join(tmp, "st", "siloai", "snapshots", "k"), plan); err != nil {
		t.Fatalf("the default snapshot root beside the state registry must pass: %v", err)
	}
}
