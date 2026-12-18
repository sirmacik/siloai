package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"golang.org/x/sys/unix"
	"siloai/core/internal/primitives"
)

type authFilePlan struct {
	rel               string
	sqlite, overwrite bool
}

type authClonePlan struct {
	source, target authSilo
	files          []authFilePlan
	skipped        []string
	roots          []string
	dirs, tighten  []string
}

func sqliteAuthFile(name string) bool {
	return slices.Contains([]string{".db", ".sqlite", ".sqlite3"}, strings.ToLower(filepath.Ext(name)))
}

func authManagedDirs(target authSilo, paths []string) ([]string, []string) {
	var roots []string
	if target.stateDir != "" {
		// WHY: XDG config and state can be on separate volumes, with shared ancestors outside our control.
		roots = []string{target.meta, filepath.Dir(target.stateDir)}
	} else {
		root := target.meta
		for !primitives.Contains(root, target.home) {
			root = filepath.Dir(root)
		}
		roots = []string{root}
	}
	dirs := []string{}
	add := func(leaf string) {
		var chain []string
		for !slices.Contains(roots, leaf) && !slices.Contains(dirs, leaf) {
			chain = append(chain, leaf)
			leaf = filepath.Dir(leaf)
		}
		slices.Reverse(chain)
		dirs = append(dirs, chain...)
	}
	add(target.meta)
	add(target.home)
	for _, rel := range paths {
		add(filepath.Dir(filepath.Join(target.home, rel)))
	}
	return roots, dirs
}

func validateAuthDir(path string, info os.FileInfo) error {
	if info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("target %s is a symlink; refusing to write credentials through it", path)
	}
	if !info.IsDir() {
		return fmt.Errorf("target %s exists and is not a directory", path)
	}
	if !primitives.Owned(info) {
		return fmt.Errorf("target %s is not owned by you", path)
	}
	if info.Mode().Perm()&0700 != 0700 {
		return fmt.Errorf("target %s is not writable by you (mode %04o); run chmod u+rwx %s and retry", path, info.Mode().Perm(), path)
	}
	return nil
}

func closeAuthFiles(files []*os.File) {
	for _, f := range files {
		f.Close()
	}
}

func inspectAuthTarget(path string, info os.FileInfo) error {
	if !info.Mode().IsRegular() && info.Mode()&os.ModeSymlink == 0 {
		return fmt.Errorf("target %s is not a regular file; refusing to replace it", path)
	}
	return nil
}

// WHY: Claude and Codex use single-use refresh-token rotation, so a cloned copy logs out the source silo.
var rotatingAuthFiles = []string{".claude/.credentials.json", ".claude.json", ".codex/auth.json"}

const safeAuthAdvice = "  Claude: set CLAUDE_CODE_OAUTH_TOKEN in the target (data_env_file / data_env in silo.yaml).\n" +
	"  Codex: run `codex login --device-auth` inside the target silo.\n"

func planAuthClone(source, target authSilo, host string, extra, dirs []string, safe bool) (authClonePlan, error) {
	p := authClonePlan{source: source, target: target}
	sourceHome, err := primitives.ResolvePath(source.home, false)
	if err != nil {
		return p, err
	}
	targetHome, err := primitives.ResolvePath(target.home, false)
	if err != nil {
		return p, err
	}
	if sourceHome == targetHome {
		return p, errors.New("source and target silo homes are the same")
	}
	configPaths, err := authConfigPaths(host)
	if err != nil {
		return p, err
	}
	paths, err := findAuthFiles(source, configPaths, extra, dirs)
	if err != nil {
		return p, err
	}
	if safe {
		var kept []string
		for _, rel := range paths {
			if slices.Contains(rotatingAuthFiles, rel) {
				p.skipped = append(p.skipped, rel)
			} else {
				kept = append(kept, rel)
			}
		}
		paths = kept
		if len(paths) == 0 && len(p.skipped) > 0 {
			return p, nil
		}
	}
	if len(paths) == 0 {
		return p, fmt.Errorf("no auth files found in %s", source.label)
	}
	for _, rel := range paths {
		if sqliteAuthFile(rel) {
			var clashes []string
			for _, suffix := range authSidecars {
				if slices.Contains(paths, rel+suffix) {
					clashes = append(clashes, rel+suffix)
				}
			}
			if len(clashes) > 0 {
				slices.Sort(clashes)
				return p, fmt.Errorf("auth selection includes both database %s and its sidecar(s) %s; drop the sidecar path(s) — the database is cloned as a consistent snapshot", rel, strings.Join(clashes, ", "))
			}
		}
		file, _, err := openAuthSource(filepath.Join(source.home, rel))
		if err != nil {
			return p, err
		}
		file.Close()
	}
	if _, err := describeAuthStatus(target); err != nil {
		return p, err
	}

	p.roots, p.dirs = authManagedDirs(target, paths)
	created := map[string]bool{}
	for _, dir := range p.dirs {
		if created[filepath.Dir(dir)] {
			created[dir] = true
			continue
		}
		info, err := os.Lstat(dir)
		if errors.Is(err, os.ErrNotExist) {
			created[dir] = true
			continue
		}
		if err != nil {
			return p, err
		}
		if err := validateAuthDir(dir, info); err != nil {
			return p, err
		}
		if info.Mode().Perm()&0022 != 0 {
			p.tighten = append(p.tighten, dir)
		}
	}
	for _, rel := range paths {
		dst := filepath.Join(target.home, rel)
		file := authFilePlan{rel: rel, sqlite: sqliteAuthFile(rel)}
		if !created[filepath.Dir(dst)] {
			info, err := os.Lstat(dst)
			if err == nil {
				if err := inspectAuthTarget(dst, info); err != nil {
					return p, err
				}
				file.overwrite = true
			} else if !errors.Is(err, os.ErrNotExist) {
				return p, err
			}
			if file.sqlite {
				parent, err := primitives.Directory(filepath.Dir(dst), false, false)
				if err != nil {
					return p, err
				}
				held, err := authLockSQLiteTarget(parent, dst)
				closeAuthFiles(held)
				parent.Close()
				if err != nil {
					return p, err
				}
			}
		}
		p.files = append(p.files, file)
	}
	return p, nil
}

func (p authClonePlan) print() {
	fmt.Printf("plan: clone %d auth file(s) from %s -> %s\n", len(p.files), p.source.label, p.target.label)
	for _, file := range p.files {
		suffix := ""
		if file.overwrite {
			suffix = " (overwrite existing)"
		}
		fmt.Printf("  %s%s\n", file.rel, suffix)
	}
	p.printSkipped()
	for _, path := range p.tighten {
		fmt.Printf("  tighten %s to 0700 (group/other writable)\n", path)
	}
}

func (p authClonePlan) printSkipped() {
	if len(p.skipped) == 0 {
		return
	}
	fmt.Printf("safe mode: skipped %d rotating OAuth file(s) (cloning them would log out the source silo):\n", len(p.skipped))
	for _, rel := range p.skipped {
		fmt.Printf("  %s\n", rel)
	}
	fmt.Print(safeAuthAdvice)
}

func (p authClonePlan) prompt() string {
	overwrites := 0
	for _, file := range p.files {
		if file.overwrite {
			overwrites++
		}
	}
	suffix := ""
	if overwrites > 0 {
		suffix = fmt.Sprintf(" (%d existing file(s) will be overwritten)", overwrites)
	}
	return fmt.Sprintf("Clone %d auth file(s) from '%s' to '%s'%s?", len(p.files), p.source.label, p.target.label, suffix)
}

func openAuthTargetDir(parent *os.Root, path string) (*os.Root, error) {
	name := filepath.Base(path)
	if err := parent.Mkdir(name, 0700); err != nil && !errors.Is(err, os.ErrExist) {
		return nil, err
	}
	fd, err := parent.OpenFile(name, unix.O_DIRECTORY|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, fmt.Errorf("target %s cannot be opened as a directory without following symlinks: %w", path, err)
	}
	defer fd.Close()
	before, err := fd.Stat()
	if err != nil {
		return nil, err
	}
	if err := validateAuthDir(path, before); err != nil {
		return nil, err
	}
	if before.Mode().Perm()&0022 != 0 {
		if err := fd.Chmod(0700); err != nil {
			return nil, err
		}
	}
	child, err := parent.OpenRoot(name + "/.")
	if err != nil {
		return nil, err
	}
	after, err := child.Stat(".")
	if err != nil || !os.SameFile(before, after) {
		child.Close()
		return nil, fmt.Errorf("target directory changed while opening %s", path)
	}
	return child, nil
}

func authTargetHomeLock(home *os.Root, label string) (*os.File, error) {
	fd, err := home.Open(".")
	if err != nil {
		return nil, err
	}
	err = unix.Flock(int(fd.Fd()), unix.LOCK_EX|unix.LOCK_NB)
	if errors.Is(err, unix.EWOULDBLOCK) {
		authWarn("waiting for another clone into %s to finish", label)
		err = unix.Flock(int(fd.Fd()), unix.LOCK_EX)
	}
	if err != nil {
		fd.Close()
		return nil, err
	}
	return fd, nil
}

type authMutation struct {
	parent       *os.Root
	name, backup string
	published    *os.File
	moved        bool
}

func authTempName(prefix string) string {
	var random [12]byte
	rand.Read(random[:])
	return prefix + hex.EncodeToString(random[:])
}

func unlinkAuthEntry(parent *os.Root, name string) error {
	err := parent.Remove(name)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

func authBackup(parent *os.Root, name string, move bool) (authMutation, error) {
	change := authMutation{parent: parent, name: name, backup: authTempName(".auth-bak-"), moved: move}
	if move {
		return change, parent.Rename(name, change.backup)
	}
	return change, parent.Link(name, change.backup)
}

func authInstallSQLite(parent *os.Root, name string, content []byte) (*os.File, error) {
	temp := authTempName(".auth-")
	file, err := parent.OpenFile(temp, os.O_RDWR|os.O_CREATE|os.O_EXCL|unix.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	defer parent.Remove(temp)
	if err = authExclusiveLock(file); err == nil {
		_, err = file.Write(content)
	}
	if err == nil {
		err = parent.Rename(temp, name)
	}
	if err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func authOpenRead(parent *os.Root, name string) ([]byte, error) {
	file, info, err := primitives.OpenRegular(parent, name, os.O_RDONLY)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	if info.Size() > primitives.MaxFile {
		return nil, errors.New("state/config input exceeds size limit")
	}
	data, err := io.ReadAll(io.LimitReader(file, primitives.MaxFile+1))
	if len(data) > primitives.MaxFile {
		return nil, errors.New("state/config input exceeds size limit")
	}
	return data, err
}

func pinAuthRoots(dirs map[string]*os.Root, roots []string, registered bool) error {
	for index, path := range roots {
		if dirs[path] != nil {
			continue
		}
		root, err := primitives.Directory(path, !registered || index > 0, false)
		if err != nil {
			return err
		}
		dirs[path] = root
		if registered {
			info, err := root.Stat(".")
			if err != nil {
				return err
			}
			if !primitives.Owned(info) || info.Mode().Perm()&0022 != 0 {
				return fmt.Errorf("target %s must be owned by you and not group/world writable", path)
			}
		}
	}
	return nil
}

func executeAuthClone(p authClonePlan) error {
	dirs := map[string]*os.Root{}
	defer func() {
		for _, dir := range dirs {
			dir.Close()
		}
	}()
	if err := pinAuthRoots(dirs, p.roots, p.target.stateDir != ""); err != nil {
		return err
	}
	pin := func(path string) error {
		if dirs[path] != nil {
			return nil
		}
		child, err := openAuthTargetDir(dirs[filepath.Dir(path)], path)
		if err == nil {
			dirs[path] = child
		}
		return err
	}
	// WARN: create no directories under the home until the home lock is held.
	for _, path := range p.dirs {
		if primitives.Contains(path, p.target.home) {
			if err := pin(path); err != nil {
				return err
			}
		}
	}
	lock, err := authTargetHomeLock(dirs[p.target.home], p.target.label)
	if err != nil {
		return err
	}
	defer lock.Close()
	for _, path := range p.dirs {
		if err := pin(path); err != nil {
			return err
		}
	}

	var rels []string
	for _, file := range p.files {
		dst := filepath.Join(p.target.home, file.rel)
		parent := dirs[filepath.Dir(dst)]
		info, err := parent.Lstat(filepath.Base(dst))
		if err == nil {
			if err := inspectAuthTarget(dst, info); err != nil {
				return err
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		if (err == nil) != file.overwrite {
			return fmt.Errorf("target %s changed after the clone was planned; review it and retry", dst)
		}
		rels = append(rels, file.rel)
	}

	meta := dirs[p.target.meta]
	provenance := filepath.Base(p.target.provenance)
	old, err := authOpenRead(meta, provenance)
	if err == nil {
		if _, err := decodeAuthProvenance(p.target.provenance, old); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}
	record := authProvenance{
		ClonedAt: time.Now().UTC().Format(time.RFC3339), ClonedFrom: p.source.label,
		Files: rels, Mode: "copy", State: "in-progress", Version: 1,
	}
	writeProvenance := func() error {
		data, err := json.MarshalIndent(record, "", "  ")
		if err != nil {
			return err
		}
		return primitives.AtomicWriteAt(meta, provenance, append(data, '\n'), 0600)
	}
	if err := writeProvenance(); err != nil {
		return err
	}

	var held []*os.File
	defer func() { closeAuthFiles(held) }()
	var changes []authMutation
	transfer := func(file authFilePlan) error {
		src := filepath.Join(p.source.home, file.rel)
		dst := filepath.Join(p.target.home, file.rel)
		parent, name := dirs[filepath.Dir(dst)], filepath.Base(dst)
		var data []byte
		if file.sqlite {
			data, err = authSQLiteSnapshot(src)
		} else {
			data, _, err = primitives.ReadFile(src, primitives.MaxFile)
		}
		if err != nil {
			return err
		}
		if file.sqlite {
			locks, err := authLockSQLiteTarget(parent, dst)
			if err != nil {
				return err
			}
			held = append(held, locks...)
			for _, suffix := range authSidecars {
				sidecar := name + suffix
				if _, err := parent.Lstat(sidecar); errors.Is(err, os.ErrNotExist) {
					continue
				} else if err != nil {
					return err
				}
				change, err := authBackup(parent, sidecar, true)
				if err != nil {
					return err
				}
				changes = append(changes, change)
			}
		}
		var oldInfo os.FileInfo
		change := authMutation{parent: parent, name: name}
		if info, err := parent.Lstat(name); err == nil {
			if err := inspectAuthTarget(dst, info); err != nil {
				return err
			}
			oldInfo = info
			change, err = authBackup(parent, name, false)
			if err != nil {
				return err
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
		changes = append(changes, change)
		if file.sqlite {
			opened, err := authInstallSQLite(parent, name, data)
			if err != nil {
				return err
			}
			held = append(held, opened)
			changes[len(changes)-1].published = opened
			if oldInfo != nil && authOtherOpeners(oldInfo) {
				return fmt.Errorf("target database %s was opened by another process during the clone; stop the agent using this silo and retry", dst)
			}
			return nil
		}
		return primitives.AtomicWriteAt(parent, name, data, 0600)
	}

	var transferErr error
	for _, file := range p.files {
		if transferErr = transfer(file); transferErr != nil {
			break
		}
	}
	if transferErr == nil {
		record.State = "complete"
		transferErr = writeProvenance()
	}
	if transferErr != nil {
		if err := rollbackAuthChanges(changes); err != nil {
			authWarn("rollback of %s was incomplete; %s stays in-progress: %v", p.target.label, p.target.provenance, err)
		} else {
			var restoreErr error
			if old == nil {
				restoreErr = unlinkAuthEntry(meta, provenance)
			} else {
				restoreErr = primitives.AtomicWriteAt(meta, provenance, old, 0600)
			}
			if restoreErr != nil {
				authWarn("could not restore %s after rollback: %v", p.target.provenance, restoreErr)
			}
		}
		return transferErr
	}
	for _, change := range changes {
		if change.backup != "" {
			if err := unlinkAuthEntry(change.parent, change.backup); err != nil {
				authWarn("could not remove backup %s in %s: %v", change.backup, p.target.label, err)
			}
		}
	}
	return nil
}

func rollbackAuthChanges(changes []authMutation) error {
	kept := make(map[string]bool)
	var rollbackErr error
	for index := len(changes) - 1; index >= 0; index-- {
		change := changes[index]
		if change.moved {
			skip := false
			for _, suffix := range authSidecars {
				if base, ok := strings.CutSuffix(change.name, suffix); ok {
					skip = kept[filepath.Join(change.parent.Name(), base)]
				}
			}
			if !skip {
				rollbackErr = errors.Join(rollbackErr, change.parent.Rename(change.backup, change.name))
			}
			continue
		}
		if change.published != nil {
			withdrawErr := withdrawAuthSQLite(change)
			if withdrawErr != nil {
				kept[filepath.Join(change.parent.Name(), change.name)] = true
				rollbackErr = errors.Join(rollbackErr, withdrawErr)
			}
			continue
		}
		if change.backup == "" {
			rollbackErr = errors.Join(rollbackErr, unlinkAuthEntry(change.parent, change.name))
			continue
		}
		if err := change.parent.Rename(change.backup, change.name); err != nil {
			rollbackErr = errors.Join(rollbackErr, err)
			continue
		}
		// WHY: renaming two links to the same inode can leave both names in place.
		rollbackErr = errors.Join(rollbackErr, unlinkAuthEntry(change.parent, change.backup))
	}
	return rollbackErr
}

func withdrawAuthSQLite(change authMutation) error {
	parent, name := change.parent, change.name
	current, err := change.published.Stat()
	if err != nil {
		return err
	}
	stillOpen := fmt.Errorf("rollback kept the replacement database %s: another process has it open", name)
	if authOtherOpeners(current) {
		return stillOpen
	}
	named, err := parent.Lstat(name)
	if err != nil || !os.SameFile(current, named) {
		return fmt.Errorf("replacement database %s changed before rollback", name)
	}
	hidden := authTempName(".auth-bak-")
	if err := parent.Link(name, hidden); err != nil {
		return err
	}
	if change.backup == "" {
		err = parent.Remove(name)
	} else {
		staged := authTempName(".auth-bak-")
		if err = parent.Link(change.backup, staged); err == nil {
			err = parent.Rename(staged, name)
			if err != nil {
				_ = parent.Remove(staged)
			}
		}
	}
	if err != nil {
		return fmt.Errorf("could not withdraw %s; the replacement stays as %s: %w", name, hidden, err)
	}
	if authOtherOpeners(current) {
		return errors.Join(stillOpen, parent.Rename(hidden, name))
	}
	if change.backup != "" {
		if err := unlinkAuthEntry(parent, change.backup); err != nil {
			return err
		}
	}
	return unlinkAuthEntry(parent, hidden)
}
