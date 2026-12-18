package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestStateImportAndRuntimeDir(t *testing.T) {
	_, project, storage, _ := fixture(t)
	home, config := filepath.Join(storage, "scope", "home"), filepath.Join(storage, "scope", "config")
	source := filepath.Join(project, "gitconfig")
	write(t, source, "[user]\nname = Example\nemail = me@example.test\n[core]\neditor = bad\n")
	args := []string{"import", "--home", home, "--config", config, "--source", source, "--target", ".gitconfig"}
	expected, manifest := "[user]\n\tname = \"Example\"\n\temail = \"me@example.test\"\n", "{\".gitconfig\": \"15b1bb1d166c443e5b1fbd52700dfcf375cb6579d861ddad8aa782a8999a96fe\"}"
	if err := runState(args); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{"files/.gitconfig": expected, "imports.json": manifest} {
		got, err := os.ReadFile(filepath.Join(config, path))
		if err != nil || string(got) != want {
			t.Fatalf("%s: got %q, want %q (%v)", path, got, want, err)
		}
	}
	for _, target := range []string{"../secret", ".aws/config", ".gitconfig/child"} {
		badArgs := append(append([]string(nil), args[:len(args)-1]...), target)
		if goErr := runState(badArgs); goErr == nil {
			t.Fatalf("unsafe target %q accepted", target)
		}
	}
	goDir, err := stateRuntimeDir(home, project)
	if err != nil {
		t.Fatal(err)
	}
	{
		dir := goDir
		info, err := os.Stat(dir)
		if err != nil || info.Mode().Perm() != 0700 || filepath.Dir(dir) != filepath.Join(storage, "control") ||
			!strings.HasPrefix(filepath.Base(dir), "vm-") {
			t.Fatalf("incorrect runtime directory %q: %v", dir, err)
		}
	}
	if _, err := stateRuntimeDir(home, filepath.Dir(storage)); err == nil {
		t.Fatal("allowed runtime directory inside workspace")
	}
}

func TestStateSnapshot(t *testing.T) {
	_, project, storage, _ := fixture(t)
	home, config := filepath.Join(storage, "scope", "home"), filepath.Join(storage, "scope", "config")
	if _, err := prepare(home, config, "vm", false); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(home, ".cache", "large-cache"), "skip")
	write(t, filepath.Join(home, "keep"), "state")
	if err := os.Chmod(filepath.Join(home, "keep"), 0700); err != nil {
		t.Fatal(err)
	}
	goDest := filepath.Join(project, "go")
	if err := runState([]string{"snapshot", "--home", home, "--config", config, "--destination", goDest}); err != nil {
		t.Fatal(err)
	}
	{
		dest := goDest
		keep := filepath.Join(dest, "keep")
		got, err := os.ReadFile(keep)
		if err != nil || string(got) != "state" {
			t.Fatalf("%s: %q, %v", keep, got, err)
		}
		info, err := os.Stat(keep)
		if err != nil || info.Mode().Perm() != 0700 {
			t.Fatalf("snapshot did not preserve owner execute: %v", err)
		}
		list, err := os.ReadDir(filepath.Join(dest, ".cache"))
		if err != nil || len(list) != 0 {
			t.Fatalf("snapshot did not create an empty cache: %v, %v", list, err)
		}
	}
	if err := os.Symlink("keep", filepath.Join(home, "link")); err != nil {
		t.Fatal(err)
	}
	failed := filepath.Join(project, "failed")
	if err := snapshotState(home, config, failed); err == nil {
		t.Fatal("accepted a symlink")
	}
	if _, err := os.Stat(failed); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("left a partial snapshot: %v", err)
	}
}

func TestSeedDiskArchive(t *testing.T) {
	_, base, _, _ := fixture(t)
	script := filepath.Join(base, "launch")
	write(t, script, "echo launch\n")
	source := filepath.Join(base, "tree")
	if err := os.Mkdir(source, 0750); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(source, "long-"+strings.Repeat("x", 105)), "auth fixture\n")
	if err := os.Symlink("target", filepath.Join(source, "link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Link(filepath.Join(source, "long-"+strings.Repeat("x", 105)), filepath.Join(source, "z")); err != nil {
		t.Fatal(err)
	}
	goDisk := filepath.Join(base, "go.img")
	nonce := strings.Repeat("d", 32)
	options := []string{"--script", script, "--nonce", nonce, "--file", "0=" + source}
	if err := runSeedDisk(append([]string{"build", "--out", goDisk}, options...)); err != nil {
		t.Fatal(err)
	}
	want := "-rwx------ 0:0 seed.sh\n-rw------- 0:0 nonce\ndrwxr-xr-x 0:0 files/0\ndrwxr-x--- 0:0 files/0/tree\nlrwxrwxrwx 0:0 files/0/tree/link\n-rw------- 0:0 files/0/tree/long-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n-rw------- 0:0 files/0/tree/z\n"
	var got bytes.Buffer
	if err := listSeed(goDisk, &got); err != nil || got.String() != want {
		t.Fatalf("seed listing:\n%s\nwant:\n%s\n%v", &got, want, err)
	}
	info, err := os.Stat(goDisk)
	if err != nil || info.Mode().Perm() != 0600 || info.Size()%diskSector != 0 {
		t.Fatalf("wrong seed mode or size: %v", err)
	}
	if err := buildSeed(goDisk, script, nonce, []string{"bad=" + source}); err == nil {
		t.Fatal("accepted bad copy index")
	}
}

func TestSeedQMP(t *testing.T) {
	for _, released := range []bool{false, true} {
		listener, err := net.Listen("unix", filepath.Join(t.TempDir(), "qmp.sock"))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { listener.Close() })
		server := make(chan error, 1)
		go func() {
			server <- fakeSeedQMP(listener, released)
		}()
		detachErr := detachSeed(listener.Addr().String(), "seed0dev", "seed0", "/seed.img", 0)
		if err := <-server; err != nil {
			t.Fatal(err)
		}
		if (detachErr == nil) != released {
			t.Fatalf("released=%v: %v", released, detachErr)
		}
	}
	blocks := []seedBlock{{Qdev: "/machine/peripheral/seed0dev", Inserted: map[string]any{"file": "other"}}}
	if !seedAttached(blocks, "seed0dev", "seed0", "/seed.img") {
		t.Fatal("missed attached device")
	}
	blocks[0].Inserted = nil
	if seedAttached(blocks, "seed0dev", "seed0", "/seed.img") {
		t.Fatal("counted an empty backend")
	}
}

func fakeSeedQMP(listener net.Listener, released bool) error {
	conn, err := listener.Accept()
	if err != nil {
		return err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		return err
	}
	send := json.NewEncoder(conn)
	read := json.NewDecoder(conn)
	if err := send.Encode(map[string]any{"QMP": struct{}{}}); err != nil {
		return err
	}
	expected := []string{"qmp_capabilities", "device_del", "query-block"}
	if !released {
		expected = []string{"qmp_capabilities", "device_del", "human-monitor-command", "query-block"}
	}
	for _, want := range expected {
		var request struct {
			Execute   string
			Arguments map[string]string
		}
		if err := read.Decode(&request); err != nil {
			return err
		}
		if request.Execute != want {
			return errors.New("unexpected QMP request: " + request.Execute)
		}
		var result any = struct{}{}
		switch want {
		case "device_del":
			if request.Arguments["id"] != "seed0dev" {
				return errors.New("invalid device_del target")
			}
			if released {
				event := map[string]any{"event": "DEVICE_DELETED", "data": map[string]string{"device": "seed0dev"}}
				if err := send.Encode(event); err != nil {
					return err
				}
			}
		case "human-monitor-command":
			if request.Arguments["command-line"] != "drive_del seed0" {
				return errors.New("invalid drive_del target")
			}
			result = ""
		case "query-block":
			result = []map[string]string{{"device": "", "qdev": "/machine/peripheral/seed0dev"}}
		}
		if err := send.Encode(map[string]any{"return": result}); err != nil {
			return err
		}
	}
	return nil
}

func TestLayeredDisk(t *testing.T) {
	_, base, _, _ := fixture(t)
	for name, size := range map[string]int{
		"boot.ext4": 512 * 3, "grub.boot": 512, "grub.core": 1500, "layer": 512 * 4,
		"kernel": 33, "initrd": 22,
	} {
		write(t, filepath.Join(base, name), strings.Repeat(name[:1], size))
	}
	opts := layeredOptions{
		out: filepath.Join(base, "go"), bootFS: filepath.Join(base, "boot.ext4"), bootImg: filepath.Join(base, "grub.boot"),
		coreImg: filepath.Join(base, "grub.core"), kernel: filepath.Join(base, "kernel"), initrd: filepath.Join(base, "initrd"),
		arch: "amd64", cmdline: "console=ttyS0 rootwait", layers: []string{"sha256:" + strings.Repeat("a", 64) + "=" + filepath.Join(base, "layer")},
	}
	got, err := assembleLayeredDisk(opts)
	if err != nil || len(got.Layers) != 1 || got.Layers[0].Sectors != 4 {
		t.Fatalf("layered manifest: %+v (%v)", got, err)
	}
	for name, want := range map[string]string{
		"head.img":   "3a20e25d50daa028c86ab3003ca81996f340ebdc2181ec25c2cf9c91924fe42a",
		"tail.img":   "b9fe6e9dfec03b9f99ea88bf41ec73b5528b40e51d9f1d9e952df1ec10a480e1",
		"vmlinuz":    "93e07e21cdea4db12c300639eaacb364fe69f05ae3c0ec9ec791d18286ac96f5",
		"initrd.img": "f9f8d0a6ca42ef8798bcc70c4510a23ecfa29bdbb259f895c3dff21a4c8e9ad9",
	} {
		data, err := os.ReadFile(filepath.Join(opts.out, name))
		if err != nil || digest(data) != want {
			t.Fatalf("%s changed (%v)", name, err)
		}
	}
	if _, err := checkLayeredDisk(opts.out); err != nil {
		t.Fatal(err)
	}
	for _, args := range [][]string{
		{"boot", opts.out, "--arch", opts.arch},
		{"boot", "--arch", opts.arch, opts.out},
		{"boot", opts.out, "--arch=" + opts.arch},
		{"boot", "--arch=" + opts.arch, opts.out},
	} {
		expected := filepath.Join(opts.out, "vmlinuz") + "\t" + filepath.Join(opts.out, "initrd.img") + "\t" + opts.cmdline + "\n"
		var actual bytes.Buffer
		if err := layeredDiskCommand(args, &actual); err != nil || actual.String() != expected {
			t.Fatalf("%v: %q (%v), want %q", args, &actual, err, expected)
		}
	}
	write(t, filepath.Join(opts.out, "vmlinuz"), "modified")
	if _, err := checkLayeredDisk(opts.out); err == nil {
		t.Fatal("accepted a modified kernel")
	}
}

func TestLayeredArchive(t *testing.T) {
	_, base, _, _ := fixture(t)
	diffid := "sha256:" + strings.Repeat("a", 64)
	config := "sha256:" + strings.Repeat("b", 64)
	write(t, filepath.Join(base, config[7:]), `{"rootfs":{"diff_ids":["`+diffid+`"]}}`)
	for i, payload := range []string{
		`[{"Config":"` + config[7:] + `","Layers":["a/layer.tar"]}]`,
		`{"config":{"digest":"` + config + `"},"layers":[{"digest":"` + diffid + `","mediaType":"application/vnd.docker.image.rootfs.diff.tar"}]}`,
	} {
		write(t, filepath.Join(base, layerManifestName), payload)
		expected := []string{`[{"path": "a/layer.tar", "diffid": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]`, `[{"path": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "diffid": "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]`}[i]
		var want []map[string]any
		if err := json.Unmarshal([]byte(expected), &want); err != nil {
			t.Fatal(err)
		}
		got, err := layeredArchiveLayers(base)
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("Go layers: %+v, want %+v (%v)", got, want, err)
		}
	}
}

func TestVMBrowserBridge(t *testing.T) {
	runtime := filepath.Join(t.TempDir(), "runtime")
	write(t, runtime, "#!/bin/sh\n[ \"$1:$2:$3:$4:$5:$7\" = exec:-i:browser:node:-e:8931 ] || exit 1\nexec cat\n")
	if err := os.Chmod(runtime, 0700); err != nil {
		t.Fatal(err)
	}
	socket := filepath.Join(t.TempDir(), "relay.sock")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	defer func() {
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Errorf("Go bridge: %v", err)
			}
		case <-time.After(5 * time.Second):
			t.Error("bridge did not stop")
		}
	}()
	go func() { done <- vmBrowserBridge(ctx, runtime, "browser", "8931", socket, 1) }()
	var conn *net.UnixConn
	var err error
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		conn, err = net.DialUnix("unix", nil, &net.UnixAddr{Name: socket, Net: "unix"})
		if err == nil {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(socket)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("bridge socket mode: %v", err)
	}
	if _, err := io.WriteString(conn, "browser relay"); err != nil {
		t.Fatal(err)
	}
	if err := conn.CloseWrite(); err != nil {
		t.Fatal(err)
	}
	reply, err := io.ReadAll(conn)
	if err != nil || string(reply) != "browser relay" {
		t.Fatalf("relay reply: %q (%v)", reply, err)
	}
	err = runVMBrowserBridge([]string{"--runtime", "sh", "--container", "-bad", "--port", "8931", "--socket", "unused"})
	if err == nil || !strings.Contains(err.Error(), "bad container id") {
		t.Fatalf("got %v for an option-like container", err)
	}
}
