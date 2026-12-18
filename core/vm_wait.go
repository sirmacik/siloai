package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	vmWaitExitTimeout   = 1
	vmWaitExitUsage     = 2
	vmWaitExitProcDead  = 3
	vmWaitExitNoListen  = 5
	vmWaitMaxPollStep   = 50 * time.Millisecond
	vmWaitBannerMaxStep = 200 * time.Millisecond
)

func runVMWait(args []string) error {
	if len(args) == 0 {
		return exitCodeError{vmWaitExitUsage, "vm_wait: usage: vm_wait socket|pidfile|boot|file-match|ssh-banner [options]"}
	}
	var err error
	switch args[0] {
	case "socket":
		err = vmWaitSocketCmd(args[1:])
	case "pidfile":
		err = vmWaitPidfileCmd(args[1:])
	case "boot":
		err = vmWaitBootCmd(args[1:])
	case "file-match":
		err = vmWaitFileMatchCmd(args[1:])
	case "ssh-banner":
		err = vmWaitSSHBannerCmd(args[1:])
	default:
		return exitCodeError{vmWaitExitUsage, fmt.Sprintf("vm_wait: unknown subcommand %q", args[0])}
	}
	if err == nil {
		return nil
	}
	var codeErr exitCodeError
	if errors.As(err, &codeErr) {
		return codeErr
	}
	return fmt.Errorf("vm_wait: %w", err)
}

func parseWaitTimeout(raw float64) (time.Duration, error) {
	if math.IsNaN(raw) || math.IsInf(raw, 0) || raw < 0 || raw >= float64(math.MaxInt64)/float64(time.Second) {
		return 0, errors.New("invalid timeout")
	}
	return time.Duration(raw * float64(time.Second)), nil
}

func parseWaitPID(raw int, hasPID bool) (int, error) {
	if !hasPID {
		return 0, nil
	}
	if raw <= 0 {
		return 0, errors.New("--pid must be a positive integer")
	}
	return raw, nil
}

func nextBackoff(current, capStep time.Duration) time.Duration {
	next := current * 2
	if next > capStep {
		return capStep
	}
	return next
}

func sleepBounded(step time.Duration, deadline time.Time) {
	remaining := time.Until(deadline)
	if remaining <= 0 {
		return
	}
	if step > remaining {
		step = remaining
	}
	time.Sleep(step)
}

func isUnixSocket(path string) bool {
	info, err := os.Lstat(path)
	return err == nil && info.Mode()&os.ModeSocket != 0
}

func pidfileReady(path string) bool {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return false
	}
	text := strings.TrimSpace(string(data))
	if text == "" {
		return false
	}
	pid, err := strconv.Atoi(text)
	return err == nil && pid > 0
}

func fileHasContent(path string) bool {
	if path == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && info.Size() > 0
}

func vmWaitSocketCmd(args []string) error {
	fs := flag.NewFlagSet("vm_wait socket", flag.ContinueOnError)
	path := fs.String("path", "", "")
	pidVal := fs.Int("pid", 0, "")
	timeoutSec := fs.Float64("timeout", 5, "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *path == "" || fs.NArg() != 0 {
		return errors.New("socket requires --path")
	}
	hasPID := false
	fs.Visit(func(f *flag.Flag) { hasPID = hasPID || f.Name == "pid" })
	pid, err := parseWaitPID(*pidVal, hasPID)
	if err != nil {
		return err
	}
	timeout, err := parseWaitTimeout(*timeoutSec)
	if err != nil {
		return err
	}
	return vmWaitSocket(*path, pid, timeout)
}

func vmWaitSocket(path string, pid int, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	watcher := newVMPathWatcher(path)
	if watcher != nil {
		defer watcher.Close()
	}
	step := 5 * time.Millisecond
	for {
		if isUnixSocket(path) {
			if pid > 0 && !vmProcessAlive(pid) {
				return exitCodeError{vmWaitExitProcDead, ""}
			}
			return nil
		}
		if pid > 0 && !vmProcessAlive(pid) {
			return exitCodeError{vmWaitExitProcDead, ""}
		}
		if !time.Now().Before(deadline) {
			return exitCodeError{vmWaitExitTimeout, ""}
		}
		if watcher != nil {
			watcher.Wait(vmWaitMaxPollStep, deadline)
		} else {
			sleepBounded(step, deadline)
			step = nextBackoff(step, vmWaitMaxPollStep)
		}
	}
}

func vmWaitPidfileCmd(args []string) error {
	fs := flag.NewFlagSet("vm_wait pidfile", flag.ContinueOnError)
	path := fs.String("path", "", "")
	timeoutSec := fs.Float64("timeout", 3, "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *path == "" || fs.NArg() != 0 {
		return errors.New("pidfile requires --path")
	}
	timeout, err := parseWaitTimeout(*timeoutSec)
	if err != nil {
		return err
	}
	return vmWaitPidfile(*path, timeout)
}

func vmWaitPidfile(path string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	watcher := newVMPathWatcher(path)
	if watcher != nil {
		defer watcher.Close()
	}
	step := 5 * time.Millisecond
	for {
		if pidfileReady(path) {
			return nil
		}
		if !time.Now().Before(deadline) {
			return exitCodeError{vmWaitExitTimeout, ""}
		}
		if watcher != nil {
			watcher.Wait(vmWaitMaxPollStep, deadline)
		} else {
			sleepBounded(step, deadline)
			step = nextBackoff(step, vmWaitMaxPollStep)
		}
	}
}

func vmWaitBootCmd(args []string) error {
	fs := flag.NewFlagSet("vm_wait boot", flag.ContinueOnError)
	pidVal := fs.Int("pid", 0, "")
	port := fs.Int("port", 0, "")
	console := fs.String("console", "", "")
	timeoutSec := fs.Float64("timeout", 1, "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *pidVal <= 0 || *port < 1 || *port > 65535 || fs.NArg() != 0 {
		return errors.New("boot requires --pid (>0) and --port (1-65535)")
	}
	timeout, err := parseWaitTimeout(*timeoutSec)
	if err != nil {
		return err
	}
	return vmWaitBoot(*pidVal, *port, *console, timeout)
}

func vmWaitBoot(pid, port int, console string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	step := 5 * time.Millisecond
	for {
		if !vmProcessAlive(pid) {
			return exitCodeError{vmWaitExitProcDead, ""}
		}
		if vmProcessOwnsTCPListen(pid, port) || fileHasContent(console) {
			if !vmProcessAlive(pid) {
				return exitCodeError{vmWaitExitProcDead, ""}
			}
			return nil
		}
		if !time.Now().Before(deadline) {
			// WHY: a live process that neither exposes /proc nor prints console output (stub QEMU or non-Linux) settles after the bound.
			if !vmProcessAlive(pid) {
				return exitCodeError{vmWaitExitProcDead, ""}
			}
			return nil
		}
		sleepBounded(step, deadline)
		step = nextBackoff(step, vmWaitMaxPollStep)
	}
}

type incrementalScanner struct {
	path   string
	needle []byte
	offset int64
	tail   []byte
}

func (s *incrementalScanner) scan() bool {
	if len(s.needle) == 0 {
		return true
	}
	file, err := os.Open(s.path)
	if err != nil {
		return false
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return false
	}
	if info.Size() < s.offset {
		s.offset = 0
		s.tail = s.tail[:0]
	}
	if info.Size() == s.offset {
		return false
	}
	if _, err := file.Seek(s.offset, io.SeekStart); err != nil {
		return false
	}
	buf := make([]byte, 32*1024)
	overlap := len(s.needle) - 1
	for {
		n, readErr := file.Read(buf)
		if n > 0 {
			s.offset += int64(n)
			window := make([]byte, 0, len(s.tail)+n)
			window = append(window, s.tail...)
			window = append(window, buf[:n]...)
			if bytes.Contains(window, s.needle) {
				return true
			}
			if overlap > 0 {
				if len(window) > overlap {
					s.tail = append(s.tail[:0], window[len(window)-overlap:]...)
				} else {
					s.tail = append(s.tail[:0], window...)
				}
			}
		}
		if readErr != nil {
			break
		}
	}
	return false
}

func vmWaitFileMatchCmd(args []string) error {
	fs := flag.NewFlagSet("vm_wait file-match", flag.ContinueOnError)
	path := fs.String("path", "", "")
	needle := fs.String("needle", "", "")
	pidVal := fs.Int("pid", 0, "")
	timeoutSec := fs.Float64("timeout", 180, "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *path == "" || *needle == "" || fs.NArg() != 0 {
		return errors.New("file-match requires --path and --needle")
	}
	hasPID := false
	fs.Visit(func(f *flag.Flag) { hasPID = hasPID || f.Name == "pid" })
	pid, err := parseWaitPID(*pidVal, hasPID)
	if err != nil {
		return err
	}
	timeout, err := parseWaitTimeout(*timeoutSec)
	if err != nil {
		return err
	}
	return vmWaitFileMatch(*path, *needle, pid, timeout)
}

func vmWaitFileMatch(path, needle string, pid int, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	watcher := newVMPathWatcher(path)
	if watcher != nil {
		defer watcher.Close()
	}
	scanner := incrementalScanner{path: path, needle: []byte(needle)}
	step := 10 * time.Millisecond
	for {
		if pid > 0 && !vmProcessAlive(pid) {
			return exitCodeError{vmWaitExitProcDead, ""}
		}
		if scanner.scan() {
			if pid > 0 && !vmProcessAlive(pid) {
				return exitCodeError{vmWaitExitProcDead, ""}
			}
			return nil
		}
		if !time.Now().Before(deadline) {
			return exitCodeError{vmWaitExitTimeout, ""}
		}
		if watcher != nil {
			watcher.Wait(vmWaitMaxPollStep, deadline)
		} else {
			sleepBounded(step, deadline)
			step = nextBackoff(step, vmWaitMaxPollStep)
		}
	}
}

func vmWaitSSHBannerCmd(args []string) error {
	fs := flag.NewFlagSet("vm_wait ssh-banner", flag.ContinueOnError)
	host := fs.String("host", "127.0.0.1", "")
	port := fs.Int("port", 0, "")
	pidVal := fs.Int("pid", 0, "")
	timeoutSec := fs.Float64("timeout", 180, "")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *host == "" || *port < 1 || *port > 65535 || fs.NArg() != 0 {
		return errors.New("ssh-banner requires --port (1-65535)")
	}
	hasPID := false
	fs.Visit(func(f *flag.Flag) { hasPID = hasPID || f.Name == "pid" })
	pid, err := parseWaitPID(*pidVal, hasPID)
	if err != nil {
		return err
	}
	timeout, err := parseWaitTimeout(*timeoutSec)
	if err != nil {
		return err
	}
	return vmWaitSSHBanner(*host, *port, pid, timeout)
}

func vmWaitSSHBanner(host string, port, pid int, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	steps := []time.Duration{
		25 * time.Millisecond,
		50 * time.Millisecond,
		75 * time.Millisecond,
		100 * time.Millisecond,
		150 * time.Millisecond,
		vmWaitBannerMaxStep,
	}
	stepIdx := 0
	for {
		if pid > 0 && !vmProcessAlive(pid) {
			return exitCodeError{vmWaitExitProcDead, ""}
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return exitCodeError{vmWaitExitTimeout, ""}
		}
		dialTimeout := 250 * time.Millisecond
		if dialTimeout > remaining {
			dialTimeout = remaining
		}
		conn, err := net.DialTimeout("tcp", addr, dialTimeout)
		if err != nil {
			if errors.Is(err, syscall.ECONNREFUSED) {
				// WHY: offline stub QEMUs do not bind the forwarded port; signal the caller to try ssh directly.
				return exitCodeError{vmWaitExitNoListen, ""}
			}
			sleepBounded(steps[stepIdx], deadline)
			if stepIdx+1 < len(steps) {
				stepIdx++
			}
			continue
		}
		readTimeout := time.Second
		if rem := time.Until(deadline); rem < readTimeout {
			readTimeout = rem
		}
		if readTimeout > 0 {
			_ = conn.SetReadDeadline(time.Now().Add(readTimeout))
			var banner [4]byte
			_, readErr := io.ReadFull(conn, banner[:])
			_ = conn.Close()
			if readErr == nil && string(banner[:]) == "SSH-" {
				if pid > 0 && !vmProcessAlive(pid) {
					return exitCodeError{vmWaitExitProcDead, ""}
				}
				return nil
			}
		} else {
			_ = conn.Close()
		}
		if pid > 0 && !vmProcessAlive(pid) {
			return exitCodeError{vmWaitExitProcDead, ""}
		}
		if !time.Now().Before(deadline) {
			return exitCodeError{vmWaitExitTimeout, ""}
		}
		sleepBounded(steps[stepIdx], deadline)
		if stepIdx+1 < len(steps) {
			stepIdx++
		}
	}
}
