"""Print test-owned build evidence without following links or reading workspace files."""
import os
from pathlib import Path
import stat
import sys


def contents(path):
    print('--- %s ---' % path)
    try:
        if not stat.S_ISREG(path.lstat().st_mode):
            print('(not a regular file)')
            return
        print(path.read_text(errors='replace'))
    except OSError as error:
        print('(%s)' % error)


def listing(path):
    print('--- listing %s ---' % path)
    if not path.exists():
        print('(absent)')
        return
    for root, dirs, files in os.walk(str(path), followlinks=False):
        for name in sorted(dirs + files):
            item = Path(root) / name
            try:
                info = item.lstat()
                print('%s %s %s%s' % (stat.filemode(info.st_mode), info.st_size, item,
                      ' -> ' + os.readlink(str(item)) if item.is_symlink() else ''))
            except OSError as error:
                print('%s: %s' % (item, error))


print('=== Gemini failure evidence ===')
evidence = Path(sys.argv[2])
homes = set()
for build in sorted(evidence.glob('build.*')):
    for name in ('args', 'stdout-stderr', 'stdout', 'stderr'):
        if (build / name).exists():
            contents(build / name)
    try:
        home = (build / 'home').read_text().strip()
        if home:
            homes.add(home)
    except OSError:
        pass
# Some tests run export directly; their homes are also under registered test dirs.
try:
    temps = Path(sys.argv[1]).read_text().splitlines()
except OSError:
    temps = []
for temp in temps:
    for root, dirs, files in os.walk(temp, followlinks=False):
        if 'runs' in dirs:
            homes.add(root)
        dirs[:] = [d for d in dirs if d not in ('runs', 'retained', '.git')]
for home in sorted(homes):
    for name in ('runs', 'retained'):
        listing(Path(home) / name)
    runs = Path(home) / 'runs'
    for run in sorted(runs.glob('*')):
        if run.is_symlink() or not run.is_dir():
            continue
        for name in ('result.md', 'manifest.json', 'agy.stderr', 'retained-at'):
            contents(run / name)
    for note in sorted((Path(home) / 'retained').glob('*.why')):
        contents(note)
print('=== End Gemini failure evidence ===')
