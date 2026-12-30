"""Invoke the host CLI from Python integration fixtures."""
import json
import subprocess
from pathlib import Path

CORE = Path(__file__).resolve().parents[1] / "dist/silo-core"


class CoreError(ValueError, OSError):
    pass


def call(helper, *args, data=None, **options):
    argv = [CORE, helper, *map(str, args)]
    for key, value in options.items():
        if value is None:
            continue
        if key in {"env_names", "required"} and not isinstance(value, str):
            value = " ".join(value)
        if isinstance(value, bool):
            value = str(value).lower()
        argv += ["--" + key.replace("_", "-"), str(value)]
    result = subprocess.run(argv, input=data, capture_output=True)
    if result.returncode:
        raise CoreError(result.stderr.decode(errors="replace").strip())
    return result.stdout


def resolve(**options):
    return json.loads(call("data_policy", **options))


def project_plan(start, home, **options):
    return json.loads(call("project_home", "plan", start=start, home=home, **options))


def prepare(home, config, runtime="podman"):
    return call("state_store", "prepare", home=home, config=config, runtime=runtime).decode().splitlines()


def runtime_directory(home, project):
    return call("state_store", "runtime-dir", home=home, project=project).decode().strip()


def snapshot(home, config, destination):
    call("state_store", "snapshot", home=home, config=config, destination=destination)


def import_config(home, config, source, target):
    call("state_store", "import", home=home, config=config, source=source, target=target)


def create_workspace(project, destination, exclude=()):
    flags = [value for rule in exclude for value in ("--exclude", rule)]
    return json.loads(call("workspace", "create", *flags, project=project, destination=destination))


def import_workspace(snapshot, guest, project, destination):
    return json.loads(call("workspace", "import", snapshot=snapshot, guest=guest, project=project,
                           destination=destination))
