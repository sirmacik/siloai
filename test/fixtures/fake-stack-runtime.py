#!/usr/bin/env python3
"""Fake podman for test/46-stacks.sh (ticket-145): an image store with IDs and labels, `build` from the last FROM
of the -f file, `image inspect --format`, `tag`, `rmi` and the os-release read of `silo build`. Never runs a
container.

State lives in $FAKE_RT_STATE:
  images.json   {name: {"id": ..., "labels": {...}}}; names without a registry prefix
  calls         one line per invocation: the argv after podman's global --default-mounts-file
  globals       one line per invocation that passed that global flag: the flag and the subcommand
  builds        one line per build: the -t tag
  froms         one line per build: the -t tag and the image its final stage was built FROM
The label fake.os-release-id sets the os-release ID an image reports (default: its io.siloai.distro label).
"""
import hashlib
import json
import os
import re
import sys

STATE = os.environ["FAKE_RT_STATE"]
STORE = os.path.join(STATE, "images.json")
args = sys.argv[1:]


def load():
    try:
        with open(STORE) as stream:
            return json.load(stream)
    except FileNotFoundError:
        return {}


def save(images):
    with open(STORE, "w") as stream:
        json.dump(images, stream, indent=1, sort_keys=True)


def name(image):
    image = image.removeprefix("localhost/")
    return image if ":" in image.rsplit("/", 1)[-1] else image + ":latest"


def append(file, text):
    with open(os.path.join(STATE, file), "a") as stream:
        stream.write(text + "\n")


if args[:1] == ["--default-mounts-file=/dev/null"]:
    args = args[1:]
    append("globals", f"--default-mounts-file=/dev/null {args[0] if args else ''}")
append("calls", " ".join(args))
images = load()

if args[:2] == ["image", "inspect"]:
    fmt, image = args[args.index("--format") + 1], args[-1]
    found = images.get(name(image))
    if not found:
        print(f"Error: {image}: image not known", file=sys.stderr)
        sys.exit(125)
    out = fmt.replace("{{.Id}}", found["id"])
    out = re.sub(r'\{\{index \.Config\.Labels "([^"]+)"\}\}',
                 lambda m: found["labels"].get(m.group(1), "<no value>"), out)
    print(out)
elif args[:1] == ["build"]:
    rest, build_args, labels, tag, file = args[1:-1], {}, {}, None, None
    i = 0
    while i < len(rest):
        flag = rest[i]
        if flag in ("-f", "-t", "--build-arg", "--label", "--builder"):
            value = rest[i + 1]
            i += 2
            if flag == "-f":
                file = value
            elif flag == "-t":
                tag = value
            elif flag == "--build-arg":
                key, _, val = value.partition("=")
                build_args[key] = val
            elif flag == "--label":
                key, _, val = value.partition("=")
                labels[key] = val
        else:
            i += 1
    with open(file, "rb") as stream:
        content = stream.read()
    text = content.decode()
    defaults = dict(re.findall(r"(?m)^ARG[ \t]+([A-Za-z_]\w*)=(\S+)", text.split("FROM", 1)[0]))
    defaults.update(build_args)
    stages = {}
    for image, alias in re.findall(r"(?im)^[ \t]*FROM[ \t]+(\S+)(?:[ \t]+AS[ \t]+(\S+))?", text):
        for _ in range(3):
            image = re.sub(r"\$\{?([A-Za-z_]\w*)\}?", lambda m: defaults.get(m.group(1), ""), image)
        parent = stages.get(image.lower(), image)
        if alias:
            stages[alias.lower()] = parent
    base = images.get(name(parent))
    if not base:
        print(f"Error: {parent}: image not known", file=sys.stderr)
        sys.exit(125)
    merged = {**base["labels"], **labels}
    digest = hashlib.sha256(base["id"].encode() + content + json.dumps(merged, sort_keys=True).encode()).hexdigest()
    images[name(tag)] = {"id": digest, "labels": merged}
    save(images)
    append("builds", name(tag))
    append("froms", f"{name(tag)} {name(parent)}")
elif args[:1] == ["run"]:
    image = args[args.index("--entrypoint") + 2]
    found = images.get(name(image))
    if not found:
        sys.exit(125)
    distro = found["labels"].get("fake.os-release-id") or found["labels"].get("io.siloai.distro", "debian")
    print(f"ID={'opensuse-tumbleweed' if distro == 'tumbleweed' else distro}")
elif args[:1] == ["tag"]:
    source = images.get(name(args[1])) or next((image for image in images.values() if image["id"] == args[1]), None)
    if source is None:
        sys.exit(125)
    images[name(args[2])] = source
    save(images)
elif args[:1] == ["rmi"]:
    images.pop(name(args[-1]), None)
    save(images)
else:
    print(f"fake-stack-runtime: unsupported: {args}", file=sys.stderr)
    sys.exit(2)
