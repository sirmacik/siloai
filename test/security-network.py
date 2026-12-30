import contextlib
import os
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import tempfile
import unittest

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'lib'))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import core_cli as data_policy
import core_cli as state_store

import transport

from network_fixture import gateway
LIVE='--live' in sys.argv
if LIVE:sys.argv.remove('--live')


class NetworkTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='silo-net-')
        self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name)
        self.home=self.root/'home';self.home.mkdir()
        self.project=self.root/'project';self.project.mkdir()
        self.config=self.root/'policy'
        self.config.write_text('[defaults]\ndata_profile="scoped"\ndata_harden=true\ndata_network="none"\n')
        self.config.chmod(0o600)
        self.env={'HOME':str(self.home),'PATH':'/usr/bin:/bin','SILOAI_CONFIG':str(self.config),
                  'SILOAI_RUNTIME':'podman','SILOAI_DRYRUN':'1',
                  'SILOAI_IMAGE':'siloai-custom-security-20260912:local'}
        plan=data_policy.resolve(home=self.home,project=self.project,agent='python3')
        state_store.prepare(plan['state_home'],plan['config_root'])

    def test_capability_and_invalid_combinations(self):
        args=dict(home=self.home,project=self.project,agent='python3')
        with self.assertRaises(ValueError):data_policy.resolve(**args,network='none')
        with self.assertRaises(ValueError):data_policy.resolve(**args,harden=True,network='gateway')
        plan=data_policy.resolve(**args,harden=True,network='none')
        self.assertIn('enforced-egress',plan['capabilities'])
        self.assertNotEqual(plan['fingerprint'],data_policy.resolve(**args,harden=True)['fingerprint'])
        result=subprocess.run([str(ROOT/'run.sh'),'python3','-c','pass'],cwd=self.project,env=self.env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        self.assertIn('--network=none',shlex.split(result.stdout))

    @unittest.skipUnless(LIVE,'requires local sockets and Podman')
    def test_socket_boundary_and_live_routes(self):
        with gateway(self.root/'gateway') as path, socket.socket() as listener:
            listener.bind(('0.0.0.0',0));listener.listen()
            port=listener.getsockname()[1]
            transport.validate_socket(str(path),self.project,self.home)
            with self.assertRaises(ValueError):transport.validate_socket(str(path),self.root,self.home)
            path.chmod(0o666)
            with self.assertRaises(ValueError):transport.validate_socket(str(path),self.project,self.home)
            path.chmod(0o600)
            for mode in ('none','gateway'):
                env={**self.env,'SILOAI_DATA_NETWORK':mode}
                if mode=='gateway':env['SILOAI_GATEWAY_SOCKET']=str(path)
                script='exec('+repr((ROOT/'test/fixtures/egress_probe.py').read_text())+')'
                result=subprocess.run([str(ROOT/'run.sh'),'python3','-c',script,mode,str(port),'container'],cwd=self.project,env=env,capture_output=True,text=True)
                self.assertEqual(result.returncode,0,result.stderr)
                args=shlex.split(result.stdout);args[2:2]=['--pull=never']
                result=subprocess.run(args,capture_output=True,text=True,timeout=30)
                self.assertEqual(result.returncode,0,result.stderr)
                self.assertIn('EGRESS_PASS',result.stdout)
            listener.settimeout(.1)
            with self.assertRaises(TimeoutError):listener.accept()

    @unittest.skipUnless(LIVE,'requires local sockets and Podman')
    def test_gateway_loss_does_not_launch_or_fallback(self):
        with gateway(self.root/'gateway') as path:
            env={**self.env,'SILOAI_DATA_NETWORK':'gateway','SILOAI_GATEWAY_SOCKET':str(path)}
            planned=subprocess.run([str(ROOT/'run.sh'),'python3','-c',"print('MUST_NOT_RUN')"],cwd=self.project,env=env,capture_output=True,text=True)
            self.assertEqual(planned.returncode,0,planned.stderr)
            args=shlex.split(planned.stdout);args[2:2]=['--pull=never']
        result=subprocess.run(args,capture_output=True,text=True,timeout=20)
        self.assertNotEqual(result.returncode,0)
        self.assertNotIn('MUST_NOT_RUN',result.stdout)
        self.assertIn('gateway transport unavailable',result.stderr)


class RelayTests(unittest.TestCase):
    """A-F2/N3: the gateway relay outlives slow replies and keeps the reverse direction open on half-close."""
    def serve(self,reply_delay,**limits):
        temp=tempfile.TemporaryDirectory(prefix='silo-relay-');self.addCleanup(temp.cleanup)
        path=str(Path(temp.name)/'gw.sock')
        listener=socket.socket(socket.AF_UNIX);listener.bind(path);listener.listen();self.addCleanup(listener.close)
        def upstream():
            conn,_=listener.accept()
            with conn:
                request=b''
                while chunk:=conn.recv(4096):request+=chunk
                import time;time.sleep(reply_delay)
                conn.sendall(b'REPLY:'+request)
        import threading
        threading.Thread(target=upstream,daemon=True).start()
        relay=transport.Relay(path,0,**limits);self.addCleanup(relay.server_close)
        threading.Thread(target=relay.serve_forever,daemon=True).start();self.addCleanup(relay.shutdown)
        return relay.server_address[1]

    def exchange(self,port):
        with socket.create_connection(('127.0.0.1',port),timeout=10) as client:
            client.sendall(b'ping');client.shutdown(socket.SHUT_WR)
            data=b''
            while chunk:=client.recv(4096):data+=chunk
            return data

    def test_half_close_keeps_reply_direction(self):
        self.assertEqual(self.exchange(self.serve(0)),b'REPLY:ping')

    def test_reply_slower_than_old_idle_limit_is_delivered(self):
        self.assertEqual(self.exchange(self.serve(1.5,idle=3)),b'REPLY:ping')
        self.assertEqual(self.exchange(self.serve(1.5,idle=0.5)),b'')

    def test_total_deadline_bounds_a_write_to_a_peer_that_stops_reading(self):
        """A-F2 round 2: with total=1 a blocked sendall ends at the total deadline, not the 120 s send timeout."""
        import threading,time
        temp=tempfile.TemporaryDirectory(prefix='silo-relay-');self.addCleanup(temp.cleanup)
        path=str(Path(temp.name)/'gw.sock')
        listener=socket.socket(socket.AF_UNIX);listener.bind(path);listener.listen();self.addCleanup(listener.close)
        held=[]
        threading.Thread(target=lambda:held.append(listener.accept()[0]),daemon=True).start()
        self.addCleanup(lambda:[c.close() for c in held])
        relay=transport.Relay(path,0,idle=60,total=1,send=120);self.addCleanup(relay.server_close)
        threading.Thread(target=relay.serve_forever,daemon=True).start();self.addCleanup(relay.shutdown)
        client=socket.create_connection(('127.0.0.1',relay.server_address[1]),timeout=15);self.addCleanup(client.close)
        started=time.monotonic();outcome=[]
        def flood():
            try:
                while time.monotonic()-started<15:client.sendall(b'x'*65536)
                outcome.append('still open')
            except OSError:
                outcome.append('closed')
        writer=threading.Thread(target=flood,daemon=True);writer.start();writer.join(20)
        self.assertEqual(outcome,['closed'])
        self.assertLess(time.monotonic()-started,6)

    def test_timeouts_are_configurable_and_validated(self):
        self.assertGreaterEqual(transport.DEFAULT_IDLE_TIMEOUT,300)
        self.assertEqual(transport._timeout('0','x'),0)
        for bad in ('-1','nan','inf','x'):
            with self.assertRaises(ValueError):transport._timeout(bad,'x')
        env={'HOME':'/nonexistent','PATH':'/usr/bin:/bin','SILOAI_GATEWAY_IDLE_TIMEOUT':'abc'}
        result=subprocess.run([sys.executable,str(ROOT/'lib/transport.py'),'run','--socket','/nonexistent.sock','--','true'],env=env,capture_output=True,text=True)
        self.assertEqual(result.returncode,2)


class WorkspaceFlakeIgnoredTests(unittest.TestCase):
    """adr-012: a workspace flake.nix mounts no /nix store and changes no env, mount or network flag."""
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory(prefix='silo-flake-net-')
        self.addCleanup(self.temp.cleanup)
        self.root=Path(self.temp.name).resolve()
        self.home=self.root/'home';self.home.mkdir()
        self.config=self.root/'config.toml';self.config.write_text('');self.config.chmod(0o600)

    def argv(self,flake,variant):
        tree=self.root/(('flake-' if flake else 'plain-')+variant);(tree/'.silo').mkdir(parents=True);(tree/'w').mkdir()
        conf=tree/'.silo/silo.yaml'
        conf.write_text('version: 1\nworkspace: cwd\nvariants:\n  ci: {home: none, harden: true, network: none, snapshot: false}\n')
        conf.chmod(0o600)
        if flake:(tree/'w/flake.nix').write_text('{ outputs = _: {}; }\n')
        env={'HOME':str(self.home),'PATH':'/usr/bin:/bin','SILOAI_CONFIG':str(self.config),'SILOAI_RUNTIME':'podman',
             'SILOAI_DRYRUN':'1','SILOAI_IMAGE':'siloai-debian:latest','SILOAI_VARIANT':variant}
        result=subprocess.run([str(ROOT/'run.sh'),'claude'],cwd=tree/'w',env=env,capture_output=True,text=True)
        self.assertEqual(result.returncode,0,result.stderr)
        return tree,shlex.split(result.stdout)

    def test_flake_changes_nothing(self):
        for variant in ('default','ci'):
            tree,args=self.argv(True,variant)
            plain_tree,plain=self.argv(False,variant)
            self.assertFalse([a for a in args if a=='/nix' or ':/nix' in a or a.startswith('/nix/')],args)
            self.assertNotIn('silo-nix-env',' '.join(args))
            self.assertEqual([a.replace(str(tree),'@T@') for a in args],[a.replace(str(plain_tree),'@T@') for a in plain])
            if variant=='ci':
                self.assertEqual([a for a in args if a.startswith('--network')],['--network=none'])


if __name__=='__main__':unittest.main()
