import argparse
import os
from pathlib import Path
import selectors
import socket
import socketserver
import stat
import subprocess
import sys
import threading
import time


def validate_socket(value, project, home):
    path = Path(value)
    if not path.is_absolute() or any(c in value for c in (":", "\n", "\r")):
        raise ValueError("gateway socket must be an absolute canonical path")
    if str(path.resolve()) != value:
        raise ValueError("gateway socket path must not use symlinks")
    for exposed in (Path(project).resolve(), Path(home).resolve()):
        if path == exposed or exposed in path.parents:
            raise ValueError("gateway control directory overlaps workload data")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    parent = os.open("/", flags)
    try:
        for part in path.parent.parts[1:]:
            child = os.open(part, flags, dir_fd=parent)
            os.close(parent)
            parent = child
        directory = os.fstat(parent)
        if directory.st_uid != os.getuid() or directory.st_mode & 0o077:
            raise ValueError("managed state directory must be owned by the caller and mode 0700")
        info = os.stat(path.name, dir_fd=parent, follow_symlinks=False)
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError("gateway socket must be caller-owned and private")
    finally:
        os.close(parent)


# WHY: model gateways stream long responses and can think for minutes before the first byte; the deadlines
# only bound a stuck peer. 0 disables the total cap; the 16-slot semaphore bounds held connections.
DEFAULT_IDLE_TIMEOUT = 900.0
DEFAULT_TOTAL_TIMEOUT = 0.0
DEFAULT_SEND_TIMEOUT = 120.0


def _timeout(value, name):
    try:
        number = float(value)
    except (TypeError, ValueError):
        raise ValueError(f"{name} must be a number of seconds") from None
    if number < 0 or number != number or number == float("inf"):
        raise ValueError(f"{name} must be a finite non-negative number of seconds")
    return number


class Relay(socketserver.ThreadingTCPServer):
    allow_reuse_address = False
    daemon_threads = True
    request_queue_size = 16

    def __init__(self, path, port, idle=DEFAULT_IDLE_TIMEOUT, total=DEFAULT_TOTAL_TIMEOUT, send=DEFAULT_SEND_TIMEOUT):
        self.path = path
        self.idle = idle
        self.total = total
        self.send = send
        self.slots = threading.BoundedSemaphore(16)
        super().__init__(("127.0.0.1", port), Pipe)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, address)
        except BaseException:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()

    def handle_error(self, request, address):
        pass


class Pipe(socketserver.BaseRequestHandler):
    def handle(self):
        server = self.server
        deadline = time.monotonic() + server.total if server.total else None

        def budget(limit):
            """The timeout for the next blocking step: `limit` (0 = none) cut to what is left of the total."""
            if deadline is None:
                return limit or None
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("gateway connection exceeded its total deadline")
            return left if not limit else min(limit, left)

        # WARN: connect and every sendall must also stop at the total deadline; a peer that stops reading would
        # otherwise hold the connection for the whole send timeout.
        with socket.socket(socket.AF_UNIX) as upstream, selectors.DefaultSelector() as selector:
            upstream.settimeout(budget(server.send))
            upstream.connect(server.path)
            selector.register(self.request, selectors.EVENT_READ, upstream)
            selector.register(upstream, selectors.EVENT_READ, self.request)
            open_directions = 2
            while open_directions:
                ready = selector.select(timeout=budget(server.idle))
                if not ready:
                    return
                for key, _ in ready:
                    key.fileobj.settimeout(budget(server.send))
                    data = key.fileobj.recv(65536)
                    if data:
                        key.data.settimeout(budget(server.send))
                        key.data.sendall(data)
                        continue
                    # WARN: EOF closes one direction only; the peer still reads the reply (TCP half-close).
                    selector.unregister(key.fileobj)
                    open_directions -= 1
                    try:
                        key.data.shutdown(socket.SHUT_WR)
                    except OSError:
                        return


def run(path, port, command, idle=DEFAULT_IDLE_TIMEOUT, total=DEFAULT_TOTAL_TIMEOUT, send=DEFAULT_SEND_TIMEOUT):
    with socket.socket(socket.AF_UNIX) as probe:
        probe.settimeout(3)
        probe.connect(path)
    with Relay(path, port, idle, total, send) as relay:
        thread = threading.Thread(target=relay.serve_forever, daemon=True)
        thread.start()
        try:
            return subprocess.call(command)
        finally:
            relay.shutdown()


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="action", required=True)
    check = sub.add_parser("validate")
    check.add_argument("--socket", required=True)
    check.add_argument("--project", required=True)
    check.add_argument("--home", required=True)
    launch = sub.add_parser("run")
    launch.add_argument("--socket", required=True)
    launch.add_argument("--port", type=int, default=18080)
    launch.add_argument("--idle-timeout", default=os.environ.get("SILOAI_GATEWAY_IDLE_TIMEOUT", DEFAULT_IDLE_TIMEOUT))
    launch.add_argument("--total-timeout", default=os.environ.get("SILOAI_GATEWAY_TOTAL_TIMEOUT", DEFAULT_TOTAL_TIMEOUT))
    launch.add_argument("--send-timeout", default=os.environ.get("SILOAI_GATEWAY_SEND_TIMEOUT", DEFAULT_SEND_TIMEOUT))
    launch.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if args.action == "validate":
        validate_socket(args.socket, args.project, args.home)
        return 0
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        raise ValueError("missing workload command")
    return run(args.socket, args.port, command,
               _timeout(args.idle_timeout, "gateway idle timeout"),
               _timeout(args.total_timeout, "gateway total timeout"),
               _timeout(args.send_timeout, "gateway send timeout"))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError):
        print("siloai: gateway transport unavailable", file=sys.stderr)
        sys.exit(2)
