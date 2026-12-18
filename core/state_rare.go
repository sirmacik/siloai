package main

import (
	"crypto/rand"
	"encoding/base32"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"

	"golang.org/x/sys/unix"
	"siloai/core/internal/jsonout"
	"siloai/core/internal/primitives"
	"siloai/core/internal/trusted"
)

func runState(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: state_store prepare|import|snapshot|runtime-dir")
	}
	if args[0] == "prepare" {
		return prepareState(args[1:])
	}
	err := runStateOperation(args[0], args[1:])
	if err != nil {
		return fmt.Errorf("siloai: scoped state: %w", err)
	}
	return nil
}

func runStateOperation(op string, args []string) error {
	var home, config, project, source, target, destination, runtime string
	var dry bool
	required := []string{"home"}
	switch op {
	case "runtime-dir":
		required = append(required, "project")
	case "snapshot":
		required = append(required, "config", "destination")
	case "import":
		required = append(required, "config", "source", "target")
	default:
		return fmt.Errorf("unknown state_store operation %q", op)
	}
	if err := parseOptions("state_store "+op, args, map[string]*string{
		"home": &home, "config": &config, "project": &project,
		"source": &source, "target": &target, "destination": &destination, "runtime": &runtime,
	}, map[string]*bool{"dry-run": &dry}, required...); err != nil {
		return err
	}
	switch op {
	case "runtime-dir":
		dir, err := stateRuntimeDir(home, project)
		if err == nil {
			fmt.Println(dir)
		}
		return err
	case "snapshot":
		return snapshotState(home, config, destination)
	default:
		return importState(home, config, source, target)
	}
}

func stateRuntimeDir(home, project string) (string, error) {
	home, err := primitives.Absolute(home)
	if err != nil {
		return "", err
	}
	root := primitives.Parent(primitives.Parent(home))
	workspace, err := primitives.ResolvePath(project, true)
	if err != nil {
		return "", err
	}
	resolved, err := primitives.ResolvePath(root, false)
	if err != nil {
		return "", err
	}
	if primitives.Overlaps(workspace, resolved) {
		return "", errors.New("runtime control state and workspace must not overlap")
	}
	control := root + "/control"
	directory, err := primitives.Directory(root, true, true)
	if err != nil {
		return "", err
	}
	directory.Close()
	directory, err = primitives.Directory(control, true, true)
	if err != nil {
		return "", err
	}
	defer directory.Close()
	for range 10 {
		var random [5]byte
		rand.Read(random[:])
		name := "vm-" + strings.ToLower(base32.StdEncoding.EncodeToString(random[:]))
		err := directory.Mkdir(name, 0700)
		if !errors.Is(err, os.ErrExist) {
			return filepath.Join(control, name), err
		}
	}
	return "", errors.New("could not choose a unique VM runtime directory")
}

func importState(home, config, source, target string) error {
	if err := configTarget(target); err != nil {
		return err
	}
	data, _, err := primitives.ReadFile(source, primitives.MaxFile)
	if err != nil {
		return err
	}
	if target == ".gitconfig" || target == ".config/git/config" {
		data, err = trusted.GitIdentity(data)
		if err != nil {
			return err
		}
	}
	_, config, err = stateLayout(home, config, true)
	if err != nil {
		return err
	}
	configRoot, err := primitives.Directory(config, false, true)
	if err != nil {
		return err
	}
	defer configRoot.Close()
	lock, err := configRoot.Open(".")
	if err != nil {
		return err
	}
	defer lock.Close()
	if err := unix.Flock(int(lock.Fd()), unix.LOCK_EX); err != nil {
		return err
	}
	_, entries, err := configEntries(config)
	if err != nil {
		return err
	}
	for previous := range entries {
		if previous != target && primitives.Overlaps(target, previous) {
			return errors.New("config import targets overlap")
		}
	}
	path := config + "/files/" + target
	var old []byte
	var oldMode os.FileMode
	_, exists := entries[target]
	if exists {
		var info os.FileInfo
		old, info, err = primitives.ReadFile(path, primitives.MaxFile)
		if err != nil {
			return err
		}
		oldMode = info.Mode().Perm()
	} else if len(entries) >= 1000 {
		return errors.New("invalid config manifest")
	}
	if err := primitives.AtomicWrite(path, data, 0400, true); err != nil {
		return err
	}
	entries[target] = digest(data)
	manifest := make(map[string]any, len(entries))
	for name, checksum := range entries {
		manifest[name] = checksum
	}
	err = primitives.AtomicWrite(config+"/imports.json", []byte(jsonout.PythonASCII(manifest)), 0600, true)
	if err != nil {
		if !exists {
			return errors.Join(err, os.Remove(path))
		}
		return errors.Join(err, primitives.AtomicWrite(path, old, oldMode, true))
	}
	return nil
}

var stateCaches = []string{
	".cache", ".npm/_cacache", ".npm/_npx", ".npm/_logs", ".local/share/uv", ".local/share/pnpm",
	".bun/install/cache", ".cargo/registry", ".cargo/git", "go/pkg/mod",
}

func snapshotState(home, config, destination string) error {
	if _, err := prepare(home, config, "vm", false); err != nil {
		return err
	}
	home, err := primitives.ResolvePath(home, true)
	if err != nil {
		return err
	}
	resolved, err := primitives.ResolvePath(destination, false)
	if err != nil {
		return err
	}
	if primitives.Overlaps(home, resolved) {
		return errors.New("snapshot destination and home must not overlap")
	}
	parent, name, err := primitives.SplitFile(destination)
	if err != nil {
		return err
	}
	dir, err := primitives.Directory(parent, true, false)
	if err != nil {
		return err
	}
	defer dir.Close()
	if err := dir.Mkdir(name, 0700); err != nil {
		if errors.Is(err, os.ErrExist) {
			return errors.New("snapshot destination must be new")
		}
		return err
	}
	var total, count int
	err = filepath.WalkDir(home, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(home, path)
		if err != nil || rel == "." {
			return err
		}
		out := filepath.Join(destination, rel)
		if entry.IsDir() {
			if err := dir.Mkdir(filepath.Join(name, rel), 0700); err != nil {
				return err
			}
			// WHY: caches stay host-side, including any hard links and stale sockets.
			if slices.Contains(stateCaches, rel) {
				return filepath.SkipDir
			}
		}
		count++
		if count > 10000 {
			return errors.New("VM state snapshot exceeds size/count limit")
		}
		if entry.IsDir() {
			return nil
		}
		data, info, err := primitives.ReadFile(path, primitives.MaxFile)
		if err != nil {
			return err
		}
		total += len(data)
		if total > 256*1024*1024 {
			return errors.New("VM state snapshot exceeds size/count limit")
		}
		return primitives.AtomicWrite(out, data, 0600|info.Mode().Perm()&0100, true)
	})
	if err != nil {
		return errors.Join(err, dir.RemoveAll(name))
	}
	return nil
}
