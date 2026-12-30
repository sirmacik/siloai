import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import contextlib
import socket
from network_fixture import gateway


REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "lib"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import core_cli as data_policy
import core_cli as state_store




def main():
    harden = "--harden" in sys.argv
    network = "--gateway" in sys.argv
    harden = harden or network
    with tempfile.TemporaryDirectory(prefix="siloai-security-vm-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary)
        home, project = root / "home", root / "project"
        home.mkdir()
        project.mkdir()
        (home / ".codex").mkdir()
        (home / ".codex/secret").write_text("AMBIENT_DENIED")
        config = root / "policy.toml"
        config.write_text('[defaults]\ndata_profile="scoped"\ndata_env="TEST_API_KEY"\npersist="never"\n')
        if harden:
            config.write_text(config.read_text() + "data_harden=true\n")
        if network:
            service=stack.enter_context(gateway(root/'gateway'))
            listener=stack.enter_context(socket.socket())
            listener.bind(('0.0.0.0',0));listener.listen()
            config.write_text(config.read_text() + 'data_network="gateway"\ndata_gateway_socket="'+str(service)+'"\n')
        config.chmod(0o600)
        plan = data_policy.resolve(home=home, project=project, agent="python3")
        state_store.prepare(plan["state_home"], plan["config_root"])
        history = Path(plan["state_home"]) / "history"
        history.write_text("SCOPED_SEED")
        if harden:
            (home / '.ssh').mkdir()
            (home / '.ssh/config').write_text('Host *\n  ProxyCommand /bin/false\n  ControlMaster auto\n  ControlPath /nonexistent/siloai-control\n')
            (home / '.ssh/id_ed25519').write_text('SYNTHETIC_INVALID_HOST_PRIVATE_KEY')
            (Path(plan["state_home"]) / '.bashrc').write_text('sudo -n touch /etc/SILOAI_STARTUP_BYPASS\n')
        probe = """import os
from pathlib import Path
p=Path.home()
assert str(p) == '/home/dev'
assert not (p/'.codex/secret').exists()
assert (p/'history').read_text() == 'SCOPED_SEED'
assert os.getenv('TEST_API_KEY') == 'SYNTHETIC_GRANTED'
assert os.getenv('OPENAI_API_KEY') is None
assert os.getenv('GH_TOKEN') is None
(p/'history').write_text('GUEST_ONLY')
Path('guest-result').write_text('WORKSPACE_OK')
print('SCOPED_VM_PASS')
"""
        if harden:
            probe += "\nimport subprocess, resource\nassert 'NoNewPrivs:\t1' in Path('/proc/self/status').read_text()\nassert subprocess.run(['sudo','-n','true'],capture_output=True).returncode != 0\nassert resource.getrlimit(resource.RLIMIT_NPROC)[0] == 256\nassert not Path('/etc/SILOAI_STARTUP_BYPASS').exists()\nassert subprocess.run(['ssh','-F','/dev/null','-o','BatchMode=yes','-o','StrictHostKeyChecking=no','-o','UserKnownHostsFile=/dev/null','-o','ConnectTimeout=2','dev@127.0.0.1','sudo -n true'],capture_output=True).returncode != 0\nprint('HARDENED_VM_PASS')\n"
        if network:
            probe += '\nimport sys\nsys.argv='+repr(['probe','gateway',str(listener.getsockname()[1]),'vm'])+'\n'+(REPO/'test/fixtures/egress_probe.py').read_text()
        env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": str(home),
               "SILOAI_CONFIG": str(config), "SILOAI_IMAGE": "siloai-debian:latest",
               "SILOAI_DIST": str(REPO / "dist"), "SILOAI_VM_MEM": "2048", "SILOAI_VM_CPUS": "2",
               "SILOAI_VM_SHARE": "virtiofs" if harden else "9p", "LIBGUESTFS_BACKEND": "direct",
               "TEST_API_KEY": "SYNTHETIC_GRANTED", "OPENAI_API_KEY": "SYNTHETIC_DENIED",
               "GH_TOKEN": "SYNTHETIC_DENIED_GH", "SILOAI_VM_EXEC": "python3 -c " + shlex.quote(probe)}
        process = subprocess.Popen([str(REPO / "silo-vm.sh"), "python3"], cwd=project, env=env,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        try:
            output, _ = process.communicate(timeout=240)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                output, _ = process.communicate(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                output, _ = process.communicate()
            print(output)
            raise RuntimeError("VM probe timed out; owned process group stopped")
        print(output)
        if process.returncode != 0 or "SCOPED_VM_PASS" not in output:
            raise RuntimeError("VM scoped data probe failed")
        assert history.read_text() == "SCOPED_SEED"
        assert (project / "guest-result").read_text() == "WORKSPACE_OK"
        if network:
            assert 'EGRESS_PASS' in output
            listener.settimeout(.1)
            try:
                listener.accept()
            except TimeoutError:
                pass
            else:
                raise AssertionError('host listener reached')
        print(json.dumps({"result": "passed", "scope": "live VM scoped snapshot, explicit env, no ambient auth, workspace, no saveback"}))


if __name__ == "__main__":
    main()
