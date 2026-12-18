package main

import (
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"sync/atomic"
	"testing"
	"time"
)

func vmWaitExitCode(err error) int {
	if err == nil {
		return 0
	}
	var codeErr exitCodeError
	if errors.As(err, &codeErr) {
		return codeErr.code
	}
	return -1
}

func startSleeper(t *testing.T, seconds string) *exec.Cmd {
	t.Helper()
	cmd := exec.Command("sleep", seconds)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if cmd.Process != nil {
			_ = cmd.Process.Kill()
		}
		_ = cmd.Wait()
	})
	return cmd
}

func TestVMWaitSocket(t *testing.T) {
	dir := t.TempDir()
	sockPath := filepath.Join(dir, "vfs.sock")
	sleeper := startSleeper(t, "30")

	done := make(chan struct{})
	go func() {
		defer close(done)
		time.Sleep(30 * time.Millisecond)
		ln, err := net.Listen("unix", sockPath)
		if err == nil {
			defer ln.Close()
			time.Sleep(300 * time.Millisecond)
		}
	}()

	start := time.Now()
	err := runVMWait([]string{"socket", "--path", sockPath, "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "2"})
	elapsed := time.Since(start)
	if err != nil {
		t.Fatalf("Go socket wait failed: %v", err)
	}
	if elapsed > time.Second {
		t.Fatalf("Go socket wait too slow: %v", elapsed)
	}
	<-done

	missing := filepath.Join(dir, "missing.sock")
	if got := vmWaitExitCode(runVMWait([]string{"socket", "--path", missing, "--timeout", "0.08"})); got != vmWaitExitTimeout {
		t.Fatalf("Go socket timeout got %d, want %d", got, vmWaitExitTimeout)
	}

	// WHY: a background child exits into zombie state before Wait(); verify dead-process detection catches it.
	short := exec.Command("true")
	if err := short.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = short.Wait() }()
	time.Sleep(30 * time.Millisecond)
	if runtime.GOOS == "linux" {
		if got := vmWaitExitCode(runVMWait([]string{"socket", "--path", missing, "--pid", strconv.Itoa(short.Process.Pid), "--timeout", "2"})); got != vmWaitExitProcDead {
			t.Fatalf("Go zombie socket wait got %d, want %d", got, vmWaitExitProcDead)
		}
	}
}

func TestVMWaitPidfile(t *testing.T) {
	dir := t.TempDir()
	pidPath := filepath.Join(dir, "qemu.pid")
	go func() {
		time.Sleep(25 * time.Millisecond)
		_ = os.WriteFile(pidPath, []byte("12345\n"), 0600)
	}()
	if err := runVMWait([]string{"pidfile", "--path", pidPath, "--timeout", "2"}); err != nil {
		t.Fatalf("Go pidfile wait failed: %v", err)
	}
	emptyPath := filepath.Join(dir, "empty.pid")
	if got := vmWaitExitCode(runVMWait([]string{"pidfile", "--path", emptyPath, "--timeout", "0.08"})); got != vmWaitExitTimeout {
		t.Fatalf("Go pidfile timeout got %d, want %d", got, vmWaitExitTimeout)
	}
}

func TestVMWaitBoot(t *testing.T) {
	dir := t.TempDir()
	consolePath := filepath.Join(dir, "console.log")
	if err := os.WriteFile(consolePath, nil, 0600); err != nil {
		t.Fatal(err)
	}
	sleeper := startSleeper(t, "30")

	go func() {
		time.Sleep(25 * time.Millisecond)
		_ = os.WriteFile(consolePath, []byte("Linux version\n"), 0600)
	}()
	start := time.Now()
	if err := runVMWait([]string{"boot", "--pid", strconv.Itoa(sleeper.Process.Pid), "--port", "65001", "--console", consolePath, "--timeout", "2"}); err != nil {
		t.Fatalf("Go boot console settle failed: %v", err)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("Go boot console settle did not wake early: %v", time.Since(start))
	}

	if runtime.GOOS == "linux" {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		defer ln.Close()
		port := ln.Addr().(*net.TCPAddr).Port
		emptyConsole := filepath.Join(dir, "empty.log")
		_ = os.WriteFile(emptyConsole, nil, 0600)

		start = time.Now()
		if err := runVMWait([]string{"boot", "--pid", strconv.Itoa(os.Getpid()), "--port", strconv.Itoa(port), "--console", emptyConsole, "--timeout", "2"}); err != nil {
			t.Fatalf("Go boot TCP owner check failed: %v", err)
		}
		if time.Since(start) > 500*time.Millisecond {
			t.Fatalf("Go boot TCP owner check did not return early: %v", time.Since(start))
		}

		// WHY: a rival listener holds the port; boot settle must require port ownership by the watched PID.
		dying := exec.Command("sleep", "0.04")
		if err := dying.Start(); err != nil {
			t.Fatal(err)
		}
		defer func() { _ = dying.Wait() }()
		if got := vmWaitExitCode(runVMWait([]string{"boot", "--pid", strconv.Itoa(dying.Process.Pid), "--port", strconv.Itoa(port), "--console", emptyConsole, "--timeout", "2"})); got != vmWaitExitProcDead {
			t.Fatalf("Go boot rival-port dying process got %d, want %d", got, vmWaitExitProcDead)
		}
	}
}

func TestVMWaitFileMatch(t *testing.T) {
	dir := t.TempDir()
	logPath := filepath.Join(dir, "console.log")
	sleeper := startSleeper(t, "30")
	needle := "siloai-seed-consumed 0123456789abcdef0123456789abcdef"

	// WHY: split the needle across two writes to exercise incremental tail overlap.
	f, err := os.Create(logPath)
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		defer f.Close()
		time.Sleep(25 * time.Millisecond)
		_, _ = f.WriteString("booting...\nsiloai-seed-con")
		time.Sleep(25 * time.Millisecond)
		_, _ = f.WriteString("sumed 0123456789abcdef0123456789abcdef\n")
	}()

	start := time.Now()
	if err := runVMWait([]string{"file-match", "--path", logPath, "--needle", needle, "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "2"}); err != nil {
		t.Fatalf("Go file-match failed: %v", err)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("Go file-match too slow: %v", time.Since(start))
	}
	if got := vmWaitExitCode(runVMWait([]string{"file-match", "--path", logPath, "--needle", "never-appears", "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "0.08"})); got != vmWaitExitTimeout {
		t.Fatalf("Go file-match timeout got %d, want %d", got, vmWaitExitTimeout)
	}
}

// WHY (ticket-192): kernel text inside one copy of the marker must not hide a later intact copy, and a mangled or prefix-only nonce must never match.
func TestVMWaitFileMatchInterleaved(t *testing.T) {
	dir := t.TempDir()
	sleeper := startSleeper(t, "30")
	nonce := "0123456789abcdef0123456789abcdef"
	needle := "siloai-seed-consumed " + nonce
	mangled := "siloai-seed-consumed 01234567[    5.1 cfg80211: Loading regulatory.db]\n89abcdef0123456789abcdef\n"

	// WHY: the guest retry arrives while vm_wait is already scanning; the mangled line must not end the wait or poison later reads.
	okPath := filepath.Join(dir, "ok.log")
	f, err := os.Create(okPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.WriteString("booting...\n" + mangled); err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() {
		done <- runVMWait([]string{"file-match", "--path", okPath, "--needle", needle, "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "5"})
	}()
	select {
	case err := <-done:
		t.Fatalf("matched before the intact copy was written: %v", err)
	case <-time.After(150 * time.Millisecond):
	}
	for _, chunk := range []string{"\nsiloai-seed-consumed 0123", nonce[4:], "\n"} {
		if _, err := f.WriteString(chunk); err != nil {
			t.Fatal(err)
		}
		time.Sleep(40 * time.Millisecond)
	}
	_ = f.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("intact retry after a mangled copy: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("file-match did not see the appended intact copy")
	}

	badPath := filepath.Join(dir, "bad.log")
	if err := os.WriteFile(badPath, []byte(mangled+"siloai-seed-consumed "+nonce[:31]+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := vmWaitExitCode(runVMWait([]string{"file-match", "--path", badPath, "--needle", needle, "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "0.08"})); got != vmWaitExitTimeout {
		t.Fatalf("mangled/prefix nonce got %d, want %d", got, vmWaitExitTimeout)
	}
}

func TestVMWaitSSHBanner(t *testing.T) {
	sleeper := startSleeper(t, "30")

	// WHY: simulate QEMU slirp closing connections until guest sshd starts sending its banner.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	var count atomic.Int32
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			n := count.Add(1)
			if n <= 2 {
				_ = conn.Close()
				continue
			}
			_, _ = conn.Write([]byte("SSH-2.0-OpenSSH_test\r\n"))
			_ = conn.Close()
		}
	}()

	start := time.Now()
	if err := runVMWait([]string{"ssh-banner", "--host", "127.0.0.1", "--port", strconv.Itoa(port), "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "3"}); err != nil {
		t.Fatalf("Go ssh-banner failed: %v", err)
	}
	if time.Since(start) > time.Second {
		t.Fatalf("Go ssh-banner too slow: %v", time.Since(start))
	}

	// WHY: an unbound port must return exit 5 so offline stub launches fall through to ssh directly.
	probe, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closedPort := probe.Addr().(*net.TCPAddr).Port
	_ = probe.Close()
	if got := vmWaitExitCode(runVMWait([]string{"ssh-banner", "--host", "127.0.0.1", "--port", strconv.Itoa(closedPort), "--pid", strconv.Itoa(sleeper.Process.Pid), "--timeout", "2"})); got != vmWaitExitNoListen {
		t.Fatalf("Go ssh-banner closed port got %d, want %d", got, vmWaitExitNoListen)
	}
}
