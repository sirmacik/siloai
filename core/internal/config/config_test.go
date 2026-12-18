package config

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestDecodeYAMLCompatibility(t *testing.T) {
	for _, tc := range []struct{ input, want string }{
		{"version: 1", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 01", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 0x1", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 0b1", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 0o1", "reject"},
		{"version: 1.0", "reject"},
		{"version: true", "reject"},
		{"version: '1'", "reject"},
		{"version: 1\ninherit: yes\nbrowser: OFF", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\ninherit: !!bool on", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\ninherit: y", "reject"},
		{"version: 1\ninherit: 'yes'", "reject"},
		{"version: 1\ninherit: null", "reject"},
		{"version: 1\nname: yes", "reject"},
		{"version: 1\nname: 'yes'", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"yes\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nname: 1e2", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"1e2\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nversion: 1", "reject"},
		{"version: 1\n'version': 1", "reject"},
		{"version: 1\nextra: a", "reject"},
		{"version: 1\nvariants: {test: {extra: a}}", "reject"},
		{"version: 1\nsnapshot: {extra: a}", "reject"},
		{"version: 1\nbuild: {extra: a}", "reject"},
		{"version: 1\n---\nversion: 1", "reject"},
		{"[]", "reject"},
		{"", "reject"},
		{"version: 1\nvariants: []", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nvariants: {test: null}", "reject"},
		{"version: 1\nbuild: null", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nsnapshot: {roots: null}", "reject"},
		{"version: 1\nvariants: {test: {data_env: null}}", "reject"},
		{"version: 1\nvariants: {test: {data_gh: true}}", "reject"},
		{"version: 1\nvariants: {test: {network: none}}", "reject"},
		{"version: 1\nvariants: {test: {home: none, snapshot: true}}", "reject"},
		{"version: 1\nvariants: {test: {<<: {home: none}}}", "reject"},
		{"version: 1\nvariants: {test: &v {home: none}, copied: *v}", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{\"copied\":{\"browser\":false,\"data_env\":null,\"data_gh\":null,\"harden\":false,\"home\":\"none\",\"image\":\"\",\"network\":\"open\",\"snapshot\":false,\"workspace\":\"live\",\"workspace_exclude\":[]},\"test\":{\"browser\":false,\"data_env\":null,\"data_gh\":null,\"harden\":false,\"home\":\"none\",\"image\":\"\",\"network\":\"open\",\"snapshot\":false,\"workspace\":\"live\",\"workspace_exclude\":[]}},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nbrowser: true\nvariants: {test: {browser: false, harden: yes, network: none, workspace: snapshot, workspace_exclude: ['a/*'], data_env: [B, A, B], data_gh: off}}\ndefault_variant: test", "{\"auth_paths\":[],\"browser\":true,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"test\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{\"test\":{\"browser\":false,\"data_env\":[\"A\",\"B\"],\"data_gh\":false,\"harden\":true,\"home\":\"shared\",\"image\":\"\",\"network\":\"none\",\"snapshot\":true,\"workspace\":\"snapshot\",\"workspace_exclude\":[\"a/*\"]}},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nvariants: {test: {data_env: []}}\nsnapshot: {roots: ['~/cfg/', /tmp], paths: ['$HOME/a/*.txt'], exclude: [tmp/], git_identity: no}\nauth_paths: ['~/a/secret']\nbuild: {pi_acp_harness: '${HOME}/foo'}", "{\"auth_paths\":[\"a/secret\"],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/foo\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":{\"exclude\":[\"tmp\"],\"git_identity\":false,\"paths\":[\"a/*.txt\"],\"roots\":[\"~/cfg\",\"/tmp\"],\"vibe\":true},\"variants\":{\"test\":{\"browser\":false,\"data_env\":[],\"data_gh\":null,\"harden\":false,\"home\":\"shared\",\"image\":\"\",\"network\":\"open\",\"snapshot\":true,\"workspace\":\"live\",\"workspace_exclude\":[]}},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"\"}"},
		{"version: 1\nsnapshot: {roots: [~/], paths: ['a*/x']}", "reject"},
		{"version: 1\nauth_paths: ['a/../b']", "reject"},
		{"version: 1\nvariants: {test: {workspace_exclude: []}}", "reject"},
		{"version: 1\nhome_mode: per-agent\nvariants: {test: {snapshot: false}}", "reject"},
		{"version: 1\nname: !!foo hi", "reject"},
		{"version: 1\nworkspace_path: ~/Projekty/dyson", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"~/Projekty/dyson\"}"},
		{"version: 1\nworkspace_path: /srv/repo", "{\"auth_paths\":[],\"browser\":false,\"build\":{\"pi_acp_harness\":\"~/Projekty/pi-acp-harness\"},\"default_variant\":\"\",\"distro\":\"debian\",\"home_mode\":\"shared\",\"image\":\"\",\"inherit\":true,\"name\":\"\",\"snapshot\":null,\"variants\":{},\"version\":1,\"workspace\":\"git-root\",\"workspace_path\":\"/srv/repo\"}"},
		{"version: 1\nworkspace_path: null", "reject"},
		{"version: 1\nworkspace_path: /", "reject"},
		{"version: 1\nworkspace_path: ~", "reject"},
		{"version: 1\nworkspace_path: ~/", "reject"},
		{"version: 1\nworkspace_path: relative/x", "reject"},
		{"version: 1\nworkspace_path: /a/../b", "reject"},
		{"version: 1\nworkspace_path: /a/./b", "reject"},
		{"version: 1\nworkspace_path: /a/", "reject"},
		{"version: 1\nworkspace_path: //a", "reject"},
		{"version: 1\nworkspace_path: ~//a", "reject"},
		{"version: 1\nworkspace_path: ''", "reject"},
		{"version: 1\nworkspace_path: yes", "reject"},
		{"version: 1\nworkspace_path: 5", "reject"},
		{"version: 1\nworkspace_path: [/a]", "reject"},
		{"version: 1\nworkspace_path: \"/a\\tb\"", "reject"},
		{"version: 1\nworkspace_path: /a b/c: d", "reject"},
	} {
		document, err := DecodeYAML([]byte(tc.input))
		if tc.want == "reject" {
			if err == nil {
				t.Errorf("accepted %q", tc.input)
			}
			continue
		}
		got, marshalErr := json.Marshal(document)
		var actual, expected any
		decodeErr := errors.Join(json.Unmarshal(got, &actual), json.Unmarshal([]byte(tc.want), &expected))
		if err != nil || marshalErr != nil || decodeErr != nil || !reflect.DeepEqual(actual, expected) {
			t.Errorf("%q: got %s (%v, %v), want %s", tc.input, got, err, marshalErr, tc.want)
		}
	}
}

func TestDecodeTOMLCompatibility(t *testing.T) {
	for _, tc := range []struct{ input, want string }{
		{"", "{}"},
		{"[defaults]\nllm_roots = ['~/cfg', '/opt']\n[mcp_servers.demo]\ncommand = 'tool'\nargs = ['--stdio']", "{\"defaults\":{\"llm_roots\":[\"~/cfg\",\"/opt\"]},\"mcp_servers\":{\"demo\":{\"args\":[\"--stdio\"],\"command\":\"tool\"}}}"},
		{`"defaults".llm_roots = ["~\u002Fcfg"]`, "{\"defaults\":{\"llm_roots\":[\"~/cfg\"]}}"},
		{"defaults = {llm_roots = [], other = true}", "{\"defaults\":{\"llm_roots\":[],\"other\":true}}"},
		{"x = 1\nx = 2", "reject"},
		{"\ufeffx = 1", "reject"},
		{"\xff", "reject"},
		{"x = '''a\nb'''", "{\"x\":\"a\\nb\"}"},
		{"x = [1, # comment\n2,]", "{\"x\":[1,2]}"},
		{"x = '\\e'", "{\"x\":\"\\\\e\"}"},
		{"defaults = {\nllm_roots = []\n}", "reject"},
		{"defaults = { llm_roots = [], }", "reject"},
		{`x = "\e"`, "reject"},
		{`x = "\x41"`, "reject"},
		{"x = 07:32", "reject"},
		{"x = 1979-05-27T07:32Z", "reject"},
	} {
		document, err := DecodeTOML([]byte(tc.input))
		if tc.want == "reject" {
			if err == nil {
				t.Errorf("accepted %q", tc.input)
			}
			continue
		}
		got, marshalErr := json.Marshal(document)
		var actual, expected any
		decodeErr := errors.Join(json.Unmarshal(got, &actual), json.Unmarshal([]byte(tc.want), &expected))
		if err != nil || marshalErr != nil || decodeErr != nil || !reflect.DeepEqual(actual, expected) {
			t.Errorf("%q: got %s (%v, %v), want %s", tc.input, got, err, marshalErr, tc.want)
		}
	}
}

func TestConfigReads(t *testing.T) {
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "config.toml")
	document, err := ReadTOML(path)
	if err != nil || len(document) != 0 {
		t.Fatalf("missing config: %v, %v", document, err)
	}
	if err := os.WriteFile(path, []byte("[defaults]\nllm_roots = []"), 0600); err != nil {
		t.Fatal(err)
	}
	document, err = ReadTOML(path)
	if err != nil || document["defaults"] == nil {
		t.Fatalf("config present: %v, %v", document, err)
	}
	link := filepath.Join(dir, "linked.toml")
	if err := os.Symlink(path, link); err != nil {
		t.Fatal(err)
	}
	if _, err := ReadTOML(link); err == nil {
		t.Fatal("accepted linked config file")
	}
	t.Setenv("BURNTSUSHI_TOML_110", "1")
	if _, err := DecodeTOML([]byte(`x = "\e"`)); err == nil {
		t.Fatal("enabled TOML 1.1 through the environment")
	}
}

func FuzzDecodeYAML(f *testing.F) {
	for _, seed := range []string{"version: 1", "version: 1\ninherit: off", "version: 1\nbuild: {pi_acp_harness: &a [*a]}", "version: 1\nvariants: {a: null}"} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, input string) {
		project, err := DecodeYAML([]byte(input))
		if err == nil && project.Version != 1 {
			t.Fatal("accepted unsupported schema version")
		}
	})
}

func FuzzDecodeTOML(f *testing.F) {
	for _, seed := range []string{"[defaults]\nllm_roots = ['~/path']", "x = { y = [], }", "\xff"} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, input string) {
		_, _ = DecodeTOML([]byte(input))
	})
}
