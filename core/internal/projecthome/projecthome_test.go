package projecthome

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestPlanVariantWorkspaceAndHome(t *testing.T) {
	tmp := t.TempDir()
	hostHome := filepath.Join(tmp, "host")
	tree := filepath.Join(tmp, "proj")
	work := filepath.Join(tree, "work")
	siloDir := filepath.Join(tree, ".silo")
	if err := os.MkdirAll(hostHome, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(work, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(siloDir, 0700); err != nil {
		t.Fatal(err)
	}
	siloYAML := `version: 1
name: demo
workspace: cwd
home_mode: shared
variants:
  restricted:
    home: per-agent
    harden: true
    network: none
    data_gh: false
    data_env: [OPENAI_API_KEY]
`
	if err := os.WriteFile(filepath.Join(siloDir, "silo.yaml"), []byte(siloYAML), 0600); err != nil {
		t.Fatal(err)
	}
	cfg := filepath.Join(tmp, "config.toml")
	if err := os.WriteFile(cfg, []byte("[defaults]\n"), 0600); err != nil {
		t.Fatal(err)
	}

	for _, variant := range []string{"", "restricted"} {
		goMap, err := Plan(PlanOptions{
			Start:       work,
			Home:        hostHome,
			Runtime:     "podman",
			Config:      cfg,
			EnvNames:    []string{"OPENAI_API_KEY", "ANTHROPIC_API_KEY"},
			GH:          true,
			Agent:       "codex",
			Variant:     variant,
			CheckInputs: true,
		})
		if err != nil {
			t.Fatalf("Plan(variant=%q): %v", variant, err)
		}
		wantHome := filepath.Join(tree, HomeDir)
		if variant == "restricted" {
			wantHome = filepath.Join(tree, HomesDir, "agent-codex")
		}
		if goMap["home"] != wantHome || goMap["workspace"] != work || goMap["variant"] != variant && variant != "" {
			t.Fatalf("plan for %q: %v", variant, goMap)
		}
		if variant == "restricted" && (goMap["network"] != "none" || goMap["gh"] != false) {
			t.Fatalf("restricted plan widened permissions: %v", goMap)
		}
	}
}

func TestPrepareOverlayCodexAndPiSeed(t *testing.T) {
	tmp := t.TempDir()
	parentHome := filepath.Join(tmp, ".silo-home")
	if err := os.MkdirAll(filepath.Join(parentHome, ".config"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(parentHome, ".config", "tool.conf"), []byte("a=1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(parentHome, ".claude.json"), []byte("secret"), 0600); err != nil {
		t.Fatal(err)
	}

	makeTree := func(name string) string {
		tree := filepath.Join(tmp, name)
		siloDir := filepath.Join(tree, ".silo")
		if err := os.MkdirAll(siloDir, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(siloDir, "silo.yaml"), []byte("version: 1\nworkspace: cwd\n"), 0600); err != nil {
			t.Fatal(err)
		}
		seed := `{
  "version": 1,
  "settings": {
    "packages": ["npm:pi-btw@0.8.1", "git:github.com/u/r@main"],
    "acp": {"autoApproveTools": false}
  }
}`
		if err := os.WriteFile(filepath.Join(siloDir, "pi-seed.json"), []byte(seed), 0600); err != nil {
			t.Fatal(err)
		}
		return tree
	}

	goTree := makeTree("go-proj")

	goReport, err := Prepare(goTree, "", false, true, false)
	if err != nil {
		t.Fatalf("Prepare: %v", err)
	}
	if _, err := os.Stat(filepath.Join(goTree, ".silo-home", ".config", "tool.conf")); err != nil {
		t.Fatalf("overlay missing in goTree: %v", err)
	}
	if _, err := os.Stat(filepath.Join(goTree, ".silo-home", ".claude.json")); !os.IsNotExist(err) {
		t.Fatalf("deny-listed .claude.json should not be copied")
	}
	codexGo, err := os.ReadFile(filepath.Join(goTree, ".silo-home", ".codex", "config.toml"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(codexGo), "cli_auth_credentials_store") {
		t.Fatalf("missing private Codex credentials store: %q", codexGo)
	}
	piGoRaw, err := os.ReadFile(filepath.Join(goTree, ".silo-home", ".pi", "agent", "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var piGo map[string]any
	if err := json.Unmarshal(piGoRaw, &piGo); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(piGo["packages"], []any{"npm:pi-btw@0.8.1", "git:github.com/u/r@main"}) ||
		!reflect.DeepEqual(piGo["acp"], map[string]any{"autoApproveTools": false}) {
		t.Fatalf("Pi seed: %s", piGoRaw)
	}
	if !slices.ContainsFunc(goReport, func(s string) bool { return strings.Contains(s, "merged the baked pi baseline") }) {
		t.Errorf("expected pi merge report line, got %v", goReport)
	}

	if err := os.Remove(filepath.Join(goTree, ".silo", "pi-seed.json")); err != nil {
		t.Fatal(err)
	}
	retireReport, err := Prepare(goTree, "", false, true, false)
	if err != nil {
		t.Fatalf("retire Prepare: %v", err)
	}
	if !slices.ContainsFunc(retireReport, func(s string) bool { return strings.Contains(s, "removed the retired pi baseline") }) {
		t.Errorf("expected pi retire report line, got %v", retireReport)
	}
	afterRetire, err := os.ReadFile(filepath.Join(goTree, ".silo-home", ".pi", "agent", "settings.json"))
	if err != nil {
		t.Fatal(err)
	}
	var retiredMap map[string]any
	if err := json.Unmarshal(afterRetire, &retiredMap); err != nil {
		t.Fatal(err)
	}
	if pkgs, _ := retiredMap["packages"].([]any); len(pkgs) != 0 {
		t.Errorf("expected retired packages removed, got %v", pkgs)
	}
}

func TestMergeDropsStaleHarnessSlot(t *testing.T) {
	const slot = "/opt/pi-acp-harness"
	stale := map[string]any{"packages": []any{"npm:mine@1", slot}}
	noLocal := map[string]any{
		"settings": map[string]any{"packages": []any{"/opt/pi-agent/git/github.com/u/r"}},
		"replaces": []any{"git:github.com/u/r", slot},
	}
	got := MergePiSettings(stale, noLocal, nil)["packages"]
	if want := []any{"npm:mine@1", "/opt/pi-agent/git/github.com/u/r"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("seed without local harness: packages %v, want %v", got, want)
	}
	local := map[string]any{
		"settings": map[string]any{"packages": []any{slot}},
		"replaces": []any{"~/harness"},
	}
	got = MergePiSettings(stale, local, nil)["packages"]
	if want := []any{"npm:mine@1", slot}; !reflect.DeepEqual(got, want) {
		t.Fatalf("seed with local harness: packages %v, want %v", got, want)
	}
}
