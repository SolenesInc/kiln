"""tests/pace.py <kiln>: a worker that is ten times slower than its crates say is expected to be ten times slower, also after
several builds that were chosen at one moment. Builds asked at once spread over the machines. Runs a server of its own and speaks as a client and a worker to it."""
import hashlib, json, os, socket, subprocess, sys, tempfile, urllib.request

kiln = sys.argv[1]
admin = 'a' * 64
with socket.socket() as s: s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]
url = f'http://127.0.0.1:{port}'

def call(method, path, key, body=None):
    request = urllib.request.Request(url + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                     headers={'Authorization': 'Bearer ' + key, 'Content-Type': 'application/json'})
    with urllib.request.urlopen(request) as answer: return json.loads(answer.read() or b'null')

def join(name, role):
    key = hashlib.sha256(name.encode()).hexdigest()
    call('POST', '/v1/approve', admin, {'code': call('POST', '/v1/join', key, {'name': name, 'role': role})['code']})
    return key

def beat(ended=(), timed=(), of=None):
    call('POST', '/v1/worker/beat', of or worker, dict(url='http://127.0.0.1:1', image='ubuntu-24.04-x', rusts=['1.100.0'], targets=['x86_64-unknown-linux-gnu'],
         cores=16, places=4, load=0.0, free_cores=16.0, free_memory_gb=20, free_disk_gb=100, closed='', building=[], ended=list(ended), dropped=[], timed=list(timed), results=[]))

def ask(number, project=None, here=False, cores=4):
    """Asks for a build whose crates no machine has, and returns its id and how long the server expects it to compile. Several can be
    of one project."""
    crates = [dict(name=f'crate_{i}', id=f'{project or number}.0.{i}', size=1000, files='') for i in range(10)]
    turn = call('POST', '/v1/asks', client, dict(key=hashlib.sha256(str(number).encode()).hexdigest(), worktree=f'/p{number}', profile='dev', target='x86_64-unknown-linux-gnu',
         image='ubuntu-24.04', rust='1.100.0', command='cargo build', here=here, cores=cores, load=0.0, mode='debug', crates=crates, size=1000))
    if turn['state'] == 'none': return None, None
    return call('GET', '/v1/status', admin)['builds'][-1]['id'], call('GET', '/v1/log', admin)['runs'][-1]['machines'][0]['compiling']

with tempfile.TemporaryDirectory() as folder:
    server = subprocess.Popen([kiln, 'server', '--local', 'yes', '--port', str(port), '--folder', folder], env={**os.environ, 'KILN_ADMIN_TOKEN': admin}, stderr=subprocess.PIPE)
    try:
        server.stderr.readline()  # it says when it listens
        client, worker, other = join('laptop', 'client'), join('box', 'worker'), join('den', 'worker')
        beat(timed=[dict(name=f'crate_{i}', mode='debug', ms=2000) for i in range(10)])
        builds = [ask(n) for n in range(3)]
        beat(ended=[dict(build=id, kept=True, moved=False, ms=round(said * 10_000)) for id, said in builds])
        first, now = builds[0][1], ask(3)[1]
        assert 9 < now / first < 11, f'expected {first} s at first, and {now} s after three builds that took ten times as long as expected'
        beat(of=other)
        for n in range(4, 8): ask(n)
        went = [b['worker'] for b in call('GET', '/v1/status', admin)['builds']]
        assert abs(went.count('box') - went.count('den')) == 1, f'five equal builds went to {went}'
        # A fast client takes the first builds of one project itself, but not all of them.
        went = [ask(n, project='same', here=True, cores=32)[0] for n in range(10, 22)]
        assert went[0] is None and any(went), f'twelve builds of one project went to {went}, where None is the client'
        speed = call('GET', '/v1/status', admin)['workers'][0]['speed']
        assert speed == 1.0, f'the only worker has speed {speed}'
    finally:
        server.terminate(); server.wait()
