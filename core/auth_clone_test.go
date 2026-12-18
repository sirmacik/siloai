package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestAuthSQLiteStageHonorsDeadline(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "source")
	write(t, path, "fixture")
	source, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer source.Close()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := authStageSQLiteFile(ctx, dir, "staged", source, 7); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected canceled staging, got %v", err)
	}
	staged, err := os.Stat(filepath.Join(dir, "staged"))
	if err != nil || staged.Size() != 0 {
		t.Fatalf("staging copied data after cancellation: %v", err)
	}
}

func makeAuthFixture(t *testing.T) (string, string, string) {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	host, src, dst := filepath.Join(root, "host"), filepath.Join(root, "src"), filepath.Join(root, "dst")
	for _, dir := range []string{host, src + "/.silo", dst + "/.silo", src + "/.silo-home/.codex", src + "/.silo-home/.config/tool"} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	write(t, src+"/.silo/silo.yaml", "version: 1\nworkspace: cwd\n")
	write(t, dst+"/.silo/silo.yaml", "version: 1\nworkspace: cwd\n")
	write(t, src+"/.silo-home/.codex/auth.json", "fixture credential")
	write(t, src+"/.silo-home/.config/tool/session.json", "fixture session")
	lib, err := filepath.Abs("../lib")
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("SILOAI_CORE_LIB_DIR", lib)
	t.Setenv("HOME", host)
	t.Setenv("XDG_STATE_HOME", filepath.Join(host, "state"))
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(host, "config"))
	t.Setenv("SILOAI_CONFIG", filepath.Join(host, "config.toml"))
	t.Setenv("SILOAI_AUTH_SCAN_ROOTS", root)
	t.Setenv("SILOAI_DATA_PROFILE", "")
	t.Setenv("SILOAI_VARIANT", "")
	t.Setenv("SILOAI_HOME_AGENT", "")
	return host, src, dst
}

func TestAuthCloneSubprocess(t *testing.T) {
	if os.Getenv("SILOAI_TEST_AUTH_COMMAND") != "1" {
		return
	}
	for i, arg := range os.Args {
		if arg == "--" {
			os.Args = append([]string{os.Args[0], "auth_clone"}, os.Args[i+1:]...)
			main()
			os.Exit(0)
		}
	}
	t.Fatal("missing -- before auth subcommand")
}

func authGoProcess(args ...string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], append([]string{"-test.run=^TestAuthCloneSubprocess$", "--"}, args...)...)
	cmd.Env = append(os.Environ(), "SILOAI_TEST_AUTH_COMMAND=1")
	return cmd
}

func authGoCommand(t *testing.T, args ...string) ([]byte, error) {
	t.Helper()
	return authGoProcess(args...).CombinedOutput()
}

func TestAuthCLI(t *testing.T) {
	_, src, dst := makeAuthFixture(t)
	for _, args := range [][]string{
		{"list"},
		{"status", dst},
		{"clone", src, "--dry-run", dst, "--agent", "c"},
		{"clone", src, dst},
		{"clone", src, dst, "--yes"},
		{"status", dst},
	} {
		goProcess := authGoProcess(args...)
		var goStderr bytes.Buffer
		goProcess.Stderr = &goStderr
		goOut, goErr := goProcess.Output()
		if len(args) == 4 && args[3] == "--yes" {
			if err := os.RemoveAll(dst + "/.silo-home"); err != nil {
				t.Fatal(err)
			}
			if err := os.Remove(dst + "/.silo/auth-source.json"); err != nil {
				t.Fatal(err)
			}
		}
		text := string(goOut) + goStderr.String()
		want := map[string]string{"list": ".codex/auth.json", "status": "separate credentials", "clone": "cloned"}
		failed := args[0] == "clone" && len(args) == 3
		if failed {
			want["clone"] = "without --yes"
		} else if slices.Contains(args, "--dry-run") {
			want["clone"] = "dry run: nothing written"
		}
		if (goErr != nil) != failed || !strings.Contains(text, want[args[0]]) {
			t.Fatalf("%v: %s (%v)", args, text, goErr)
		}
	}
}

func TestAuthCloneSafeSkipsRotatingFiles(t *testing.T) {
	host, src, dst := makeAuthFixture(t)
	source := projectAuthSilo(src, src+"/.silo-home", nil)
	target := projectAuthSilo(dst, dst+"/.silo-home", nil)
	if err := os.MkdirAll(source.home+"/.claude", 0700); err != nil {
		t.Fatal(err)
	}
	write(t, source.home+"/.claude/.credentials.json", "rotating claude")
	write(t, source.home+"/.claude.json", "{}")
	plan, err := planAuthClone(source, target, host, nil, nil, true)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{".claude.json", ".claude/.credentials.json", ".codex/auth.json"}; !slices.Equal(plan.skipped, want) {
		t.Fatalf("skipped %v, want %v", plan.skipped, want)
	}
	if len(plan.files) != 1 || plan.files[0].rel != ".config/tool/session.json" {
		t.Fatalf("safe plan keeps %v", plan.files)
	}
	if err := executeAuthClone(plan); err != nil {
		t.Fatal(err)
	}
	for _, rel := range plan.skipped {
		if _, err := os.Lstat(filepath.Join(target.home, rel)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("rotating file %s was cloned: %v", rel, err)
		}
	}
	if _, err := os.Stat(target.home + "/.config/tool/session.json"); err != nil {
		t.Fatal(err)
	}
	full, err := planAuthClone(source, target, host, nil, nil, false)
	if err != nil || len(full.skipped) != 0 || len(full.files) != 4 {
		t.Fatalf("unsafe plan: %v %v", full.files, err)
	}
}

func TestAuthCloneSafeWithOnlyRotatingFilesIsNotAnError(t *testing.T) {
	host, src, dst := makeAuthFixture(t)
	source := projectAuthSilo(src, src+"/.silo-home", nil)
	target := projectAuthSilo(dst, dst+"/.silo-home", nil)
	if err := os.Remove(source.home + "/.config/tool/session.json"); err != nil {
		t.Fatal(err)
	}
	plan, err := planAuthClone(source, target, host, nil, nil, true)
	if err != nil || len(plan.files) != 0 || len(plan.skipped) != 1 {
		t.Fatalf("plan %v, %v", plan, err)
	}
	if _, err := planAuthClone(source, target, host, nil, nil, false); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(source.home + "/.codex/auth.json"); err != nil {
		t.Fatal(err)
	}
	if _, err := planAuthClone(source, target, host, nil, nil, true); err == nil {
		t.Fatal("an empty source must still fail")
	}
	o, err := parseAuthOptions([]string{"clone", "--safe", "a", "b"})
	if err != nil || !o.safe {
		t.Fatalf("--safe not parsed: %v", err)
	}
	if _, err := parseAuthOptions([]string{"status", "--safe"}); err == nil {
		t.Fatal("--safe accepted outside clone")
	}
}

func TestAuthCloneRejectsUnsafeInputAndRollsBack(t *testing.T) {
	if _, err := exec.LookPath("sqlite3"); err != nil {
		t.Skip("sqlite3 CLI unavailable")
	}
	host, src, dst := makeAuthFixture(t)
	source := projectAuthSilo(src, src+"/.silo-home", nil)
	target := projectAuthSilo(dst, dst+"/.silo-home", nil)
	plan, err := planAuthClone(source, target, host, nil, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := executeAuthClone(plan); err != nil {
		t.Fatal(err)
	}
	old, err := os.ReadFile(target.provenance)
	if err != nil {
		t.Fatal(err)
	}
	write(t, source.home+"/.codex/auth.json", "new credential")
	write(t, source.home+"/.config/tool/z.db", "invalid database")
	if err := os.Symlink(source.home+"/.codex", source.home+"/.escape"); err != nil {
		t.Fatal(err)
	}
	if _, err := planAuthClone(source, target, host, []string{".escape/auth.json"}, nil, false); err == nil {
		t.Fatal("accepted a symlink ancestor in a requested auth path")
	}
	plan, err = planAuthClone(source, target, host, []string{".config/tool/z.db"}, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := executeAuthClone(plan); err == nil || !strings.Contains(err.Error(), "integrity check") {
		t.Fatalf("invalid SQLite database clone returned %v", err)
	}
	restored, err := os.ReadFile(target.home + "/.codex/auth.json")
	if err != nil || string(restored) != "fixture credential" {
		t.Fatalf("previous credential was not restored: %v", err)
	}
	provenance, err := os.ReadFile(target.provenance)
	if err != nil || !bytes.Equal(provenance, old) {
		t.Fatalf("previous provenance was not restored: %v", err)
	}
	if _, err := os.Lstat(target.home + "/.config/tool/z.db"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("invalid database exists: %v", err)
	}
}

func TestAuthSQLiteWALSnapshot(t *testing.T) {
	if _, err := exec.LookPath("sqlite3"); err != nil {
		t.Skip("sqlite3 CLI unavailable")
	}
	host, src, dst := makeAuthFixture(t)
	temp := filepath.Join(host, "tmp")
	if err := os.Symlink(t.TempDir(), temp); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TMPDIR", temp)
	db := src + "/.silo-home/.config/tool/session.db"
	writer := exec.Command("sqlite3", "-batch", "-bail", "-init", "/dev/null", db)
	stdin, err := writer.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := writer.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	writer.Stderr = os.Stderr
	if err := writer.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		stdin.Close()
		writer.Wait()
	}()
	if _, err := io.WriteString(stdin, "PRAGMA journal_mode=WAL;\nCREATE TABLE t(v);\nINSERT INTO t VALUES ('committed transaction');\n.print ready\n"); err != nil {
		t.Fatal(err)
	}
	output := bufio.NewReader(stdout)
	for _, want := range []string{"wal\n", "ready\n"} {
		line, err := output.ReadString('\n')
		if err != nil || line != want {
			t.Fatalf("SQLite setup: %q, %v", line, err)
		}
	}
	if out, err := authGoCommand(t, "clone", src, dst, "--path", ".config/tool/session.db", "--yes"); err != nil {
		t.Fatalf("Go clone failed: %v: %s", err, out)
	}
	query := exec.Command("sqlite3", dst+"/.silo-home/.config/tool/session.db", "SELECT v FROM t;")
	want, err := query.Output()
	if err != nil || string(want) != "committed transaction\n" {
		t.Fatalf("Go SQLite WAL snapshot did not include the committed transaction: %v", err)
	}

	// WHY: an inactive WAL tail can remain allocated past the last committed frame.
	if err := os.Truncate(db+"-wal", (256<<20)+4096); err != nil {
		t.Fatal(err)
	}
	if out, err := authGoCommand(t, "clone", src, dst, "--path", ".config/tool/session.db", "--yes"); err != nil {
		t.Fatalf("clone with a large WAL tail: %v: %s", err, out)
	}
	query = exec.Command("sqlite3", dst+"/.silo-home/.config/tool/session.db", "SELECT v FROM t;")
	got, err := query.Output()
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("large WAL snapshot: %q, %v", got, err)
	}
}

func TestAuthCLIRegistered(t *testing.T) {
	host, src, dst := makeAuthFixture(t)
	workspace := filepath.Join(filepath.Dir(host), "regws")
	configBase := filepath.Join(filepath.Dir(host), "shared", "config")
	stateBase := filepath.Join(host, "state")
	entry := filepath.Join(configBase, "siloai", "projects", "reg")
	state := filepath.Join(stateBase, "siloai", "projects", "reg")
	t.Setenv("XDG_CONFIG_HOME", configBase)
	t.Setenv("XDG_STATE_HOME", stateBase)
	for _, dir := range []string{filepath.Join(workspace, "sub"), entry, filepath.Join(state, ".silo-home", ".codex")} {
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
	write(t, filepath.Join(state, ".silo-home", ".codex", "auth.json"), "registered credential")
	for _, args := range [][]string{
		{"list"},
		{"status", workspace},
		{"status", filepath.Join(workspace, "sub")},
		{"status", filepath.Join(state, ".silo-home")},
		{"clone", workspace, "--dry-run", dst},
		{"clone", src, "--dry-run", workspace},
		{"clone", src, workspace, "--yes"},
		{"status", workspace},
	} {
		goProcess := authGoProcess(args...)
		var goStderr bytes.Buffer
		goProcess.Stderr = &goStderr
		goOut, goErr := goProcess.Output()
		if args[0] == "clone" && args[len(args)-1] == "--yes" {
			if _, err := os.Stat(filepath.Join(entry, "auth-source.json")); err != nil {
				t.Fatalf("provenance must be written to the registry entry: %v", err)
			}
			if _, err := os.Stat(filepath.Join(workspace, ".silo-home")); !os.IsNotExist(err) {
				t.Fatalf("clone wrote a home into the workspace: %v", err)
			}
			if err := os.Remove(filepath.Join(entry, "auth-source.json")); err != nil {
				t.Fatal(err)
			}
			write(t, filepath.Join(state, ".silo-home", ".codex", "auth.json"), "registered credential")
			if err := os.RemoveAll(filepath.Join(state, ".silo-home", ".config")); err != nil {
				t.Fatal(err)
			}
		}
		if goErr != nil {
			t.Fatalf("%v: %s%s (%v)", args, goOut, &goStderr, goErr)
		}
		if args[0] == "list" && !strings.Contains(string(goOut), workspace+"\t.codex/auth.json") {
			t.Fatalf("list misses the registered project: %q", goOut)
		}
	}
}

func TestCloneRevalidatesTargetBeforePublication(t *testing.T) {
	for _, change := range []string{"appeared", "vanished", "read-only directory"} {
		t.Run(change, func(t *testing.T) {
			host, src, dst := makeAuthFixture(t)
			source, err := resolveAuthSilo(src, host, "", "", "", true, "")
			if err != nil {
				t.Fatal(err)
			}
			target, err := resolveAuthSilo(dst, host, "", "", "", false, "")
			if err != nil {
				t.Fatal(err)
			}
			dir := filepath.Join(target.home, ".config/tool")
			if err := os.MkdirAll(dir, 0700); err != nil {
				t.Fatal(err)
			}
			earlier := filepath.Join(dir, "a.json")
			late := filepath.Join(dir, "z.json")
			write(t, earlier, "keep")
			for _, name := range []string{"a.json", "z.json"} {
				write(t, filepath.Join(source.home, ".config/tool", name), "incoming")
			}
			if change == "vanished" {
				write(t, late, "old")
			}
			plan, err := planAuthClone(source, target, host, []string{".config/tool/a.json", ".config/tool/z.json"}, nil, false)
			if err != nil {
				t.Fatal(err)
			}
			switch change {
			case "appeared":
				write(t, late, "late arrival")
			case "vanished":
				if err := os.Remove(late); err != nil {
					t.Fatal(err)
				}
			case "read-only directory":
				if err := os.Chmod(dir, 0500); err != nil {
					t.Fatal(err)
				}
				defer os.Chmod(dir, 0700)
			}
			if err := executeAuthClone(plan); err == nil {
				t.Fatal("clone accepted a changed target")
			}
			if got, err := os.ReadFile(earlier); err != nil || string(got) != "keep" {
				t.Fatalf("previous credential changed: %q (%v)", got, err)
			}
			if _, err := os.Lstat(target.provenance); !os.IsNotExist(err) {
				t.Fatalf("failed clone wrote provenance: %v", err)
			}
		})
	}
}

func TestSQLiteRollbackKeepsAnOpenedReplacement(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("detecting idle database openers uses procfs")
	}
	dir := t.TempDir()
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	write(t, filepath.Join(dir, "backup.db"), "old database")
	write(t, filepath.Join(dir, "backup-wal"), "old sidecar")
	published, err := authInstallSQLite(root, "active.db", []byte("new database"))
	if err != nil {
		t.Fatal(err)
	}
	defer published.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	opener := exec.CommandContext(ctx, "bash", "-c", `exec 3<"$1"; printf 'ready\n'; read -r _`, "_", filepath.Join(dir, "active.db"))
	stdin, err := opener.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := opener.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := opener.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		stdin.Close()
		opener.Wait()
	}()
	if line, err := bufio.NewReader(stdout).ReadString('\n'); err != nil || line != "ready\n" {
		t.Fatalf("opening fixture: %q, %v", line, err)
	}
	changes := []authMutation{
		{parent: root, name: "active.db-wal", backup: "backup-wal", moved: true},
		{parent: root, name: "active.db", backup: "backup.db", published: published},
	}
	if err := rollbackAuthChanges(changes); err == nil || !strings.Contains(err.Error(), "kept the replacement") {
		t.Fatalf("rollback allowed withdrawal of an open database: %v", err)
	}
	for name, want := range map[string]string{
		"active.db": "new database", "backup.db": "old database", "backup-wal": "old sidecar",
	} {
		got, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil || string(got) != want {
			t.Fatalf("%s: %q (%v), want %q", name, got, err, want)
		}
	}
	if _, err := root.Lstat("active.db-wal"); !os.IsNotExist(err) {
		t.Fatalf("rollback attached the old WAL to the live replacement: %v", err)
	}
}

func TestInitAuthSafeEdgeCases(t *testing.T) {
	host, src, dst := makeAuthFixture(t)
	source := projectAuthSilo(src, src+"/.silo-home", nil)
	if err := os.Remove(source.home + "/.config/tool/session.json"); err != nil {
		t.Fatal(err)
	}
	_, err := initAuthSource(src, host, false, true, true)
	var nothing *nothingSafeError
	if !errors.As(err, &nothing) || !slices.Equal(nothing.skipped, []string{".codex/auth.json"}) {
		t.Fatalf("initAuthSource returned %v", err)
	}
	if _, err := initAuthSource(src, host, false, true, false); err != nil {
		t.Fatalf("without --safe the source is usable: %v", err)
	}
	if err := offerInitAuth(dst, host, &source, true, true); err != nil {
		t.Fatalf("empty safe plan: %v", err)
	}
	if _, err := os.Lstat(dst + "/.silo-home/.codex/auth.json"); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("rotating file cloned: %v", err)
	}
}

func TestInitAuthRetryCommandKeepsSafe(t *testing.T) {
	host, src, dst := makeAuthFixture(t)
	source := projectAuthSilo(src, src+"/.silo-home", nil)
	if err := os.MkdirAll(dst+"/.silo-home", 0700); err != nil {
		t.Fatal(err)
	}
	write(t, dst+"/.silo-home/.config", "not a directory")
	for _, safe := range []bool{true, false} {
		err := offerInitAuth(dst, host, &source, true, safe)
		if err == nil {
			t.Fatal("clone into a blocked target succeeded")
		}
		if got := strings.Contains(err.Error(), "silo auth clone --safe "); got != safe {
			t.Fatalf("safe=%v: retry command %q", safe, err)
		}
	}
}
