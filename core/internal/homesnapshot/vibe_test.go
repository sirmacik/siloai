package homesnapshot

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/BurntSushi/toml"
)

func TestVibeSeedKeepsModelsAndDropsHostOnlyParts(t *testing.T) {
	var document map[string]any
	input := `active_model = "dev"
theme = "auto"
[[providers]]
name = "mistral"
api_base = "https://api.mistral.ai/v1"
api_key_env_var = "MISTRAL_API_KEY"
api_key = "leaked-value"
extra_headers = { Authorization = "Bearer leaked-header" }
[[providers]]
name = "llamacpp"
api_base = "http://localhost:8080/v1"
[[models]]
name = "dev-latest"
provider = "mistral"
alias = "dev"
temperature = 1.0
[[models]]
name = "local"
provider = "llamacpp"
alias = "dev-local"
[[mcp_servers]]
name = "tool"
command = "/host/bin/tool"
`
	if _, err := toml.Decode(input, &document); err != nil {
		t.Fatal(err)
	}
	seed := string(VibeSeed(document))
	for _, want := range []string{`active_model = "dev"`, `api_key_env_var = "MISTRAL_API_KEY"`, `name = "dev-latest"`, "temperature = 1.0"} {
		if !strings.Contains(seed, want) {
			t.Errorf("seed lacks %q:\n%s", want, seed)
		}
	}
	for _, leak := range []string{"leaked", "llamacpp", "local", "mcp_servers", "theme", "/host/bin"} {
		if strings.Contains(seed, leak) {
			t.Errorf("seed contains %q:\n%s", leak, seed)
		}
	}
	document["active_model"] = "dev-local"
	if seed := string(VibeSeed(document)); strings.Contains(seed, "active_model") {
		t.Errorf("an active model of a dropped model must be left out:\n%s", seed)
	}
	if VibeSeed(map[string]any{"theme": "auto"}) != nil {
		t.Error("a config without providers, models or an active model has no seed")
	}
}

func TestVibeSeedGolden(t *testing.T) {
	input := `active_model = "a"
active_tts_model = "v6"
models = [
  { name = "inline", provider = "mistral", alias = "a", temperature = 1, max_output_tokens = 4096, access_token = "x", note = "tab\there \u00e9" },
  { name = "v6", provider = "ipv6", alias = "b" },
  { name = "m", provider = "v4" },
]
[[providers]]
name = "mistral"
api_base = "https://api.mistral.ai/v1"
api_key_env_var = "MISTRAL_API_KEY"
[[providers]]
name = "ipv6"
api_base = "http://[::1]:8080/v1"
[[providers]]
name = "v4"
api_base = "http://127.0.0.2:9/v1"
[[tts_providers]]
name = "ipv6"
api_base = "http://[::1]:9/v1"
[[tts_models]]
name = "v6"
provider = "ipv6"
`
	var document map[string]any
	if _, err := toml.Decode(input, &document); err != nil {
		t.Fatal(err)
	}
	got := string(VibeSeed(document))
	want, err := os.ReadFile("testdata/vibe-host-seed.toml")
	if err != nil || got != string(want) {
		t.Fatalf("seed mismatch (%v):\n%s", err, got)
	}
	for _, leak := range []string{"::1", "ipv6", "127.0.0.2", "inline-x", "access_token", `name = "m"`} {
		if strings.Contains(got, leak) {
			t.Errorf("seed contains %q:\n%s", leak, got)
		}
	}
	for _, keep := range []string{"max_output_tokens = 4096", `name = "inline"`} {
		if !strings.Contains(got, keep) {
			t.Errorf("seed lacks %q:\n%s", keep, got)
		}
	}
}

func mustAbs(t *testing.T, relative string) string {
	t.Helper()
	path, err := filepath.Abs(relative)
	if err != nil {
		t.Fatal(err)
	}
	return path
}
