package main

import (
	"bytes"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

func TestRefreshMetadata(t *testing.T) {
	if got, ok := claudeExpiry([]byte(`{"claudeAiOauth":{"expiresAt":1766966400000}}`)); !ok || got != 1766966400000 {
		t.Fatalf("claudeExpiry = %d, %v", got, ok)
	}
	for _, bad := range []string{`{}`, `[]`, `null`, `{"claudeAiOauth":{"expiresAt":"1"}}`, `{"claudeAiOauth":{"expiresAt":1.5}}`,
		`{"claudeAiOauth":{"expiresAt":true}}`, `{"claudeAiOauth":{"expiresAt":-1}}`, `{"claudeAiOauth":{"expiresAt":99999999999999999999}}`} {
		if got, ok := claudeExpiry([]byte(bad)); ok {
			t.Fatalf("claudeExpiry(%s) accepted %d", bad, got)
		}
	}
	if got, ok := claudeExpiry([]byte(`{"claudeAiOauth":{"expiresAt":0}}`)); !ok || got != 0 {
		t.Fatal("expiresAt 0 must be readable")
	}
	for text, want := range map[string]int64{
		"2026-12-25T10:00:00Z":        1798192800,
		"2026-12-25T11:00:00+01:00":   1798192800,
		"2026-12-25T09:00:00-01:00":   1798192800,
		"2026-12-25T10:00:00.5Z":      1798192800,
		"2026-12-25T10:00:00.123456Z": 1798192800,
	} {
		got, ok := codexRefreshed([]byte(`{"last_refresh":"` + text + `"}`))
		if !ok || got[0] != want {
			t.Fatalf("codexRefreshed(%s) = %v, %v; want %d", text, got, ok, want)
		}
	}
	for _, bad := range []string{"2026-13-01T00:00:00Z", "2026-02-30T00:00:00Z", "2026-12-25 10:00:00Z", "2026-12-25T10:00:00", "2026-12-25T24:00:00Z", "x"} {
		if _, ok := codexRefreshed([]byte(`{"last_refresh":"` + bad + `"}`)); ok {
			t.Fatalf("codexRefreshed accepted %q", bad)
		}
	}
	if got, _ := codexRefreshed([]byte(`{"last_refresh":"2026-12-25T10:00:00.5Z"}`)); got[1] != 500000000 {
		t.Fatalf("fraction = %d", got[1])
	}
}

func TestRefreshDecide(t *testing.T) {
	host := []byte(`{"claudeAiOauth":{"expiresAt":2000}}`)
	older := []byte(`{"claudeAiOauth":{"expiresAt":1000}}`)
	newer := []byte(`{"claudeAiOauth":{"expiresAt":3000}}`)
	undated := []byte(`{"x":1}`)
	for _, c := range []struct {
		name         string
		host         []byte
		current      refreshContent
		force        bool
		kind, reason string
	}{
		{"missing", host, refreshContent{}, false, "create", "target missing"},
		{"identical", host, refreshContent{present: true, data: host}, false, "skip", "identical to host"},
		{"identical forced", host, refreshContent{present: true, data: host}, true, "skip", "identical to host"},
		{"older target", host, refreshContent{present: true, data: older}, false, "replace", "host is newer"},
		{"newer target", host, refreshContent{present: true, data: newer}, false, "skip", "target is not older than host (--force replaces it)"},
		{"newer target forced", host, refreshContent{present: true, data: newer}, true, "replace", "forced"},
		{"undated target", host, refreshContent{present: true, data: undated}, false, "replace", "target has no usable date"},
		{"undated host, dated target", undated, refreshContent{present: true, data: older}, false, "skip", "host file has no usable date; the dated target is kept (--force replaces it)"},
		{"undated host, dated target forced", undated, refreshContent{present: true, data: older}, true, "replace", "forced"},
		{"both undated", undated, refreshContent{present: true, data: []byte(`{"y":1}`)}, false, "replace", "cannot compare dates"},
	} {
		if kind, reason := decideRefresh("claude", c.host, c.current, c.force); kind != c.kind || reason != c.reason {
			t.Fatalf("%s: decide = %s, %s; want %s, %s", c.name, kind, reason, c.kind, c.reason)
		}
	}
}

func TestRefreshMergeOAuthAccount(t *testing.T) {
	account, ok := hostOAuthAccount([]byte("{\n \"a\": 1,\n \"oauthAccount\": {\"n\" : \"é <&> \\u2028\", \"z\": [1, 2],\n \"o\": {\"k\": null}}\n}"))
	if !ok || string(account) != `{"n":"é <&> \u2028","z":[1,2],"o":{"k":null}}` {
		t.Fatalf("account = %s, %v", account, ok)
	}
	for _, bad := range []string{`{"oauthAccount": 1}`, `{"oauthAccount": null}`, `{}`, `[]`} {
		if _, ok := hostOAuthAccount([]byte(bad)); ok {
			t.Fatalf("accepted %s", bad)
		}
	}
	if got := string(mergeOAuthAccount([]byte("{\n  \"projects\": {}\n}\n"), []byte(`{"a":1}`))); got != "{\n  \"projects\": {},\n  \"oauthAccount\": {\"a\":1}\n}\n" {
		t.Fatalf("merged = %q", got)
	}
	if got := string(mergeOAuthAccount([]byte("{ }"), []byte(`{"a":1}`))); got != "{\n  \"oauthAccount\": {\"a\":1}\n}" {
		t.Fatalf("empty object merged = %q", got)
	}
}

var refreshStamp = regexp.MustCompile(`\.bak-\d{8}T\d{6}Z(-\d+)?`)
var refreshClock = regexp.MustCompile(`"cloned_at": "[^"]*"`)

func refreshSetup(t *testing.T, host, dst string) {
	t.Helper()
	for _, dir := range []string{host + "/.claude", host + "/.codex", dst + "/.silo-home/.claude", dst + "/.silo-home/.codex"} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	write(t, host+"/.claude/.credentials.json", `{"claudeAiOauth":{"accessToken":"HOST-ACCESS-TOKEN","refreshToken":"HOST-REFRESH-TOKEN","expiresAt":4102444800000}}`)
	write(t, host+"/.claude.json", "{\"oauthAccount\": {\"emailAddress\": \"user@example.test\", \"name\": \"Zażółć\"}, \"history\": [1]}")
	write(t, host+"/.codex/auth.json", `{"tokens":{"refresh_token":"HOST-CODEX-REFRESH"},"last_refresh":"2026-12-25T10:00:00.5Z"}`)
	write(t, dst+"/.silo-home/.claude/.credentials.json", `{"claudeAiOauth":{"accessToken":"OLD-ACCESS","expiresAt":0}}`)
	write(t, dst+"/.silo-home/.claude.json", "{\n  \"projects\": {}\n}\n")
	write(t, dst+"/.silo-home/.codex/auth.json", `{"tokens":{"refresh_token":"OLD-CODEX"},"last_refresh":"2026-12-02T10:00:00Z"}`)
	write(t, dst+"/.silo-home/.unrelated", "unrelated")
}

func refreshManifest(t *testing.T, root string) string {
	t.Helper()
	var lines []string
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		rel := refreshStamp.ReplaceAllString(strings.TrimPrefix(path, root), ".bak-STAMP")
		line := rel + " " + info.Mode().String()
		if info.Mode().IsRegular() {
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			line += " " + strconv.Quote(refreshClock.ReplaceAllString(string(data), `"cloned_at": "T"`))
		}
		lines = append(lines, line)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(lines)
	return strings.Join(lines, "\n")
}

func refreshFakeRuntime(t *testing.T) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "fake-runtime")
	script := "#!/bin/sh\ncase \"$1\" in\nps) printf '%s' \"$FAKE_IDS\" ;;\ninspect) printf '%s' \"$FAKE_INSPECT\" ;;\nesac\nexit ${FAKE_RC:-0}\n"
	if err := os.WriteFile(path, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestRefreshFixtureProcess(t *testing.T) {
	if os.Getenv("SILOAI_TEST_REFRESH_PROCESS") == "1" {
		if _, err := io.Copy(io.Discard, os.Stdin); err != nil {
			t.Fatal(err)
		}
	}
}

func TestRefreshScenariosAndSafety(t *testing.T) {
	root, _, dst := makeAuthFixture(t)
	host := root
	runtime := refreshFakeRuntime(t)
	t.Setenv("SILOAI_RUNTIME", runtime)
	home := dst + "/.silo-home"
	reset := func(mutate func()) {
		t.Helper()
		for _, path := range []string{host + "/.claude", host + "/.codex", host + "/.claude.json", host + "/other", host + "/hardlink.json", host + "/real-target.json", home, dst + "/.silo/auth-source.json"} {
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
		}
		refreshSetup(t, host, dst)
		if mutate != nil {
			mutate()
		}
	}
	mountOf := func(path string) []string {
		return []string{"FAKE_IDS=0123456789abcdef", "FAKE_INSPECT=0123456789abcdef\t/unrelated\t" + path + "\n"}
	}
	type scenario struct {
		name      string
		mutate    func()
		env       []string
		args      []string
		process   string
		wantFail  bool
		unchanged bool
		contains  []string
		absent    []string
	}
	scenarios := []scenario{
		{name: "dry run", args: []string{"--dry-run"}, unchanged: true, contains: []string{"claude: target expired (expiresAt 0); host valid until 2100-01-01T00:00:00Z", "nothing written", "pi: ", "gh: "}},
		{name: "refresh", args: []string{"--yes"}, contains: []string{"merged oauthAccount into .claude.json", "refreshed 3 file(s)"}},
		{name: "agent codex", args: []string{"--yes", "--agent", "codex", "--agent", "agy"}, contains: []string{"agy: ", "refreshed 1 file(s)"}},
		{name: "fresh target kept", mutate: func() {
			write(t, home+"/.codex/auth.json", `{"last_refresh":"2026-12-26T10:00:00Z"}`)
		}, args: []string{"--yes", "--agent", "codex"}, unchanged: true, contains: []string{"skip (target is not older than host (--force replaces it))", "nothing to refresh"}},
		{name: "fresh target forced", mutate: func() {
			write(t, home+"/.codex/auth.json", `{"last_refresh":"2026-12-26T10:00:00Z"}`)
		}, args: []string{"--yes", "--force", "--agent", "codex"}, contains: []string{"replace (forced; backup kept)", "refreshed 1 file(s)"}},
		{name: "undated host keeps dated target", mutate: func() { write(t, host+"/.codex/auth.json", `{"OPENAI_API_KEY":"HOST-CODEX-REFRESH"}`) },
			args: []string{"--yes", "--agent", "codex"}, unchanged: true, contains: []string{"host file has no usable date; the dated target is kept"}},
		{name: "undated host forced", mutate: func() { write(t, host+"/.codex/auth.json", `{"OPENAI_API_KEY":"HOST-CODEX-REFRESH"}`) },
			args: []string{"--yes", "--force", "--agent", "codex"}, contains: []string{"refreshed 1 file(s)"}},
		{name: "host claude logged out", mutate: func() {
			write(t, host+"/.claude/.credentials.json", `{"claudeAiOauth":{"accessToken":"HOST-ACCESS-TOKEN","expiresAt":0}}`)
		}, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "host claude logged out forced", mutate: func() {
			write(t, host+"/.claude/.credentials.json", `{"claudeAiOauth":{"accessToken":"HOST-ACCESS-TOKEN","expiresAt":0}}`)
		}, args: []string{"--yes", "--force", "--agent", "claude"}, contains: []string{"refreshed"}},
		{name: "claude kept so no oauthAccount merge", mutate: func() {
			write(t, home+"/.claude/.credentials.json", `{"claudeAiOauth":{"expiresAt":4202444800000}}`)
		}, args: []string{"--yes", "--agent", "claude"}, unchanged: true, contains: []string{"claude .claude.json: skip (claude login not refreshed)"}},
		{name: "missing host file", mutate: func() { os.Remove(host + "/.codex/auth.json") }, args: []string{"--yes"}, contains: []string{"skip (no host file)", "codex: target last_refresh 2026-12-02T10:00:00Z; host missing"}},
		{name: "empty host file", mutate: func() { write(t, host+"/.codex/auth.json", "") }, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "invalid host file", mutate: func() { write(t, host+"/.claude/.credentials.json", "{not json") }, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "invalid UTF-8 host file", mutate: func() { write(t, host+"/.codex/auth.json", "{\"last_refresh\":\"\xff\"}") }, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "symlinked host file", mutate: func() {
			os.Remove(host + "/.codex/auth.json")
			write(t, host+"/real-auth.json", `{"a":1}`)
			os.Symlink(host+"/real-auth.json", host+"/.codex/auth.json")
		}, args: []string{"--yes"}, wantFail: true, unchanged: true, contains: []string{"host file ~/.codex/auth.json cannot be used"}},
		{name: "group-writable host file", mutate: func() { os.Chmod(host+"/.codex/auth.json", 0660) }, args: []string{"--yes"}, wantFail: true, unchanged: true, contains: []string{"host path ~/.codex/auth.json is not owned by you or is group/world-writable"}},
		{name: "group-writable host directory", mutate: func() { os.Chmod(host+"/.claude", 0770) }, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "HOME inside a silo home", env: []string{"HOME=" + root + "/.silo-home/h"}, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "HOME unset", env: []string{"HOME="}, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "running container refused", env: mountOf(home + "/.claude"), args: []string{}, wantFail: true, unchanged: true},
		{name: "running container dry run", env: mountOf(home), args: []string{"--dry-run"}, unchanged: true, contains: []string{"running session: container 0123456789ab uses this home", "a real run needs --yes"}},
		{name: "running container yes", env: mountOf(home), args: []string{"--yes"}, contains: []string{"running session: container 0123456789ab", "refreshed 3 file(s)"}},
		{name: "container of another home", env: mountOf(dst + "/.silo-home-other"), args: []string{"--yes"}, absent: []string{"running session"}, contains: []string{"refreshed 3 file(s)"}},
		{name: "runtime query fails closed", env: []string{"FAKE_RC=1"}, args: []string{}, wantFail: true, unchanged: true},
		{name: "runtime query fails dry run", env: []string{"FAKE_RC=1"}, args: []string{"--dry-run"}, unchanged: true, contains: []string{"cannot tell whether a session is running: cannot query " + runtime}},
		{name: "runtime query fails yes", env: []string{"FAKE_RC=1"}, args: []string{"--yes"}, contains: []string{"refreshed 3 file(s)"}},
		{name: "VM process refused", process: home, args: []string{}, wantFail: true, unchanged: true},
		{name: "VM process dry run", process: home, args: []string{"--dry-run"}, unchanged: true, contains: []string{"uses this home"}},
		{name: "VM process of another home", process: dst + "/other-home", args: []string{"--yes"}, absent: []string{"running session"}},
		{name: "unknown agent", args: []string{"--agent", "nonesuch"}, wantFail: true, unchanged: true},
		{name: "only unrefreshable agents", args: []string{"--agent", "pi", "--agent", "gh"}, wantFail: true, unchanged: true, contains: []string{"pi: provider logins", "gh: the host login"}},
		{name: "target has oauthAccount", mutate: func() { write(t, home+"/.claude.json", `{"oauthAccount":{"x":1}}`) }, args: []string{"--yes"}, contains: []string{"skip (target already has oauthAccount)"}},
		{name: "symlinked target dir", mutate: func() {
			os.RemoveAll(home + "/.codex")
			os.Mkdir(host+"/elsewhere", 0700)
			os.Symlink(host+"/elsewhere", home+"/.codex")
		}, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "symlinked target file", mutate: func() {
			os.Remove(home + "/.codex/auth.json")
			os.Symlink(host+"/real-target.json", home+"/.codex/auth.json")
		}, args: []string{"--yes"}, wantFail: true, unchanged: true, contains: nil},
		{name: "hard-linked target file", mutate: func() { os.Link(home+"/.codex/auth.json", host+"/hardlink.json") }, args: []string{"--yes"}, wantFail: true, unchanged: true},
		{name: "FIFO target file", mutate: func() {
			os.Remove(home + "/.codex/auth.json")
			if err := syscall.Mkfifo(home+"/.codex/auth.json", 0600); err != nil {
				t.Fatal(err)
			}
		}, args: []string{"--yes"}, wantFail: true, unchanged: true},
	}
	run := func(cmd *exec.Cmd, env []string) (string, string, bool) {
		cmd.Env = append(append(os.Environ(), cmd.Env...), env...)
		var stdout, stderr bytes.Buffer
		cmd.Stdout, cmd.Stderr = &stdout, &stderr
		err := cmd.Run()
		return refreshStamp.ReplaceAllString(stdout.String(), ".bak-STAMP"), stderr.String(), err == nil
	}
	for _, s := range scenarios {
		t.Run(s.name, func(t *testing.T) {
			args := append([]string{"refresh", dst}, s.args...)
			reset(s.mutate)
			if s.process != "" {
				sleeper := exec.Command(os.Args[0], "-test.run=^TestRefreshFixtureProcess$", "--", "--shared-dir", s.process)
				sleeper.Args[0] = "virtiofsd"
				sleeper.Env = append(os.Environ(), "SILOAI_TEST_REFRESH_PROCESS=1")
				stdin, err := sleeper.StdinPipe()
				if err != nil {
					t.Fatal(err)
				}
				if err := sleeper.Start(); err != nil {
					stdin.Close()
					t.Fatal(err)
				}
				defer func() {
					stdin.Close()
					sleeper.Wait()
				}()
			}
			before := refreshManifest(t, dst)
			goOut, goErr, goOK := run(authGoProcess(args...), s.env)
			goManifest := refreshManifest(t, dst)
			if goOK == s.wantFail {
				t.Fatalf("success = %v, want failure %v: %s%s", goOK, s.wantFail, goOut, goErr)
			}
			for _, want := range s.contains {
				if !strings.Contains(goOut+goErr, want) {
					t.Fatalf("output lacks %q:\n%s%s", want, goOut, goErr)
				}
			}
			for _, unwanted := range s.absent {
				if strings.Contains(goOut, unwanted) {
					t.Fatalf("output has %q:\n%s", unwanted, goOut)
				}
			}
			if s.unchanged && goManifest != before {
				t.Fatalf("a refused, skipped or dry run changed the target:\n%s\n---\n%s", before, goManifest)
			}
			for _, secret := range []string{"HOST-ACCESS-TOKEN", "HOST-REFRESH-TOKEN", "HOST-CODEX-REFRESH", "OLD-ACCESS", "OLD-CODEX"} {
				if strings.Contains(goOut+goErr, secret) {
					t.Fatalf("output contains token text %s", secret)
				}
			}
		})
	}
}

func TestRefreshWritesOnlyAllowedFiles(t *testing.T) {
	root, _, dst := makeAuthFixture(t)
	refreshSetup(t, root, dst)
	before := refreshManifest(t, dst)
	if out, err := authGoCommand(t, "refresh", dst, "--yes"); err != nil {
		t.Fatalf("refresh failed: %v: %s", err, out)
	}
	changed := []string{}
	beforeLines := map[string]bool{}
	for _, line := range strings.Split(before, "\n") {
		beforeLines[line] = true
	}
	for _, line := range strings.Split(refreshManifest(t, dst), "\n") {
		if !beforeLines[line] {
			changed = append(changed, strings.Fields(line)[0])
		}
	}
	want := []string{"/.silo-home/.claude.json", "/.silo-home/.claude.json.bak-STAMP", "/.silo-home/.claude/.credentials.json",
		"/.silo-home/.claude/.credentials.json.bak-STAMP", "/.silo-home/.codex/auth.json", "/.silo-home/.codex/auth.json.bak-STAMP", "/.silo/auth-source.json"}
	slices.Sort(changed)
	for _, path := range changed {
		if !slices.Contains(want, path) {
			t.Fatalf("unexpected change %s (all: %v)", path, changed)
		}
	}
	info, err := os.Stat(dst + "/.silo-home/.codex/auth.json")
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("codex auth mode: %v %v", info, err)
	}
	data, _ := os.ReadFile(dst + "/.silo-home/.claude.json")
	if !strings.Contains(string(data), `"projects": {}`) || !strings.Contains(string(data), "Zażółć") {
		t.Fatalf("claude.json: %s", data)
	}
	if status, err := describeAuthStatus(projectAuthSilo(dst, dst+"/.silo-home", nil)); err != nil || !strings.Contains(status, "refreshed from the host home") {
		t.Fatalf("status %q, %v", status, err)
	}
}

func TestRefreshBackupsAreFreshPrivateFiles(t *testing.T) {
	root, _, dst := makeAuthFixture(t)
	t.Setenv("SILOAI_RUNTIME", refreshFakeRuntime(t))
	refreshSetup(t, root, dst)
	if err := os.Chmod(dst+"/.silo-home/.codex/auth.json", 0644); err != nil {
		t.Fatal(err)
	}
	if out, err := authGoCommand(t, "refresh", dst, "--yes"); err != nil {
		t.Fatalf("refresh failed: %v: %s", err, out)
	}
	matches, _ := filepath.Glob(dst + "/.silo-home/.codex/auth.json.bak-*")
	if len(matches) != 1 {
		t.Fatalf("backups: %v", matches)
	}
	info, err := os.Stat(matches[0])
	if err != nil || info.Mode().Perm() != 0600 || info.Sys().(*syscall.Stat_t).Nlink != 1 {
		t.Fatalf("backup mode/links: %v %v", info, err)
	}
	live, _ := os.Stat(dst + "/.silo-home/.codex/auth.json")
	if os.SameFile(info, live) {
		t.Fatal("backup shares the inode of the live file")
	}
	if data, _ := os.ReadFile(matches[0]); !strings.Contains(string(data), "OLD-CODEX") {
		t.Fatalf("backup content: %s", data)
	}
}

func TestRefreshRevalidatesTargetAtExecuteTime(t *testing.T) {
	root, _, dst := makeAuthFixture(t)
	t.Setenv("SILOAI_RUNTIME", refreshFakeRuntime(t))
	for name, swap := range map[string]func(string){
		"symlink": func(path string) { os.Remove(path); os.Symlink(root+"/elsewhere", path) },
		"FIFO":    func(path string) { os.Remove(path); syscall.Mkfifo(path, 0600) },
		"changed": func(path string) { write(t, path, `{"last_refresh":"2026-12-03T10:00:00Z"}`) },
	} {
		t.Run(name, func(t *testing.T) {
			os.RemoveAll(dst + "/.silo-home")
			refreshSetup(t, root, dst)
			target := projectAuthSilo(dst, dst+"/.silo-home", nil)
			group := &refreshGroup{target: target, agents: []string{"codex"}}
			hosts := map[string][]byte{refreshCodexAuth: []byte(`{"last_refresh":"2026-12-25T10:00:00Z"}`)}
			if err := planRefreshGroup(group, root, hosts, 0, refreshLive{}, false); err != nil {
				t.Fatal(err)
			}
			swap(dst + "/.silo-home/.codex/auth.json")
			before := refreshManifest(t, dst)
			if _, err := executeRefreshGroup(group); err == nil {
				t.Fatal("execute accepted a target that changed after planning")
			}
			if refreshManifest(t, dst) != before {
				t.Fatal("a refused execute changed the target")
			}
		})
	}
}

func TestRefreshRegistered(t *testing.T) {
	host, _, _ := makeAuthFixture(t)
	t.Setenv("SILOAI_RUNTIME", refreshFakeRuntime(t))
	workspace := filepath.Join(filepath.Dir(host), "regws")
	configBase := filepath.Join(filepath.Dir(host), "shared", "config")
	stateBase := filepath.Join(host, "state")
	entry := filepath.Join(configBase, "siloai", "projects", "reg")
	state := filepath.Join(stateBase, "siloai", "projects", "reg")
	t.Setenv("XDG_CONFIG_HOME", configBase)
	t.Setenv("XDG_STATE_HOME", stateBase)
	for _, dir := range []string{filepath.Join(workspace, "sub"), entry} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Chmod(filepath.Dir(configBase), 0770); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		info, err := os.Stat(filepath.Dir(configBase))
		if err != nil || info.Mode().Perm() != 0770 {
			t.Errorf("auth changed permissions on a shared ancestor: %v %v", info, err)
		}
	})
	write(t, filepath.Join(entry, "silo.yaml"), "version: 1\nworkspace: cwd\nworkspace_path: "+workspace+"\n")
	reset := func() {
		t.Helper()
		for _, path := range []string{host + "/.claude", host + "/.codex", host + "/.claude.json", state, entry + "/auth-source.json"} {
			if err := os.RemoveAll(path); err != nil {
				t.Fatal(err)
			}
		}
		refreshSetup(t, host, state)
	}
	snapshot := func() string {
		return refreshManifest(t, state) + refreshManifest(t, entry) + refreshManifest(t, workspace)
	}
	for _, args := range [][]string{
		{"refresh", filepath.Join(workspace, "sub"), "--dry-run"},
		{"refresh", workspace, "--yes"},
		{"refresh", filepath.Join(state, ".silo-home"), "--yes", "--agent", "codex"},
	} {
		reset()
		goProcess := authGoProcess(args...)
		var goOut, goErr bytes.Buffer
		goProcess.Stdout, goProcess.Stderr = &goOut, &goErr
		goRun := goProcess.Run()
		goManifest := snapshot()
		goText := refreshStamp.ReplaceAllString(goOut.String(), ".bak-STAMP")
		if goRun != nil {
			t.Fatalf("%v failed: %s%s", args, goText, &goErr)
		}
		if strings.Contains(goManifest, "/auth-source.json") != (args[2] == "--yes") {
			t.Fatalf("%v: unexpected target state:\n%s", args, goManifest)
		}
	}
	if _, err := os.Stat(filepath.Join(workspace, ".silo-home")); !os.IsNotExist(err) {
		t.Fatalf("refresh wrote a home into the workspace: %v", err)
	}
}
