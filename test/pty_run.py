#!/usr/bin/env python3
"""Run a command on a pseudo-terminal (stdin, stdout and stderr) and answer its prompts.

usage: pty_run.py [--cwd DIR] [--timeout SECONDS] [--expect TEXT --send LINE]... -- COMMAND [ARG...]

Each --expect/--send pair is handled in order: once TEXT has appeared in the output since the previous
answer, LINE plus a newline is written. --eof after the pairs closes the input once they are answered.
Prints the combined output without carriage returns and exits with the command's status (124 on timeout).
"""
import argparse
import os
import pty
import select
import signal
import subprocess
import sys
import time


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cwd")
    parser.add_argument("--timeout", type=float, default=30.0)
    parser.add_argument("--expect", action="append", default=[])
    parser.add_argument("--send", action="append", default=[])
    parser.add_argument("--eof", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command or len(args.expect) != len(args.send):
        parser.error("need a command and matching --expect/--send pairs")

    master, slave = pty.openpty()
    proc = subprocess.Popen(command, cwd=args.cwd, stdin=slave, stdout=slave, stderr=slave,
                            close_fds=True, start_new_session=True)
    os.close(slave)
    steps = list(zip(args.expect, args.send))
    buf, mark = b"", 0
    deadline = time.monotonic() + args.timeout
    timed_out = False
    if not steps and args.eof:
        os.write(master, b"\x04")
    while True:
        while steps and steps[0][0].encode() in buf[mark:]:
            mark = buf.index(steps[0][0].encode(), mark) + len(steps[0][0].encode())
            os.write(master, steps.pop(0)[1].encode() + b"\n")
            if not steps and args.eof:
                os.write(master, b"\x04")
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            break
        ready, _, _ = select.select([master], [], [], min(remaining, 0.2))
        if not ready:
            if proc.poll() is not None:
                break
            continue
        try:
            chunk = os.read(master, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    if not timed_out:
        # WHY: a child that closed its terminal descriptors (EOF/EIO above) may still be running.
        try:
            proc.wait(timeout=max(0.0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            timed_out = True
    if timed_out:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    rc = proc.wait()
    os.close(master)
    sys.stdout.write(buf.decode("utf-8", errors="replace").replace("\r", ""))
    sys.exit(124 if timed_out else rc)


if __name__ == "__main__":
    main()
