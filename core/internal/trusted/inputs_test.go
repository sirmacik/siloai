package trusted

import (
	"net"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"golang.org/x/sys/unix"
)

func TestTrustedPolicyLinksAndCacheMasks(t *testing.T) {
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	project, home, config, policy := root+"/project", root+"/home", root+"/config", root+"/policy"
	for _, dir := range []string{project, home + "/.cache/outer/inner", config} {
		if err := os.MkdirAll(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"outer/pipe", "outer/inner/pipe"} {
		if err := unix.Mkfifo(home+"/.cache/"+name, 0600); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(policy, nil, 0600); err != nil {
		t.Fatal(err)
	}
	link := root + "/link"
	if err := os.Symlink(policy, link); err != nil {
		t.Fatal(err)
	}
	if err := ValidatePolicy(link, project, false); err == nil {
		t.Fatal("strict policy accepted symbolic link")
	}
	projectLink := project + "/link"
	if err := os.Symlink(policy, projectLink); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{policy, link, projectLink} {
		masks, err := CheckInputs(path, project, home, config)
		if path == projectLink {
			if err == nil {
				t.Fatal("accepted policy link located in project")
			}
			continue
		}
		if err != nil || !slices.Equal(masks, []string{".cache/outer"}) {
			t.Fatalf("%s: masks %v (%v)", path, masks, err)
		}
	}

}

func TestReadDirectoryRejectsSymlinkSpellings(t *testing.T) {
	dir := t.TempDir()
	if err := os.Mkdir(dir+"/target", 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("target", dir+"/symlink"); err != nil {
		t.Fatal(err)
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	if _, err := readDirectory(root, "target"); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"symlink", "symlink/.", "symlink/"} {
		if _, err := readDirectory(root, name); err == nil {
			t.Errorf("read directory through %q", name)
		}
	}
}

func TestValidGatewayResolvesWorkloadPaths(t *testing.T) {
	dir, err := os.MkdirTemp("", "silo-gw-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	root, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	project, home := root+"/p", root+"/h"
	for _, path := range []string{project, home} {
		if err := os.Mkdir(path, 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(path, path+"-link"); err != nil {
			t.Fatal(err)
		}
	}
	for _, tc := range []struct {
		path string
		want bool
	}{
		{project + "/s", false},
		{home + "/s", false},
		{root + "/s", true},
	} {
		listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: tc.path, Net: "unix"})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { listener.Close() })
		if err := os.Chmod(tc.path, 0600); err != nil {
			t.Fatal(err)
		}
		if got := ValidGateway(tc.path, project+"-link", home+"-link"); got != tc.want {
			t.Errorf("ValidGateway(%q) = %t, want %t", tc.path, got, tc.want)
		}
	}
}

func TestValidatePolicyRejectsTrailingSlash(t *testing.T) {
	dir := t.TempDir()
	sub := dir + "/sub"
	if err := os.Mkdir(sub, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(sub+"/sub", []byte("ok\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(sub, dir+"/link"); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		path   string
		follow bool
	}{
		{sub + "/", false},
		{dir + "/link/", false},
		{dir + "/link/", true},
	} {
		if err := ValidatePolicy(tc.path, dir, tc.follow); err == nil {
			t.Errorf("ValidatePolicy(%q, follow=%t) succeeded", tc.path, tc.follow)
		}
	}
}
