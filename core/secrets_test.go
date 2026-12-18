package main

import (
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func secretFixture(t *testing.T, body string, mode os.FileMode) (home, project, file string) {
	t.Helper()
	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	home, project = base+"/home", base+"/work"
	for _, dir := range []string{home, project} {
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	file = home + "/secrets.env"
	if err := os.WriteFile(file, []byte(body), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(file, mode); err != nil {
		t.Fatal(err)
	}
	return
}

func fakeSecretTool(t *testing.T, script string) {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(dir+"/secret-tool", []byte("#!/bin/sh\n"+script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":/usr/bin:/bin")
}

func TestSecretFileAccepted(t *testing.T) {
	home, project, file := secretFixture(t, "# c\n\nA_KEY=one\nB_KEY=\"two words\"\nC_KEY='x=y'\nD_KEY = ignored\n", 0600)
	_ = file
	o := secretOptions{home: home, project: project, envFile: "~/secrets.env"}
	if _, _, _, err := o.sources(); err == nil {
		t.Fatal("a name with spaces around = must be refused")
	}
	home, project, _ = secretFixture(t, "# c\n\nA_KEY=one\nB_KEY=\"two words\"\nC_KEY='x=y'\nE_KEY= spaced \n", 0400)
	o = secretOptions{home: home, project: project, envFile: "~/secrets.env"}
	found, values, _, err := o.sources()
	if err != nil {
		t.Fatal(err)
	}
	if len(found) != 4 || values["A_KEY"] != "one" || values["B_KEY"] != "two words" || values["C_KEY"] != "x=y" || values["E_KEY"] != "spaced" {
		t.Fatalf("unexpected %v %v", found, values)
	}
}

func TestSecretFileRefusals(t *testing.T) {
	for name, tc := range map[string]struct {
		body string
		mode os.FileMode
		want string
	}{
		"group readable":  {"A=1\n", 0640, "must be 0600"},
		"world readable":  {"A=1\n", 0644, "must be 0600"},
		"export prefix":   {"export A=1\n", 0600, "line 1"},
		"no equals":       {"A\n", 0600, "line 1"},
		"lowercase":       {"a=1\n", 0600, "invalid variable name"},
		"reserved":        {"PATH=/x\n", 0600, "reserved variable: PATH"},
		"reserved prefix": {"\nSILOAI_X=1\n", 0600, "line 2"},
		"quote":           {"A=\"open\n", 0600, "unterminated quote"},
		"duplicate":       {"A=1\nA=2\n", 0600, "duplicate variable A"},
	} {
		t.Run(name, func(t *testing.T) {
			home, project, _ := secretFixture(t, tc.body, tc.mode)
			_, _, _, err := secretOptions{home: home, project: project, envFile: home + "/secrets.env"}.sources()
			if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("want %q, got %v", tc.want, err)
			}
			if strings.Contains(err.Error(), "=1") || strings.Contains(err.Error(), "/x") {
				t.Fatalf("error leaks content: %v", err)
			}
		})
	}
}

func TestSecretFilePathRefusals(t *testing.T) {
	home, project, file := secretFixture(t, "A=1\n", 0600)
	link := home + "/link.env"
	if err := os.Symlink(file, link); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: link}).sources(); err == nil || !strings.Contains(err.Error(), "symlink") {
		t.Fatalf("symlink: %v", err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: home + "/missing.env"}).sources(); err == nil || !strings.Contains(err.Error(), "does not exist") {
		t.Fatalf("missing: %v", err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: "relative.env"}).sources(); err == nil {
		t.Fatal("relative path accepted")
	}
	inside := project + "/s.env"
	if err := os.WriteFile(inside, []byte("A=1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: inside}).sources(); err == nil || !strings.Contains(err.Error(), "inside the workspace") {
		t.Fatalf("workspace: %v", err)
	}
	dirLink := home + "/dir"
	if err := os.Symlink(project, dirLink); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: dirLink + "/s.env"}).sources(); err == nil || !strings.Contains(err.Error(), "inside the workspace") {
		t.Fatalf("workspace via symlinked dir: %v", err)
	}
	if err := os.Mkdir(home+"/d.env", 0700); err != nil {
		t.Fatal(err)
	}
	if _, _, _, err := (secretOptions{home: home, project: project, envFile: home + "/d.env"}).sources(); err == nil || !strings.Contains(err.Error(), "not a regular file") {
		t.Fatalf("directory: %v", err)
	}
}

func TestKeyringParse(t *testing.T) {
	entries, err := parseKeyring("A_KEY=service:x,username:y; B_KEY=k:v\nC_KEY=a:b")
	if err != nil || len(entries) != 3 || strings.Join(entries[0].attrs, " ") != "service x username y" {
		t.Fatalf("%v %v", entries, err)
	}
	for _, bad := range []string{"A_KEY", "A_KEY=", "A_KEY=novalue", "a=k:v", "HOME=k:v", "A=k:v A=k:w", "A=-k:v", "A=k:-v", "A=k:", "A=k:v,"} {
		if _, err := parseKeyring(bad); err == nil {
			t.Fatalf("%q accepted", bad)
		}
	}
	if entries, err := parseKeyring(""); err != nil || entries != nil {
		t.Fatal("empty spec")
	}
}

func TestSecretsPrecedenceAndKeyring(t *testing.T) {
	home, project, _ := secretFixture(t, "FILE_KEY=fromfile\nBOTH=fromfile\n", 0600)
	record := t.TempDir() + "/argv"
	fakeSecretTool(t, `printf '%s\n' "$*" >> `+record+`
if [ "$3" = missing ]; then exit 1; fi
printf 'kr-%s\n' "$3"
`)
	o := secretOptions{home: home, project: project, envFile: home + "/secrets.env",
		keyring: "BOTH=service:both KR_KEY=service:ai KR_MISSING=service:missing"}
	found, values, entries, err := o.sources()
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]string{}
	for _, item := range found {
		got[item.name] = item.source
	}
	if got["BOTH"] != "file" || got["FILE_KEY"] != "file" || got["KR_KEY"] != "keyring" || len(got) != 4 {
		t.Fatalf("sources %v", got)
	}
	_ = values
	value, err := lookupKeyring(entries[1])
	if err != nil || value != "kr-ai" {
		t.Fatalf("%q %v", value, err)
	}
	if _, err := lookupKeyring(entries[2]); err == nil || strings.Contains(err.Error(), "kr-") {
		t.Fatalf("missing entry: %v", err)
	}
	logged, _ := os.ReadFile(record)
	if !strings.Contains(string(logged), "lookup service ai") {
		t.Fatalf("argv %q", logged)
	}
}

func TestKeyringToolMissing(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	if _, err := lookupKeyring(keyringEntry{name: "A", attrs: []string{"k", "v"}}); err == nil || !strings.Contains(err.Error(), "not installed") {
		t.Fatal(err)
	}
}

func TestKeyringRejectsNUL(t *testing.T) {
	fakeSecretTool(t, "printf 'a\\000b\\n'\n")
	if value, err := lookupKeyring(keyringEntry{name: "A", attrs: []string{"k", "v"}}); err == nil || value != "" || !strings.Contains(err.Error(), "NUL") {
		t.Fatalf("%q %v", value, err)
	}
}

func TestResolveEndsWithTerminator(t *testing.T) {
	home, project, _ := secretFixture(t, "A_KEY=one\nB_KEY=two\n", 0600)
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stdout
	os.Stdout = writer
	runErr := runSecrets([]string{"resolve", "--home", home, "--project", project, "--env-file", home + "/secrets.env", "--names", "B_KEY"})
	os.Stdout = saved
	writer.Close()
	data, _ := io.ReadAll(reader)
	if runErr != nil || string(data) != "B_KEY\x00two\x00.\x00" {
		t.Fatalf("%q %v", data, runErr)
	}
	os.Stdout = writer
	if err := runSecrets([]string{"resolve", "--home", home, "--project", project, "--env-file", home + "/missing.env"}); err == nil {
		t.Fatal("a missing file must fail without a terminator")
	}
	os.Stdout = saved
}
