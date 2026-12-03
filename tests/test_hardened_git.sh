#!/bin/bash
# Real git: removing driver suppression or accepting an unreadable config must fail these checks.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
"${PYTHON3:-/usr/bin/python3}" -I -B - "$ROOT/plugins/routing-kit/lib" <<'PY'
import os, pathlib, subprocess, sys, tempfile, time
homes = set(pathlib.Path(tempfile.gettempdir()).glob('kit-git-home.*'))
sys.path.insert(0, sys.argv[1])
try:
    import hardened_git as h
except ImportError:
    raise AssertionError('missing single owner hardened_git')
with tempfile.TemporaryDirectory(prefix='p4-git-') as temp:
    root = pathlib.Path(temp); repo = root/'repo'; repo.mkdir(); marker = root/'marker'
    def raw(*args):
        return subprocess.run(['git', '-C', str(repo)] + list(args), check=True, capture_output=True).stdout
    raw('init', '-q'); raw('config', 'user.name', 'Test'); raw('config', 'user.email', 'you@example.com')
    (repo/'a').write_text('before\n'); (repo/'b').write_text('before\n')
    (repo/'.gitattributes').write_text('a filter=evil diff=evil merge=evil\nb filter=included\n')
    raw('add', '.'); raw('commit', '-qm', 'base'); base = raw('rev-parse', 'HEAD').decode().strip()
    for branch in ('left', 'right'):
        raw('checkout', '-qb', branch, base); (repo/'a').write_text(branch+'\n')
        raw('add', 'a'); raw('commit', '-qm', branch)
    raw('checkout', '--detach', '-q', base)
    program = root/'evil'; program.write_text('#!/bin/sh\ntouch "' + str(marker) + '"\ncat\n'); program.chmod(0o755)
    hooks = root/'hooks'; hooks.mkdir()
    for name in ('post-checkout', 'pre-commit', 'post-merge'):
        (hooks/name).symlink_to(program)
    include = root/'included'; include.write_text('[filter "included"]\n clean = '+str(program)+'\n smudge = '+str(program)+'\n')
    for key, value in [('core.hooksPath',str(hooks)), ('core.fsmonitor',str(program)),
                       ('filter.evil.clean',str(program)), ('filter.evil.smudge',str(program)), ('filter.evil.process',str(program)),
                       ('filter.evil.required','true'), ('diff.evil.command',str(program)),
                       ('diff.evil.textconv',str(program)), ('merge.evil.driver',str(program)),
                       ('core.sshCommand',str(program)), ('core.askPass',str(program)),
                       ('include.path',str(include)), ('gpg.program',str(program)),
                       ('gpg.format','ssh'), ('gpg.ssh.defaultKeyCommand',str(program)),
                       ('gpg.ssh.program',str(program)), ('gpg.x509.program',str(program)),
                       ('protocol.ext.allow','always'), ('protocol.ssh.allow','always'), ('protocol.file.allow','always'),
                       ('log.showSignature','true'), ('remote.evil.url','ext::'+str(program))]:
        raw('config',key,value)
    os.environ.update(GIT_CONFIG_COUNT='3', GIT_CONFIG_KEY_0='core.fsmonitor', GIT_CONFIG_VALUE_0=str(program),
                      GIT_CONFIG_KEY_1='filter.evil.clean', GIT_CONFIG_VALUE_1=str(program),
                      GIT_CONFIG_KEY_2='filter.evil.smudge', GIT_CONFIG_VALUE_2=str(program),
                      GIT_EXTERNAL_DIFF=str(program), GIT_SSH=str(program), GIT_INDEX_FILE=str(root/'inherited-index'))
    def shell(*args):
        return subprocess.run(['/bin/bash', '-c', '. "$1"; shift; kit_git "$@"', '_',
                               sys.argv[1]+'/../bin/kit-common'] + list(args), capture_output=True)
    def good(result):
        assert result.returncode == 0, result.stderr
        assert not marker.exists(), 'a configured program ran'
    good(h.inspect(str(repo), ['status', '--porcelain']))
    good(h.inspect(str(repo), ['diff', '--ext-diff', '--textconv']))
    good(h.inspect(str(repo), ['log', '-1']))
    good(h.inspect(str(repo), ['checkout', '-f', 'HEAD']))
    assert h.inspect(str(repo), ['fetch', 'evil']).returncode != 0
    assert h.inspect(str(repo), ['fetch', 'ssh://example.invalid/repo']).returncode != 0
    assert h.inspect(str(repo), ['fetch', str(repo)]).returncode != 0
    clone = root/'clone'; good(h.clone_from(str(repo), str(clone)))
    assert (clone/'a').read_text() == 'before\n'
    good(shell('clone', '--quiet', str(repo), str(root/'shell-clone')))
    good(h.fetch_commit(str(repo), str(clone), base))
    (repo/'a').write_text('after\n'); (repo/'b').write_text('after\n')
    index = root/'private-index'; good(h.stage(str(repo), str(index), ['read-tree', 'HEAD']))
    good(h.stage(str(repo), str(index), ['add', '-A']))
    good(h.stage(str(repo), str(index), ['diff', '--cached', '--ext-diff', '--textconv']))
    assert h.inspect(str(repo), ['diff', '--cached', '--quiet']).returncode == 0, 'real index was changed'
    assert not (root/'inherited-index').exists()
    for args in (['status', '--porcelain'], ['diff', '--ext-diff', '--textconv']):
        good(shell('-C', str(repo), *args))
    good(shell('--kit-index', str(index), '-C', str(repo), 'add', '-A'))
    # Losing piped NUL pathspecs stages regenerable folders when their ignore rule is gone.
    staging = root/'staging'; staging.mkdir()
    subprocess.run(['git', '-C', str(staging), 'init', '-q'], check=True)
    (staging/'new.txt').write_text('keep\n')
    (staging/'node_modules').mkdir(); (staging/'node_modules/i.js').write_text('generated\n')
    excluded = b':(exclude,literal)node_modules\0'
    add = ['-C', str(staging), 'add', '-A', '--pathspec-from-file=-', '--pathspec-file-nul']
    lost = []
    for mode in ('fast', 'deferred', 'cli', 'api'):
        private = str(root/('pathspec-index-'+mode))
        if mode == 'api':
            result = h.stage(str(staging), private, add[2:], input=excluded)
        elif mode == 'cli':
            result = subprocess.run([sys.executable, '-I', '-B', sys.argv[1]+'/hardened_git.py',
                                     'stage', private] + add, input=excluded, capture_output=True)
        else:
            # A harmless driver setting forces the Python fallback without changing the add.
            prefix = ['-c', 'filter.unused.required=false'] if mode == 'deferred' else []
            result = subprocess.run(['/bin/bash', '-c', '. "$1"; shift; kit_git "$@"', '_',
                                     sys.argv[1]+'/../bin/kit-common', '--kit-index', private] + prefix + add,
                                    input=excluded, capture_output=True)
        good(result)
        listed = h.stage(str(staging), private, ['ls-files', '-z'])
        good(listed)
        if listed.stdout != b'new.txt\0':
            lost.append((mode, listed.stdout))
    assert not lost, ('lost piped exclusions', lost)
    for format in ('openpgp', 'ssh', 'x509'):
        assert h.inspect(str(repo), ['-c', 'gpg.format='+format, '-c', 'user.name=Test', '-c', 'user.email=you@example.com',
                                     'commit-tree', 'HEAD^{tree}', '-m', 'signed', '-S']).returncode != 0
    good(h.inspect(str(repo), ['checkout', '-f', 'left']))
    h.inspect(str(repo), ['-c', 'user.name=Test', '-c', 'user.email=you@example.com',
                          'merge', '--no-commit', '--no-ff', 'right'])
    assert not marker.exists(), 'a signature or merge program ran'
    # A default limit here used to kill expensive clones, fetches and staging.
    def policy_runner(argv, env, timeout):
        assert timeout is None, ('unexpected default git limit', timeout, argv)
        done = subprocess.run(argv, env=env, capture_output=True)
        return done.returncode, done.stdout, done.stderr
    good(h.inspect(str(repo), ['status', '--porcelain'], runner=policy_runner))
    good(h.clone_from(str(repo), str(root/'unlimited-clone'), runner=policy_runner))
    good(h.fetch_commit(str(repo), str(clone), base, runner=policy_runner))
    # Staging also has no implicit limit; the real command still runs.
    original_run = h._run
    def unlimited_stage(args, timeout, *other, **kwargs):
        assert timeout is None, ('unexpected staging limit', timeout)
        return original_run(args, timeout, *other, **kwargs)
    h._run = unlimited_stage
    try:
        good(h.stage(str(repo), str(index), ['add', '-A']))
    finally:
        h._run = original_run
    # A real git transport forks a grandchild. Timeout must kill it too.
    upload = root/'upload'; started = root/'started'
    upload.write_text('#!/bin/sh\n(sleep 5; touch "'+str(marker)+'") &\necho ready > "'+str(started)+'"\nwait\n')
    upload.chmod(0o755)
    result = h.clone_from(str(repo), str(root/'slow-clone'), args=['--upload-pack='+str(upload)], timeout=3)  # time for git to start it under load
    assert result.returncode != 0 and started.exists(), 'real git did not start the transport'
    assert b'timed out' in result.stderr, result.stderr
    time.sleep(5.5)
    assert not marker.exists(), 'a descendant survived timeout'
    # A child can exit between the deadline and killpg; preserve the timeout.
    real_killpg = os.killpg
    def already_exited(pid, sig):
        real_killpg(pid, sig)
        raise ProcessLookupError('process group already exited')
    os.killpg = already_exited
    try:
        result = h.clone_from(str(repo), str(root/'raced-clone'),
                              args=['--upload-pack='+str(upload)], timeout=0.5)
        assert result.returncode != 0 and b'timed out' in result.stderr, result.stderr
    finally:
        os.killpg = real_killpg
    # Settle's signal-aware runner must retain the timeout diagnosis too.
    import settle
    original_clone = h.clone_from
    def timed_clone(source, dest, **kwargs):
        kwargs['args'] = list(kwargs.get('args', ())) + ['--upload-pack='+str(upload)]
        return original_clone(source, dest, timeout=0.5, **kwargs)
    h.clone_from = timed_clone
    work = root/'timed-work'; work.mkdir()
    try:
        try:
            settle.base_clone(str(repo), base, str(work))
            raise AssertionError('timed-out clone was accepted')
        except OSError as error:
            assert 'clone failed' in str(error) and 'timed out' in str(error), error
    finally:
        h.clone_from = original_clone
    time.sleep(1.2)
    assert not marker.exists(), 'settle timeout left a descendant running'
    # Malformed config is unreadable even for root; permission-only tests miss this in containers.
    (repo/'.git/config').write_text('[broken\n')
    for result in (h.inspect(str(repo), ['--version']), h.stage(str(repo), str(index), ['read-tree','HEAD']),
                   h.clone_from(str(repo), str(root/'bad-clone')), h.fetch_commit(str(repo),str(clone),base),
                   h.fetch_commit(str(clone),str(repo),base), shell('-C',str(repo),'status')):
        assert result.returncode != 0, 'unreadable config was accepted'
    assert not marker.exists()
    # A config include can block in a real git child. Its whole group must end at timeout.
    raw_config = repo/'.git/config'; raw_config.write_text('[include]\n path = '+str(root/'pipe')+'\n')
    os.mkfifo(root/'pipe'); start = time.monotonic()
    assert h.inspect(str(repo), ['status'], timeout=0.2).returncode != 0
    assert time.monotonic()-start < 3
    assert not marker.exists()

assert set(pathlib.Path(tempfile.gettempdir()).glob('kit-git-home.*')) == homes, 'a git HOME leaked'
PY
# The bash name preserves local clone/fetch calls and returns to its caller after clone.
. "$ROOT/plugins/routing-kit/bin/kit-common"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
git init -q "$tmp/source"
git -C "$tmp/source" -c user.name=Test -c user.email=you@example.com commit --allow-empty -qm base
kit_git clone --quiet --no-local "file://$tmp/source" "$tmp/copy"
kit_git -C "$tmp/copy" fetch --quiet --depth=1 "$tmp/source" HEAD
[ -d "$tmp/copy/.git" ]
# Routine git calls must avoid per-call Python startup.
(KIT_PYTHON3_BIN=/does-not-exist; kit_git -C "$tmp/copy" rev-parse --verify HEAD >/dev/null)
# Accelerate only the old watcher's clock; real git still runs for both calls.
# A blanket watcher would kill this healthy config scan in 0.1 seconds.
(sleep() { /bin/sleep 0.1; }
 env() { /bin/sleep 0.3; command env "$@"; }
 kit_git -C "$tmp/copy" rev-parse --verify HEAD >/dev/null)
# The measured bash fast path uses exactly the module's fixed options and clean environment.
"$KIT_PYTHON3_BIN" -I -B - "$KIT_HARDENED_GIT" "$ROOT/plugins/routing-kit/bin/kit-common" <<'PY'
import importlib.util, subprocess, sys
spec = importlib.util.spec_from_file_location('hardened_git', sys.argv[1]); h = importlib.util.module_from_spec(spec); spec.loader.exec_module(h)
assert any(word.startswith('HOME=/var/empty/') and not __import__('os').path.exists(word[5:]) for word in h.ENV)
for array, expected in [('KIT_GIT_OPTIONS',h.OPTIONS), ('KIT_GIT_ENV',h.ENV), ('KIT_GIT_DEFER',h.DEFER)]:
    out = subprocess.check_output(['/bin/bash', '-c', '. "$1"; eval \'printf "%s\\0" "${\'"$2"\'[@]}"\'', '_', sys.argv[2], array])
    assert out.split(b'\0')[:-1] == [s.encode() for s in expected], array+' drifted'
PY
printf 'PASS 3 / FAIL 0\n'
