package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const bridgeRelay = "const s=require('net').connect(Number(process.argv[1]),'127.0.0.1');" +
	"process.stdin.pipe(s);s.pipe(process.stdout);" +
	"s.on('error',()=>process.exit(1));s.on('close',()=>process.exit(0));"
const bridgeMaxConnections = 16

func runVMBrowserBridge(args []string) error {
	var runtime, container, port, socket string
	limitValue := strconv.Itoa(bridgeMaxConnections)
	if err := parseOptions("vm_browser_bridge", args, map[string]*string{
		"runtime": &runtime, "container": &container, "port": &port,
		"socket": &socket, "max-connections": &limitValue,
	}, nil, "runtime", "container", "port", "socket"); err != nil {
		return err
	}
	if _, err := exec.LookPath(runtime); err != nil {
		return exitCodeError{1, fmt.Sprintf("vm_browser_bridge: %s not found", runtime)}
	}
	if container == "" || strings.HasPrefix(container, "-") {
		return exitCodeError{1, "vm_browser_bridge: bad container id"}
	}
	parsedPort, err := strconv.Atoi(port)
	if err != nil || (parsedPort != 9222 && parsedPort != 8931) {
		return errors.New("vm_browser_bridge: --port must be 9222 or 8931")
	}
	limit, err := strconv.Atoi(limitValue)
	if err != nil || limit < 1 || limit > bridgeMaxConnections {
		return exitCodeError{1, "vm_browser_bridge: --max-connections must be 1 to 16"}
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	return vmBrowserBridge(ctx, runtime, container, strconv.Itoa(parsedPort), socket, limit)
}

func listenBrowserBridge(path string) (*net.UnixListener, error) {
	// WHY: bind with mode 0600 from the start, including before the first accept.
	mask := syscall.Umask(0177)
	defer syscall.Umask(mask)
	return net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
}

func vmBrowserBridge(ctx context.Context, runtime, container, port, socket string, limit int) error {
	listener, err := listenBrowserBridge(socket)
	if err != nil {
		return err
	}
	defer listener.Close()
	ctx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(ctx, func() { listener.Close() })
	defer stop()
	var connections sync.WaitGroup
	defer func() {
		cancel()
		connections.Wait()
	}()
	slots := make(chan struct{}, limit)
	for {
		connection, err := listener.AcceptUnix()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case slots <- struct{}{}:
			connections.Go(func() {
				defer func() { <-slots }()
				if err := relayBrowser(ctx, connection, runtime, container, port); err != nil {
					fmt.Fprintf(os.Stderr, "vm_browser_bridge: relay failed: %v\n", err)
				}
			})
		default:
			connection.Close()
		}
	}
}

func relayBrowser(ctx context.Context, connection *net.UnixConn, runtime, container, port string) error {
	defer connection.Close()
	stop := context.AfterFunc(ctx, func() { connection.Close() })
	defer stop()
	cmd := exec.CommandContext(ctx, runtime, "exec", "-i", container, "node", "-e", bridgeRelay, port)
	input, err := cmd.StdinPipe()
	if err != nil {
		return err
	}
	defer input.Close()
	output, err := cmd.StdoutPipe()
	if err != nil {
		return err
	}
	defer output.Close()
	if err := cmd.Start(); err != nil {
		return err
	}
	stopOutput := context.AfterFunc(ctx, func() { output.Close() })
	defer stopOutput()
	outbound := make(chan struct{})
	go func() {
		defer close(outbound)
		defer input.Close()
		_, _ = io.Copy(input, connection)
	}()
	_, _ = io.Copy(connection, output)
	_ = connection.CloseWrite()
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	select {
	case <-outbound:
	case <-timer.C:
	case <-ctx.Done():
	}
	_ = connection.Close()
	_ = cmd.Process.Kill()
	_ = cmd.Wait()
	<-outbound
	return nil
}
