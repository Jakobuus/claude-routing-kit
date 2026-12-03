#!/bin/bash
# Catch cycles (including function-local imports) and reversed lifecycle dependencies.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
python3 -I -B - "$ROOT/plugins/routing-kit/lib" <<'PY'
import ast
import pathlib
import os
import subprocess
import sys

lib = pathlib.Path(sys.argv[1])
order = 'safe_fs in_use hardened_git workspace_copy tidy_policy workspace_files quarantine retained settle tidy'.split()
files = {p.stem: p for p in lib.glob('*.py')}
errors, graph = [], {}
for name in order:
    if name not in files:
        errors.append('missing module: ' + name)
for name, path in sorted(files.items()):
    edges = set()
    for node in ast.walk(ast.parse(path.read_text(), filename=str(path))):
        imports = ([a.name for a in node.names] if isinstance(node, ast.Import) else
                   [node.module or ''] if isinstance(node, ast.ImportFrom) else [])
        for target in imports:
            target = target.split('.')[0]
            if target in files:
                edges.add(target)
                if name in order and (target not in order or order.index(target) >= order.index(name)):
                    errors.append('%s:%d imports later module %s' % (path.name, node.lineno, target))
                if ((name == 'scratch' and target not in ('safe_fs', 'in_use', 'hardened_git')) or
                    (name == 'quarantine' and target != 'safe_fs') or name in ('in_use', 'hardened_git', 'workspace_copy')):
                    errors.append('%s:%d imports forbidden kit module %s' % (path.name, node.lineno, target))
    graph[name] = edges
    # Fresh interpreters; CLI-only files take their read-only error exits, with no owner profile.
    result = subprocess.run([sys.executable, '-I', '-B', '-c',
                             "import sys; lib, name = sys.argv[1:]; sys.path.insert(0, lib); "
                             "sys.argv = [name] + ({'quota_pick': [lib + '/../bin', '__import_check__'], "
                             "'quota_resets': ['/dev/null']}.get(name, [])); "
                             "exec('try: __import__(name)\\nexcept SystemExit as e: assert name in "
                             "{\"quota_pick\": 2, \"quota_resets\": 1, \"run_governor\": 2} and "
                             "e.code == {\"quota_pick\": 2, \"quota_resets\": 1, \"run_governor\": 2}[name]')",
                             str(lib), name], capture_output=True, text=True,
                            env=dict(os.environ, ROUTING_KIT_HOME='/dev/null'))
    if result.returncode:
        errors.append('isolated import %s failed: %s' % (name, result.stderr.strip()))

visited = set()
def visit(name, trail):
    if name in trail:
        errors.append('import cycle: ' + ' -> '.join(trail + [name]))
    elif name not in visited:
        for target in sorted(graph[name]):
            visit(target, trail + [name])
        visited.add(name)
for name in sorted(graph):
    visit(name, [])
for error in errors:
    print('FAIL: ' + error, file=sys.stderr)
print('PASS %d / FAIL %d' % (len(files) if not errors else 0, len(errors)))
sys.exit(bool(errors))
PY
