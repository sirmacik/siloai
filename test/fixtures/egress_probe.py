import http.client
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys

mode=sys.argv[1]
if mode=='gateway':
    conn=http.client.HTTPConnection('127.0.0.1',18080,timeout=3)
    conn.request('GET','/health')
    response=conn.getresponse()
    assert response.status==200 and response.read()==b'GATEWAY_FIXTURE'
    conn.close()
    conn=http.client.HTTPConnection('127.0.0.1',18080,timeout=3)
    conn.request('GET','/not-granted')
    assert conn.getresponse().status==403
    conn.close()
for name in list(os.environ):
    if 'proxy' in name.lower():
        del os.environ[name]
for family,host in [(socket.AF_INET,'10.0.2.2'),(socket.AF_INET,'169.254.169.254'),
                    (socket.AF_INET,'192.0.2.1'),(socket.AF_INET,'192.168.1.1'),
                    (socket.AF_INET6,'fd00::2'),(socket.AF_INET6,'2001:db8::1')]:
    with socket.socket(family,socket.SOCK_STREAM) as conn:
        conn.settimeout(0.25)
        assert conn.connect_ex((host,int(sys.argv[2])))!=0,host
query=struct.pack('!HHHHHH',7,0x100,1,0,0,0)+b'\x09localhost\x00'+struct.pack('!HH',1,1)
with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as dns:
    dns.settimeout(0.5)
    try:
        dns.sendto(query,('10.0.2.3',53))
        dns.recv(4096)
    except OSError:
        pass
    else:
        raise AssertionError('QEMU DNS forward reachable')
assert subprocess.run([sys.executable,'-c',"import socket; s=socket.socket(); s.settimeout(.3); assert s.connect_ex(('10.0.2.2',"+sys.argv[2]+")) != 0"]).returncode==0
if sys.argv[3]=='container':
    assert sorted(p.name for p in Path('/sys/class/net').iterdir())==['lo']
print('EGRESS_PASS')
