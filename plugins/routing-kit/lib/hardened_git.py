#!/usr/bin/env python3
"""Git launch policy; unreadable configuration fails closed. Python 3.9, stdlib only.
inspect checks a repo; clone_from/fetch_commit allow only a named local source; stage uses a
private index. CLI: inspect | stage. kit_git reads OPTIONS/ENV/DEFER for its bash fast path
and defers configuration that can name programs, clone/fetch and init/capability checks here.
There is no blanket deadline; callers may set one (settle bounds its copy-.git questions).
A timeout ends the whole process group.
"""
import os
import re
import signal
import subprocess
import sys
# These literal lists are also read by kit-common's measured bash fast path. Tests hold them equal.
OPTIONS = "--no-pager --no-optional-locks -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.untrackedCache=false -c core.attributesFile=/dev/null -c core.sshCommand=false -c core.askPass=false -c core.gitProxy=false -c core.alternateRefsCommand=false -c core.editor=false -c sequence.editor=false -c core.pager=false -c interactive.diffFilter= -c credential.helper= -c log.showSignature=false -c gc.auto=0 -c maintenance.auto=false -c gpg.program=false -c gpg.ssh.program=false -c gpg.ssh.defaultKeyCommand=false -c gpg.x509.program=false -c protocol.allow=never -c protocol.ext.allow=never -c protocol.fd.allow=never -c protocol.file.allow=never -c protocol.ftp.allow=never -c protocol.ftps.allow=never -c protocol.git.allow=never -c protocol.http.allow=never -c protocol.https.allow=never -c protocol.ssh.allow=never".split()
ENV = "PATH=/usr/bin:/bin HOME=/var/empty/kit-git-home-none GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_OPTIONAL_LOCKS=0 GIT_ATTR_NOSYSTEM=1 GIT_NO_LAZY_FETCH=1 GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 GIT_PROTOCOL_FROM_USER=0".split()
DEFER = "filter diff merge alias pager credential url protocol gpg include includeif extensions".split()

def _split_global_options(args):
    args = list(args); n = 0
    while n < len(args) and args[n].startswith('-') and args[n] not in ('--version', '--help'):
        n += 2 if args[n] in ('-C', '-c', '--git-dir', '--work-tree', '--namespace', '--config-env') else 1
    return args[:n], args[n:]

def _run(args, timeout, index=None, input=None, runner=None):
    env = dict(word.split('=', 1) for word in ENV)
    if index is not None:
        env['GIT_INDEX_FILE'] = os.path.abspath(index)
    argv = ['git'] + args
    try:
        if runner is not None:
            code, out, err = runner(argv, env, timeout)
            return subprocess.CompletedProcess(argv, code, out, err)
        proc = subprocess.Popen(argv, env=env, stdin=subprocess.PIPE if input is not None else subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        try:
            out, err = proc.communicate(input, timeout=timeout)
        except BaseException:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass  # The group exited at the deadline; keep the original timeout.
            proc.communicate()
            raise
        return subprocess.CompletedProcess(argv, proc.returncode, out, err)
    except (OSError, subprocess.SubprocessError) as error:
        return subprocess.CompletedProcess(argv, 4, b'', str(error).encode())

def _inspect(repo, args, timeout=None, input=None, index=None, runner=None, local=False):
    prefix, command = _split_global_options(args)
    if repo is not None:
        prefix = ['-C', os.path.abspath(repo)] + prefix
    cfg = _run(prefix + OPTIONS + ['config', '--list', '--includes', '--name-only', '-z'], timeout, runner=runner)
    if cfg.returncode:
        return cfg
    extra = []
    for record in cfg.stdout.split(b'\0'):
        key = os.fsdecode(record)
        if re.match(r'^(filter|diff|merge|alias|pager|credential|url)\.', key):
            extra += ['-c', key + '=']
            if key.startswith('filter.'):
                extra += ['-c', key.rsplit('.', 1)[0] + '.required=false']
        if re.match(r'^protocol\..+\.allow$', key):
            extra += ['-c', key + '=never']
        if re.match(r'^gpg\..+\.program$', key):
            extra += ['-c', key + '=false']
    if local:
        extra += ['-c', 'protocol.file.allow=always']
    if command and command[0] in ('diff', 'show', 'log'):
        at = command.index('--') if '--' in command else len(command)
        command[at:at] = ['--no-ext-diff', '--no-textconv']
    return _run(prefix + OPTIONS + extra + command, timeout, index, input, runner)

def inspect(repo, args, *, timeout=None, input=None, runner=None):
    """Ask an agent-writable repo; an optional runner supplies signal handling, never policy."""
    return _inspect(repo, args, timeout, input, runner=runner)

def clone_from(source, dest, *, args=(), timeout=None, runner=None):
    """Clone a named local repo, never its hooks, templates, or configured transport."""
    source = os.path.abspath(os.fspath(source).removeprefix('file://'))
    cfg = inspect(source, ['rev-parse', '--git-dir'], timeout=timeout, runner=runner)
    if cfg.returncode:
        return cfg
    return _inspect('/', ['clone'] + list(args) + ['--template=', '--no-local', '--', source,
                                                os.path.abspath(dest)], timeout, runner=runner, local=True)

def fetch_commit(source, repo, commit, *, args=(), timeout=None, runner=None):
    """Read a named local repo or bundle. COMMIT may be the explicit refspecs of a saved bundle."""
    source = os.path.abspath(os.fspath(source).removeprefix('file://'))
    if os.path.isdir(source):
        cfg = inspect(source, ['rev-parse', '--git-dir'], timeout=timeout, runner=runner)
        if cfg.returncode:
            return cfg
    refs = [commit] if isinstance(commit, str) else list(commit)
    return _inspect(repo, ['fetch', '--quiet', '--no-tags'] + list(args) + ['--', source] + refs,
                    timeout, runner=runner, local=True)

def stage(repo, index, args, *, timeout=None, input=None):
    """Stage using a private index; HOME and host configuration stay isolated."""
    return _inspect(repo, args, index=index, timeout=timeout, input=input)

def main(args):
    mode, *args = args
    # Read piped pathspecs only when requested; other calls must not consume caller input.
    input = sys.stdin.buffer.read() if '--pathspec-from-file=-' in args else None
    if mode == 'stage':
        result = stage(None, args[0], args[1:], input=input)
    else:
        prefix, command = _split_global_options(args)
        if command and command[0] == 'clone':
            result = clone_from(command[-2], command[-1], args=command[1:-2])
        elif command and command[0] == 'fetch':
            n = next((i for i in range(1, len(command)) if not command[i].startswith('-')), len(command))
            repo = os.getcwd()
            for i, word in enumerate(prefix):
                if word == '-C':
                    repo = os.path.abspath(os.path.join(repo, prefix[i + 1]))
            result = fetch_commit(command[n], repo, command[n+1:], args=command[1:n])
        else:
            result = inspect(None, args, input=input)
    sys.stdout.buffer.write(result.stdout); sys.stderr.buffer.write(result.stderr)
    return result.returncode if result.returncode >= 0 else 4


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
