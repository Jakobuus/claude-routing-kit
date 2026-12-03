#!/bin/bash
# tests/test_settle.sh -- kit-settle RECORD COPY REPO BASE: the one operation that proves a build copy's
# work is saved in the run's patch and then deletes that very copy (lib/settle.py). Everything here goes
# through the command, as kit-tidy calls it; the end of a run (run_cleanup_checked) calls the same code and
# is tested in test_cleanup_checks.sh. Where a test has to act at a precise moment inside settle it does so
# from a stand-in `lsof` or `bash` on PATH (settle looks for a process in the copy before it takes the copy
# aside and once more after; it stages the copy again through bash). The moments no program on PATH can
# reach (a kill between two steps, a mount point) are acted in by running lib/settle.py in a Python of the
# test's own with one function stood in for (settle_py, in the review 3 part).
# Every kit home is a temp dir.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
BIN="$ROOT/plugins/routing-kit/bin"
SETTLE="$BIN/kit-settle"
LSOF_REAL=$(command -v lsof 2>/dev/null)
export ROUTING_KIT_HOME=$(mktmp)/lib-home
. "$BIN/kit-common"
. "$ROOT/plugins/routing-kit/lib/export.sh"

mk_src_repo() {
  local d
  d=$(mktmp)
  git -C "$d" init -q
  git -C "$d" config user.email you@example.com
  git -C "$d" config user.name "Test User"
  echo hello > "$d/a.txt"
  printf '%s\n' '*.log' 'node_modules/' > "$d/.gitignore"
  git -C "$d" add a.txt .gitignore
  git -C "$d" commit -q -m init
  echo "$d"
}
# build NAME -- a fresh kit home (H), source repo (SRC, at BASE) and run (RUN) whose copy (WT) holds a
# finished build: a new file, a changed file, an ignored log, a dependency folder; build.patch is made.
build() {
  H=$(mktmp); export ROUTING_KIT_HOME="$H"; KIT_HOME="$H"
  SRC=$(mk_src_repo); BASE=$(git -C "$SRC" rev-parse HEAD)
  RUN=$(run_export "$SRC" "$1") || { fail "fixture $1: export"; return 1; }
  WT="$RUN/wt"
  echo new > "$WT/new.txt"; echo changed >> "$WT/a.txt"; echo notes > "$WT/debug.log"
  mkdir -p "$WT/node_modules/p"; echo js > "$WT/node_modules/p/i.js"
  patch_it
}
patch_it() { run_build_patch_fresh "$WT" "$SRC" "$BASE" 2>/dev/null || fail "fixture: build.patch"; }
# settle ARGS... -- runs kit-settle; sets out (its standard output) and rc
settle() { out=$("$SETTLE" "$@" 2>/dev/null); rc=$?; [ -z "${SETTLE_TEST_SHOW:-}" ] || echo "    [$rc] $out" >&2; }
# tree DIR -- one digest of everything in DIR: names, kinds, modes, sizes, times and file contents
tree() {
  ( cd "$1" 2>/dev/null && { find . -print0 | sort -z | test_stat_listing
    find . -type f -print0 | sort -z | xargs -0 shasum; } ) 2>&1 | shasum | cut -d' ' -f1
}
gone() { [ ! -e "$1" ] && [ ! -L "$1" ] && echo yes || echo no; }
quarantine_empty() { [ ! -e "$(dirname "$1")/.settling" ] && echo yes || echo no; }
commit_in() { git -C "$1" -c user.name=a -c user.email=a@b commit -q -m "$2"; }
# wait_sleep PID -- returns once the process PID has become `sleep` (the subshell that starts it has
# changed folder or opened its file, and exec'd), however loaded the machine is
wait_sleep() { local n=0; while [ "$(ps -o comm= -p "$1" 2>/dev/null | sed 's|.*/||')" != sleep ] && [ $n -lt 600 ]; do sleep 0.05; n=$((n + 1)); done; }

# unsaved_case NAME WHY-CONTAINS MSG -- the copy in WT was just made unsaved; settle must say so and change nothing
unsaved_case() {
  local before after
  before=$(tree "$WT")
  settle "$RUN" "$WT" "$SRC" "$BASE"
  after=$(tree "$WT")
  assert_eq 10 "$rc" "$1: exit 10"
  case "$out" in "unsaved: "*"$2"*) pass ;; *) fail "$1: one line, unsaved: ...$2... (got [$out])" ;; esac
  assert_eq 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "$1: exactly one line"
  assert_eq "$before" "$after" "$1: the copy is back where it was, byte for byte (names, modes, sizes, times, contents)"
  assert_eq "yes" "$(quarantine_empty "$WT")" "$1: nothing is left in quarantine"
  assert_eq "no" "$([ -e "$RUN/leftovers" ] || [ -e "$RUN/leftovers.txt" ] && echo yes || echo no)" "$1: no leftovers are saved for a copy that stays"
}


# Helpers used by independently run parts. No cases run when this is sourced.
orphan_source() {
  local old
  old=$(git -C "$SRC" symbolic-ref --short HEAD)
  git -C "$SRC" checkout -q --orphan replacement
  git -C "$SRC" rm -q -rf .
  echo unrelated > "$SRC/unrelated"
  git -C "$SRC" add unrelated; commit_in "$SRC" replacement
  git -C "$SRC" branch -D "$old" >/dev/null
}

squat_shim() {
  shim=$(mktmp)
  cat > "$shim/lsof" <<SHIM
#!/bin/bash
case "\$*" in */.settling/*) [ -e "$WT" ] || { mkdir "$WT" && echo precious > "$WT/keep.txt"; } ;; esac
exec "$LSOF_REAL" "\$@"
SHIM
  chmod +x "$shim/lsof"
}

start_paused() {
  local n=0
  shim=$(mktmp)
  cat > "$shim/lsof" <<SHIM
#!/bin/bash
case "\$*" in */.settling/*) echo \$\$ > "$H/paused.pid"; exec sleep 600 ;; esac
exec "$LSOF_REAL" "\$@"
SHIM
  chmod +x "$shim/lsof"
  PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" > "$H/settle.out" 2>/dev/null & spid=$!
  while [ ! -s "$H/paused.pid" ] && [ $n -lt 1200 ]; do sleep 0.05; n=$((n + 1)); done
  [ -s "$H/paused.pid" ] || fail "(fixture) settle did not reach its second look"
}

settle_py() {
  out=$(kit_python3 - "$LIBDIR" "$H" "$RUN" "$WT" "$SRC" "$BASE" "$1" 2>/dev/null <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import settle, quarantine, safe_fs
H, RUN, WT, SRC, BASE = sys.argv[2:7]
exec(sys.argv[7])
sys.exit(settle.main(['settle', H, RUN, WT, SRC, BASE]))
PY
  ); rc=$?
  [ -z "${SETTLE_TEST_SHOW:-}" ] || echo "    [$rc] $out" >&2
}

held_copy() { ls -d "$(dirname "$WT")"/.settling/"$(basename "$WT")".* 2>/dev/null | grep -v -e '\.json$' -e '\.deleting$' -e '\.proved$' | head -1; }

from_bundle() {
  got=$(mktmp); git clone -q "$SRC" "$got/c" 2>/dev/null
  git -C "$got/c" fetch -q "$1" 'refs/*:refs/copy/*' 2>/dev/null
  git -C "$got/c" fetch -q "$1" 'HEAD:refs/copy-head' 2>/dev/null
  got="$got/c"
}

build_sub() {
  H=$(mktmp); export ROUTING_KIT_HOME="$H"; KIT_HOME="$H"
  SRC=$(mk_src_repo); mkdir "$SRC/sub"
  git -C "$SRC" update-index --add --cacheinfo "160000,$(git -C "$SRC" rev-parse HEAD),sub"; commit_in "$SRC" "a submodule entry"
  BASE=$(git -C "$SRC" rev-parse HEAD)
  RUN=$(run_export "$SRC" "$1") || { fail "fixture $1: export"; return 1; }
  WT="$RUN/wt"; echo new > "$WT/new.txt"
}

lsof_case() {
  build "lsof-$1"; shim=$(mktmp); printf '#!/bin/bash\n%s\n' "$2" > "$shim/lsof"; chmod +x "$shim/lsof"; before=$(tree "$WT")
  out=$(PATH="$shim:$PATH" "$SETTLE" "$RUN" "$WT" "$SRC" "$BASE" 2>/dev/null); rc=$?
  case "$rc $out" in "4 error: lsof "*) pass ;; *) fail "lsof $1: error (got [$rc $out])" ;; esac
  assert_eq "$before yes" "$(tree "$WT") $(quarantine_empty "$WT")" "lsof $1: the copy is where it was, untouched"
  assert_eq "unknown" "$(PATH="$shim:$PATH" kit_python3 "$LIBDIR/settle.py" busy "$WT" | sed 's/:.*//')" "lsof $1: run_copy_busy's look says unknown too"
}

delete_py() {
  kit_python3 - "$LIBDIR" "$1" "$2" "${3:-}" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
import safe_fs
named = []
real_chmod = os.chmod
def chmod(path, *args, **kwargs):
    if not isinstance(path, int) and not str(path).startswith('/proc/self/fd/'):
        named.append(path)
    return real_chmod(path, *args, **kwargs)
os.chmod = chmod
exec(sys.argv[4])
fd = os.open(sys.argv[2], os.O_RDONLY)
try:
    safe_fs.delete_disposable(fd, sys.argv[3])
    print('ok named=%d' % len(named))
except OSError as error:
    print('failed named=%d: %s' % (len(named), error.strerror or error))
PY
}


LIBDIR="$ROOT/plugins/routing-kit/lib"
