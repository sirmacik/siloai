package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
	"siloai/core/internal/primitives"
)

const (
	authSQLitePending      = 0x40000000
	authSQLiteReserved     = authSQLitePending + 1
	authSQLiteShared       = authSQLitePending + 2
	authSQLiteSharedCount  = 510
	authSQLiteSHMLocks     = 120
	authSQLiteSHMLockCount = 8
	authSQLiteTimeout      = 5 * time.Second
)

func authOtherOpeners(info os.FileInfo) bool {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return false
	}
	own := strconv.Itoa(os.Getpid())
	for _, entry := range entries {
		if !entry.IsDir() || entry.Name() == own {
			continue
		}
		if _, err := strconv.Atoi(entry.Name()); err != nil {
			continue
		}
		directory := filepath.Join("/proc", entry.Name(), "fd")
		fds, _ := os.ReadDir(directory)
		for _, fd := range fds {
			if opened, err := os.Stat(filepath.Join(directory, fd.Name())); err == nil && os.SameFile(info, opened) {
				return true
			}
		}
	}
	return false
}

func authRangeLock(file *os.File, kind int16, start, length int64) error {
	lock := unix.Flock_t{Type: kind, Whence: io.SeekStart, Start: start, Len: length}
	return unix.FcntlFlock(file.Fd(), unix.F_SETLK, &lock)
}

func authBusy(err error) bool {
	return errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EACCES) || errors.Is(err, unix.EWOULDBLOCK)
}

func authExclusiveLock(file *os.File) error {
	if err := authRangeLock(file, unix.F_WRLCK, 0, 0); err != nil {
		return err
	}
	return unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB)
}

func authLockSQLiteTarget(parent *os.Root, path string) ([]*os.File, error) {
	name := filepath.Base(path)
	for _, suffix := range authSidecars {
		info, err := parent.Lstat(name + suffix)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("target %s%s is not a regular file; remove it and retry", path, suffix)
		}
	}
	var held []*os.File
	if err := func() error {
		for _, candidate := range []string{name, name + "-shm"} {
			file, err := parent.OpenFile(candidate, os.O_RDWR|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
			if errors.Is(err, os.ErrNotExist) {
				continue
			}
			if err != nil {
				return err
			}
			held = append(held, file)
			info, err := file.Stat()
			if err != nil {
				return err
			}
			if !info.Mode().IsRegular() {
				return fmt.Errorf("target %s is not a regular file", filepath.Join(filepath.Dir(path), candidate))
			}
			err = authExclusiveLock(file)
			if authBusy(err) {
				return fmt.Errorf("target database %s is in use by another process; stop the agent using this silo and retry", path)
			}
			if err != nil {
				return err
			}
			if candidate == name && authOtherOpeners(info) {
				return fmt.Errorf("target database %s is open in another process; stop the agent using this silo and retry", path)
			}
		}
		return nil
	}(); err != nil {
		closeAuthFiles(held)
		return nil, err
	}
	return held, nil
}

func authSourceBusy(path string) error {
	return fmt.Errorf("source database %s is locked by another process; stop the agent using it and retry", path)
}

func authWaitSharedLock(file *os.File, start, length int64, deadline time.Time, path string) error {
	for {
		err := authRangeLock(file, unix.F_RDLCK, start, length)
		if !authBusy(err) {
			return err
		}
		if time.Now().After(deadline) {
			return authSourceBusy(path)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func authHotJournal(parent *os.Root, name string, db *os.File) (bool, error) {
	journal, _, err := primitives.OpenRegular(parent, name+"-journal", os.O_RDONLY)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	defer journal.Close()
	header := make([]byte, 8)
	n, err := journal.ReadAt(header, 0)
	if err != nil && !errors.Is(err, io.EOF) {
		return false, err
	}
	if len(bytes.Trim(header[:n], "\x00")) == 0 {
		return false, nil
	}
	err = authRangeLock(db, unix.F_RDLCK, authSQLiteReserved, 1)
	if authBusy(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return true, authRangeLock(db, unix.F_UNLCK, authSQLiteReserved, 1)
}

func authStageSQLiteFile(ctx context.Context, dir, name string, source *os.File, size int64) (err error) {
	destination, err := os.OpenFile(filepath.Join(dir, name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, destination.Close()) }()
	buffer := make([]byte, 128<<10)
	zero := make([]byte, len(buffer))
	for offset := int64(0); offset < size; {
		if err := ctx.Err(); err != nil {
			return err
		}
		n, err := source.ReadAt(buffer[:min(size-offset, int64(len(buffer)))], offset)
		if err != nil {
			return err
		}
		// WHY: a preallocated WAL can have a large sparse tail that need not consume staging space.
		if !bytes.Equal(buffer[:n], zero[:n]) {
			if _, err := destination.WriteAt(buffer[:n], offset); err != nil {
				return err
			}
		}
		offset += int64(n)
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return destination.Truncate(size)
}

func authSQLiteSnapshot(path string) ([]byte, error) {
	deadline := time.Now().Add(authSQLiteTimeout)
	ctx, cancel := context.WithDeadline(context.Background(), deadline)
	defer cancel()
	parent, err := primitives.Directory(filepath.Dir(path), false, false)
	if err != nil {
		return nil, err
	}
	defer parent.Close()
	name := filepath.Base(path)
	db, initial, err := primitives.OpenRegular(parent, name, os.O_RDONLY)
	if err != nil {
		return nil, err
	}
	defer db.Close()
	// WHY: SQLite takes the PENDING then SHARED byte range to exclude writers to the main database.
	if err := authWaitSharedLock(db, authSQLitePending, 1, deadline, path); err != nil {
		return nil, err
	}
	if err := authWaitSharedLock(db, authSQLiteShared, authSQLiteSharedCount, deadline, path); err != nil {
		return nil, err
	}
	if err := authRangeLock(db, unix.F_UNLCK, authSQLitePending, 1); err != nil {
		return nil, err
	}
	hot, err := authHotJournal(parent, name, db)
	if err != nil {
		return nil, err
	}
	if hot {
		return nil, fmt.Errorf("source database %s has an unfinished transaction journal; start its agent once so SQLite recovers it, then retry", path)
	}

	// WHY: freezing all WAL locks prevents writes and checkpoints while copying pinned SQLite files.
	shm, _, err := primitives.OpenRegular(parent, name+"-shm", os.O_RDONLY)
	hasSHM := err == nil
	if hasSHM {
		defer shm.Close()
		if err := authWaitSharedLock(shm, authSQLiteSHMLocks, authSQLiteSHMLockCount, deadline, path); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	wal, walInfo, err := primitives.OpenRegular(parent, name+"-wal", os.O_RDONLY)
	hasWAL := err == nil
	if hasWAL {
		defer wal.Close()
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	locked, err := db.Stat()
	if err != nil {
		return nil, err
	}
	if locked.Size() > primitives.MaxFile {
		return nil, fmt.Errorf("source %s exceeds the %d-byte limit", path, primitives.MaxFile)
	}
	tempRoot, err := filepath.EvalSymlinks(os.TempDir())
	if err != nil {
		return nil, err
	}
	stage, err := os.MkdirTemp(tempRoot, "siloai-auth-db-")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(stage)
	if err := authStageSQLiteFile(ctx, stage, "source.db", db, locked.Size()); err != nil {
		if ctx.Err() != nil {
			return nil, authSourceBusy(path)
		}
		return nil, err
	}
	if hasWAL {
		if err := authStageSQLiteFile(ctx, stage, "source.db-wal", wal, walInfo.Size()); err != nil {
			if ctx.Err() != nil {
				return nil, authSourceBusy(path)
			}
			return nil, err
		}
	}
	changed := fmt.Errorf("source %s changed while it was copied; retry", path)
	after, err := os.Lstat(path)
	if err != nil || !os.SameFile(initial, after) {
		return nil, changed
	}
	walAfter, err := parent.Lstat(name + "-wal")
	if hasWAL {
		if err != nil || !os.SameFile(walInfo, walAfter) || walInfo.Size() != walAfter.Size() || !walInfo.ModTime().Equal(walAfter.ModTime()) {
			return nil, changed
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, changed
	}
	if !hasSHM {
		if _, err := parent.Lstat(name + "-shm"); !errors.Is(err, os.ErrNotExist) {
			return nil, changed
		}
	}
	// WHY: SQLite reads only the staged copies, so the source locks can be released before validation.
	if hasSHM {
		_ = shm.Close()
	}
	_ = db.Close()
	if locked.Size() == 0 && !hasWAL {
		return []byte{}, nil
	}

	sqlite, err := exec.LookPath("sqlite3")
	if err != nil {
		return nil, errors.New("install sqlite3 to clone SQLite credentials")
	}
	runSQLite := func(file, query string) ([]byte, error) {
		cmd := exec.CommandContext(ctx, sqlite, "-batch", "-bail", "-init", "/dev/null", file, query)
		cmd.Dir = stage
		return cmd.Output()
	}
	database := "source.db"
	if hasWAL {
		if _, err := runSQLite(database, ".backup result.db"); err != nil {
			if ctx.Err() != nil {
				return nil, authSourceBusy(path)
			}
			return nil, fmt.Errorf("could not snapshot source database %s", path)
		}
		database = "result.db"
	}
	out, err := runSQLite(database, "PRAGMA trusted_schema=OFF; PRAGMA quick_check;")
	if ctx.Err() != nil {
		return nil, authSourceBusy(path)
	}
	if err != nil || strings.TrimSpace(string(out)) != "ok" {
		return nil, fmt.Errorf("source database %s failed SQLite's integrity check", path)
	}
	data, _, err := primitives.ReadFile(filepath.Join(stage, database), primitives.MaxFile)
	if err != nil {
		return nil, fmt.Errorf("cannot read snapshot of %s: %w", path, err)
	}
	return data, nil
}
