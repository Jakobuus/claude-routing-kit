#!/bin/bash
# Missing Gemini roles behave like unavailable models, without availability notices.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
T=$(mktmp)
python3 - "$ROOT" "$T" <<'PY'
import copy, json, os, pathlib, shutil, subprocess, sys
root, tmp = map(pathlib.Path, sys.argv[1:])
plugin = root/'plugins/routing-kit'
env = dict(os.environ, ROUTING_KIT_HOME=str(tmp/'kit'), CODEX_HOME=str(tmp/'codex'),
           HOME=str(tmp/'home'), ROUTING_KIT_TIDY='off')
cache = tmp/'kit/cache'
cache.mkdir(parents=True)
# Offered Gemini models after Argon's retirement; no dependency on host caches.
(cache/'agy-models.txt').write_text('gemini-4-hydrogen-high\ngemini-4-hydrogen-medium\ngemini-4-hydrogen-low\n')
failures = []
checks = 0
def check(ok, name, detail=''):
    global checks
    checks += 1
    if not ok:
        failures.append(name)
        print('FAIL:', name, detail)
def run(args):
    return subprocess.run(list(map(str, args)), env=env, text=True, capture_output=True)
# This catches reintroducing a retired model in the shipped routing data.
result = run([sys.executable, plugin/'bin/kit-models-validate', plugin/'rules/models.json'])
check(result.returncode == 0, 'shipped models validate against offered Gemini list', result.stderr)
fixture = json.loads((root/'tests/fixtures/routing-table/models.json').read_text())
missing = copy.deepcopy(fixture)
for role in ('strong', 'build', 'long_read'):
    del missing['gemini'][role]
missing_file = tmp/'missing.json'
missing_file.write_text(json.dumps(missing))
# Validate each omission separately too; other providers' required roles stay required.
validator = tmp/'validator'
validator.mkdir()
shutil.copyfile(plugin/'bin/kit-models-validate', validator/'kit-models-validate')
available = validator/'kit-models-available'
available.write_text('#!/bin/sh\nexit 4\n')
available.chmod(0o755)
for roles in (('strong',), ('build',), ('long_read',), ('strong', 'build', 'long_read')):
    data = copy.deepcopy(fixture)
    for role in roles:
        del data['gemini'][role]
    path = tmp/'validate.json'
    path.write_text(json.dumps(data))
    result = run([sys.executable, validator/'kit-models-validate', path])
    check(result.returncode == 0, 'validator accepts missing '+','.join(roles), result.stderr)
full_file = root/'tests/fixtures/routing-table/models.json'
profile_file = tmp/'kit/profile.json'
for main in ('claude', 'codex', 'gemini'):
    profile_file.write_text(json.dumps(dict(version=1, main_agent=main, claude_plan='max5',
        codex='plus', gemini='pro', jules=False, kimi=False, glm=False, paseo=False)))
    full = run([plugin/'bin/kit-routing-table', '--models', full_file])
    absent = run([plugin/'bin/kit-routing-table', '--models', missing_file])
    check(full.returncode == 0, main+' unavailable fixture renders', full.stderr)
    check(absent.returncode == 0, main+' missing roles render', absent.stderr)
    without_notes = '\n'.join(line for line in full.stdout.splitlines() if not line.startswith('Note:')).strip()
    check(absent.stdout.strip() == without_notes, main+' missing roles match unavailable roles', absent.stdout)
    check('not offered' not in absent.stdout, main+' missing roles have no notice')
# Unknown availability must still omit absent roles quietly.
(cache/'agy-models.txt').unlink()
result = run([plugin/'bin/kit-routing-table', '--models', missing_file])
check(result.returncode == 0 and 'not offered' not in result.stdout and 'null' not in result.stdout,
      'missing roles with unknown model list render quietly', result.stderr)
# Exercise downstream consumers with the same missing-role data and real commands.
copy_plugin = tmp/'plugin'
shutil.copytree(plugin, copy_plugin)
(copy_plugin/'rules/models.json').write_text(json.dumps(missing))
(cache/'agy-models.txt').write_text('gemini-4-hydrogen-high\ngemini-4-hydrogen-medium\ngemini-4-hydrogen-low\n')
stubs = tmp/'bin'
stubs.mkdir()
for cli in ('claude', 'codex', 'agy', 'paseo', 'jules'):
    path = stubs/cli
    path.write_text('#!/bin/sh\nexit 4\n')
    path.chmod(0o755)
env['PATH'] = str(stubs)+os.pathsep+os.environ['PATH']
env['CLAUDE_PLUGIN_ROOT'] = str(copy_plugin)
env['KIT_GUIDE_TODAY'] = missing['checked']
# Prevent the hook's asynchronous refresh: the list is already known.
(cache/'agy-refresh.stamp').touch()
result = run([copy_plugin/'hooks/session-start'])
check(result.returncode == 0 and '## Your routing table' in result.stdout
      and 'not offered' not in result.stdout and 'rules did not load' not in result.stdout,
      'session start loads missing roles without a notice', result.stdout+result.stderr)
result = run([copy_plugin/'bin/kit-doctor', '--setup', '--json', '--repos-root', tmp/'repos'])
rows = json.loads(result.stdout)
check(any(row['check'] == 'models gemini' and row['status'] == 'ok' for row in rows),
      'doctor accepts remaining Gemini models', result.stdout)
profile = json.loads(profile_file.read_text())
profile['main_agent'] = 'claude'
profile_file.write_text(json.dumps(profile))
import time
now = int(time.time())
(tmp/'kit/claude-limits.json').write_text(json.dumps(dict(sampled=now,
    five_hour=dict(used_percentage=10, resets_at=now+9000),
    seven_day=dict(used_percentage=10, resets_at=now+302400))))
result = run([copy_plugin/'bin/kit-quota', '--pick', 'Features, fixes, tests'])
check(result.returncode == 0 and result.stdout.strip() == 'sonnet',
      'quota picker uses the remaining build lane', result.stdout+result.stderr)
sys.path.insert(0, str(plugin/'lib'))
import route
try:
    check(route.model_for('gemini', 'Unlisted model', missing) is None,
          'media routing omits a missing build role')
except KeyError as exc:
    check(False, 'media routing omits a missing build role', str(exc))
print('PASS %d / FAIL %d' % (checks-len(failures), len(failures)))
sys.exit(bool(failures))
PY
