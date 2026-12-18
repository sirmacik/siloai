package main

import (
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	"siloai/core/internal/jsonout"
	"siloai/core/internal/trusted"
)

func fixture(t *testing.T) (string, string, string, string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home, project, storage, policy := base+"/home", base+"/work & 🐈", base+"/scopes", base+"/policy.toml"
	for _, dir := range []string{home, project} {
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	write(t, policy, "")
	return home, project, storage, policy
}

func write(t *testing.T, path, value string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(value), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestPolicyEncodingAndIsolation(t *testing.T) {
	home, project, storage, policy := fixture(t)
	for _, isolated := range []bool{false, true} {
		o := policyOptions{home: home, project: project, storage: storage, config: policy, agent: "pi", identity: "dev",
			env: "B Z B", gh: "true", harden: "false", network: "open", adapter: "podman", image: "<image>", isolated: isolated, required: "explicit-env"}
		actual, err := o.resolve()
		if err != nil {
			t.Fatal(err)
		}
		masks := []string{}
		if !isolated {
			masks, err = trusted.CheckInputs(policy, project, actual["state_home"].(string), actual["config_root"].(string))
			if err != nil {
				t.Fatal(err)
			}
		}
		actual["home_masks"] = masks
		encoded := jsonout.PythonASCII(actual)
		if !strings.Contains(encoded, `"agent": "pi"`) || !strings.Contains(encoded, `"runtime": "podman"`) ||
			!strings.Contains(encoded, `"home_masks": []`) || !strings.Contains(encoded, `work & \ud83d\udc08`) {
			t.Fatalf("invalid policy JSON: %s", encoded)
		}
		wantEnv := `"env_names": ["B", "Z"]`
		if isolated {
			wantEnv = `"env_names": []`
		}
		if !strings.Contains(encoded, wantEnv) {
			t.Fatalf("grant: %s", encoded)
		}
	}
}

func TestInputChecksCacheAndBrowser(t *testing.T) {
	home, project, storage, policy := fixture(t)
	o := policyOptions{home: home, project: project, storage: storage, config: policy, agent: "pi", identity: "default",
		gh: "false", harden: "false", network: "open", adapter: "podman"}
	result, err := o.resolve()
	if err != nil {
		t.Fatal(err)
	}
	stateHome, config := result["state_home"].(string), result["config_root"].(string)
	if _, err := prepare(stateHome, config, "podman", false); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(stateHome+"/.cache/pipe", 0600); err != nil {
		t.Fatal(err)
	}
	masks, err := trusted.CheckInputs(policy, project, stateHome, config)
	if err != nil || len(masks) != 1 || masks[0] != ".cache" {
		t.Fatalf("cache masks: %v (%v)", masks, err)
	}
	write(t, project+"/Cookies", "")
	write(t, project+"/Login Data", "")
	_, err = trusted.CheckInputs(policy, project, stateHome, config)
	if err == nil || !strings.Contains(err.Error(), "browser") {
		t.Fatalf("browser profile: %v", err)
	}
}

func TestPrepareReadOnlyImport(t *testing.T) {
	_, _, storage, _ := fixture(t)
	storage += "/../scopes"
	home, config := storage+"/scope/home", storage+"/scope/config"
	if _, err := prepare(home, config, "podman", false); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(config+"/files/.config", 0700); err != nil {
		t.Fatal(err)
	}
	write(t, config+"/files/.config/tool", "config")
	write(t, config+"/imports.json", `{".config/tool":"`+digest([]byte("config"))+`"}`)
	for _, dry := range []bool{true, false} {
		mounts, err := prepare(home, config, "podman", dry)
		if err != nil || len(mounts) != 1 || !strings.Contains(mounts[0], ".config/tool") || !strings.HasSuffix(mounts[0], ":ro") {
			t.Fatalf("mounts: %v (%v)", mounts, err)
		}
	}
	if err := os.Remove(home + "/.config/tool"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(config+"/files/.config/tool", home+"/.config/tool"); err != nil {
		t.Fatal(err)
	}
	if _, err := prepare(home, config, "podman", false); err == nil {
		t.Fatal("Go accepted a symlink mount target")
	}

}
