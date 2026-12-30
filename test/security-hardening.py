import os
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'lib'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import core_cli as data_policy
import core_cli as state_store


LIVE='--live' in sys.argv
if LIVE:
    sys.argv.remove('--live')


class HardeningTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='siloai-hardening-')
        self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name)
        self.home=self.root/'home';self.home.mkdir()
        self.project=self.root/'project';self.project.mkdir()
        self.config=self.root/'policy'
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_harden=true\ndata_require="runtime-hardening"\n')
        self.config.chmod(0o600)
        self.env={'HOME':str(self.home),'PATH':'/usr/bin:/bin','SILOAI_CONFIG':str(self.config),
                  'SILOAI_RUNTIME':'podman','SILOAI_DRYRUN':'1',
                  'SILOAI_IMAGE':'siloai-custom-security-20260912:local'}

    def test_shared_capability_requires_enabled_control(self):
        kwargs=dict(home=self.home,project=self.project,agent='python3',required=['runtime-hardening'])
        with self.assertRaises(ValueError):
            data_policy.resolve(**kwargs)
        self.assertIn('runtime-hardening',data_policy.resolve(**kwargs,harden=True)['capabilities'])
        with self.assertRaises(ValueError):
            data_policy.resolve(**kwargs,harden=True,runtime='container')

    def test_container_flags_and_vm_seccomp(self):
        result=subprocess.run([str(ROOT/'run.sh'),'python3','-c','pass'],cwd=self.project,env=self.env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        args=shlex.split(result.stdout)
        for flag in ('--read-only','--cap-drop=ALL','--security-opt=no-new-privileges','--pids-limit=256','--memory=4g','--cpus=2'):
            self.assertIn(flag,args)
        self.assertNotIn('label=disable',args)
        result=subprocess.run([str(ROOT/'silo-vm.sh'),'python3'],cwd=self.project,env=self.env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('spawn=deny',result.stdout)
        self.assertIn('-nodefaults',result.stdout)

    def test_invalid_vm_resource_refused(self):
        result=subprocess.run([str(ROOT/'silo-vm.sh'),'python3'],cwd=self.project,
                              env={**self.env,'SILOAI_VM_MEM':'-1'},capture_output=True)
        self.assertNotEqual(result.returncode,0)

    def test_control_files_outside_workspace_and_custom_state(self):
        plan=data_policy.resolve(home=self.home,project=self.project,agent='python3',harden=True)
        control=Path(state_store.runtime_directory(plan['state_home'],self.project))
        self.assertNotIn(self.project,control.parents)
        self.assertNotIn(Path(plan['state_home']),control.parents)
        self.assertEqual(control.stat().st_mode & 0o777,0o700)
        with self.assertRaises(ValueError):
            state_store.runtime_directory(plan['state_home'],self.root)
        custom=self.root/'custom-state';custom.mkdir()
        child=custom/'other-project';child.mkdir()
        with self.assertRaises(ValueError):
            data_policy.resolve(home=self.home,project=child,agent='python3',state_root=custom)

    def test_docker_missing_controllers_refused(self):
        bindir=self.root/'bin';bindir.mkdir()
        docker=bindir/'docker'
        docker.write_text('#!/usr/bin/python3\nprint(\'{"SecurityOptions":["name=rootless"],"CgroupVersion":"2","CgroupDriver":"systemd","MemoryLimit":true,"PidsLimit":true,"CpuCfsQuota":false,"CpuCfsPeriod":true}\')\n')
        docker.chmod(0o755)
        result=subprocess.run(['bash','-c','DATA_HARDEN=true; source "$1"; siloai_hardening_check docker','_',str(ROOT/'lib/hardening.sh')],env={'PATH':str(bindir)+':/usr/bin:/bin'},capture_output=True)
        self.assertNotEqual(result.returncode,0)
        self.assertIn(b'controllers',result.stderr)

    @unittest.skipUnless(LIVE,'pass --live for local runtime enforcement')
    def test_live_kernel_limits_and_no_escalation(self):
        plan=data_policy.resolve(home=self.home,project=self.project,agent='python3',harden=True)
        state_store.prepare(plan['state_home'],plan['config_root'])
        code="""import os,pathlib,subprocess
assert os.getuid()!=0
assert 'NoNewPrivs:\\t1' in pathlib.Path('/proc/self/status').read_text()
assert subprocess.run(['sudo','-n','true'],capture_output=True).returncode != 0
for path in ['/etc/siloai-denied','/opt/siloai/denied']:
 try: pathlib.Path(path).write_text('bad')
 except OSError: pass
 else: raise AssertionError('root filesystem writable')
p=pathlib.Path('/sys/fs/cgroup')
assert (p/'pids.max').read_text().strip()=='256'
assert (p/'memory.max').read_text().strip()=='4294967296'
quota,period=map(int,(p/'cpu.max').read_text().split()); assert quota==period*2
pathlib.Path('/home/dev/allowed').write_text('ok')
pathlib.Path('allowed').write_text('ok')
"""
        code='exec('+repr(code)+')'
        planned=subprocess.run([str(ROOT/'run.sh'),'python3','-c',code],cwd=self.project,env=self.env,capture_output=True,text=True)
        self.assertEqual(planned.returncode,0,planned.stderr)
        args=shlex.split(planned.stdout);args[2:2]=['--network=none','--pull=never']
        result=subprocess.run(args,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertEqual((self.project/'allowed').read_text(),'ok')


if __name__=='__main__':
    unittest.main()
