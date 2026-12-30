#!/usr/bin/env python3
"""qmp_fake.py <qemu argv...> — the guest and QMP side of a stub QEMU for offline silo-vm.sh tests (ticket-130).

Plays the guest's siloai-launch-seed.service: reads the nonce from the seed disk in the argv and appends
`siloai-seed-consumed <nonce>` to the `-serial file:` console (not with VMT_NO_SEED_MARKER=1). Then serves the
`-qmp unix:PATH,...` socket in the background and exits. Every command is appended to $VMT_LOG/qmp.

VMT_QMP_STATE picks what `query-block` reports after `device_del`, in the shapes real QEMU 10.0 returns:
    gone      (default) the guest released the device: DEVICE_DELETED, and no entry is left
    empty     DEVICE_DELETED, but an empty backend is left: "device": "", the qdev path, no "inserted"
    inserted  DEVICE_DELETED, yet the seed medium is still inserted
    noack     no DEVICE_DELETED (the guest never releases it); after `drive_del` only the empty backend is left
"""
import json
import os
import socket
import sys
import tarfile

QDEV = "/machine/peripheral/seed0dev/virtio-backend"


def _entry(seed, inserted):
    block = {"device": "seed0" if inserted else "", "qdev": QDEV, "locked": False, "removable": False}
    if inserted:
        block["inserted"] = {"file": seed, "ro": True, "drv": "raw", "node-name": "#block102"}
    return block


def serve(path, log, state, seed):
    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen(1)
    server.settimeout(60)
    try:
        conn, _ = server.accept()
    except OSError:
        return
    blocks = [_entry(seed, True)]
    with conn, conn.makefile("r") as reader:
        conn.sendall(b'{"QMP": {"version": {}, "capabilities": []}}\n')
        for line in reader:
            command = json.loads(line)
            if log:
                with open(log, "a") as handle:
                    handle.write(json.dumps(command) + "\n")
            name, events = command["execute"], []
            reply = {"return": {}}
            if name == "device_del":
                if state != "noack":
                    events.append({"event": "DEVICE_DELETED", "data": {"path": QDEV}})
                    events.append({"event": "DEVICE_DELETED",
                                   "data": {"device": command["arguments"]["id"], "path": QDEV[: -len("/virtio-backend")]}})
                    blocks = {"gone": [], "empty": [_entry(seed, False)]}.get(state, blocks)
            elif name == "human-monitor-command":
                reply = {"return": ""}
                if command["arguments"]["command-line"].startswith("drive_del") and state == "noack":
                    blocks = [_entry(seed, False)]
            elif name == "query-block":
                reply = {"return": blocks}
            # WHY: QEMU sends the reply first and the event when the guest acks; tests see both orders work.
            conn.sendall(json.dumps(reply).encode() + b"\n")
            for event in events:
                conn.sendall(json.dumps(event).encode() + b"\n")


def main(argv):
    path = console = seed = None
    for flag, value in zip(argv, argv[1:]):
        if flag == "-qmp" and value.startswith("unix:"):
            path = value[len("unix:"):].split(",")[0]
        elif flag == "-serial" and value.startswith("file:"):
            console = value[len("file:"):]
        elif flag == "-drive" and "id=seed0" in value.split(","):
            seed = value.split(",")[0][len("file="):]
    if console and seed and os.environ.get("VMT_NO_SEED_MARKER") != "1":
        with tarfile.open(seed) as tar:
            nonce = tar.extractfile("nonce").read().decode()
        with open(console, "a") as handle:
            handle.write(f"siloai-seed-consumed {nonce}\n")
    if path is None or os.fork():
        return
    os.setsid()
    log = os.path.join(os.environ["VMT_LOG"], "qmp") if os.environ.get("VMT_LOG") else None
    serve(path, log, os.environ.get("VMT_QMP_STATE", "gone"), seed)
    os._exit(0)


if __name__ == "__main__":
    main(sys.argv[1:])
