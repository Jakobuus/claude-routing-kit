#!/bin/bash
# tests/test_workspace_files.sh -- lib/workspace_files.py: the one place that knows which files of a
# build's copy matter. `regen-dirs` (folders staging skips), `size`, `staged-inside` and `save-leftovers`
# (the files the patch cannot hold), as commands and as an import. The repo's own files are always read
# from the base commit by git, never from a list in the run folder. Staging itself is tested in
# test_helpers.sh, settle in test_settle.sh.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
LIB="$ROOT/plugins/routing-kit/lib"
. "$ROOT/plugins/routing-kit/bin/kit-common"
WF="$LIB/workspace_files.py"

# mkrun EXPORTED... -- a run dir with an empty copy (wt) and the repo it was made from (base): a git repo
# whose one commit holds EXPORTED
mkrun() {
  local r p
  r=$(mktmp); mkdir "$r/wt" "$r/base"
  git -C "$r/base" init -q
  for p in "$@"; do mkdir -p "$r/base/$(dirname "$p")"; echo tracked > "$r/base/$p"; done
  git -C "$r/base" add -A -f
  git -C "$r/base" -c user.name=t -c user.email=t@t commit -q --allow-empty -m base
  echo "$r"
}
# names RUN [COPY] -- regen-dirs output, one folder per line (NUL turned into newline)
names() { kit_python3 "$WF" regen-dirs "${2:-$1/wt}" "$1/base" HEAD | tr '\0' '\n'; }

# --- regen-dirs: which folders, and what it never lists ------------------------------------------
r=$(mkrun a.txt)
mkdir -p "$r/wt/node_modules/p" "$r/wt/deep/__pycache__" "$r/wt/src/.venv" "$r/wt/x.egg-info" "$r/wt/plain/inner"
echo c > "$r/wt/node_modules/p/f.js"; echo a > "$r/wt/a.txt"
assert_eq "deep/__pycache__
node_modules
src/.venv
x.egg-info" "$(names "$r")" "every regenerable folder, relative to the copy, sorted"
assert_eq 4 "$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD | tr -cd '\0' | wc -c | tr -d ' ')" "four names, each ended by NUL"

r=$(mkrun a.txt)
mkdir -p "$r/wt/node_modules/node_modules/__pycache__" "$r/wt/node_modules/.cache"
assert_eq "node_modules" "$(names "$r")" "it does not descend into a folder it lists"

r=$(mkrun a.txt .cache/tracked.txt)
mkdir -p "$r/wt/.cache/sub/__pycache__" "$r/wt/.cache/node_modules"
echo t > "$r/wt/.cache/tracked.txt"
assert_eq ".cache/node_modules
.cache/sub/__pycache__" "$(names "$r")" "a folder the export names a file in is not listed, but the regenerable folders inside it are"

r=$(mkrun deep/node_modules/pkg/index.js)
mkdir -p "$r/wt/deep/node_modules/pkg" "$r/wt/deep/node_modules/other/node_modules"
assert_eq "deep/node_modules/other/node_modules" "$(names "$r")" "inside a tracked node_modules, an untracked folder is walked and the regenerable one in it is listed"

r=$(mkrun a.txt)
mkdir -p "$r/wt/.git/hooks" "$r/wt/real" "$r/elsewhere/node_modules"
ln -s "$r/elsewhere" "$r/wt/node_modules"
ln -s "$r/elsewhere" "$r/wt/venv"
mkdir -p "$r/wt/.git/node_modules"
assert_eq "" "$(names "$r")" "a link named like a regenerable folder is not a folder: not listed, not followed; the copy's own .git is never entered"
assert_eq "exit=0" "exit=$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD >/dev/null; echo $?)" "links only: still a clean exit"

r=$(mkrun a.txt)
mkdir -p "$r/wt/real/node_modules"
ln -s real "$r/wt/alias"
assert_eq "real/node_modules" "$(names "$r")" "a link to a folder inside the copy is not walked a second time"

r=$(mkrun a.txt)
mkdir -p "$r/other/node_modules" "$r/other/keep"
assert_eq "node_modules" "$(names "$r" "$r/other")" "COPY can be given: the list is relative to it"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs "$r/nope" "$r/base" HEAD >/dev/null 2>&1; echo $?)" "a COPY that is not a folder is exit 2"
ln -s other "$r/wtlink"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs "$r/wtlink" "$r/base" HEAD >/dev/null 2>&1; echo $?)" "a COPY that is a link is exit 2 (never followed)"

r=$(mkrun a.txt)
mkdir -p "$r/wt/odd
name/node_modules"
assert_eq "odd
name/node_modules" "$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD | tr -d '\0' | sed 's/$/!/' | tr -d '!')" "a name with a newline in it comes out whole"
assert_eq 1 "$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD | tr -cd '\0' | wc -c | tr -d ' ')" "and as one NUL-ended entry"

# a tracked folder whose name the volume would take for the same one (other case) is not skipped: a doubt
# means the folder is looked at in full
r=$(mkrun Node_Modules/kept.js)
mkdir -p "$r/wt/node_modules"; echo k > "$r/wt/node_modules/kept.js"
assert_eq "" "$(names "$r")" "a folder that differs only by case from one the base commit names files in is not regenerable"

# the base commit cannot be listed: exit 2, a plain message, nothing on stdout
r=$(mkrun a.txt); mkdir -p "$r/wt/node_modules"
out=$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" 0000000000000000000000000000000000000000 2>"$r/err"); code=$?
assert_eq 2 "$code" "regen-dirs: a commit that is not there is exit 2"
assert_eq "" "$out" "regen-dirs: a commit that is not there prints no folder"
assert_contains "$(cat "$r/err")" "base commit could not be listed" "regen-dirs: the message says what could not be had"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/not-a-repo" HEAD >/dev/null 2>&1; echo $?)" "regen-dirs: a repo that is not there is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" --output=/tmp/x >/dev/null 2>&1; echo $?)" "regen-dirs: a commit that looks like an option is refused"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs >/dev/null 2>&1; echo $?)" "regen-dirs without arguments is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" regen-dirs "$r" >/dev/null 2>&1; echo $?)" "regen-dirs with the old one-argument form is exit 2: there is no list in the run dir to read"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" nonsense >/dev/null 2>&1; echo $?)" "an unknown command is exit 2"
# a list in the run folder is not read: writing one there changes nothing (review 2, finding 9)
r=$(mkrun a.txt); mkdir -p "$r/wt/node_modules/p"; printf './node_modules/p/i.js\0' > "$r/export-files"
assert_eq "node_modules" "$(names "$r")" "an export-files list in the run folder is not what decides"

# A missing tree in a partial clone must not run a transport from the repo config.
r=$(mkrun a.txt); mkdir -p "$r/wt/node_modules"
mark="$r/transport-ran"
printf '#!/bin/sh\ntouch "%s"\n' "$mark" > "$r/planted"; chmod +x "$r/planted"
tree=$(git -C "$r/base" rev-parse 'HEAD^{tree}')
rm "$r/base/.git/objects/${tree:0:2}/${tree:2}"
cat >> "$r/base/.git/config" <<CFG
[extensions]
    partialClone = origin
[remote "origin"]
    url = ext::$r/planted
    promisor = true
[protocol "ext"]
    allow = always
CFG
out=$(kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD 2>"$r/err"); code=$?
assert_eq 2 "$code" "a partial clone with a missing tree cannot list base paths"
assert_eq "" "$out" "an unavailable base lists no regenerable folder"
assert_eq no "$([ -e "$mark" ] && echo yes || echo no)" "base path listing never runs a command from repo config"

# --- size: allocated KB of the copy, one pass, skipped folders left out, each inode once --------------
r=$(mkrun a.txt)
mkdir -p "$r/wt/src" "$r/wt/node_modules/a" "$r/wt/.venv" "$r/outside"
dd if=/dev/zero of="$r/wt/src/real.bin" bs=1048576 count=2 2>/dev/null
dd if=/dev/zero of="$r/outside/big.bin" bs=1048576 count=8 2>/dev/null
dd if=/dev/zero of="$r/wt/node_modules/a/big.bin" bs=1048576 count=30 2>/dev/null
ln "$r/wt/node_modules/a/big.bin" "$r/wt/.venv/big.bin"
ln -s ../outside "$r/wt/linkdir"
sk=$(mktmp)/skip; kit_python3 "$WF" regen-dirs "$r/wt" "$r/base" HEAD > "$sk"
kb=$(kit_python3 "$WF" size "$r/wt" "$sk"); code=$?
assert_eq 0 "$code" "size: exit 0"
case "$kb" in ''|*[!0-9]*) fail "size prints a number ($kb)" ;; *) pass ;; esac
[ "${kb:-0}" -ge 2048 ] && [ "${kb:-0}" -lt 2200 ] && pass || fail "size counts the 2 MB file and neither skipped folder nor the linked folder (got $kb KB)"
# a hard link twice inside the counted part is one file
ln "$r/wt/src/real.bin" "$r/wt/src/again.bin"
assert_eq "$kb" "$(kit_python3 "$WF" size "$r/wt" "$sk")" "size: two names of one inode count once"
all=$(kit_python3 "$WF" size "$r/wt" /dev/null)
[ "${all:-0}" -ge 32000 ] && pass || fail "size with nothing to skip counts the 30 MB under node_modules too (got $all KB)"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" size "$r/wt" "$sk.none" >/dev/null 2>&1; echo $?)" "size: a skip list that cannot be read is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" size "$r/nope" "$sk" >/dev/null 2>&1; echo $?)" "size: a copy that is not a folder is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" size >/dev/null 2>&1; echo $?)" "size without arguments is exit 2"
# it agrees with du on a tree with nothing to skip
r=$(mkrun a.txt)
mkdir -p "$r/wt/d1/d2"; i=0
while [ "$i" -lt 40 ]; do echo "file $i" > "$r/wt/d1/d2/f$i.txt"; i=$((i + 1)); done
dd if=/dev/zero of="$r/wt/d1/blob" bs=1048576 count=5 2>/dev/null; ln -s d1 "$r/wt/lnk"; ln -s nowhere "$r/wt/dangling"
du_kb=$(du -sk "$r/wt" | cut -f1); my_kb=$(kit_python3 "$WF" size "$r/wt" /dev/null)
diff=$((du_kb - my_kb)); [ "$diff" -lt 0 ] && diff=$((0 - diff))
echo "size vs du -sk: $my_kb vs $du_kb" >&2
[ "$diff" -le 8 ] && pass || fail "size agrees with du -sk within 8 KB on a tree with nothing skipped ($my_kb vs $du_kb)"

# --- staged-inside: staged paths that lie in a skipped folder -------------------------------------
sk=$(mktmp)/skip; printf 'node_modules\0src/.venv\0' > "$sk"
si() { printf '%b' "$1" | kit_python3 "$WF" staged-inside "$sk"; }
out=$(si 'a.txt\0src/x.py\0'); code=$?
assert_eq "0" "$code" "staged-inside: nothing inside: exit 0"
assert_eq "" "$out" "staged-inside: nothing inside: no output"
out=$(si 'a.txt\0node_modules/p/i.js\0'); code=$?
assert_eq "1" "$code" "staged-inside: a path inside a skipped folder: exit 1"
assert_eq "node_modules/p/i.js" "$out" "staged-inside: it names the path"
assert_eq "1" "$(si 'src/.venv/cfg\0' >/dev/null; echo $?)" "staged-inside: a nested skipped folder"
assert_eq "0" "$(si 'node_modules2/x\0my_node_modules/x\0' >/dev/null; echo $?)" "staged-inside: a sibling that only shares a prefix is not inside"
assert_eq "1" "$(si 'Node_Modules/p/i.js\0' >/dev/null; echo $?)" "staged-inside: case-insensitive"
dec=$(printf 'e\xcc\x81'); com=$(printf '\xc3\xa9')
printf '%s/node_modules\0' "$dec" > "$sk"
assert_eq "1" "$(printf '%s/node_modules/f.js\0' "$com" | kit_python3 "$WF" staged-inside "$sk" >/dev/null; echo $?)" "staged-inside: precomposed staged path against a decomposed skipped folder"
printf '%s/node_modules\0' "$com" > "$sk"
assert_eq "1" "$(printf '%s/node_modules/f.js\0' "$dec" | kit_python3 "$WF" staged-inside "$sk" >/dev/null; echo $?)" "staged-inside: decomposed staged path against a precomposed skipped folder"
assert_eq "exit=2" "exit=$(printf 'a\0' | kit_python3 "$WF" staged-inside "$sk/none" >/dev/null 2>&1; echo $?)" "staged-inside: an unreadable skip list is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" staged-inside >/dev/null 2>&1; echo $?)" "staged-inside without arguments is exit 2"

# Without creation time an inode can be reused after deletion. A later process
# must keep each earlier save: device/inode cannot justify replacing it.
HAS_BIRTH=$(/usr/bin/python3 -c 'import os; print(int(hasattr(os.lstat("."), "st_birthtime")))')
# --- save-leftovers --------------------------------------------------------------------------------
# SAVE RUN [COPY] -- save the leftover files of RUN's copy into its place in RUN (leftovers, leftovers-2 ...)
SAVE() { kit_python3 "$WF" save-leftovers "$1" "${2:-$1/wt}" "$1/base" HEAD; }
# listed RUN [PLACE] -- the files the listing of PLACE (default leftovers) lists, sorted, on one line
listed() { sed -n 's/^saved	[0-9]*	//p' "$1/${2:-leftovers}.txt" | sort | tr '\n' ' ' | sed 's/ $//'; }
# nothing_saved RUN -- yes when RUN holds nothing of a save: no place, no listing, no private folder
nothing_saved() { [ -z "$(ls -A "$1" | grep -i leftovers)" ] && echo yes || echo no; }
r=$(mkrun a.txt); : > "$r/build.patch"
echo a > "$r/wt/a.txt"; mkdir -p "$r/wt/logs/deep" "$r/wt/__pycache__" "$r/wt/node_modules/p"
echo one > "$r/wt/notes.log"; echo two > "$r/wt/logs/deep/run.log"; echo x > "$r/wt/__pycache__/m.pyc"; echo n > "$r/wt/node_modules/p/i.js"
: > "$r/wt/.DS_Store"
chmod 640 "$r/wt/notes.log"
out=$(SAVE "$r" 2>&1); rc=$?
assert_eq 0 "$rc" "save-leftovers: exit 0"
assert_contains "$out" "saved 2 files" "save-leftovers: says how many"
assert_eq "one" "$(cat "$r/leftovers/notes.log")" "save-leftovers: a leftover file is copied"
assert_eq "two" "$(cat "$r/leftovers/logs/deep/run.log")" "save-leftovers: with its relative path"
assert_eq "640" "$(test_mode "$r/leftovers/notes.log")" "save-leftovers: and its mode"
assert_eq "no" "$([ -e "$r/leftovers/a.txt" ] || [ -e "$r/leftovers/__pycache__" ] || [ -e "$r/leftovers/node_modules" ] || [ -e "$r/leftovers/.DS_Store" ] && echo yes || echo no)" "save-leftovers: exported and regenerable files are never saved"
assert_contains "$(cat "$r/leftovers.txt")" "2 files saved" "save-leftovers: leftovers.txt has a summary"
assert_contains "$(cat "$r/leftovers.txt")" "saved	4	notes.log" "save-leftovers: and a line per file with its size"
assert_contains "$(sed -n 2p "$r/leftovers.txt")" "copy	$r/wt	" "save-leftovers: its second line names the copy it was made from"
assert_eq "yes" "$([ -d "$r/wt" ] && [ -f "$r/wt/notes.log" ] && echo yes || echo no)" "save-leftovers: the copy is not touched"
assert_eq "saved 2 files, 0 skipped, 0 commits, in leftovers" "$(kit_python3 "$WF" leftovers-count "$r")" "leftovers-count reads back what the save listed, and where it is"
assert_eq "saved 2 files, 0 skipped, 0 commits, in leftovers" "$(kit_python3 "$WF" leftovers-count "$r" "$r/wt" 1)" "leftovers-count for the copy at a path, saved since a time"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" leftovers-count "$r" "$r/other-copy" >/dev/null 2>&1; echo $?)" "leftovers-count for a copy that has no save: exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" leftovers-count "$r" "$r/wt" "$(($(date +%s) + 600))" >/dev/null 2>&1; echo $?)" "leftovers-count for a save newer than there is: exit 2"
# a second call for the same copy makes the same save again from the copy as it is, in the same place
out=$(SAVE "$r" 2>&1); assert_eq 0 "$?" "save-leftovers: a second call after a finished save is fine"
assert_contains "$out" "saved 2 files" "save-leftovers: and reports the same"
assert_eq "one two" "$(cat "$r/leftovers/notes.log" "$r/leftovers/logs/deep/run.log" | tr '\n' ' ' | sed 's/ $//')" "save-leftovers: a complete earlier save is still complete afterwards"
assert_eq "" "$(ls -A "$r" | grep '^\.leftovers')" "save-leftovers: no private folder of the save is left behind"
if [ "$HAS_BIRTH" = 1 ]; then
  latest=leftovers; second_place=leftovers-2; third_place=leftovers-3
  assert_eq "no" "$([ -e "$r/leftovers-2" ] || [ -e "$r/leftovers-2.txt" ] && echo yes || echo no)" "save-leftovers: the same copy saved again takes no second place"
else
  latest=leftovers-3; second_place=leftovers-4; third_place=leftovers-5
  assert_eq "one" "$(cat "$r/leftovers-2/notes.log")" "without creation time: a later save gets a separate complete place"
fi
# the copy changed since the earlier save: the save follows the copy, it does not trust the old listing
echo three > "$r/wt/more.log"; rm "$r/wt/notes.log"
SAVE "$r" >/dev/null 2>&1
assert_eq "logs/deep/run.log more.log" "$(listed "$r" "$latest")" "save-leftovers: a later save of the same copy lists it as it is now"
assert_eq "no" "$([ -e "$r/$latest/notes.log" ] && echo yes || echo no)" "save-leftovers: and holds nothing the copy no longer has"

# review 3, finding 6: another copy of the same run never takes the place of an earlier copy's save
mkdir "$r/wt2"; echo a > "$r/wt2/a.txt"; echo second > "$r/wt2/second.log"
out=$(SAVE "$r" "$r/wt2" 2>&1); assert_eq 0 "$?" "a second copy of the run: saved"
assert_eq "logs/deep/run.log more.log" "$(listed "$r" "$latest")" "a second copy: the first copy's listing is as it was"
assert_eq "two three" "$(cat "$r/$latest/logs/deep/run.log" "$r/$latest/more.log" | tr '\n' ' ' | sed 's/ $//')" "a second copy: the first copy's files are as they were"
assert_eq "second" "$(cat "$r/$second_place/second.log" 2>/dev/null)" "a second copy: its files are in a place of their own"
assert_eq "second.log" "$(listed "$r" "$second_place")" "a second copy: with a listing of their own"
assert_contains "$(sed -n 2p "$r/$second_place.txt")" "copy	$r/wt2	" "a second copy: which names that copy"
assert_eq "saved 1 files, 0 skipped, 0 commits, in $second_place" "$(kit_python3 "$WF" leftovers-count "$r" "$r/wt2")" "leftovers-count for the second copy finds its place"
assert_eq "saved 2 files, 0 skipped, 0 commits, in $latest" "$(kit_python3 "$WF" leftovers-count "$r" "$r/wt")" "leftovers-count for the first copy finds the first place"
if [ "$HAS_BIRTH" = 0 ]; then
  assert_eq "one" "$(cat "$r/leftovers/notes.log")" "without creation time: the first save stays untouched after the copy changes"
fi
# a new folder under the first copy's path is another copy: it gets a third place
rm -r "$r/wt"; mkdir "$r/wt"; echo a > "$r/wt/a.txt"; echo third > "$r/wt/third.log"
SAVE "$r" >/dev/null 2>&1
assert_eq "third two" "$(cat "$r/$third_place/third.log" "$r/$latest/logs/deep/run.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "a new folder at an old copy's path is another copy: a place of its own, the old save untouched"
# saves into one record run one at a time: while the record is held, another save waits, then gives up
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo keep-me > "$r/wt/notes.log"
out=$(kit_python3 - "$LIB" "$r" <<'PYL' 2>&1
import fcntl, os, sys
sys.path.insert(0, sys.argv[1])
import workspace_files as w
r = sys.argv[2]
other = os.open(r, os.O_RDONLY)     # another save holds the record
fcntl.flock(other, fcntl.LOCK_EX)
try:
    w.save_leftovers(r, r + '/wt', w.base_paths(r + '/base', 'HEAD'), wait=0.3)
except w.Unavailable as error:
    print('refused:', error)
print(sorted(name for name in os.listdir(r) if 'leftovers' in name))
os.close(other)
print(w.save_leftovers(r, r + '/wt', w.base_paths(r + '/base', 'HEAD'), wait=0.3))
PYL
)
assert_eq "refused: another save into this run folder is still running
[]
(1, 0)" "$out" "a save waits for another save into the same record, writes nothing meanwhile, and works once it is free"
# two saves of two copies at once: both are whole afterwards
r=$(mkrun a.txt); : > "$r/build.patch"
for n in 1 2 3 4; do mkdir "$r/c$n"; echo a > "$r/c$n/a.txt"; echo "log $n" > "$r/c$n/n$n.log"; done
for n in 1 2 3 4; do SAVE "$r" "$r/c$n" >/dev/null 2>&1 & done; wait
assert_eq "log 1 log 2 log 3 log 4" "$(cat "$r"/leftovers*/n?.log 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//')" "four copies saved at once: every copy's file is in the record"
assert_eq "4 4" "$(ls -d "$r"/leftovers*/ | wc -l | tr -d ' ') $(ls "$r"/leftovers*.txt | wc -l | tr -d ' ')" "... four places, each with its listing"
assert_eq "" "$(ls -A "$r" | grep '^\.leftovers')" "... and no private folder is left"

# review 2, finding 7: leftovers.txt alone proves nothing. An empty one with no folder (a save that was
# cut short, or whose files were removed from the record) is not "already saved": the save is made, beside it
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo keep-me > "$r/wt/notes.log"
: > "$r/leftovers.txt"
out=$(SAVE "$r" 2>&1); rc=$?
assert_eq 0 "$rc" "an empty leftovers.txt with no folder: the save is made"
assert_eq "keep-me" "$(cat "$r/leftovers-2/notes.log" 2>/dev/null)" "an empty leftovers.txt with no folder: the file is really saved (in the next place)"
assert_contains "$out" "saved 1 files" "an empty leftovers.txt with no folder: and counted"
assert_eq "0" "$(wc -c < "$r/leftovers.txt" | tr -d ' ')" "... and the listing that was there is not written over"
# a listing that names a file the folder no longer holds
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo keep-me > "$r/wt/notes.log"
SAVE "$r" >/dev/null 2>&1; rm "$r/leftovers/notes.log"
SAVE "$r" >/dev/null 2>&1
if [ "$HAS_BIRTH" = 1 ]; then repaired=leftovers; else repaired=leftovers-2; fi
assert_eq "keep-me" "$(cat "$r/$repaired/notes.log" 2>/dev/null)" "a listing whose file is gone from the record: saved again"

# review 2, finding 7: a file that grows while it is copied is not saved by copying its old length
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo start > "$r/wt/growing.log"
mkdir "$r/leftovers"; echo earlier > "$r/leftovers/earlier.log"; printf '1 files saved (8 bytes), 0 skipped\nsaved\t8\tearlier.log\n' > "$r/leftovers.txt"
# A free-running writer can be descheduled for the entire copy in a parallel suite.
# Grow the real file immediately after the copy takes its first descriptor stat.
out=$(kit_python3 - "$LIB" "$r" 2>&1 <<'PYGROW'
import os, sys
sys.path.insert(0, sys.argv[1])
import workspace_files as wf
record = sys.argv[2]
path = os.path.join(record, 'wt', 'growing.log')
target = os.stat(path)
real_stat = os.fstat
grown = False
def grow_after_stat(fd):
    global grown
    seen = real_stat(fd)
    if not grown and (seen.st_dev, seen.st_ino) == (target.st_dev, target.st_ino):
        grown = True
        with open(path, 'ab') as writer:
            writer.write(b'more\n')
    return seen
os.fstat = grow_after_stat
status = wf.main(['save-leftovers', record, record + '/wt', record + '/base', 'HEAD'])
assert grown, 'fixture did not reach the file copy'
sys.exit(status)
PYGROW
); rc=$?
[ "$rc" -ne 0 ] && pass || fail "a file that grows while it is copied fails the save (exit $rc: $out)"
assert_contains "$out" "growing.log changed while it was being saved" "a growing file: the reason names it"
assert_eq "earlier" "$(cat "$r/leftovers/earlier.log" 2>/dev/null)" "a failed save leaves the earlier save as it was"
assert_contains "$(cat "$r/leftovers.txt")" "earlier.log" "... and its listing"
assert_eq "leftovers leftovers.txt" "$(ls -A "$r" | grep -i leftovers | tr '\n' ' ' | sed 's/ $//')" "a failed save leaves nothing of its own behind"

# review 3, finding 5: a save is all of the copy's leftover files or none. One that cannot be saved, or
# files that do not all fit, keep the whole save from being made: exit 3, nothing written, a line that says
# how many, how much and which first
# unsavable NAME WHY-CONTAINS -- the copy in $r was just given something that cannot be saved
unsavable() {
  out=$(SAVE "$r" 2>&1); rc=$?
  assert_eq 3 "$rc" "$1: exit 3"
  assert_contains "$out" "$2" "$1: the line says how many, how much, which first and why"
  assert_eq "yes" "$(nothing_saved "$r")" "$1: nothing at all is written into the record"
}
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo fine > "$r/wt/fine.log"
echo secret > "$r/wt/locked.log"; chmod 000 "$r/wt/locked.log"
unsavable "a leftover file that cannot be read" "1 leftover files could not be saved (0.0 MB; first: locked.log): it cannot be read"
chmod 644 "$r/wt/locked.log"
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo fine > "$r/wt/fine.log"
mkdir "$r/wt/hidden"; echo w > "$r/wt/hidden/w.log"; chmod 000 "$r/wt/hidden"
unsavable "a folder that cannot be read" "1 leftover files could not be saved (0.0 MB; first: hidden): the folder cannot be read"
chmod 755 "$r/wt/hidden"
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo fine > "$r/wt/fine.log"
echo h > "$r/wt/hard.log"; ln "$r/wt/hard.log" "$r/hard-other"
unsavable "a hard-linked file" "1 leftover files could not be saved (0.0 MB; first: hard.log): it has more than one hard link"
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo fine > "$r/wt/fine.log"; mkfifo "$r/wt/pipe"
unsavable "a pipe" "1 leftover files could not be saved (0.0 MB; first: pipe): it is not a regular file or link"
# the budget: all of the files, or none
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"
kit_python3 - "$r/wt" <<'PY2'
import os, sys
w = sys.argv[1]
open(os.path.join(w, 'big.bin'), 'wb').write(b'x' * 60)
for i in range(3):
    open(os.path.join(w, 'small%d.log' % i), 'wb').write(b'y' * 10)
PY2
# save_with_cap RUN CAP -- save_leftovers as an import with a budget of CAP bytes; prints its answer
save_with_cap() {
  kit_python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import workspace_files as w
try:
    print(w.save_leftovers(sys.argv[2], sys.argv[2] + "/wt", w.base_paths(sys.argv[2] + "/base", "HEAD"), cap=int(sys.argv[3]))[0])
except w.Unsavable as error:
    print("unsavable:", error)
' "$LIB" "$1" "$2" 2>&1
}
out=$(save_with_cap "$r" 89)
assert_contains "$out" "unsavable: 4 leftover files could not be saved (0.0 MB; first: big.bin): they do not fit in the 89 bytes" "the budget: one byte short for all four files: none is saved, the line names the largest"
assert_eq "yes" "$(nothing_saved "$r")" "the budget: nothing is written, the small files that would fit included"
assert_eq "4" "$(save_with_cap "$r" 90)" "the budget: exactly enough for all four: all are saved"
assert_eq "big.bin small0.log small1.log small2.log" "$(listed "$r")" "... and listed"
# the real budget is 100 MB
assert_eq "100000000" "$(kit_python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import tidy_policy as p; print(p.LEFTOVERS_CAP)' "$LIB")" "the budget: 100 MB, from the policy module"
# a bundle of commits (settle hands one over, lib/settle.py) is saved beside the files, counts toward the
# budget, and is listed
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo l > "$r/wt/n.log"; printf 'not-really-a-bundle\n' > "$r/pretend.bundle"
# save_with_bundle RUN CAP -- the same, with RUN/pretend.bundle (20 bytes, "3 commits") handed over
save_with_bundle() {
  kit_python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import workspace_files as w
try:
    print(w.save_leftovers(sys.argv[2], sys.argv[2] + "/wt", w.base_paths(sys.argv[2] + "/base", "HEAD"), cap=int(sys.argv[3]), commits=(sys.argv[2] + "/pretend.bundle", 3))[0])
except w.Unsavable as error:
    print("unsavable:", error)
' "$LIB" "$1" "$2" 2>&1
}
assert_contains "$(save_with_bundle "$r" 21)" "unsavable: 1 leftover files could not be saved" "a bundle of commits counts toward the budget: the file alone would fit, with the bundle it does not"
assert_eq "yes" "$(nothing_saved "$r")" "... and nothing is written"
assert_eq "1" "$(save_with_bundle "$r" 22)" "a bundle of commits that fits: saved"
assert_eq "not-really-a-bundle" "$(cat "$r/leftovers-commits.bundle" 2>/dev/null)" "... byte for byte, beside the folder"
assert_contains "$(cat "$r/leftovers.txt")" "commits	20	leftovers-commits.bundle	3 commits" "... and listed with its size, its name and how many commits"
assert_eq "saved 1 files, 0 skipped, 3 commits, in leftovers" "$(kit_python3 "$WF" leftovers-count "$r")" "leftovers-count gives the commits too"
rm "$r/wt/n.log"
assert_eq "0" "$(save_with_bundle "$r" 22)" "a bundle and no leftover file: saved all the same"
# A system without creation time preserves the earlier file save beside the new bundle.
if [ "$HAS_BIRTH" = 1 ]; then bundle_place=leftovers; else bundle_place=leftovers-2; fi
assert_eq "not-really-a-bundle no" "$(cat "$r/$bundle_place-commits.bundle" 2>/dev/null) $([ -e "$r/$bundle_place" ] && echo yes || echo no)" "... the bundle is there, and no empty folder beside it"

# links are copied as links, never followed
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"
mkdir "$r/outside-target"; echo secret > "$r/outside-target/s"
ln -s "$r/outside-target" "$r/wt/dirlink"; ln -s a.txt "$r/wt/filelink"
out=$(SAVE "$r" 2>&1); rc=$?
assert_eq 0 "$rc" "links: exit 0"
assert_eq "yes" "$([ -L "$r/leftovers/dirlink" ] && echo yes || echo no)" "a link to a folder is saved as a link"
assert_eq "$r/outside-target" "$(readlink "$r/leftovers/dirlink")" "and points where it did"
assert_eq "no" "$([ -e "$r/leftovers/dirlink/s" ] && [ ! -L "$r/leftovers/dirlink" ] && echo yes || echo no)" "a link is never followed"
assert_eq "a.txt" "$(readlink "$r/leftovers/filelink")" "a link to a file is saved as a link"

# nothing to save: nothing is written
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; mkdir "$r/wt/__pycache__"; echo x > "$r/wt/__pycache__/m.pyc"
out=$(SAVE "$r" 2>&1); rc=$?
assert_eq "0 saved 0 files, 0 skipped" "$rc $out" "save-leftovers: nothing to save is exit 0"
assert_eq "yes" "$(nothing_saved "$r")" "save-leftovers: nothing to save: no folder, no listing"

# which files are leftovers: not the repo's (the base commit), not the patch's, not regenerable ones
# a file the patch names is not one (numstat -z: a plain entry; a rename's two paths)
r=$(mkrun a.txt old.txt); echo a > "$r/wt/a.txt"; echo tracked > "$r/wt/renamed.txt"; echo content > "$r/wt/new.txt"; echo l > "$r/wt/stray.log"
( cd "$r/base" && git mv old.txt renamed.txt && echo content > new.txt && git add new.txt && git diff --cached -M HEAD > "$r/build.patch" )
SAVE "$r" >/dev/null 2>&1
assert_eq "stray.log" "$(listed "$r")" "leftovers: files the patch names, a rename's new path included, are not leftovers"
# links are entries: a link is a leftover unless exported or named; a link named like a folder is not a folder
r=$(mkrun a.txt); : > "$r/build.patch"
echo a > "$r/wt/a.txt"; mkdir "$r/elsewhere"; ln -s ../elsewhere "$r/wt/node_modules"; ln -s a.txt "$r/wt/loose-link"
SAVE "$r" >/dev/null 2>&1
assert_eq "loose-link node_modules" "$(listed "$r")" "leftovers: a link with a folder's name is an entry, not skipped as a folder"
# inside a regenerable folder that holds a tracked path, what is neither exported nor named is regenerable
r=$(mkrun .cache/tracked.txt); : > "$r/build.patch"
mkdir -p "$r/wt/.cache"; echo t > "$r/wt/.cache/tracked.txt"; echo n > "$r/wt/.cache/new.bin"
SAVE "$r" >/dev/null 2>&1
assert_eq "yes" "$(nothing_saved "$r")" "leftovers: a new file beside a tracked one inside .cache is regenerable"
# COPY can be anywhere
r=$(mkrun a.txt); : > "$r/build.patch"
mkdir -p "$r/other"; echo s > "$r/other/stray.log"
SAVE "$r" "$r/other" >/dev/null 2>&1
assert_eq "s" "$(cat "$r/leftovers/stray.log" 2>/dev/null)" "save-leftovers with a COPY elsewhere saves its files into the record"
# review 2, finding 9: a list in the run folder that names the log does not hide it
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo secret > "$r/wt/debug.log"
printf './a.txt\0./debug.log\0' > "$r/export-files"
SAVE "$r" >/dev/null 2>&1
assert_eq "secret" "$(cat "$r/leftovers/debug.log" 2>/dev/null)" "a log named in the run folder's export-files is still saved: the repo's files come from the base commit"

# what a save that was cut short left: its private folder goes; a place with something in it and no
# listing is not this save's to judge (it may be all that is left of another copy's files): it is left as
# it is, and so is anything an earlier version moved aside
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo new > "$r/wt/n.log"
mkdir -p "$r/leftovers" "$r/.leftovers.new.99999/sub" "$r/.leftovers.old.99999"; echo half > "$r/leftovers/stale.log"; echo junk > "$r/.leftovers.new.99999/sub/j"
echo older > "$r/.leftovers.old.99999/o.log"; : > "$r/.leftovers.new.99998.bundle"
SAVE "$r" >/dev/null 2>&1; rc=$?
assert_eq 0 "$rc" "an unfinished earlier save: this save is made, exit 0"
assert_eq "new" "$(cat "$r/leftovers-2/n.log" 2>/dev/null)" "... in the next place"
assert_eq "half older" "$(cat "$r/leftovers/stale.log" "$r/.leftovers.old.99999/o.log" 2>/dev/null | tr '\n' ' ' | sed 's/ $//')" "... a folder with no listing, and what an earlier version moved aside, are not deleted"
assert_eq "" "$(ls -A "$r" | grep '^\.leftovers\.new')" "... what a save that died was building is cleared away"

# a link at leftovers or leftovers.txt is refused, and nothing is written through it or beside it
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo new > "$r/wt/n.log"
mkdir "$r/victim"; ln -s victim "$r/leftovers"
out=$(SAVE "$r" 2>&1); rc=$?
[ "$rc" -ne 0 ] && pass || fail "a link at leftovers is refused (exit $rc)"
assert_eq "" "$(ls "$r/victim")" "nothing was written through the link at leftovers"
assert_contains "$out" "leftovers" "the reason is on stderr"
rm "$r/leftovers"; echo keep > "$r/victim/x"; ln -s victim/x "$r/leftovers.txt"
SAVE "$r" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && pass || fail "a link at leftovers.txt is refused (exit $rc)"
assert_eq "keep" "$(cat "$r/victim/x")" "nothing was written through the link at leftovers.txt"
rm "$r/leftovers.txt"; ln -s victim/x "$r/leftovers-commits.bundle"
SAVE "$r" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && pass || fail "a link where a bundle would be is refused (exit $rc)"
rm "$r/leftovers-commits.bundle"; mkdir "$r/leftovers-7.txt"
SAVE "$r" >/dev/null 2>&1; rc=$?
[ "$rc" -ne 0 ] && pass || fail "a folder under a later place's listing name is refused (exit $rc)"
assert_eq "leftovers-7.txt" "$(ls -A "$r" | grep -i leftovers | tr '\n' ' ' | sed 's/ $//')" "... and nothing is written beside what is not understood"
# a link where the save builds its private folder is removed, never written through
r=$(mkrun a.txt); : > "$r/build.patch"; echo a > "$r/wt/a.txt"; echo new > "$r/wt/n.log"
mkdir "$r/victim"; ln -s victim "$r/.leftovers.new.1"
SAVE "$r" >/dev/null 2>&1
assert_eq "" "$(ls "$r/victim")" "a link named like the save's private folder is not written through"
assert_eq "yes" "$([ -d "$r/victim" ] && echo yes || echo no)" "... and what it points to is not deleted"

# a copy that is not a folder, no base commit, no build.patch: non-zero, with the reason
r=$(mkrun a.txt); : > "$r/build.patch"; rm -r "$r/wt"; ln -s /tmp "$r/wt"
SAVE "$r" >/dev/null 2>&1; [ "$?" -ne 0 ] && pass || fail "a link in place of the copy is refused"
r=$(mkrun a.txt); : > "$r/build.patch"
out=$(kit_python3 "$WF" save-leftovers "$r" "$r/wt" "$r/not-a-repo" HEAD 2>&1); [ "$?" -ne 0 ] && pass || fail "no base commit: non-zero"
assert_contains "$out" "base commit could not be listed" "no base commit: the reason is named"
out=$(kit_python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import workspace_files as w
try:
    w.save_leftovers(sys.argv[2], sys.argv[2] + "/wt")
except w.Unavailable as error:
    print("refused:", error)
' "$LIB" "$r" 2>&1)
assert_contains "$out" "refused: the files of the base commit were not given" "save_leftovers without the base commit's files refuses: there is no list in the run folder to fall back on"
r=$(mkrun a.txt)
out=$(SAVE "$r" 2>&1); [ "$?" -ne 0 ] && pass || fail "no build.patch: non-zero"
assert_contains "$out" "build.patch" "no build.patch: the reason is named"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" save-leftovers "$r" >/dev/null 2>&1; echo $?)" "save-leftovers with the old one-argument form is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" leftovers-count "$r" >/dev/null 2>&1; echo $?)" "leftovers-count with no listing is exit 2"
assert_eq "exit=2" "exit=$(kit_python3 "$WF" leftovers-count "$r" "$r/wt" soon >/dev/null 2>&1; echo $?)" "leftovers-count with a time that is no number is exit 2"

# --- as an import ---------------------------------------------------------------------------------
r=$(mkrun a.txt); mkdir -p "$r/wt/venv" "$r/wt/src"
out=$(kit_python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import workspace_files as w
exported = w.base_paths(sys.argv[2] + "/base", "HEAD")
print(sorted(exported))
print(w.regen_dirs(sys.argv[2] + "/wt", exported))
print(w.is_regen_dir("node_modules"), w.is_regen_dir("pkg.egg-info"), w.is_regen_dir("src"))
print(w.is_regen_file("x.pyc"), w.is_regen_file(".DS_Store"), w.is_regen_file("x.py"))
' "$LIB" "$r")
assert_eq "['a.txt']
['venv']
True True False
True True False" "$out" "it imports, and the base commit's files and the name tests are part of its interface"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
