package diagnostics

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestReportAndScanGolden(t *testing.T) {
	tmp := t.TempDir()
	cleanDir := filepath.Join(tmp, "clean")
	dirtyDir := filepath.Join(tmp, "dirty")
	if err := os.MkdirAll(cleanDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dirtyDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cleanDir, "note.txt"), []byte("hello world\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dirtyDir, "leak.txt"), []byte("api_key = \"supersecret12345\"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	for dir, want := range map[string]string{
		cleanDir: `{"bytes_scanned":12,"coverage":"selected_files_only","detected":false,"entries_seen":1,"files_scanned":1,"findings":{"bearer_header":0,"credential_assignment":0,"private_key_header":0},"kind":"secret_scan","schema":"siloai.diagnostics.v1","skipped_entries":0,"truncated":false}`,
		dirtyDir: `{"bytes_scanned":29,"coverage":"selected_files_only","detected":true,"entries_seen":1,"files_scanned":1,"findings":{"bearer_header":0,"credential_assignment":1,"private_key_header":0},"kind":"secret_scan","schema":"siloai.diagnostics.v1","skipped_entries":0,"truncated":false}`,
	} {
		result, err := ScanTree(dir, MaxScan, MaxFile, MaxFiles)
		if err != nil {
			t.Fatalf("ScanTree(%s): %v", dir, err)
		}
		got, err := json.Marshal(result)
		if err != nil || string(got) != want {
			t.Errorf("scan: %s (%v), want %s", got, err, want)
		}
	}

	policyJSON := `{"profile":"scoped","runtime":"podman","capabilities":["explicit-env","no-ambient-auth","scoped-state"],"required":["explicit-env"],"isolated":false,"env_names":["FOO"],"gh":false}`
	var policy map[string]any
	if err := json.Unmarshal([]byte(policyJSON), &policy); err != nil {
		t.Fatal(err)
	}
	goRep, err := ProtectionReport(policy, nil)
	if err != nil {
		t.Fatal(err)
	}
	got, err := json.Marshal(goRep)
	if err != nil || string(got) != `{"controls":{"enforced-egress":{"configured":false,"required":false,"runtime_evidence":"unverified"},"explicit-env":{"configured":true,"required":true,"runtime_evidence":"unverified"},"no-ambient-auth":{"configured":true,"required":false,"runtime_evidence":"unverified"},"runtime-hardening":{"configured":false,"required":false,"runtime_evidence":"unverified"},"scoped-state":{"configured":true,"required":false,"runtime_evidence":"unverified"},"service-transport":{"configured":false,"required":false,"runtime_evidence":"unverified"}},"explicit_env_grants":1,"gh_granted":false,"isolated":false,"kind":"protection_report","policy_fingerprint":null,"profile":"scoped","remediation":"Configured protections require runtime evidence before they can be reported as observed.","runtime":"podman","schema":"siloai.diagnostics.v1","scope":null,"unknown_required_count":0}` {
		t.Errorf("report: %s (%v)", got, err)
	}
}

func TestScanOnlyReportsPatternsAndBounds(t *testing.T) {
	fixture := []byte(`api_key="test_secret_for_diagnostics"`)
	full, scanErr := ScanBytes(fixture, MaxScan)
	encoded, err := json.Marshal(full)
	if scanErr != nil || err != nil || !bytes.Contains(encoded, []byte(`"detected":true`)) || bytes.Contains(encoded, fixture) {
		t.Fatalf("unsafe scan result: %s (%v)", encoded, err)
	}
	truncated, scanErr := ScanBytes(fixture, 8)
	encoded, err = json.Marshal(truncated)
	if scanErr != nil || err != nil || !bytes.Contains(encoded, []byte(`"truncated":true`)) {
		t.Fatalf("scan failed to report truncation: %s (%v)", encoded, err)
	}
}
