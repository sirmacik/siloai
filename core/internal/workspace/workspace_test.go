package workspace

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"

	"siloai/core/internal/jsonout"
)

func TestSnapshotAndImport(t *testing.T) {
	tmp := t.TempDir()
	proj := filepath.Join(tmp, "proj")
	if err := os.MkdirAll(proj, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(proj, "a.txt"), []byte("hello\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(proj, "run.sh"), []byte("#!/bin/sh\necho hi\n"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(filepath.Join(proj, "a.txt"), 0644); err != nil {
		t.Fatal(err)
	}

	snapParent := filepath.Join(tmp, "snaps")
	if err := os.MkdirAll(snapParent, 0700); err != nil {
		t.Fatal(err)
	}
	snapDir := filepath.Join(snapParent, "snap")
	res, err := CreateSnapshot(proj, snapDir, nil)
	if err != nil {
		t.Fatalf("CreateSnapshot: %v", err)
	}

	raw, err := os.ReadFile(filepath.Join(snapDir, "manifest.json"))
	if err != nil {
		t.Fatal(err)
	}
	var record map[string]any
	if err := json.Unmarshal(raw, &record); err != nil {
		t.Fatal(err)
	}
	id := record["snapshot_id"]
	delete(record, "snapshot_id")
	want := fmt.Sprintf("%x", sha256.Sum256([]byte(jsonout.PythonASCII(record))))
	if id != want || res["snapshot_id"] != want {
		t.Errorf("snapshot_id = %v, want %s", id, want)
	}

	guestWS := filepath.Join(snapDir, "workspace")
	if err := os.WriteFile(filepath.Join(guestWS, "a.txt"), []byte("guest edit\n"), 0600); err != nil {
		t.Fatal(err)
	}
	revDir := filepath.Join(snapParent, "rev")
	imp, err := PrepareImport(snapDir, guestWS, proj, revDir)
	if err != nil {
		t.Fatalf("PrepareImport: %v", err)
	}
	if len(imp["conflicts"].([]string)) != 0 {
		t.Errorf("unexpected conflicts: %v", imp["conflicts"])
	}
	got, err := os.ReadFile(filepath.Join(revDir, "review", "a.txt"))
	if err != nil || string(got) != "guest edit\n" {
		t.Errorf("reviewed file = %q, err=%v", got, err)
	}
}

func TestStableTreeRejectsChangedSource(t *testing.T) {
	root := t.TempDir()
	path := filepath.Join(root, "code")
	if err := os.WriteFile(path, []byte("before"), 0600); err != nil {
		t.Fatal(err)
	}
	first, firstIDs, firstOmitted, err := ScanTree(root, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	for _, replace := range []bool{false, true} {
		if replace {
			if err := os.Remove(path); err != nil {
				t.Fatal(err)
			}
		}
		data := "during"
		if replace {
			data = "before"
		}
		if err := os.WriteFile(path, []byte(data), 0600); err != nil {
			t.Fatal(err)
		}
		second, secondIDs, secondOmitted, err := ScanTree(root, nil, false)
		if err != nil {
			t.Fatal(err)
		}
		if treesEqual(first, second, firstIDs, secondIDs, firstOmitted, secondOmitted) {
			t.Fatalf("changed source accepted (same bytes: %t)", replace)
		}
	}
}

func TestWorkspaceLimitsLeaveNoSnapshot(t *testing.T) {
	root := t.TempDir()
	project := filepath.Join(root, "project")
	destination := filepath.Join(root, "snapshot")
	if err := os.Mkdir(project, 0700); err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(project, "large")
	if err := os.WriteFile(file, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(file, MaxFile+1); err != nil {
		t.Fatal(err)
	}
	if _, err := CreateSnapshot(project, destination, nil); err == nil {
		t.Fatal("snapshot accepted oversized fixture")
	}
	if _, err := os.Lstat(destination); !os.IsNotExist(err) {
		t.Fatalf("oversized snapshot left a destination: %v", err)
	}
}
