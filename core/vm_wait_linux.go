//go:build linux

package main

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

func vmProcessAlive(pid int) bool {
	if err := syscall.Kill(pid, 0); err != nil && !errors.Is(err, syscall.EPERM) {
		return false
	}
	// WHY: a background child of the caller shell stays a zombie until reaped; kill -0 still succeeds on zombies.
	statData, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return !errors.Is(err, os.ErrNotExist)
	}
	idx := strings.LastIndexByte(string(statData), ')')
	if idx < 0 || idx+2 >= len(statData) {
		return true
	}
	state := statData[idx+2]
	return state != 'Z' && state != 'X' && state != 'x'
}

func vmProcessOwnsTCPListen(pid, port int) bool {
	loopback := binary.NativeEndian.Uint32([]byte{127, 0, 0, 1})
	wantAddr := fmt.Sprintf("%08X:%04X", loopback, port)
	inodes := map[string]struct{}{}
	tcpFile, err := os.Open("/proc/net/tcp")
	if err != nil {
		return false
	}
	defer tcpFile.Close()
	scanner := bufio.NewScanner(tcpFile)
	if scanner.Scan() {
		for scanner.Scan() {
			fields := strings.Fields(scanner.Text())
			if len(fields) >= 10 && fields[1] == wantAddr && fields[3] == "0A" {
				inodes[fields[9]] = struct{}{}
			}
		}
	}
	if len(inodes) == 0 {
		return false
	}
	fdDir := fmt.Sprintf("/proc/%d/fd", pid)
	entries, err := os.ReadDir(fdDir)
	if err != nil {
		return false
	}
	for _, entry := range entries {
		target, err := os.Readlink(filepath.Join(fdDir, entry.Name()))
		if err != nil {
			continue
		}
		if strings.HasPrefix(target, "socket:[") && strings.HasSuffix(target, "]") {
			inode := target[len("socket:[") : len(target)-1]
			if _, ok := inodes[inode]; ok {
				return true
			}
		}
	}
	return false
}

type vmPathWatcher struct {
	file *os.File
	buf  []byte
}

func newVMPathWatcher(path string) *vmPathWatcher {
	fd, err := syscall.InotifyInit1(syscall.IN_NONBLOCK | syscall.IN_CLOEXEC)
	if err != nil {
		return nil
	}
	dir := filepath.Dir(path)
	const mask = syscall.IN_CREATE | syscall.IN_MOVED_TO | syscall.IN_MODIFY | syscall.IN_CLOSE_WRITE | syscall.IN_ATTRIB
	if _, err := syscall.InotifyAddWatch(fd, dir, mask); err != nil {
		_ = syscall.Close(fd)
		return nil
	}
	// WHY: non-blocking fd wrapped in os.File integrates with Go's runtime epoll poller for SetReadDeadline.
	file := os.NewFile(uintptr(fd), "inotify")
	if file == nil {
		_ = syscall.Close(fd)
		return nil
	}
	return &vmPathWatcher{file: file, buf: make([]byte, 4096)}
}

func (w *vmPathWatcher) Wait(maxWait time.Duration, deadline time.Time) {
	waitUntil := time.Now().Add(maxWait)
	if deadline.Before(waitUntil) {
		waitUntil = deadline
	}
	if !waitUntil.After(time.Now()) {
		return
	}
	if err := w.file.SetReadDeadline(waitUntil); err != nil {
		sleepBounded(maxWait, deadline)
		return
	}
	_, _ = w.file.Read(w.buf)
}

func (w *vmPathWatcher) Close() {
	if w != nil && w.file != nil {
		_ = w.file.Close()
	}
}
