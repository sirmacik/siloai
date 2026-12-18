package primitives

import (
	"os"
	"path/filepath"
	"testing"

	"golang.org/x/sys/unix"
)

func testRoot(t *testing.T) string {
	t.Helper()
	root, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(root, 0700); err != nil {
		t.Fatal(err)
	}
	return root
}

func TestReadFile(t *testing.T) {
	root := testRoot(t)
	path := root + "/file"
	if err := os.WriteFile(path, []byte("public"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(path, root+"/hard"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(path, root+"/link"); err != nil {
		t.Fatal(err)
	}
	if err := unix.Mkfifo(root+"/pipe", 0600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"file", "link", "pipe", "."} {
		if _, _, err := ReadFile(root+"/"+name, MaxFile); err == nil {
			t.Fatalf("read unsafe file %s", name)
		}
	}
	if err := os.Remove(root + "/hard"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ReadFile(path, 5); err == nil {
		t.Fatal("ignored size limit")
	}
	data, _, err := ReadFile(path, 6)
	if err != nil || string(data) != "public" {
		t.Fatalf("read: %q, %v", data, err)
	}
	if err := os.Symlink(root, root+"/alias"); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ReadFile(root+"/alias/file", MaxFile); err == nil {
		t.Fatal("allowed symlink parent")
	}
}

func TestAtomicWriteReplacesLinkSafely(t *testing.T) {
	root := testRoot(t)
	target := root + "/target"
	if err := os.WriteFile(target, []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	path := root + "/link"
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	if err := AtomicWrite(path, []byte("new data"), 0640, true); err != nil {
		t.Fatal(err)
	}
	goBytes, info, err := ReadFile(path, 1024)
	if err != nil || string(goBytes) != "new data" || info.Mode().Perm() != 0640 {
		t.Fatalf("atomic write: %q, %v", goBytes, err)
	}
	if data, err := os.ReadFile(target); err != nil || string(data) != "original" {
		t.Fatalf("symlink target: %q, %v", data, err)
	}
	dir, err := Directory(root, false, true)
	if err != nil {
		t.Fatal(err)
	}
	defer dir.Close()
	if err := AtomicWriteAt(dir, "../escape", nil, 0600); err == nil {
		t.Fatal("accepted relative traversal")
	}
	if _, err := dir.Open("../escape"); err == nil {
		t.Fatal("root allowed traversal")
	}
	if created, err := CreateNew(path, nil, 0600); err != nil || created {
		t.Fatalf("replaced existing destination: %v, %v", created, err)
	}
	if created, err := CreateNew(root+"/new/file", nil, 0600); err != nil || !created {
		t.Fatalf("create new: %v, %v", created, err)
	}
	if err := os.Chmod(root, 0770); err != nil {
		t.Fatal(err)
	}
	if err := CheckPrivate(root); err == nil {
		t.Fatal("accepted group-writable directory")
	}
	if err := AtomicWrite(path, nil, 0600, true); err == nil {
		t.Fatal("accepted non-private parent")
	}
}

func TestOpenDirectoryRejectsSymlinkSpellings(t *testing.T) {
	dir := testRoot(t)
	if err := os.Mkdir(dir+"/target", 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("target", dir+"/symlink"); err != nil {
		t.Fatal(err)
	}
	root, err := Directory(dir, false, false)
	if err != nil {
		t.Fatal(err)
	}
	defer root.Close()
	for _, name := range []string{"symlink", "symlink/.", "symlink/"} {
		if subdir, err := openDirectory(root, name, false); err == nil {
			subdir.Close()
			t.Errorf("opened directory through %q", name)
		}
	}
}

func TestTrailingSlashFileOperationsFail(t *testing.T) {
	dir := testRoot(t) + "/sub"
	if err := os.Mkdir(dir, 0700); err != nil {
		t.Fatal(err)
	}
	nested := dir + "/sub"
	if err := os.WriteFile(nested, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := ReadFile(dir+"/", 1024); err == nil {
		t.Fatal("ReadFile accepted trailing slash")
	}
	if _, _, err := ReadFile("/", 1024); err == nil {
		t.Fatal("ReadFile accepted root slash")
	}
	if err := AtomicWrite(dir+"/", []byte("overwrite"), 0600, false); err == nil {
		t.Fatal("AtomicWrite accepted trailing slash")
	}
	if created, err := CreateNew(dir+"/", []byte("overwrite"), 0600); err == nil || created {
		t.Fatalf("CreateNew accepted trailing slash: created=%t err=%v", created, err)
	}
	got, err := os.ReadFile(nested)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != "keep" {
		t.Fatalf("nested file modified: %q", got)
	}
}

func FuzzNormalizedRelative(f *testing.F) {
	for _, path := range []string{"x", "a/b", "/absolute", "a//b", "../x", "a/../b", ".", "a/"} {
		f.Add(path)
	}
	f.Fuzz(func(t *testing.T, path string) {
		if NormalizedRelative(path) && !filepath.IsLocal(path) {
			t.Fatalf("nonlocal path accepted: %q", path)
		}
	})
}
