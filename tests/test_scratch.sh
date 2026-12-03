#!/bin/bash
# kit-scratch: registers scratch roots, scans them, and deletes only what is provably unneeded.
# Everything runs in temp dirs with a made-up home; decoy files outside the root must always survive.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REALBIN="$ROOT/plugins/routing-kit/bin/kit-scratch"
BIN="$ROOT/tests/kit-scratch-test"   # test mode lives only in this entry point
LIB="$ROOT/plugins/routing-kit/lib/scratch.py"
REAL_HOME="$HOME"
GIT_ENV="GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=you@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=you@example.com"

setup() { # fresh made-up home, registry, lsof stub; sets T, R (scratch root), D (decoy folder), FUT (a "now" a day ahead)
  T=$(mktmp)
  mkdir -p "$T/home" "$T/root" "$T/decoy"
  R="$T/root"; D="$T/decoy"
  echo keep > "$D/precious.txt"
  export HOME="$T/home" ROUTING_KIT_HOME="$T/home/kit" KIT_SCRATCH_REGISTRY="$T/reg.json"
  export KIT_SCRATCH_TEST_ROOT="$T" KIT_SCRATCH_TEST_TEMP_BASE="$T" KIT_SCRATCH_LSOF="$T/lsof" KIT_STUB_OPEN="$T/open.txt"
  : > "$T/open.txt"
  cat > "$T/lsof" <<'STUB'
#!/bin/bash
# Stand-in mirrors the real cwd fields and table, including process identity.
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
case " $* " in *" +D -"*) echo "lsof: usage (the folder must follow +D directly)" >&2; exit 1 ;; esac
last="${!#}"
if grep -qxF "$last" "$KIT_STUB_OPEN" 2>/dev/null; then printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nsleep 4242 user 3r REG 1,1 0 42 /held\n'; exit 0; fi
exit 1
STUB
  chmod +x "$T/lsof"
  FUT=$(( $(date +%s) + 86400 ))
  export KIT_SCRATCH_NOW="$FUT"
  unset KIT_SCRATCH_DF_CMD
}
settime() { python3 -I - "$1" "$2" <<'PY'
import os, sys
p, t = sys.argv[1], int(sys.argv[2])
for dp, dn, fn in os.walk(p):
    for n in fn + dn:
        os.utime(os.path.join(dp, n), (t, t), follow_symlinks=False)
    os.utime(dp, (t, t), follow_symlinks=False)
PY
}
reg() { "$BIN" register --root "$R" --owner t-owner "$@" >/dev/null 2>&1; }
regd() { reg --nested-git discard; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }

# --- usage and refusals
setup
out=$("$BIN" 2>&1); assert_eq 2 "$?" "no arguments is a usage error"
out=$("$BIN" bogus 2>&1); assert_eq 2 "$?" "unknown subcommand is a usage error"
out=$("$BIN" register --root "$R" 2>&1); assert_eq 2 "$?" "register without an owner is a usage error"
out=$("$BIN" clean --root "$R" 2>&1); assert_eq 2 "$?" "clean for an unregistered root is refused"
out=$("$BIN" register --root / --owner x 2>&1); assert_eq 2 "$?" "register / is refused"
assert_contains "$out" "refused" "refusal says so"
out=$("$BIN" register --root "$HOME" --owner x 2>&1); assert_eq 2 "$?" "register the made-up \$HOME is refused"
out=$(HOME="$REAL_HOME" "$BIN" register --root "$REAL_HOME" --owner x 2>&1); assert_eq 2 "$?" "register the real \$HOME is refused"
out=$("$BIN" register --root "$T" --owner x 2>&1); assert_eq 2 "$?" "register a folder that contains \$HOME is refused"
out=$("$BIN" register --root /usr/bin --owner x 2>&1); assert_eq 2 "$?" "register a system folder is refused"
out=$("$BIN" register --root relative/dir --owner x 2>&1); assert_eq 2 "$?" "register a relative path is refused"
out=$("$BIN" register --root "$R" --owner x --min-age 0 2>&1); assert_eq 2 "$?" "min age 0 is refused"
assert_eq 0 "$(grep -c . "$KIT_SCRATCH_REGISTRY" 2>/dev/null || echo 0)" "refusals wrote no registry"

# git checkouts: nested ones are fine (candidates go whole); a root that is one is refused
mkdir -p "$R/cand/inbox-base" "$T/deep/a/b"; git -C "$R/cand/inbox-base" init -q
out=$("$BIN" register --root "$R" --owner x 2>&1); assert_eq 0 "$?" "a git checkout nested inside a candidate does not block registering"
"$BIN" unregister --root "$R" >/dev/null
rm -rf "$R/cand"
mkdir -p "$HOME/Vault/sub" "$T/prot/inner"
out=$("$BIN" register --root "$HOME/Vault" --owner x 2>&1); assert_eq 2 "$?" "a protected folder is refused"
out=$("$BIN" register --root "$HOME/Vault/sub" --owner x 2>&1); assert_eq 0 "$?" "a folder inside a protected one is allowed"
"$BIN" unregister --root "$HOME/Vault/sub" >/dev/null
out=$(KIT_SCRATCH_PROTECTED="$T/prot/inner" "$BIN" register --root "$T/prot" --owner x 2>&1); assert_eq 2 "$?" "an ancestor of a protected folder is refused"
git -C "$T/deep/a/b" init -q
out=$("$BIN" register --root "$T/deep/a/b" --owner x 2>&1); assert_eq 2 "$?" "a root that is itself a git checkout is refused"

# a symlinked root registers as what it points at; nested roots are refused
ln -s "$R" "$T/rootlink"
out=$("$BIN" register --root "$T/rootlink" --owner via-link 2>&1); assert_eq 0 "$?" "a symlinked root registers"
roots=$("$BIN" roots)
assert_contains "$roots" "$R" "the resolved path is what is stored"
case "$roots" in *rootlink*) fail "the link path must not be stored" ;; *) pass ;; esac
mkdir -p "$R/sub"
out=$("$BIN" register --root "$R/sub" --owner x 2>&1); assert_eq 2 "$?" "a root inside a registered root is refused"
"$BIN" unregister --root "$T/rootlink" >/dev/null; assert_eq 0 "$?" "unregister through the link works"
assert_contains "$("$BIN" roots)" "0 registered roots" "no roots left"

# --- replay-like layout registers and cleans; unpushed work in a candidate checkout is kept
setup; reg
mkdir -p "$T/src"
( cd "$T/src" && env $GIT_ENV git init -q && echo c > c && git add . && env $GIT_ENV git commit -qm init ) >/dev/null 2>&1
mkdir -p "$R/replay1" && git clone -q "$T/src" "$R/replay1/inbox-base" 2>/dev/null
git clone -q "$T/src" "$R/pushedclone" 2>/dev/null
git clone -q "$T/src" "$R/unpushed" 2>/dev/null; ( cd "$R/unpushed" && echo n > n && git add . && env $GIT_ENV git commit -qm local ) >/dev/null 2>&1
git clone -q "$T/src" "$R/dirty" 2>/dev/null; echo u > "$R/dirty/untracked"
git init -q "$R/noremote" 2>/dev/null; ( cd "$R/noremote" && echo q > q && git add . && env $GIT_ENV git commit -qm x ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
scan=$("$BIN" scan 2>&1)
assert_contains "$scan" "unpushed git work" "the scan names unpushed git work"
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/replay1" && fail "candidate holding a nested clone removed" || pass
exists "$R/pushedclone" && fail "a clone with nothing beyond its remote removed" || pass
exists "$R/unpushed/n" && pass || fail "a checkout with unpushed commits kept"
exists "$R/dirty/untracked" && pass || fail "a checkout with uncommitted changes kept"
exists "$R/noremote/q" && pass || fail "a checkout with commits and no remote kept"

# --- a hand-edited registry cannot widen the reach
setup
printf '[{"root": "/", "owner": "evil"}, {"root": "%s", "owner": "home"}]\n' "$HOME" > "$KIT_SCRATCH_REGISTRY"
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a registry naming / and \$HOME is skipped, exit 4"
assert_contains "$out" "skipped root /" "the skip is reported"
exists "$D/precious.txt" && pass || fail "decoy survived the bad registry"

# --- the main scenario
setup
reg --in-use-cmd "printf '%s\n' '$R/inuse' '$R/parentkept/deep/file'"
mkdir -p "$R/old1/inner" "$R/inuse/x" "$R/parentkept/deep" "$R/young" "$R/emptydir" "$R/spaced name" "$R/$(printf 'new\nline')" "$R/-dash" "$R/ro/locked"
echo a > "$R/old1/inner/f"; echo b > "$R/inuse/x/f"; echo c > "$R/parentkept/deep/file"; echo d > "$R/young/f"
echo e > "$R/spaced name/f"; echo f > "$(printf '%s/new\nline' "$R")/f"; echo g > "$R/-dash/f"; echo h > "$R/ro/locked/f"; chmod 555 "$R/ro/locked"
echo i > "$R/plain-file.txt"
ln -s "$D" "$R/linkout"                      # a link to outside: the link goes, the target stays
ln -s "$D" "$R/old1/inner/linkinside"        # a link inside a deleted folder: not followed
ln -s "$T" "$R/up"                           # a link to the parent of the root
settime "$R" $((FUT - 7200))
settime "$R/young" $((FUT - 60))
touch -h -t 202001010000 "$R/linkout" 2>/dev/null; python3 -I -c "import os,sys; os.utime(sys.argv[1], (1,1), follow_symlinks=False)" "$R/linkout"
python3 -I -c "import os,sys; os.utime(sys.argv[1], (1,1), follow_symlinks=False)" "$R/up"
echo 1 > "$R/open-by-process" ; settime "$R/open-by-process" $((FUT - 7200)); echo "$R/open-by-process" > "$KIT_STUB_OPEN"

before=$(find "$R" | wc -l)
scan=$("$BIN" scan 2>&1); assert_eq 0 "$?" "scan exits 0"
assert_contains "$scan" "dry run" "scan says it is a dry run"
after=$(find "$R" | wc -l)
assert_eq "$before" "$after" "scan deletes nothing"
out=$("$BIN" clean 2>&1); assert_eq 0 "$?" "clean without --apply exits 0"
assert_eq "$before" "$(find "$R" | wc -l)" "clean without --apply deletes nothing"
assert_contains "$scan" "younger than 30 min" "young item is kept for its age"
assert_contains "$scan" "in use (listed by the in-use command)" "in-use item is kept for that reason"
assert_contains "$scan" "open by a process" "an item a process has open is kept"
json=$("$BIN" scan --json); echo "$json" | /usr/bin/jq -e '.roots[0].items | length > 5' >/dev/null && pass || fail "scan --json is valid JSON with items"
assert_eq "keep" "$(echo "$json" | /usr/bin/jq -r --arg p "$R/young" '.roots[0].items[] | select(.path == $p) | .action')" "json says young is kept"

out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "clean --apply exits 0"
assert_contains "$out" "freed" "clean prints freed space"
assert_contains "$out" "kept by reason" "clean prints kept by reason"
exists "$D/precious.txt" && pass || fail "decoy file outside the root survived"
[ "$(cat "$D/precious.txt")" = keep ] && pass || fail "decoy content intact"
exists "$T/root" && pass || fail "the root itself survived"
exists "$T/home" && pass || fail "the parent of the root survived (link up/ not followed)"
exists "$R/linkout" && fail "the link to outside was removed as a link" || pass
exists "$R/up" && fail "the link to the parent was removed as a link" || pass
exists "$R/old1" && fail "old folder removed" || pass
exists "$R/spaced name" && fail "name with spaces removed" || pass
exists "$R/$(printf 'new\nline')" && fail "name with a newline removed" || pass
exists "$R/-dash" && fail "name with a leading dash removed" || pass
exists "$R/plain-file.txt" && fail "old plain file removed" || pass
exists "$R/emptydir" && fail "empty direct child removed" || pass
exists "$R/ro" && fail "folder with a read-only subfolder removed" || pass
exists "$R/young/f" && pass || fail "young item survived"
exists "$R/inuse/x/f" && pass || fail "in-use item survived"
exists "$R/parentkept/deep/file" && pass || fail "parent of an in-use path survived"
exists "$R/open-by-process" && pass || fail "item open by a process survived"

log="$HOME/.local/state/kit-scratch/log"
[ -f "$log" ] && pass || fail "a log was written"
assert_contains "$(cat "$log")" "t-owner" "log names the owner"
assert_contains "$(cat "$log")" "$R/old1" "log names the path"
assert_contains "$(cat "$log")" 'new\nline' "a newline in a name is escaped in the log"
assert_eq 0 "$(grep -c 'a$' "$log")" "log holds no file contents"
lines=$(wc -l < "$log" | tr -d ' ')
assert_eq 9 "$lines" "one log line per deletion (9 candidates went)"
second=$("$BIN" clean --apply 2>&1)
assert_eq "$lines" "$(wc -l < "$log" | tr -d ' ')" "a second clean deletes and logs nothing more"

# --- empty folders below a kept item: pruned by their own age and use
setup
reg --in-use-cmd "printf '%s\n' '$R/busy'"
mkdir -p "$R/mixed/.git/refs/tags" "$R/mixed/old_empty/inner" "$R/mixed/young_empty" "$R/mixed/has_file" "$R/busy/empty_in_use"
echo x > "$R/mixed/has_file/f"; echo y > "$R/mixed/keepfile"
settime "$R" $((FUT - 7200)); settime "$R/mixed/young_empty" $((FUT - 60)); settime "$R/mixed/keepfile" $((FUT - 60))
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/mixed/old_empty" && fail "old empty folder below a kept item pruned" || pass
exists "$R/mixed/young_empty" && pass || fail "young empty folder kept"
exists "$R/mixed/.git/refs/tags" && pass || fail "empty folders inside a .git folder are never pruned"
exists "$R/mixed/has_file/f" && pass || fail "folder with a file kept"
exists "$R/mixed/keepfile" && pass || fail "young file kept"
exists "$R/busy/empty_in_use" && pass || fail "empty folder below an in-use path kept"
rep=$("$BIN" report 2>&1)
assert_contains "$rep" "kit-scratch clean --apply" "report prints the clean command"
assert_contains "$rep" "kit-scratch clean --root" "report prints a per-root command"
assert_contains "$rep" "empty folder that was kept" "report lists leftover empty folders in plain words"
assert_contains "$rep" "owner t-owner" "report names the owner"

# --- unknown means keep
setup; reg
mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
KIT_SCRATCH_LSOF=/nonexistent "$BIN" clean --apply >/dev/null 2>&1
exists "$R/a/f" && pass || fail "no lsof: everything is kept"
"$BIN" unregister --root "$R" >/dev/null; reg --in-use-cmd "exit 3"
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/a/f" && pass || fail "a failing in-use command keeps everything"
"$BIN" clean --apply 2>&1 | grep -q "in-use command failed" && pass || fail "failing in-use command is reported"

# --- young items with the real clock
setup; reg
mkdir -p "$R/fresh"; echo x > "$R/fresh/f"
unset KIT_SCRATCH_NOW
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/fresh/f" && pass || fail "an item made just now is kept"

# --- git worktrees go through git; the repo stays whole and clean
setup; regd
mkdir -p "$T/main"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/wt1" -b wt1 && git worktree add -q -b wt2 "$R/run2-wt" ) >/dev/null 2>&1
mkdir -p "$R/run2" && mv "$R/run2-wt" "$R/run2/wt" 2>/dev/null
( cd "$T/main" && git worktree repair "$R/run2/wt" ) >/dev/null 2>&1
echo dirty > "$R/wt1/untracked.txt"
settime "$R" $((FUT - 7200))
"$BIN" clean --apply >/dev/null 2>&1; code=$?
assert_eq 0 "$code" "clean with worktrees exits 0"
exists "$R/wt1" && fail "worktree removed" || pass
exists "$R/run2" && fail "folder holding a worktree removed" || pass
assert_eq "code" "$(cat "$T/main/code.txt")" "main repo files intact"
wl=$(git -C "$T/main" worktree list --porcelain | grep -c '^worktree ')
assert_eq 1 "$wl" "git worktree list shows only the main checkout"
assert_eq 0 "$(git -C "$T/main" worktree list | grep -c prunable)" "no prunable worktree left"
assert_eq 0 "$(git -C "$T/main" fsck 2>&1 | grep -ci 'error')" "main repo passes fsck"

# --- free-check
setup; reg
mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
dfs() { printf '#!/bin/bash\n%s\n' "$1" > "$T/df"; chmod +x "$T/df"; export KIT_SCRATCH_DF_CMD="$T/df"; }
dfs "echo 50"
out=$("$BIN" free-check --min-gb 10 2>&1); assert_eq 0 "$?" "free-check passes with enough space"
exists "$R/a/f" && pass || fail "free-check cleans nothing when space is enough"
dfs "if [ -e '$R/a' ]; then echo 5; else echo 50; fi"
out=$("$BIN" free-check --min-gb 10 2>&1); assert_eq 0 "$?" "free-check cleans and passes when that is enough"
exists "$R/a" && fail "free-check cleaned the scratch" || pass
mkdir -p "$R/b"; echo x > "$R/b/f"; settime "$R" $((FUT - 7200)); echo "$R/b" > "$KIT_STUB_OPEN"
dfs "echo 5"
out=$("$BIN" free-check --min-gb 10 2>&1); assert_eq 3 "$?" "free-check exits 3 when still short"
assert_contains "$out" "disk low: 5.0 GB free, need 10, " "the disk low line states the numbers"
assert_contains "$out" "GB still held by in-use items" "the disk low line names the held space"
exists "$R/b/f" && pass || fail "the open item survived free-check"
out=$("$BIN" free-check 2>&1); assert_eq 2 "$?" "free-check without --min-gb is a usage error"


# --- env overrides cannot widen the reach (outside test mode they are ignored)
setup
mkdir -p "$T/victim"; echo v > "$T/victim/f"; settime "$T/victim" 1
printf '[{"root": "%s", "owner": "planted", "min_age_minutes": 1}]\n' "$T/victim" > "$T/planted.json"
out=$(KIT_SCRATCH_REGISTRY="$T/planted.json" KIT_SCRATCH_NOW="$FUT" "$REALBIN" roots 2>&1)
case "$out" in *victim*|*planted*) fail "a planted registry was used outside test mode" ;; *) pass ;; esac
out=$(KIT_SCRATCH_REGISTRY="$T/planted.json" KIT_SCRATCH_NOW="$FUT" "$REALBIN" scan 2>&1)
case "$out" in *victim*) fail "scan used a planted registry outside test mode" ;; *) pass ;; esac
out=$(KIT_SCRATCH_TEST_ROOT="$REAL_HOME" "$BIN" roots 2>&1); assert_eq 2 "$?" "a test root outside the temp area is refused"
# test mode: a registry naming a root outside the test root is refused
mkdir -p "$T/inside"; setup2=$(mktmp); mkdir -p "$setup2/out"; echo o > "$setup2/out/f"; settime "$setup2/out" 1
printf '[{"root": "%s", "owner": "outside", "min_age_minutes": 1}]\n' "$setup2/out" > "$KIT_SCRATCH_REGISTRY"
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a root outside the test root is skipped, exit 4"
exists "$setup2/out/f" && pass || fail "file under an outside root survived"
out=$("$BIN" register --root "$setup2/out" --owner x 2>&1); assert_eq 2 "$?" "register refuses a root outside the test root"

# --- a root that was replaced after registering is not worked on
setup; reg
mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
mv "$R" "$T/root.orig"; ln -s "$D" "$R"; echo extra > "$D/more.txt"; settime "$D" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a root replaced by a symlink is skipped, exit 4"
assert_contains "$out" "skipped root" "the skip is reported"
exists "$D/precious.txt" && exists "$D/more.txt" && pass || fail "decoy files survived a symlinked root"
rm "$R"; mkdir "$R"; mkdir "$R/fresh"; settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a root replaced by another folder is skipped"
exists "$R/fresh" && pass || fail "content of a replaced root survived"
rm -r "$R"; mv "$T/root.orig" "$R"
out=$("$BIN" scan 2>&1); assert_eq 0 "$?" "the original root works again"
git init -q "$R"
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a root that became a git checkout is skipped at clean time"
exists "$R/a/f" && pass || fail "files in a root that became a checkout survived"

# --- the installed command has no test switches
setup
mkdir -p "$T/victim"; echo v > "$T/victim/f"; settime "$T/victim" 1
printf '[{"root": "%s", "owner": "planted", "min_age_minutes": 1}]\n' "$T/victim" > "$T/planted.json"
out=$(KIT_SCRATCH_TEST_ROOT="$T" KIT_SCRATCH_REGISTRY="$T/planted.json" KIT_SCRATCH_TEST_TEMP_BASE="$T" "$REALBIN" scan 2>&1)
case "$out" in *victim*) fail "the installed command honoured a test registry" ;; *) pass ;; esac
out=$(KIT_SCRATCH_TEST_ROOT="$T" KIT_SCRATCH_REGISTRY="$T/planted.json" python3 -I "$LIB" x scan 2>&1)
case "$out" in *victim*) fail "running the library directly honoured a test registry" ;; *) pass ;; esac
# Never let a test reach the real registry with a deleting command (2026-11-25: this line used to run the installed
# free-check, which cleaned the owner's real roots). The fake HOME below must make the real tool refuse to delete.
out=$(HOME="$T" KIT_SCRATCH_TEST_ROOT="$T" KIT_SCRATCH_DF_CMD="echo 999" "$REALBIN" free-check --min-gb 99999999 2>&1); assert_eq 2 "$?" "the installed command refuses to delete under a HOME that is not the account home"
out=$(HOME="$T" "$REALBIN" clean --apply 2>&1); assert_eq 2 "$?" "installed clean --apply refuses under a foreign HOME"
exists "$T/victim/f" && pass || fail "victim survived"

# --- roots are bounded by allowed bases, even for a hand-edited registry
setup; reg
mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a root outside every allowed base is skipped, exit 4"
assert_contains "$out" "allowed base" "the skip names the allowed base rule"
exists "$R/a/f" && pass || fail "files under a root outside the bases survived"
exists "$D/precious.txt" && pass || fail "decoy survived"
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/decoy" --owner x 2>&1); assert_eq 2 "$?" "register refuses a root outside the bases"
mkdir -p "$T/bases/b1/root2/a" "$HOME/.config/routing-kit"; echo y > "$T/bases/b1/root2/a/f"; settime "$T/bases/b1" $((FUT - 7200))
"$BIN" register --root "$T/bases/b1/root2" --owner listed >/dev/null 2>&1
"$BIN" unregister --root "$R" >/dev/null
printf '%s\n' "$T/bases" > "$HOME/.config/routing-kit/scratch-bases"
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" clean --root "$T/bases/b1/root2" --apply 2>&1); assert_eq 0 "$?" "an owner-listed base makes the root valid"
exists "$T/bases/b1/root2/a" && fail "the listed base allowed cleaning" || pass
mkdir -p "$T/bases/whole"
"$BIN" unregister --root "$T/bases/b1/root2" >/dev/null 2>&1
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/bases" --owner whole 2>&1); assert_eq 0 "$?" "an owner-listed base can be registered as a whole"
"$BIN" unregister --root "$T/bases" >/dev/null 2>&1
KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/bases/b1/root2" --owner listed >/dev/null 2>&1
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/allowed" --owner builtin 2>&1); assert_eq 2 "$?" "a built-in base itself is still refused"
rm "$HOME/.config/routing-kit/scratch-bases"; ln -s "$T/x" "$HOME/.config/routing-kit/scratch-bases"
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" scan 2>&1); assert_contains "$out" "allowed base" "a symlinked bases file is not trusted"
rm "$HOME/.config/routing-kit/scratch-bases"
mkdir -p "$T/allowed/sub"
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/allowed" --owner x 2>&1); assert_eq 2 "$?" "a base itself is not a valid root"
out=$(KIT_SCRATCH_TEST_TEMP_BASE="$T/allowed" "$BIN" register --root "$T/allowed/sub" --owner x 2>&1); assert_eq 0 "$?" "a folder inside a base is valid"

# --- git inside scratch never runs the repo's own settings
setup; reg
mkdir -p "$T/src"; ( cd "$T/src" && env $GIT_ENV git init -q && echo c > c && git add . && env $GIT_ENV git commit -qm init ) >/dev/null 2>&1
git clone -q "$T/src" "$R/clone" 2>/dev/null
printf '#!/bin/bash\ntouch "%s/marker"\nexit 0\n' "$T" > "$T/fsm.sh"; chmod +x "$T/fsm.sh"
git -C "$R/clone" config core.fsmonitor "$T/fsm.sh"
git -C "$R/clone" status >/dev/null 2>&1
[ -e "$T/marker" ] && pass || fail "control: plain git should have run the fsmonitor hook"
rm -f "$T/marker"
settime "$R" $((FUT - 7200))
"$BIN" scan >/dev/null 2>&1; "$BIN" clean --apply >/dev/null 2>&1
[ -e "$T/marker" ] && fail "a candidate repo's core.fsmonitor ran" || pass
exists "$R/clone" && fail "the clean pushed clone was removed" || pass

# Signature display must not start a verifier named by a nested checkout's config.
setup; reg
mkdir -p "$R/candidate/deep"; nested="$R/candidate/deep"
git -C "$nested" init -q
# Write a signed-looking commit directly: verification only needs the signature header.
tree=$(git -C "$nested" mktree </dev/null)
commit=$(printf 'tree %s\nauthor t <t@t> 1700000000 +0000\ncommitter t <t@t> 1700000000 +0000\ngpgsig -----BEGIN PGP SIGNATURE-----\n \n ZmFrZQ==\n -----END PGP SIGNATURE-----\n\nsigned-looking\n' "$tree" | git -C "$nested" hash-object -t commit -w --stdin)
git -C "$nested" update-ref HEAD "$commit"
printf '#!/bin/sh\ntouch "%s/signature-ran"\nexit 1\n' "$T" > "$T/verifier"; chmod +x "$T/verifier"
git -C "$nested" config log.showSignature true
git -C "$nested" config gpg.program "$T/verifier"
git -C "$nested" log -1 --format=%H >/dev/null 2>&1
exists "$T/signature-ran" && pass || fail "control: plain git log runs the configured signature verifier"
rm -f "$T/signature-ran"
# stash list uses log too; the same commit can stand in for a signed stash entry.
git -C "$nested" update-ref --create-reflog refs/stash "$commit"
git -C "$nested" stash list --no-show-signature >/dev/null 2>&1
assert_eq 0 "$?" "git accepts --no-show-signature for stash list"
rm -f "$T/signature-ran"
settime "$R" $((FUT - 7200))
"$BIN" scan >/dev/null 2>&1
exists "$T/signature-ran" && fail "scratch scan ran a nested repo's signature verifier" || pass
rm -f "$T/signature-ran"
"$BIN" clean --apply >/dev/null 2>&1
exists "$T/signature-ran" && fail "scratch clean ran a nested repo's signature verifier" || pass
exists "$nested" && pass || fail "the nested checkout with a stash stays"
# Without a stash, reach the separate branch-log check as well.
git -C "$nested" update-ref -d refs/stash
settime "$R" $((FUT - 7200))
rm -f "$T/signature-ran"
"$BIN" scan >/dev/null 2>&1
exists "$T/signature-ran" && fail "scratch branch log ran a nested repo's signature verifier" || pass
rm -f "$T/signature-ran"
"$BIN" clean --apply >/dev/null 2>&1
exists "$T/signature-ran" && fail "scratch clean branch log ran a nested repo's signature verifier" || pass
exists "$nested" && pass || fail "the nested checkout with an unpushed commit stays"

# --- nested checkouts: protect keeps unpushed work, discard does not
setup; reg
mkdir -p "$T/src"; ( cd "$T/src" && env $GIT_ENV git init -q && echo c > c && git add . && env $GIT_ENV git commit -qm init ) >/dev/null 2>&1
mkdir -p "$R/runA" "$R/runB" "$R/runC" "$R/runD"
git clone -q "$T/src" "$R/runA/inner" 2>/dev/null                                   # clean clone
git clone -q "$T/src" "$R/runB/deep" 2>/dev/null; ( cd "$R/runB/deep" && echo n > n && git add . && env $GIT_ENV git commit -qm local ) >/dev/null 2>&1   # unpushed commit
git clone -q "$T/src" "$R/runC/deep" 2>/dev/null; echo u > "$R/runC/deep/untracked"   # uncommitted
git clone -q "$T/src" "$R/runD/deep" 2>/dev/null; ( cd "$R/runD/deep" && echo s > s && git add s && git stash -q ) >/dev/null 2>&1   # stash
settime "$R" $((FUT - 7200))
scan=$("$BIN" scan 2>&1)
assert_contains "$scan" "unpushed git work in deep" "the reason names the nested path"
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/runA" && fail "a candidate with only a clean nested clone removed" || pass
exists "$R/runB/deep/n" && pass || fail "nested unpushed commit kept (protect)"
exists "$R/runC/deep/untracked" && pass || fail "nested uncommitted change kept (protect)"
exists "$R/runD/deep/s" && fail "stash fixture should have removed s from the tree" || true
exists "$R/runD/deep" && pass || fail "nested stash kept (protect)"
"$BIN" unregister --root "$R" >/dev/null; regd
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/runB" && fail "discard root removed nested unpushed work" || pass
exists "$R/runC" && fail "discard root removed nested uncommitted work" || pass
assert_contains "$("$BIN" roots)" "nested git: discard" "roots shows the discard setting"
out=$("$BIN" register --root "$R" --owner x --nested-git bogus 2>&1); assert_eq 2 "$?" "a bad --nested-git value is a usage error"

# --- worktrees: protect checks them before git worktree remove
setup; reg
mkdir -p "$T/bare" ; git init -q --bare "$T/bare" 2>/dev/null
mkdir -p "$T/main"; ( cd "$T/main" && env $GIT_ENV git init -q && git remote add origin "$T/bare" && echo c > c && git add . && env $GIT_ENV git commit -qm init && git push -q origin HEAD:refs/heads/trunk && git fetch -q origin ) >/dev/null 2>&1
( cd "$T/main" && git branch --set-upstream-to=origin/trunk >/dev/null 2>&1; git worktree add -q "$R/wclean" -b wclean origin/trunk && git worktree add -q "$R/wdirty" -b wdirty origin/trunk ) >/dev/null 2>&1
echo d > "$R/wdirty/untracked.txt"
settime "$R" $((FUT - 7200))
"$BIN" clean --apply >/dev/null 2>&1
exists "$R/wclean" && fail "a clean pushed worktree removed" || pass
exists "$R/wdirty/untracked.txt" && pass || fail "a dirty worktree kept (protect)"
assert_eq 2 "$(git -C "$T/main" worktree list | grep -c .)" "main keeps its own checkout plus the kept worktree"
assert_eq "c" "$(cat "$T/main/c")" "main repo intact"

# --- root identity survives a changed device number (macOS changes it at every restart)
# KIT_SCRATCH_DEV_SHIFT adds a number to every st_dev the tool sees (test mode only); KIT_SCRATCH_NO_BIRTH
# makes the tool act as on a platform without a creation time (Linux).
HAS_BIRTH=$(python3 -I -c 'import os; print(1 if hasattr(os.lstat("/"), "st_birthtime") else 0)')
regjq() { /usr/bin/jq -r "$1" "$KIT_SCRATCH_REGISTRY"; }
if [ "$HAS_BIRTH" = 1 ]; then
  setup; reg
  assert_eq "true" "$(regjq '.[0] | (.birth | type) == "number"')" "register records the creation time"
  assert_eq "true" "$(regjq '.[0] | (.dev | type) == "number" and (.ino | type) == "number"')" "register still records dev and ino"
  mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
  out=$(KIT_SCRATCH_DEV_SHIFT=1 "$BIN" clean --apply 2>&1); assert_eq 0 "$?" "a root with a creation time survives a changed device number"
  exists "$R/a" && fail "the root worked after the device number changed" || pass
  mkdir -p "$R/b"; settime "$R" $((FUT - 7200))
  mv "$R" "$T/root.orig"; mkdir "$R"; mkdir "$R/fresh"; settime "$R" $((FUT - 7200))
  out=$(KIT_SCRATCH_DEV_SHIFT=1 "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a replaced folder is skipped even when the device number changed"
  assert_contains "$out" "not the folder that was registered" "the replaced folder is named as such"
  exists "$R/fresh" && pass || fail "the replacing folder survived"
  rm -r "$R"; mv "$T/root.orig" "$R"
  out=$("$BIN" scan 2>&1); assert_eq 0 "$?" "the original folder works again"
  # same inode but a different creation time is not the same folder
  /usr/bin/jq '.[0].birth = 1000' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
  out=$("$BIN" scan 2>&1); assert_eq 4 "$?" "a creation time that differs means another folder"

  # an old entry (dev and ino only) that matches gets its creation time written, then survives a changed device
  setup; reg
  /usr/bin/jq 'del(.[0].birth)' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
  assert_eq "null" "$(regjq '.[0].birth')" "fixture: an old entry has no creation time"
  mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
  out=$("$BIN" scan 2>&1); assert_eq 0 "$?" "an old entry that matches works"
  assert_eq "null" "$(regjq '.[0].birth')" "a preview (scan) does not write the creation time"
  mkdir -p "$R/b"; echo x > "$R/b/f"; settime "$R" $((FUT - 7200))
  out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "clean --apply works on an old entry that matches"
  assert_eq "true" "$(regjq '.[0] | (.birth | type) == "number"')" "a matching old entry gets its creation time in clean --apply"
  mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
  out=$(KIT_SCRATCH_DEV_SHIFT=1 "$BIN" clean --apply 2>&1); assert_eq 0 "$?" "the upgraded entry survives a changed device number"
  exists "$R/a" && fail "the upgraded root worked" || pass

  # an old entry with a changed device number is skipped with the new message, and is not upgraded
  setup; reg
  /usr/bin/jq 'del(.[0].birth)' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
  mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
  out=$(KIT_SCRATCH_DEV_SHIFT=1 "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "an old entry with a changed device number is skipped"
  assert_contains "$out" "the disk's device number changed (it does after a restart) and no creation time was recorded; register it again" "the skip says what to do"
  exists "$R/a/f" && pass || fail "files under the skipped old entry survived"
  assert_eq "null" "$(regjq '.[0].birth')" "a mismatching old entry is not upgraded"
fi
# without a creation time (Linux): dev and ino must match, and nothing is recorded
setup; KIT_SCRATCH_NO_BIRTH=1 "$BIN" register --root "$R" --owner t-owner >/dev/null 2>&1
assert_eq "null" "$(regjq '.[0].birth')" "no creation time is recorded where the platform has none"
mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
out=$(KIT_SCRATCH_NO_BIRTH=1 KIT_SCRATCH_DEV_SHIFT=1 "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "without a creation time a changed device number skips the root"
assert_contains "$out" "register it again" "the skip says to register again"
out=$(KIT_SCRATCH_NO_BIRTH=1 "$BIN" clean --apply 2>&1); assert_eq 0 "$?" "without a creation time a full dev and ino match works"
assert_eq "null" "$(regjq '.[0].birth')" "nothing is written without a platform creation time"

# --- the kit's folder for throwaway clones: dir, new
setup; KD="$HOME/.cache/routing-kit/scratch"
out=$("$BIN" dir 2>&1); assert_eq 0 "$?" "dir exits 0"
assert_eq "$KD" "$out" "dir prints the kit's folder under the account home"
exists "$HOME/.cache" && fail "dir created something" || pass
exists "$KIT_SCRATCH_REGISTRY" && fail "dir registered something" || pass
out=$("$BIN" dir extra 2>&1); assert_eq 2 "$?" "dir takes no arguments"

P1=$("$BIN" new demo 2>&1); assert_eq 0 "$?" "new exits 0"
case "$P1" in "$KD"/????-??-??-demo-??????) pass ;; *) fail "new prints <folder>/<date>-demo-<6 chars> (got [$P1])" ;; esac
[ -d "$P1" ] && pass || fail "new made the folder"
assert_eq "700" "$(test_mode "$P1")" "the new folder is mode 700"
assert_eq "700" "$(test_mode "$KD")" "the kit folder is mode 700"
assert_eq "1" "$(regjq 'length')" "new registered the kit folder"
assert_eq "$KD" "$(regjq '.[0].root')" "the entry is the kit folder"
assert_eq "kit-disposable" "$(regjq '.[0].owner')" "owner is kit-disposable"
assert_eq "1440" "$(regjq '.[0].min_age_minutes')" "min age is 1440 minutes"
assert_eq "discard" "$(regjq '.[0].nested_git')" "nested git is discard"
assert_eq "true" "$(regjq '.[0].kit')" "the entry carries the kit marker"
assert_eq "null" "$(regjq '.[0].in_use_cmd')" "there is no in-use command"
P2=$("$BIN" new demo 2>&1); assert_eq 0 "$?" "a second new exits 0"
assert_eq "1" "$(regjq 'length')" "a second new adds no second entry"
[ "$P1" != "$P2" ] && [ -d "$P2" ] && pass || fail "two calls with the same name give two folders"
assert_contains "$("$BIN" roots)" "$KD" "roots shows the kit folder"
for nm in '../x' '../../etc' 'a b/c' '' '/abs/olute' '..' 'ÄÖ'; do
  p=$("$BIN" new "$nm" 2>&1); c=$?
  assert_eq 0 "$c" "new with the name [$nm] works"
  case "$p" in "$KD"/*) [ "$(dirname "$p")" = "$KD" ] && pass || fail "name [$nm] escaped the folder: $p" ;; *) fail "name [$nm] escaped the folder: $p" ;; esac
  base=$(basename "$p")
  case "$base" in *[!a-z0-9-]*) fail "name [$nm] left odd characters in [$base]" ;; *) pass ;; esac
done
long=$(printf 'A%.0s' $(seq 1 100)); p=$("$BIN" new "$long"); b=$(basename "$p")
assert_eq "$((10 + 1 + 40 + 1 + 6))" "${#b}" "a long name is cut to 40 characters"
out=$("$BIN" new 2>&1); assert_eq 2 "$?" "new without a name is a usage error"
out=$("$BIN" new a b 2>&1); assert_eq 2 "$?" "new with two names is a usage error"
exists "$T/home/x" || exists "$HOME/.cache/x" && fail "a strange name escaped" || pass

# new after the folder was removed and made again
setup; KD="$HOME/.cache/routing-kit/scratch"
"$BIN" new one >/dev/null; rm -r "$KD"; mkdir "$KD"
P=$("$BIN" new two 2>&1); assert_eq 0 "$?" "new works after the folder was removed and made again"
[ -d "$P" ] && pass || fail "the folder was made in the new kit folder"
assert_eq "1" "$(regjq 'length')" "still one entry after re-registering"
out=$("$BIN" scan 2>&1); assert_eq 0 "$?" "the re-registered kit folder is valid"
# an entry the owner made for the kit's path (no kit marker) is never replaced by new
setup; KD="$HOME/.cache/routing-kit/scratch"; mkdir -p "$KD"
"$BIN" register --root "$KD" --owner the-owner --min-age 5000 --in-use-cmd "echo /nothing" >/dev/null 2>&1
cp "$KIT_SCRATCH_REGISTRY" "$T/reg.before"
out=$("$BIN" new x 2>&1); assert_eq 2 "$?" "new refuses when the owner registered the kit folder himself"
assert_contains "$out" "unregister" "the message says how to let the kit manage it"
cmp -s "$KIT_SCRATCH_REGISTRY" "$T/reg.before" && pass || fail "the owner's registry entry was changed"
assert_eq "0" "$(ls "$KD" | wc -l | tr -d ' ')" "nothing was made under the owner's folder"
# a kit folder that is a symlink is refused
setup; KD="$HOME/.cache/routing-kit/scratch"; mkdir -p "$HOME/.cache/routing-kit" "$T/elsewhere"; ln -s "$T/elsewhere" "$KD"
out=$("$BIN" new x 2>&1); assert_eq 2 "$?" "new refuses a kit folder that is a link"
assert_eq "0" "$(ls "$T/elsewhere" | wc -l | tr -d ' ')" "nothing was made behind the link"

# the disposable folder is an ordinary root: things idle for a day go at the next clean
setup; KD="$HOME/.cache/routing-kit/scratch"
P=$("$BIN" new old); echo x > "$P/f"; settime "$P" $((FUT - 7200 * 20))  # not $KD: an older mtime would also move its creation time back
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "clean treats the kit folder like any root"
exists "$P" && fail "an item idle for a day was cleaned" || pass
P=$("$BIN" new young); echo x > "$P/f"
unset KIT_SCRATCH_NOW; "$BIN" clean --apply >/dev/null 2>&1
exists "$P/f" && pass || fail "a young item in the kit folder survived a normal clean"

# --- clean --item: delete one thing in the kit folder now
setup; KD="$HOME/.cache/routing-kit/scratch"
P=$("$BIN" new job); echo x > "$P/f"
out=$("$BIN" clean --item "$P" 2>&1); assert_eq 0 "$?" "a dry run exits 0"
assert_contains "$out" "$P" "the dry run names the item"
assert_contains "$out" "dry run" "the dry run says so"
exists "$P/f" && pass || fail "a dry run deleted nothing"
out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 0 "$?" "clean --item --apply exits 0"
exists "$P" && fail "a fresh item was deleted at once" || pass
exists "$KD" && pass || fail "the kit folder itself survived"
assert_contains "$(cat "$HOME/.local/state/kit-scratch/log")" "$P" "the deletion is logged"
assert_contains "$(cat "$HOME/.local/state/kit-scratch/log")" "kit-disposable" "the log names the owner"
# a trailing slash is the same item
P=$("$BIN" new slash); "$BIN" clean --item "$P/" --apply >/dev/null 2>&1; exists "$P" && fail "a trailing slash is fine" || pass
# outside the folder, the folder itself, nested paths, other roots
echo keep > "$D/more.txt"
out=$("$BIN" clean --item "$D/precious.txt" --apply 2>&1); assert_eq 2 "$?" "a path outside the kit folder is refused"
exists "$D/precious.txt" && pass || fail "the outside file survived"
out=$("$BIN" clean --item "$KD" --apply 2>&1); assert_eq 2 "$?" "the kit folder itself is refused"
exists "$KD" && pass || fail "the kit folder survived"
P=$("$BIN" new nest); mkdir -p "$P/a/b"; echo n > "$P/a/b/f"
out=$("$BIN" clean --item "$P/a" --apply 2>&1); assert_eq 2 "$?" "a nested path is refused"
out=$("$BIN" clean --item "$P/a/b/f" --apply 2>&1); assert_eq 2 "$?" "a deeper path is refused"
exists "$P/a/b/f" && pass || fail "the nested file survived"
out=$("$BIN" clean --item "$KD/../scratch/$(basename "$P")/a" --apply 2>&1); assert_eq 2 "$?" "a dotted path into a nested folder is refused"
out=$("$BIN" clean --item "$KD/nothing-here" --apply 2>&1); assert_eq 2 "$?" "a missing item is refused"
out=$("$BIN" clean --item relative --apply 2>&1); assert_eq 2 "$?" "a relative path is refused"
out=$("$BIN" clean --item "$P" --root "$KD" --apply 2>&1); assert_eq 2 "$?" "--item together with --root is a usage error"
exists "$P/a/b/f" && pass || fail "the usage error deleted nothing"
# another registered root keeps its own min age
reg; mkdir -p "$R/young"; echo y > "$R/young/f"
out=$("$BIN" clean --item "$R/young" --apply 2>&1); assert_eq 2 "$?" "a path in another registered root is refused"
exists "$R/young/f" && pass || fail "the other root's item survived"
# a hand-edited kit marker on another root does not widen --item
/usr/bin/jq '(.[] | select(.root == "'"$R"'")) += {kit: true}' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
out=$("$BIN" clean --item "$R/young" --apply 2>&1); assert_eq 2 "$?" "a kit marker on another root does not make it the kit folder"
exists "$R/young/f" && pass || fail "the marked root's item survived"
# a link in the folder pointing outside is removed, its target stays
ln -s "$D" "$KD/outlink"
out=$("$BIN" clean --item "$KD/outlink" --apply 2>&1); assert_eq 0 "$?" "a link in the kit folder is removed"
exists "$KD/outlink" && fail "the link went" || pass
exists "$D/precious.txt" && pass || fail "the link's target survived"
# a link elsewhere that points into the kit folder is not an item
P=$("$BIN" new viaother); ln -s "$P" "$T/linkin"
out=$("$BIN" clean --item "$T/linkin" --apply 2>&1); assert_eq 2 "$?" "a link outside the kit folder is refused"
exists "$P" && pass || fail "the target of the outside link survived"
# in use: open by a process, working folder of a process, open-check unknown
P=$("$BIN" new busy); echo b > "$P/f"; echo "$P" > "$KIT_STUB_OPEN"
out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "an item a process has open is kept, exit 4"
assert_contains "$out" "open by a process" "the reason is on stderr"
exists "$P/f" && pass || fail "the open item survived"
: > "$KIT_STUB_OPEN"
out=$(KIT_SCRATCH_LSOF=/nonexistent "$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "an unknown open-check keeps the item"
exists "$P/f" && pass || fail "the item with an unknown open-check survived"
cat > "$T/lsof" <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn%s\n' "$KIT_STUB_CWD"; exit 0 ;; esac
exit 1
STUB
out=$(KIT_STUB_CWD="$P/f" "$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "a process working inside the item keeps it"
exists "$P/f" && pass || fail "the item with a working process survived"
# under a foreign HOME the installed command refuses to delete
out=$(HOME="$T" "$REALBIN" clean --item "$P" --apply 2>&1); assert_eq 2 "$?" "installed clean --item --apply refuses under a foreign HOME"
exists "$P/f" && pass || fail "the item survived the foreign HOME"
# the installed command has no test switches for the new things
out=$(KIT_SCRATCH_DEV_SHIFT=1 KIT_SCRATCH_NO_BIRTH=1 "$REALBIN" dir 2>&1); assert_eq 0 "$?" "the installed dir works"


# ======== review round: same folder under another spelling, links in the kit folder's path, races ========
RACE="$ROOT/tests/kit-scratch-race-test"

# --- finding 1: ownership and overlap are decided by what a folder is, not by its spelling
setup; KP="$HOME/.cache/routing-kit"; mkdir -p "$KP/Scratch"
if [ -d "$KP/scratch" ]; then
  "$BIN" register --root "$KP/Scratch" --owner the-owner --min-age 5000 >/dev/null 2>&1
  cp "$KIT_SCRATCH_REGISTRY" "$T/reg.before"
  out=$("$BIN" new x 2>&1); assert_eq 2 "$?" "new refuses when the owner registered the kit folder under another spelling"
  cmp -s "$KIT_SCRATCH_REGISTRY" "$T/reg.before" && pass || fail "the registry changed behind the owner's other spelling"
  assert_eq "0" "$(ls "$KP/Scratch" | wc -l | tr -d ' ')" "nothing was made in the owner's folder"
  setup; KP="$HOME/.cache/routing-kit"; "$BIN" new a >/dev/null
  out=$("$BIN" register --root "$KP/SCRATCH" --owner o 2>&1); assert_eq 2 "$?" "register refuses the kit folder under another spelling"
  assert_contains "$out" "same folder" "the refusal says it is the same folder"
  mkdir -p "$KP/SCRATCH/sub"
  out=$("$BIN" register --root "$KP/SCRATCH/sub" --owner o 2>&1); assert_eq 2 "$?" "register refuses a folder inside a registered root under another spelling"
  assert_eq "1" "$(regjq 'length')" "no second entry was added"
else
  echo "SKIP: the temp area is case-sensitive; the same-folder spelling tests did not run" >&2
fi

# --- finding 2: nothing in the kit folder's path may be a link
setup; mkdir -p "$T/elsewhere/scratch" "$HOME/.cache"; chmod 755 "$T/elsewhere/scratch"; ln -s "$T/elsewhere" "$HOME/.cache/routing-kit"
out=$("$BIN" new x 2>&1); assert_eq 2 "$?" "new refuses a link in the middle of the kit folder's path"
assert_eq "755" "$(test_mode "$T/elsewhere/scratch")" "the folder behind the link was not chmodded"
assert_eq "0" "$(ls "$T/elsewhere/scratch" | wc -l | tr -d ' ')" "nothing was made behind the link"
exists "$KIT_SCRATCH_REGISTRY" && assert_eq "0" "$(regjq 'length')" "nothing was registered" || pass
setup; mkdir -p "$T/elsewhere/routing-kit/scratch"; ln -s "$T/elsewhere" "$HOME/.cache"
out=$("$BIN" new x 2>&1); assert_eq 2 "$?" "new refuses a link as ~/.cache"
assert_eq "0" "$(ls "$T/elsewhere/routing-kit/scratch" | wc -l | tr -d ' ')" "nothing was made behind the .cache link"

# --- finding 3: deletion works on the object that was checked, by descriptor
setup; reg; mkdir -p "$R/old"; echo x > "$R/old/f"; settime "$R" $((FUT - 7200))
out=$(RACE=swap "$RACE" clean --apply 2>&1); assert_eq 4 "$?" "an item swapped after the check is not deleted, exit 4"
exists "$R/old/precious" && pass || fail "the replacement that arrived after the check was deleted"
setup; reg; mkdir -p "$R/old" "$D/old"; echo x > "$R/old/f"; echo p > "$D/old/precious"; settime "$R" $((FUT - 7200))
out=$(RACE=redirect RACE_DECOY="$D" "$RACE" clean --apply 2>&1)
exists "$D/old/precious" && pass || fail "a root swapped for a link redirected the deletion"
exists "$T/root.moved/old" && fail "the checked item was deleted in the pinned root" || pass
# the holding folders are no candidates; only what was verified goes at the next clean, what was not is reported
setup; reg; mkdir -p "$R/.kit-scratch-verified/left/x" "$R/.kit-scratch-trash/unchecked/x" "$R/old"
echo l > "$R/.kit-scratch-verified/left/x/f"; echo u > "$R/.kit-scratch-trash/unchecked/x/f"; echo x > "$R/old/f"; settime "$R" $((FUT - 7200))
out=$("$BIN" scan 2>&1); echo "$out" | grep -E '^  (keep|delete) .*\.kit-scratch-' >/dev/null && fail "a holding folder was offered as a candidate" || pass
assert_contains "$out" "left unverified by an interrupted clean: $R/.kit-scratch-trash/unchecked" "scan names what an interrupted clean left unverified"
assert_contains "$("$BIN" report 2>&1)" "left unverified by an interrupted clean: $R/.kit-scratch-trash/unchecked" "report names it too"
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "clean with leftovers in the holding folders exits 0"
exists "$R/.kit-scratch-verified/left/x/f" && pass || fail "a hand-placed folder in the verified folder was deleted (no record)"
exists "$R/.kit-scratch-trash/unchecked/x/f" && pass || fail "an unverified leftover was deleted"
exists "$R/old" && fail "the item was deleted" || pass
exists "$R/.kit-scratch-trash" && pass || fail "the unverified folder stays"
# a crash right after the move (before the identity check) leaves the item unverified: reported, never deleted
setup; reg; mkdir -p "$R/old"; echo x > "$R/old/f"; settime "$R" $((FUT - 7200))
out=$(RACE=crash "$RACE" clean --apply 2>&1); assert_eq 9 "$?" "fixture: the clean was interrupted right after the move"
exists "$R/old" && fail "fixture: the item was moved out" || pass
out=$("$BIN" scan 2>&1)
assert_contains "$out" "left unverified by an interrupted clean: $R/.kit-scratch-trash/" "an item left by a crash is reported by scan"
out=$("$BIN" clean --apply 2>&1)
assert_eq 1 "$(find "$R/.kit-scratch-trash" -name f | wc -l | tr -d ' ')" "the next clean did not delete what was never verified"
assert_contains "$("$BIN" report 2>&1)" "left unverified by an interrupted clean" "report names it after the next clean too"
# a nested empty folder is deleted the same way
setup; reg; mkdir -p "$R/mixed/inner/empty"; echo y > "$R/mixed/keepfile"; settime "$R" $((FUT - 7200)); settime "$R/mixed/keepfile" $((FUT - 60))
"$BIN" clean --apply >/dev/null 2>&1; exists "$R/mixed/inner" && fail "a nested empty folder was deleted through the holding folder" || pass

# --- finding 8: registry writers never undo each other
setup; reg; /usr/bin/jq 'del(.[0].birth)' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
if [ "$HAS_BIRTH" = 1 ]; then
  RACE=unreg RACE_ROOT="$R" "$RACE" clean --apply >/dev/null 2>&1
  assert_eq "0" "$(regjq 'length')" "an upgrade does not bring back a root the owner unregistered meanwhile"
fi
# many writers at once: every entry survives
setup
for i in 1 2 3 4 5 6 7 8; do mkdir -p "$T/many$i"; done
for i in 1 2 3 4 5 6 7 8; do "$BIN" register --root "$T/many$i" --owner o$i >/dev/null 2>&1 & done
for i in 1 2 3 4; do "$BIN" new job$i >/dev/null 2>&1 & done
wait
assert_eq "9" "$(regjq 'length')" "eight registers and the kit folder all survived concurrent writers"
# the owner check of new is inside the same step as its write
setup; KD="$HOME/.cache/routing-kit/scratch"; mkdir -p "$KD" "$HOME/.config" ; : > "$T/ready"
python3 -I - "$KIT_SCRATCH_REGISTRY.lock" "$T/ready" "$T/go" <<'PY' &
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], 'w').write('locked')
while not os.path.exists(sys.argv[3]):
    time.sleep(0.05)
PY
HOLDER=$!
for i in $(seq 1 100); do [ -s "$T/ready" ] && break; sleep 0.05; done
"$BIN" new late > "$T/new.out" 2>&1 & NEWPID=$!
sleep 0.5
printf '[{"root": "%s", "owner": "the-owner", "min_age_minutes": 5000, "dev": 1, "ino": 1}]\n' "$KD" > "$KIT_SCRATCH_REGISTRY"
cp "$KIT_SCRATCH_REGISTRY" "$T/reg.before"; : > "$T/go"
wait $NEWPID; code=$?; wait $HOLDER
assert_eq 2 "$code" "new that waited for the lock sees an owner entry written meanwhile"
cmp -s "$KIT_SCRATCH_REGISTRY" "$T/reg.before" && pass || fail "new replaced the owner entry that appeared while it waited"

# --- finding 9: clean --item and the open-file check
stub_lsof() { cat > "$T/lsof"; chmod +x "$T/lsof"; }
setup; P=$("$BIN" new busy); echo b > "$P/out"; echo "$P/out" > "$KIT_STUB_OPEN"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
case " $* " in *" +D -"*) echo "lsof: usage (the folder must follow +D directly)" >&2; exit 1 ;; esac
last="${!#}"
case " $* " in *" +D "*) grep -q "^$last/" "$KIT_STUB_OPEN" && { printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nsleep 4242 user 3r REG 1,1 0 42 /held\n'; exit 0; }; exit 1 ;; esac
grep -qxF "$last" "$KIT_STUB_OPEN" && { printf 'COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\nsleep 4242 user 3r REG 1,1 0 42 /held\n'; exit 0; }
exit 1
STUB
out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "a folder with a file open below it is kept by clean --item"
assert_contains "$out" "open by a process" "the reason is on stderr"
exists "$P/out" && pass || fail "the folder with the open file survived"
: > "$KIT_STUB_OPEN"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
case " $* " in *" +D -"*) echo "lsof: usage (the folder must follow +D directly)" >&2; exit 1 ;; esac
case " $* " in *" +D "*) sleep 5; exit 1 ;; esac
exit 1
STUB
out=$(KIT_SCRATCH_DEEP_TIMEOUT=1 "$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "a listing that timed out keeps the item"
assert_contains "$out" "open-check unknown" "the timeout reads as cannot tell"
exists "$P/out" && pass || fail "the item survived a timed-out listing"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" +D "*) exit 2 ;; esac
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
exit 1
STUB
out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "a failed listing (exit 2) keeps the item"
exists "$P/out" && pass || fail "the item survived a failed listing"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
case " $* " in *" +D -"*) echo "lsof: usage (the folder must follow +D directly)" >&2; exit 1 ;; esac
exit 1
STUB
out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 0 "$?" "with nothing open the item is deleted"
# a failed process listing is never a valid "nothing open", in the sweep either
setup; reg; mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) exit 2 ;; esac
exit 1
STUB
out=$("$BIN" clean --apply 2>&1)
exists "$R/a/f" && pass || fail "a failed process listing counted as nothing open"
assert_contains "$out" "open-check unknown" "the sweep says it could not tell"

# --- finding 2 (round 2): the real lsof, a busy folder is kept, a free one goes
LSOF_REAL=$(command -v lsof 2>/dev/null)
if [ -n "$LSOF_REAL" ]; then
  setup; export KIT_SCRATCH_LSOF="$LSOF_REAL"; P=$("$BIN" new reallsof); echo b > "$P/held"; echo c > "$P/other"
  python3 -I -c 'import sys, time; f = open(sys.argv[1]); open(sys.argv[2], "w").write("r"); time.sleep(120)' "$P/held" "$T/held.ready" &
  HOLDPID=$!
  for i in $(seq 1 100); do [ -s "$T/held.ready" ] && break; sleep 0.1; done
  out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "real lsof: a folder with a file held open by a process is kept"
  assert_contains "$out" "open by a process" "real lsof: the reason says so"
  exists "$P/held" && pass || fail "real lsof: the folder with the open file survived"
  kill "$HOLDPID" 2>/dev/null; wait "$HOLDPID" 2>/dev/null
  out=$("$BIN" clean --item "$P" --apply 2>&1); assert_eq 0 "$?" "real lsof: with the file closed the folder is deleted"
  exists "$P" && fail "real lsof: the closed folder was not deleted" || pass
  # a stand-in lsof that prints usage on stderr and exits 1 with no output is "cannot tell", not "nothing open"
  P=$("$BIN" new realusage); echo b > "$P/f"
  cat > "$T/lsof" <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
echo "lsof: usage: something is wrong" >&2; exit 1
STUB
  chmod +x "$T/lsof"
  out=$(KIT_SCRATCH_LSOF="$T/lsof" "$BIN" clean --item "$P" --apply 2>&1); assert_eq 4 "$?" "a listing that failed with a usage message keeps the item"
  assert_contains "$out" "open-check unknown" "the failed listing reads as cannot tell"
  exists "$P/f" && pass || fail "the item survived a listing that printed usage"
else
  echo "SKIP: no lsof on this machine; the real-lsof test did not run" >&2
fi

# --- row 9 (round 2): a cwd listing that exits 1 with partial output is not a complete snapshot
setup; reg; mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
cat > "$T/lsof" <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/somewhere/else\n'; exit 1 ;; esac
exit 1
STUB
chmod +x "$T/lsof"
out=$("$BIN" clean --apply 2>&1)
exists "$R/a/f" && pass || fail "a partial process listing (exit 1) counted as a full snapshot"
assert_contains "$out" "open-check unknown" "the sweep says it could not tell after a partial listing"
cat > "$T/lsof" <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/somewhere/else\n'; echo "lsof: WARNING something" >&2; exit 0 ;; esac
exit 1
STUB
out=$("$BIN" clean --apply 2>&1)
exists "$R/a/f" && pass || fail "a process listing that complained on stderr counted as a full snapshot"

# --- finding 3 (round 2): a registered worktree is checked again right before git removes it
setup; regd
mkdir -p "$T/main" "$R/cand"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/cand/wt" -b wtrace ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
out=$(RACE=wtswap "$RACE" clean --apply 2>&1); assert_eq 4 "$?" "a worktree swapped after the scan is kept, exit 4"
exists "$R/cand/wt/precious" && pass || fail "the replacement that arrived before git ran was removed by git"
assert_contains "$out" "changed" "the refusal says it changed"
setup; regd
mkdir -p "$T/main" "$R/cand"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/cand/wt" -b wtok ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "an unchanged registered worktree inside a candidate is still removed"
exists "$R/cand" && fail "the candidate with a registered worktree was not removed" || pass
assert_eq 0 "$(git -C "$T/main" worktree list | grep -c prunable)" "no prunable worktree left after removing a nested one"

# --- finding 11, second half (round 2): a preview writes nothing, not even the creation-time upgrade
if [ "$HAS_BIRTH" = 1 ]; then
  setup; reg; /usr/bin/jq 'del(.[0].birth)' "$KIT_SCRATCH_REGISTRY" > "$T/r2.json" && mv "$T/r2.json" "$KIT_SCRATCH_REGISTRY"
  mkdir -p "$R/a"; echo x > "$R/a/f"; settime "$R" $((FUT - 7200))
  fp() { python3 -I -c 'import hashlib, os, sys
p = sys.argv[1]; st = os.stat(p)
print(st.st_ino, st.st_mtime_ns, hashlib.sha256(open(p, "rb").read()).hexdigest(), sorted(os.listdir(os.path.dirname(p))))' "$KIT_SCRATCH_REGISTRY"; }
  before=$(fp); sleep 1.1
  "$BIN" scan >/dev/null 2>&1; "$BIN" scan --json >/dev/null 2>&1; "$BIN" report >/dev/null 2>&1
  "$BIN" roots >/dev/null 2>&1; "$BIN" dir >/dev/null 2>&1; "$BIN" clean >/dev/null 2>&1; "$BIN" clean --root "$R" >/dev/null 2>&1
  assert_eq "$before" "$(fp)" "scan, report, roots, dir and a clean without --apply leave the registry and its folder exactly as they were"
  assert_eq "null" "$(regjq '.[0].birth')" "the old entry still has no creation time after the previews"
  KD="$HOME/.cache/routing-kit/scratch"
  "$BIN" clean --apply >/dev/null 2>&1
  assert_eq "true" "$(regjq '.[0] | (.birth | type) == "number"')" "clean --apply does the upgrade"
fi

# ======== fix round 3 ========

# --- item 1: every deleting command asks about files open below the item (real lsof, a real holding process)
if [ -n "$LSOF_REAL" ]; then
  for mode in root all; do
    setup; export KIT_SCRATCH_LSOF="$LSOF_REAL"; reg; mkdir -p "$R/old/a/b"; echo h > "$R/old/a/b/held"; settime "$R" $((FUT - 7200))
    python3 -I -c 'import sys, time; f = open(sys.argv[1]); open(sys.argv[2], "w").write("r"); time.sleep(120)' "$R/old/a/b/held" "$T/held.ready" &
    HOLDPID=$!
    for i in $(seq 1 100); do [ -s "$T/held.ready" ] && break; sleep 0.1; done
    if [ "$mode" = root ]; then out=$("$BIN" clean --root "$R" --apply 2>&1); else out=$("$BIN" clean --apply 2>&1); fi
    assert_eq 4 "$?" "real lsof, sweep ($mode): a folder with a file held open two levels down is kept, exit 4"
    exists "$R/old/a/b/held" && pass || fail "real lsof, sweep ($mode): the folder with the open file was deleted"
    assert_contains "$out" "open by a process" "real lsof, sweep ($mode): the reason says so"
    kill "$HOLDPID" 2>/dev/null; wait "$HOLDPID" 2>/dev/null
    if [ "$mode" = root ]; then out=$("$BIN" clean --root "$R" --apply 2>&1); else out=$("$BIN" clean --apply 2>&1); fi
    exists "$R/old" && fail "real lsof, sweep ($mode): with the file closed the folder was not deleted" || pass
  done
else
  echo "SKIP: no lsof on PATH; real-lsof sweep tests did not run" >&2
fi
# the descendant question has three answers in the sweep too: a failed or slow listing keeps the item
setup; reg; mkdir -p "$R/a/b"; echo x > "$R/a/b/f"; settime "$R" $((FUT - 7200))
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" +D "*) exit 2 ;; esac
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
exit 1
STUB
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "sweep: a failed descendant listing keeps the item"
exists "$R/a/b/f" && pass || fail "sweep: the item was deleted after a failed descendant listing"
assert_contains "$out" "open-check unknown" "sweep: a failed descendant listing reads as cannot tell"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
case " $* " in *" +D "*) sleep 5; exit 1 ;; esac
exit 1
STUB
out=$(KIT_SCRATCH_SWEEP_TIMEOUT=1 "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "sweep: a descendant listing that hit its time limit keeps the item"
exists "$R/a/b/f" && pass || fail "sweep: the item was deleted after a timed-out descendant listing"
assert_contains "$out" "took longer than" "sweep: the time limit is named"
stub_lsof <<'STUB'
#!/bin/bash
case " $* " in *" -d cwd "*) printf 'p1\nfcwd\nn/\n'; exit 0 ;; esac
exit 1
STUB
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "sweep: a recognised complete 'nothing open' lets the item go"
exists "$R/a" && fail "sweep: the free item was not deleted" || pass

# --- item 2: a registered worktree is never removed through git by path; it is taken aside, checked and deleted
setup; regd
mkdir -p "$T/main" "$R/cand" "$T/shim"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/cand/wt" -b wtbind && git worktree add -q "$R/wtalone" -b wtalone ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "registered worktrees are removed, exit 0"
# The policy uses a fixed PATH; observe real git metadata instead of a PATH spy.
assert_eq 0 "$(find "$T/main/.git/worktrees" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l | tr -d ' ')" "git pruned both worktree registrations"
exists "$R/cand" && fail "the candidate with a worktree stayed" || pass
exists "$R/wtalone" && fail "a candidate that is itself a worktree stayed" || pass
assert_eq 1 "$(git -C "$T/main" worktree list | grep -c .)" "git worktree list no longer shows the removed worktrees"
assert_eq "code" "$(cat "$T/main/code.txt")" "main repo intact after binding removal"
# a locked worktree is kept (git's own refusal is not lost)
setup; regd
mkdir -p "$T/main"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/wtlock" -b wtlock && git worktree lock "$R/wtlock" ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 4 "$?" "a locked worktree is kept, exit 4"
exists "$R/wtlock/code.txt" && pass || fail "a locked worktree was deleted"
assert_contains "$out" "locked" "the reason says it is locked"
# swapped nested worktree: the replacement survives, nothing of it goes
setup; regd
mkdir -p "$T/main" "$R/cand"
( cd "$T/main" && env $GIT_ENV git init -q && echo code > code.txt && git add . && env $GIT_ENV git commit -qm init \
  && git worktree add -q "$R/cand/wt" -b wtswap2 ) >/dev/null 2>&1
settime "$R" $((FUT - 7200))
out=$(RACE=wtswap "$RACE" clean --apply 2>&1); assert_eq 4 "$?" "a swapped nested worktree keeps its candidate, exit 4"
exists "$R/cand/wt/precious" && pass || fail "the swapped-in folder was deleted"
exists "$R/cand/wt.aside/code.txt" && pass || fail "the original worktree was lost"

# --- item 3: the verified folder deletes only what carries this tool's record of it
setup; reg; mkdir -p "$R/old"; echo x > "$R/old/f"; settime "$R" $((FUT - 7200))
out=$(RACE=crashv "$RACE" clean --apply 2>&1); assert_eq 9 "$?" "fixture: the clean was interrupted after the move to the verified folder"
VF="$R/.kit-scratch-verified"
assert_eq 2 "$(ls "$VF" | wc -l | tr -d ' ')" "an item in the verified folder has a record next to it"
mkdir -p "$R/old2"; echo x > "$R/old2/f"; settime "$R" $((FUT - 7200))   # a clean sweeps the verified folder when it deletes something
out=$("$BIN" clean --apply 2>&1)
assert_eq 0 "$(ls "$VF" | wc -l | tr -d ' ')" "the next clean deleted the verified leftover and its record"
setup; reg; mkdir -p "$R/old"; echo x > "$R/old/f"; settime "$R" $((FUT - 7200))
RACE=crashv "$RACE" clean --apply >/dev/null 2>&1
VF="$R/.kit-scratch-verified"
LEFT=$(ls "$VF" | grep -v '\.record$')
mv "$VF/$LEFT" "$T/moved-away"; mkdir "$VF/$LEFT"; echo y > "$VF/$LEFT/f"      # same name, another folder: the record no longer fits
mkdir -p "$VF/by-hand/inner"; echo h > "$VF/by-hand/inner/f"; echo z > "$VF/stray-file"
settime "$R" $((FUT - 7200))
out=$("$BIN" scan 2>&1)
assert_contains "$out" "$VF/by-hand" "scan names a hand-placed entry in the verified folder"
assert_contains "$out" "$VF/$LEFT" "scan names an entry whose record does not fit"
mkdir -p "$R/old3"; echo x > "$R/old3/f"; settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); assert_eq 0 "$?" "clean with foreign entries in the verified folder exits 0"
exists "$VF/by-hand/inner/f" && pass || fail "a hand-placed folder in the verified folder was deleted"
exists "$VF/stray-file" && pass || fail "a hand-placed file in the verified folder was deleted"
exists "$VF/$LEFT/f" && pass || fail "an entry that does not match its record was deleted"
echo '{"junk": 1}' > "$VF/9999.9.record"
mkdir -p "$R/old4"; echo x > "$R/old4/f"; settime "$R" $((FUT - 7200))
"$BIN" clean --apply >/dev/null 2>&1
exists "$VF/9999.9.record" && fail "a record without an item was left behind" || pass

# --- item 4: a folder's mode is changed only through an opened descriptor of that folder, never by path
setup; reg; mkdir -p "$R/old/ro/inner"; echo x > "$R/old/ro/inner/f"; chmod 555 "$R/old/ro/inner" "$R/old/ro"; settime "$R" $((FUT - 7200))
: > "$T/chmod.calls"
out=$(RACE=nochmod RACE_LOG="$T/chmod.calls" "$RACE" clean --apply 2>&1); assert_eq 0 "$?" "a read-only tree is deleted with no path-based chmod, exit 0"
exists "$R/old" && fail "the read-only tree stayed" || pass
assert_eq 0 "$(wc -c < "$T/chmod.calls" | tr -d ' ')" "no chmod by path was attempted"
setup; reg; mkdir -p "$R/old/sealed"; echo x > "$R/old/sealed/f"; chmod 000 "$R/old/sealed"; settime "$R" $((FUT - 7200))
out=$("$BIN" clean --apply 2>&1); code=$?; chmod 700 "$R/old/sealed" 2>/dev/null
assert_eq 4 "$code" "a folder that cannot be opened is kept, exit 4"
assert_contains "$out" "delete failed" "the reason for a folder that cannot be opened is given"
exists "$R/old/sealed/f" && pass || fail "a sealed folder was changed or deleted"

# --- item 5: deletion never enters another filesystem
setup; reg; mkdir -p "$R/old/a" "$R/old/mnt"; echo x > "$R/old/a/f"; echo m > "$R/old/mnt/precious"; settime "$R" $((FUT - 7200))
out=$(KIT_SCRATCH_MOUNT_NAME=mnt "$BIN" clean --apply 2>&1); assert_eq 4 "$?" "an item holding another filesystem is kept, exit 4"
exists "$R/old/mnt/precious" && pass || fail "something below a mount point was deleted"
assert_contains "$out" "another filesystem" "the reason names the mount"
assert_contains "$out" "already removed stays removed" "the line says what was already removed stays removed"
assert_contains "$(cat "$HOME/.local/state/kit-scratch/log")" "another filesystem" "the log line has the reason"
exists "$R/old" && pass || fail "the kept item is not back at its place"
settime "$R" $((FUT - 7200)); out=$(KIT_SCRATCH_MOUNT_NAME=mnt "$BIN" clean --apply 2>&1)
exists "$R/old/mnt/precious" && pass || fail "a second clean entered the mount point"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
