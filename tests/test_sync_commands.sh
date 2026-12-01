#!/bin/bash
# tests/test_sync_commands.sh — tests for `kit-sync commands`.
. "$(dirname "$0")/lib.sh"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
PLUGIN_ROOT="$REPO_ROOT/plugins/routing-kit"
KS="$PLUGIN_ROOT/bin/kit-sync"
BASEPATH=/usr/bin:/bin:/usr/sbin:/sbin

# setup: a fresh home, kit home and an empty target folder that is on PATH.
setup() {
  s=$(mktmp)
  export HOME="$s/home" ROUTING_KIT_HOME="$s/kit"
  mkdir -p "$HOME" "$ROUTING_KIT_HOME" "$s/target"
  T="$s/target"
  PATH="$T:$BASEPATH"
}
run() { out=$("$KS" commands "$@" 2>&1); code=$?; }
count_files() { find "$1" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' '; }

# ---- 1. writes a working wrapper per command ----------------------------------
setup
run --dir "$T"
assert_eq 0 "$code" "1: exit 0"
n=0; missing=""
for f in "$PLUGIN_ROOT"/bin/*; do
  name=$(basename "$f")
  [ "$name" = kit-common ] && continue
  n=$((n + 1))
  [ -x "$T/$name" ] || missing="$missing $name"
done
assert_eq "" "$missing" "1: every kit command has a wrapper"
[ -e "$T/kit-common" ] && fail "1: kit-common (sourced helper) got a wrapper" || pass
assert_eq "$n" "$(count_files "$T")" "1: nothing else written to the folder"
assert_eq "755" "$(test_mode "$T/kit-retained")" "1: mode 755"
w=$(cat "$T/kit-retained")
assert_contains "$w" "# kit-retained: routing-kit wrapper (kit-sync commands)" "1: marker line"
assert_contains "$w" "exec $PLUGIN_ROOT/bin/kit-retained \"\$@\"" "1: exec of the real bin path"
res=$(cd / && kit-retained list 2>&1); rc=$?
assert_eq 0 "$rc" "1: wrapper runs by name"
assert_contains "$res" "retained" "1: wrapper output comes from kit-retained"
case "$out" in *"write $T/kit-retained"*) pass;; *) fail "1: output names written file: $out";; esac

# ---- 2. a second run changes nothing -------------------------------------------
before=$(cd "$T" && ls -l -T | md5)
sleep 1
run --dir "$T"
after=$(cd "$T" && ls -l -T | md5)
assert_eq "$before" "$after" "2: second run leaves every file as it was"
assert_contains "$out" "no changes" "2: says no changes"

# ---- 3. foreign file kept and reported -------------------------------------------
setup
printf '#!/bin/sh\necho mine\n' > "$T/kit-quota"; chmod 755 "$T/kit-quota"
printf '#!/bin/bash\necho one\necho two\nexec /x/plugins/routing-kit/bin/kit-doctor "$@"\n' > "$T/kit-doctor"; chmod 755 "$T/kit-doctor"
run --dir "$T"
assert_eq 0 "$code" "3: exit 0 with a foreign file"
assert_eq "$(printf '#!/bin/sh\necho mine\n')" "$(cat "$T/kit-quota")" "3: foreign file kept"
assert_contains "$out" "skipped kit-quota: a file of that name exists that the kit did not write" "3: reported"
assert_contains "$(cat "$T/kit-doctor")" "echo two" "3: a script with more than the exec is foreign too"
assert_contains "$out" "skipped kit-doctor:" "3: multi-command script reported"
assert_contains "$out" "write $T/kit-retained" "3: the rest still written"

# ---- 4. old hand-made wrapper replaced ---------------------------------------------
setup
printf '#!/bin/bash\n# kit-scratch: routing kit wrapper so the name works on PATH.\nexec "$HOME/Developer/Projects/routing-kit/plugins/routing-kit/bin/kit-scratch" "$@"\n' > "$T/kit-scratch"; chmod 755 "$T/kit-scratch"
printf '#!/bin/bash\nexec "$HOME/x/plugins/routing-kit/bin/other-name" "$@"\n' > "$T/kit-route"; chmod 755 "$T/kit-route"
run --dir "$T"
assert_contains "$out" "replace $T/kit-scratch" "4: hand-made wrapper reported as replaced"
assert_contains "$(cat "$T/kit-scratch")" "routing-kit wrapper (kit-sync commands)" "4: hand-made wrapper now carries the marker"
assert_contains "$(cat "$T/kit-scratch")" "$PLUGIN_ROOT/bin/kit-scratch" "4: and points at this kit"
assert_contains "$out" "skipped kit-route:" "4: exec of a different name is not the kit's"

# ---- 5. symlink left alone ---------------------------------------------------------
setup
printf 'target\n' > "$s/elsewhere"
ln -s "$s/elsewhere" "$T/kit-board"
run --dir "$T"
assert_eq 0 "$code" "5: exit 0"
assert_eq "$s/elsewhere" "$(readlink "$T/kit-board")" "5: symlink untouched"
assert_eq "target" "$(cat "$s/elsewhere")" "5: its target untouched"
assert_contains "$out" "skipped kit-board:" "5: reported"
rm "$T/kit-quota"; ln -s "$PLUGIN_ROOT/bin/kit-quota" "$T/kit-quota"
"$KS" commands --dir "$T" --undo >/dev/null 2>&1
[ -L "$T/kit-quota" ] && [ -L "$T/kit-board" ] && pass || fail "5: undo left the symlinks alone"

# ---- 6. dry run writes nothing ------------------------------------------------------
setup
printf '#!/bin/sh\necho mine\n' > "$T/kit-quota"
printf '#!/bin/bash\nexec "$HOME/Developer/Projects/routing-kit/plugins/routing-kit/bin/kit-scratch" "$@"\n' > "$T/kit-scratch"
before=$(cd "$T" && ls -l -T | md5); cat "$T/kit-scratch" > "$s/scratch.before"
run --dir "$T" --dry-run
assert_eq 0 "$code" "6: dry run exit 0"
assert_eq "$before" "$(cd "$T" && ls -l -T | md5)" "6: dry run changed nothing"
assert_contains "$out" "write $T/kit-retained" "6: dry run says what it would write"
assert_contains "$out" "replace $T/kit-scratch" "6: dry run says what it would replace"
assert_contains "$out" "skipped kit-quota:" "6: dry run says what it would skip"
[ -e "$ROUTING_KIT_HOME/sync.lock" ] && fail "6: dry run left a lock file" || pass

# ---- 7. undo removes only marked wrappers pointing at this kit ------------------------
setup
run --dir "$T"
printf '#!/bin/sh\necho mine\n' > "$T/mine"; chmod 755 "$T/mine"
printf '#!/bin/bash\nexec "$HOME/x/plugins/routing-kit/bin/kit-guide-check" "$@"\n' > "$T/kit-guide-check"   # hand-made: not marked
printf '#!/bin/bash\n# kit-selftest: routing-kit wrapper (kit-sync commands)\nexec /some/other/kit/bin/kit-selftest "$@"\n' > "$T/kit-selftest"
run --dir "$T" --undo --dry-run
[ -x "$T/kit-retained" ] && pass || fail "7: undo dry run removed something"
assert_contains "$out" "removed $T/kit-retained" "7: dry run lists removals"
run --dir "$T" --undo
assert_eq 0 "$code" "7: undo exit 0"
[ -e "$T/kit-retained" ] && fail "7: marked wrapper not removed" || pass
[ -e "$T/kit-quota" ] && fail "7: another marked wrapper not removed" || pass
assert_eq "$(printf '#!/bin/sh\necho mine\n')" "$(cat "$T/mine")" "7: foreign file kept"
[ -f "$T/kit-guide-check" ] && pass || fail "7: unmarked hand-made wrapper removed"
[ -f "$T/kit-selftest" ] && pass || fail "7: marked wrapper of another kit removed"

# ---- 8. no folder on PATH: exit 0, nothing written -------------------------------------
setup
mkdir -p "$HOME/.claude/bin" "$HOME/.local/bin"   # exist, but not on PATH
PATH="$BASEPATH"
run
assert_eq 0 "$code" "8: exit 0"
assert_contains "$out" "no folder on PATH was found" "8: says so"
assert_contains "$out" "--dir" "8: says how to pass --dir"
assert_eq 0 "$(count_files "$HOME/.claude/bin")" "8: nothing written to ~/.claude/bin"
assert_eq 0 "$(count_files "$HOME/.local/bin")" "8: nothing written to ~/.local/bin"
# --dir must exist
run --dir "$s/not-there"
assert_eq 1 "$code" "8: a --dir that does not exist is an error"

# ---- 9. default folder: ~/.claude/bin first, then ~/.local/bin --------------------------
setup
PATH="$HOME/.local/bin:$HOME/.claude/bin:$BASEPATH"
mkdir -p "$HOME/.claude/bin" "$HOME/.local/bin"
run
[ -x "$HOME/.claude/bin/kit-retained" ] && pass || fail "9: ~/.claude/bin preferred"
assert_eq 0 "$(count_files "$HOME/.local/bin")" "9: ~/.local/bin untouched when ~/.claude/bin works"
setup
mkdir -p "$HOME/.claude/bin" "$HOME/.local/bin"
PATH="$HOME/.local/bin:$BASEPATH"
run
[ -x "$HOME/.local/bin/kit-retained" ] && pass || fail "9: falls back to ~/.local/bin"
assert_eq 0 "$(count_files "$HOME/.claude/bin")" "9: ~/.claude/bin not on PATH, untouched"

# ---- 10. names that already resolve to the kit's bin need no wrapper ---------------------
setup
PATH="$PLUGIN_ROOT/bin:$T:$BASEPATH"
run --dir "$T"
assert_eq 0 "$code" "10: exit 0"
assert_eq 0 "$(count_files "$T")" "10: plugin case writes nothing"

# ---- 11. a kit path with a space gives a working wrapper ---------------------------------
setup
sp="$s/kit checkout"; mkdir -p "$sp"; cp -R "$PLUGIN_ROOT" "$sp/"
env PATH="$PATH" "$sp/routing-kit/bin/kit-sync" commands --dir "$T" >/dev/null 2>&1
res=$(cd / && kit-retained list 2>&1); rc=$?
assert_eq 0 "$rc" "11: wrapper for a path with a space runs"
assert_contains "$res" "retained" "11: and reaches the kit"
assert_contains "$(cat "$T/kit-retained")" "'$sp/routing-kit/bin/kit-retained'" "11: path is shell-quoted"

# ---- 12. kit-sync all includes the step ---------------------------------------------------
setup
mkdir -p "$HOME/.claude/bin"; PATH="$HOME/.claude/bin:$BASEPATH"
out=$("$KS" all --dry-run 2>&1)
assert_contains "$out" "target folder: $HOME/.claude/bin" "12: all --dry-run includes commands"
assert_contains "$out" "write $HOME/.claude/bin/kit-retained" "12: and lists a wrapper"
assert_eq 0 "$(count_files "$HOME/.claude/bin")" "12: dry run wrote nothing"
"$KS" all >/dev/null 2>&1
[ -x "$HOME/.claude/bin/kit-retained" ] && pass || fail "12: kit-sync all writes the wrappers"
"$KS" all --undo >/dev/null 2>&1
[ -e "$HOME/.claude/bin/kit-retained" ] && fail "12: kit-sync all --undo leaves wrappers" || pass

# ---- 14. files that appear while the sync runs are not overwritten or removed --------------
setup
PYCHECK=$(cat <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1] + "/lib")
import sync_commands as sc
folder, kit_bin = sys.argv[2], sys.argv[1] + "/bin"
fd = os.open(folder, os.O_RDONLY)
def put(name, text):
    with open(os.path.join(folder, name), "w") as f: f.write(text)
def get(name):
    return open(os.path.join(folder, name)).read()
want = sc.wrapper_text("kit-quota", kit_bin)
# a new name that was taken in the meantime: not published
put("kit-quota", "foreign\n")
print("new-taken", sc.publish(fd, "kit-quota", want, False), get("kit-quota") == "foreign\n")
# a kit-owned name that turned foreign before the rename: not replaced
put("kit-doctor", "foreign\n")
print("owned-turned-foreign", sc.publish(fd, "kit-doctor", sc.wrapper_text("kit-doctor", kit_bin), True), get("kit-doctor") == "foreign\n")
# undo: the file listed as marked is foreign by the time it is removed
put("kit-profile", sc.wrapper_text("kit-profile", kit_bin))
real = sc.read_small
calls = []
def fake(dir_fd, name):
    calls.append(name)
    if name.startswith(".kit-profile.aside."):   # the entry that was taken aside turns out foreign
        return "file", "foreign\n"
    return real(dir_fd, name)
sc.read_small = fake
sc.run_undo(folder, kit_bin, "/nohome", False)
print("undo-turned-foreign", os.path.exists(os.path.join(folder, "kit-profile")))
left = [n for n in os.listdir(folder) if n.startswith(".")]
print("no-temp-left", left == [])
PY
)
res=$(python3 -c "$PYCHECK" "$PLUGIN_ROOT" "$T" 2>&1)
assert_contains "$res" "new-taken False True" "14: a name that appeared is not overwritten"
assert_contains "$res" "owned-turned-foreign False True" "14: a wrapper that turned foreign is not replaced"
assert_contains "$res" "undo-turned-foreign True" "14: undo does not remove a file that turned foreign"
assert_contains "$res" "no-temp-left True" "14: no temp files left behind"

# ---- 15. --dir naming a symlink is refused ----------------------------------------------------
setup
mkdir "$s/real"; ln -s "$s/real" "$s/link"
run --dir "$s/link"
assert_eq 2 "$code" "15: a --dir that is a symlink is refused (exit 2)"
assert_contains "$out" "symlink" "15: with a plain message"
assert_eq 0 "$(count_files "$s/real")" "15: nothing written through the link"
run --dir "$s/link" --undo
assert_eq 2 "$code" "15: undo refuses it too"

# ---- 16. usage says which files are commands ----------------------------------------------------
out=$("$KS" commands --help 2>&1)
assert_contains "$out" "kit-common" "16: usage names the exclusion"
assert_contains "$out" "hidden" "16: usage names hidden files"

# ---- 17. replace and undo act on the very file that was checked ---------------------------------
setup
PYCHECK2=$(cat <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1] + "/lib")
import sync_commands as sc
folder, kit_bin = sys.argv[2], sys.argv[1] + "/bin"
fd = os.open(folder, os.O_RDONLY)
sc.HOME_FOR_CHECKS[0] = "/nohome"
def path(n): return os.path.join(folder, n)
def put(name, text):
    with open(path(name), "w") as f: f.write(text)
def get(name):
    return open(path(name)).read()
def leftovers(): return [n for n in os.listdir(folder) if n.startswith(".")]
def swap_in(stage_wanted, name, text):
    def hook(stage, n):
        if stage == stage_wanted and n == name:
            tmp = path(".swap"); open(tmp, "w").write(text); os.rename(tmp, path(name))
    sc.HOOK[0] = hook
# replace: a foreign file arrives after the check, before the entry is moved aside
put("kit-quota", sc.wrapper_text("kit-quota", "/old/bin"))
swap_in("before-aside", "kit-quota", "foreign1\n")
r = sc.publish(fd, "kit-quota", sc.wrapper_text("kit-quota", kit_bin), True)
print("replace-before", r, get("kit-quota") == "foreign1\n", leftovers() == [])
# replace: a foreign file takes the real name while the old wrapper is aside
put("kit-doctor", sc.wrapper_text("kit-doctor", "/old/bin"))
swap_in("after-aside", "kit-doctor", "foreign2\n")
r = sc.publish(fd, "kit-doctor", sc.wrapper_text("kit-doctor", kit_bin), True)
print("replace-after", r, get("kit-doctor") == "foreign2\n", leftovers() == [])
# replace works when nothing interferes
sc.HOOK[0] = None
put("kit-profile", sc.wrapper_text("kit-profile", "/old/bin"))
r = sc.publish(fd, "kit-profile", sc.wrapper_text("kit-profile", kit_bin), True)
print("replace-ok", r, get("kit-profile") == sc.wrapper_text("kit-profile", kit_bin), leftovers() == [])
# undo: same two moments
put("kit-board", sc.wrapper_text("kit-board", kit_bin))
swap_in("before-aside", "kit-board", "foreign3\n")
sc.run_undo(folder, kit_bin, "/nohome", False)
print("undo-before", get("kit-board") == "foreign3\n", leftovers() == [])
os.unlink(path("kit-board"))
put("kit-route", sc.wrapper_text("kit-route", kit_bin))
swap_in("after-aside", "kit-route", "foreign4\n")
sc.run_undo(folder, kit_bin, "/nohome", False)
print("undo-after", get("kit-route") == "foreign4\n", leftovers() == [])
# a crash leftover (kit's wrapper under a private name) is cleaned by the next run
sc.HOOK[0] = None
os.unlink(path("kit-route"))
put(".kit-guide-check.aside.99999.ab12", sc.wrapper_text("kit-guide-check", kit_bin))
put(".kit-selftest.aside.99999.ab12", "foreign5\n")
sc.run_sync(folder, kit_bin, "/nohome", True)
print("dry-keeps", os.path.exists(path(".kit-guide-check.aside.99999.ab12")))
sc.run_sync(folder, kit_bin, "/nohome", False)
print("leftover-cleaned", not os.path.exists(path(".kit-guide-check.aside.99999.ab12")), os.path.exists(path("kit-guide-check")))
print("foreign-leftover-kept", get(".kit-selftest.aside.99999.ab12") == "foreign5\n")
PY
)
res=$(python3 -c "$PYCHECK2" "$PLUGIN_ROOT" "$T" 2>&1)
assert_contains "$res" "replace-before False True True" "17: foreign file arriving before the move survives a replace"
assert_contains "$res" "replace-after False True True" "17: foreign file taking the name mid-replace survives"
assert_contains "$res" "replace-ok True True True" "17: an undisturbed replace works"
assert_contains "$res" "undo-before True True" "17: foreign file arriving before the move survives undo"
assert_contains "$res" "undo-after True True" "17: foreign file taking the name mid-undo survives"
assert_contains "$res" "dry-keeps True" "17: a dry run leaves a leftover alone"
assert_contains "$res" "leftover-cleaned True True" "17: a later run cleans the kit's own leftover"
assert_contains "$res" "foreign-leftover-kept True" "17: a foreign leftover is kept"

# ---- 13. usage ------------------------------------------------------------------------------
run --bogus
assert_eq 2 "$code" "13: unknown option is a usage error"

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
