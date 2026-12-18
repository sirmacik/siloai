//go:build !linux

package main

import (
	"errors"
	"syscall"
	"time"
)

func vmProcessAlive(pid int) bool {
	err := syscall.Kill(pid, 0)
	return err == nil || errors.Is(err, syscall.EPERM)
}

func vmProcessOwnsTCPListen(_, _ int) bool {
	return false
}

type vmPathWatcher struct{}

func newVMPathWatcher(_ string) *vmPathWatcher {
	return nil
}

func (*vmPathWatcher) Wait(_ time.Duration, _ time.Time) {}

func (*vmPathWatcher) Close() {}
