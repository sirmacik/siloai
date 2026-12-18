package llmmounts

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPlanAndConfiguredRoots(t *testing.T) {
	tmp := t.TempDir()
	home := filepath.Join(tmp, "home")
	llmDir := filepath.Join(home, ".config", "llm")
	tmplDir := filepath.Join(llmDir, "templates")
	dotCommon := filepath.Join(home, "dotfiles-common", "llm")
	if err := os.MkdirAll(tmplDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(dotCommon, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(llmDir, "default_model.txt"), []byte("gpt\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(llmDir, "keys.json"), []byte("{}\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dotCommon, "extra.yaml"), []byte("[]\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(dotCommon, "extra.yaml"), filepath.Join(tmplDir, "extra.yaml")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tmplDir, "local.yaml"), []byte("[]\n"), 0600); err != nil {
		t.Fatal(err)
	}

	cfgPath := filepath.Join(tmp, "config.toml")
	if err := os.WriteFile(cfgPath, []byte("[defaults]\nllm_roots = [\"~/dotfiles-common\"]\n"), 0600); err != nil {
		t.Fatal(err)
	}

	roots, err := ConfiguredRoots(cfgPath)
	if err != nil {
		t.Fatalf("ConfiguredRoots: %v", err)
	}
	for _, policy := range []string{"none", "ro", "rw"} {
		goOut, err := Plan(home, policy, []string{filepath.Join(tmp, "ws") + ":/ws"}, roots)
		if err != nil {
			t.Fatalf("Plan(%s): %v", policy, err)
		}
		want := map[string]string{
			"none": "$HOME/.config/llm/default_model.txt:/home/dev/.config/llm/default_model.txt:ro\n$HOME/dotfiles-common/llm/extra.yaml:/home/dev/.config/llm/templates/extra.yaml:ro\n$HOME/.config/llm/templates/local.yaml:/home/dev/.config/llm/templates/local.yaml:ro",
			"ro":   "$HOME/.config/llm/default_model.txt:/home/dev/.config/llm/default_model.txt:ro\n$HOME/dotfiles-common/llm/extra.yaml:/home/dev/.config/llm/templates/extra.yaml:ro\n$HOME/.config/llm/templates/local.yaml:/home/dev/.config/llm/templates/local.yaml:ro\n$HOME/.config/llm/keys.json:/home/dev/.config/llm/keys.json:ro",
			"rw":   "$HOME/.config/llm/default_model.txt:/home/dev/.config/llm/default_model.txt:ro\n$HOME/dotfiles-common/llm/extra.yaml:/home/dev/.config/llm/templates/extra.yaml:ro\n$HOME/.config/llm/templates/local.yaml:/home/dev/.config/llm/templates/local.yaml:ro\n$HOME/.config/llm/keys.json:/home/dev/.config/llm/keys.json:rw",
		}
		if got := strings.ReplaceAll(strings.Join(goOut, "\n"), home, "$HOME"); got != want[policy] {
			t.Errorf("%s mounts:\n%s\nwant:\n%s", policy, got, want[policy])
		}
	}

	if _, err := Plan(home, "ro", []string{filepath.Join(llmDir, "keys.json") + ":/tmp/k"}, roots); err == nil {
		t.Fatal("expected overlap error")
	}
	if err := os.Symlink(filepath.Join(dotCommon, "extra.yaml"), filepath.Join(llmDir, "aliases.json")); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cfgPath, []byte("[defaults]\nllm_roots = [\"~/other\"]\n"), 0600); err != nil {
		t.Fatal(err)
	}
	badRoots, err := ConfiguredRoots(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := Plan(home, "none", nil, badRoots); err == nil {
		t.Fatal("expected unapproved root refusal")
	}
}
