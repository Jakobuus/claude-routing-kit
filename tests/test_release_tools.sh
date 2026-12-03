#!/bin/bash
# Real git repositories; only Docker and GitHub's network boundary are replaced.
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
t=$(mktmp)
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME='Release test' GIT_COMMITTER_NAME='Release test'
export GIT_AUTHOR_EMAIL='ambient''@example.invalid' GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GATE_TEST_OUTPUT="$t/observed"
mkdir "$GATE_TEST_OUTPUT"
mkdir -p "$t/bin" "$t/gate/scripts" "$t/gate/tests"
# An ambient home/TMPDIR outside scratch's accepted area must not choose the root.
gate_home=$(mktemp -d /var/tmp/rk-release-home.XXXXXX)
printf '%s\n' "$gate_home" >> "$_MKTMP_LIST"
[ ! -f "$ROOT/scripts/release-gate" ] || cp "$ROOT/scripts/release-gate" "$t/gate/scripts/"
printf 'not-in-the-fixtures\n' > "$t/list"
printf '%s\n' "$GATE_TEST_OUTPUT" > "$t/gate/test-output"

cat > "$t/gate/tests/run" <<'SH'
#!/bin/bash
# A polluted host environment or a reused/scratch temp folder must fail.
[ -z "${RELEASE_TEST_POISON:-}" ] || exit 22
[ "$PATH" = /usr/bin:/bin:/usr/sbin:/sbin ] || exit 23
[ "$LC_ALL" = en_US.UTF-8 ] && [ "$LANG" = en_US.UTF-8 ] || exit 24
[ "$RK_TESTS_PRIVATE_TMP" = 1 ] && [ -d "$TMPDIR" ] || exit 25
case "$TMPDIR" in *kit-scratch*) exit 26;; esac
case "$(cd "$TMPDIR" && pwd -P)/" in
  /tmp/*|/private/tmp/*|/var/folders/*|/private/var/folders/*) :;;
  *) echo 'test root outside system temp area'; exit 26;;
esac
output=$(cat test-output)
printf '%s\n' "$TMPDIR" > "$output/host-tmp"
pwd -P > "$output/host-root"
git rev-parse HEAD > "$output/host-head"
if [ -d .git ] && [ ! -f .git/objects/info/alternates ]; then
  echo yes
else
  echo no
fi > "$output/host-independent"
[ ! -f fail-host ]
SH
cat > "$t/gate/scripts/privacy-check" <<'SH'
#!/bin/bash
printf 'privacy\n' >> "$(cat test-output)/calls"
[ -r "$ROUTING_KIT_PRIVATE_LIST" ] && [ ! -f fail-privacy ]
SH
cat > "$t/bin/docker" <<'SH'
#!/bin/bash
printf 'docker\n' >> "$GATE_TEST_OUTPUT/calls"
printf '%s\n' "$@" > "$GATE_TEST_OUTPUT/docker-args"
case " $* " in *' --init '*) :;; *) exit 93;; esac
source_root=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --volume) source_root=${2%:/source:ro}; shift;;
  esac
  payload=$1
  shift
done
[ -n "$source_root" ] || exit 94
(cd "$source_root" && pwd -P) > "$GATE_TEST_OUTPUT/linux-root"
# Real git, after copying exactly what Docker receives: a worktree .git file
# must not pass as usable container metadata.
container_copy=$(mktemp -d /tmp/release-gate-container.XXXXXX)
trap 'rm -rf "$container_copy"' EXIT
cp -R "$source_root/." "$container_copy/"
[ -d "$container_copy/.git" ] || exit 95
git -C "$container_copy" rev-parse HEAD > "$GATE_TEST_OUTPUT/linux-head" || exit 96
[ ! -f "$source_root/fail-linux" ] || exit 1
# Execute the embedded shell, replacing only container setup and its suite boundary.
# This catches shell quoting errors (including a broken cleanup trap) before Docker.
apt-get() { :; }
useradd() { :; }
mkdir() { :; }
cp() { :; }
chown() { :; }
runuser() {
  [ "$1 $2 $3" = '-u runner --' ] || return 80
  shift 3
  cd() { :; }
  env() {
    for arg in "$@"; do
      case "$arg" in TMPDIR=*) linux_tmp=${arg#TMPDIR=};; esac
    done
    case "$linux_tmp" in /tmp/*) :;; *) return 81;; esac
    [ -d "$linux_tmp" ] || return 82
    printf '%s\n' "$linux_tmp" > "$GATE_TEST_OUTPUT/linux-tmp"
  }
  export -f cd env
  "$@"
}
export -f apt-get useradd mkdir cp chown runuser
/bin/bash -ec "$payload"
SH
cat > "$t/bin/gh" <<'SH'
#!/bin/bash
[ "${GH_REPO:-}" = github.com/release-tests/private-stage ] || exit 91
printf '%s\n' "$*" >> "$GH_CALLS"
case "$*" in
 'workflow run check --ref release-'*) [ "${GH_FAIL:-}" != dispatch ];;
 'run list '*)
   case "$*" in *"--commit $(git rev-parse HEAD)"*) :;; *) exit 92;; esac
   [ "${GH_FAIL:-}" != list ] || exit 1
   printf '[{"databaseId":42,"url":"https://example.invalid/run/42","headSha":"%s"}]\n' "$(git rev-parse HEAD)";;
 'run watch 42 --exit-status') [ "${GH_FAIL:-}" != watch ];;
 *) exit 90;;
esac
SH
chmod +x "$t/bin/"* "$t/gate/tests/run" "$t/gate/scripts/"*
# The source is a real linked worktree whose HEAD differs from the main repo.
git init -q "$t/gate"
git -C "$t/gate" add .
git -C "$t/gate" commit -qm base
mv "$t/gate" "$t/gate-main"
git -C "$t/gate-main" worktree add -q --detach "$t/gate" HEAD
printf 'worktree HEAD\n' > "$t/gate/head-marker"
git -C "$t/gate" add .
git -C "$t/gate" commit -qm 'worktree commit'
gate_commit() {
  git -C "$t/gate" add -A
  git -C "$t/gate" commit -qm fixture
}
gate() {
  (cd "$t/gate" && PATH="$t/bin:$PATH" HOME="$gate_home" TMPDIR="$gate_home" RELEASE_TEST_POISON=yes \
    ROUTING_KIT_PRIVATE_LIST="$list" bash scripts/release-gate "$@") > "$t/out" 2>&1
  rc=$?; out=$(cat "$t/out")
}
list="$t/list"
gate_head=$(git -C "$t/gate" rev-parse HEAD)
# Untracked, unstaged and staged changes all refuse before any suite runs.
for dirty in untracked unstaged staged; do
  rm -f "$GATE_TEST_OUTPUT/"*
  case "$dirty" in
    untracked) printf 'dirty\n' > "$t/gate/untracked";;
    unstaged) printf 'dirty\n' >> "$t/gate/head-marker";;
    staged) printf 'dirty\n' >> "$t/gate/head-marker"; git -C "$t/gate" add head-marker;;
  esac
  gate
  assert_eq 1 "$rc" "$dirty gate tree refused"
  assert_contains "$out" dirty "$dirty refusal explains why"
  assert_eq "GATE: RED (source) $gate_head" "$(tail -1 "$t/out")" "$dirty refusal names HEAD"
  assert_eq no "$([ -f "$GATE_TEST_OUTPUT/host-tmp" ] && echo yes || echo no)" "$dirty refusal never runs host"
  assert_eq no "$([ -f "$GATE_TEST_OUTPUT/calls" ] && echo yes || echo no)" "$dirty refusal never runs Docker/privacy"
  git -C "$t/gate" reset -q --hard HEAD
  rm -f "$t/gate/untracked"
done
# Unknown status must also stop before tests.
rm -f "$GATE_TEST_OUTPUT/"*
gate_gitdir=$(git -C "$t/gate" rev-parse --absolute-git-dir)
cp "$gate_gitdir/index" "$t/gate-index"
printf bad > "$gate_gitdir/index"
gate
assert_eq 1 "$rc" 'unknown gate tree refused'
assert_contains "$out" 'cannot inspect' 'unknown gate tree explained'
assert_eq no "$([ -f "$GATE_TEST_OUTPUT/host-tmp" ] && echo yes || echo no)" 'unknown status never runs host'
cp "$t/gate-index" "$gate_gitdir/index"
rm -f "$GATE_TEST_OUTPUT/"*

: > "$t/gate/fail-host"
gate_commit
gate
assert_eq 1 "$rc" 'host failure refuses release'
assert_eq "GATE: RED (host) $(git -C "$t/gate" rev-parse HEAD)" "$(tail -1 "$t/out")" 'host failure names tested commit'
assert_eq '' "$(cat "$GATE_TEST_OUTPUT/calls" 2>/dev/null)" 'host failure stops before docker/privacy'
rm "$t/gate/fail-host"
: > "$t/gate/fail-linux"
gate_commit
gate
assert_eq 1 "$rc" 'linux failure refuses release'
assert_contains "$out" 'GATE: RED (linux)' 'linux failure named'
assert_eq docker "$(cat "$GATE_TEST_OUTPUT/calls" 2>/dev/null)" 'linux failure stops privacy'
rm "$t/gate/fail-linux"; rm -f "$GATE_TEST_OUTPUT/calls"
gate_commit
list="$t/missing"
gate --skip-linux
assert_eq 1 "$rc" 'missing private list refuses release'
assert_contains "$out" 'GATE: RED (privacy)' 'missing private list named'
list="$t/list"
# Default list is also required; it must never silently fall back to a generic-only scan.
(cd "$t/gate" && PATH="$t/bin:$PATH" HOME="$gate_home" TMPDIR="$gate_home" env -u ROUTING_KIT_PRIVATE_LIST bash scripts/release-gate --skip-linux) > "$t/out" 2>&1
assert_eq 1 "$?" 'missing default private list refuses release'
assert_contains "$(cat "$t/out")" 'GATE: RED (privacy)' 'missing default list named'
: > "$t/gate/fail-privacy"
gate_commit
gate --skip-linux
assert_eq 1 "$rc" 'privacy failure refuses release'
assert_contains "$out" 'GATE: RED (privacy)' 'privacy failure named'
rm "$t/gate/fail-privacy"
gate_commit
gate_head=$(git -C "$t/gate" rev-parse HEAD)
gate --skip-linux
assert_eq 0 "$rc" 'bare host suite and privacy pass'
assert_eq "GATE: GREEN (linux skipped) $gate_head" "$(tail -1 "$t/out")" 'skip verdict names tested commit'
assert_contains "$out" 'linux: SKIPPED' 'skip gets its own summary'
assert_contains "$out" 'Logs: ' 'logs location printed'
assert_eq no "$([ -d "$(cat "$GATE_TEST_OUTPUT/host-tmp" 2>/dev/null)" ] && echo yes || echo no)" 'private temp removed'
gate
assert_eq 0 "$rc" 'all gate steps pass'
assert_eq "GATE: GREEN $gate_head" "$(tail -1 "$t/out")" 'full green names tested commit'
assert_eq "$gate_head" "$(cat "$GATE_TEST_OUTPUT/host-head" 2>/dev/null)" 'host tests worktree HEAD'
assert_eq yes "$(cat "$GATE_TEST_OUTPUT/host-independent" 2>/dev/null)" 'host has independent git directory'
assert_eq "$gate_head" "$(cat "$GATE_TEST_OUTPUT/linux-head" 2>/dev/null)" 'Linux gets working independent git metadata at worktree HEAD'
assert_eq "$(cat "$GATE_TEST_OUTPUT/host-root" 2>/dev/null)" "$(cat "$GATE_TEST_OUTPUT/linux-root" 2>/dev/null)" 'host and Linux use the same clone'
assert_eq no "$([ "$(cat "$GATE_TEST_OUTPUT/host-root" 2>/dev/null)" = "$t/gate" ] && echo yes || echo no)" 'host runs clone instead of source'
assert_eq no "$([ -d "$(cat "$GATE_TEST_OUTPUT/host-root" 2>/dev/null)" ] && echo yes || echo no)" 'private clone removed'
assert_eq '' "$(git -C "$t/gate" status --porcelain)" 'gate leaves source clean'
assert_eq no "$([ -d "$(cat "$GATE_TEST_OUTPUT/linux-tmp" 2>/dev/null)" ] && echo yes || echo no)" 'Linux cleanup trap removes its private temp'
assert_eq yes "$([ "$(cat "$GATE_TEST_OUTPUT/host-tmp")" != "$(cat "$GATE_TEST_OUTPUT/linux-tmp")" ] && echo yes || echo no)" 'host and Linux get separate fresh temp folders'
args=$(cat "$GATE_TEST_OUTPUT/docker-args" 2>/dev/null)
assert_contains "$args" 'ubuntu:24.04' 'Linux version fixed'
assert_contains "$args" '--init' 'Linux reaps orphaned test children'
assert_contains "$args" ':ro' 'Linux source read only'
assert_contains "$args" 'LC_ALL=C.UTF-8' 'Linux uses CI locale'
assert_contains "$args" 'git jq lsof python3 ca-certificates' 'Linux dependencies installed'
assert_contains "$args" 'runuser' 'Linux suite drops root'

# Every stage invocation uses real git, including fetch, apply, commit and push.
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME='Release test' GIT_COMMITTER_NAME='Release test'
export GIT_AUTHOR_EMAIL='ambient''@example.invalid' GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
git init -q --bare "$t/public.git"
git init -q --bare "$t/staging.git"
git init -q "$t/work"
work="$t/work"; clone="$t/release clone"
mkdir -p "$work/plugins/routing-kit/lib" "$work/plugins/routing-kit/.claude-plugin" "$work/scripts" "$work/maintainer" "$work/tests/fixtures/refresh"
printf '{"version":"1.2.3"}\n' > "$work/plugins/routing-kit/.claude-plugin/plugin.json"
printf 'old\n' > "$work/keep"
for p in maintainer/private tests/test_refresh.sh tests/test_refresh_loop.sh tests/test_research.sh tests/fixtures/refresh/data tests/refresh-git-wrapper.py; do
  printf 'old\n' > "$work/$p"
done
cp "$ROOT/scripts/privacy-check" "$work/scripts/privacy-check"
cp "$ROOT/plugins/routing-kit/lib/secret_patterns.py" "$work/plugins/routing-kit/lib/"
[ ! -f "$ROOT/scripts/stage-release" ] || cp "$ROOT/scripts/stage-release" "$work/scripts/"
chmod +x "$work/scripts/"*
git -C "$work" add .; git -C "$work" commit -qm base
git -C "$work" branch -M main
git -C "$work" remote add origin "$t/public.git"
git -C "$work" push -q origin main
public_before=$(git --git-dir="$t/public.git" for-each-ref --format='%(refname) %(objectname)')
git clone -q --branch main "$t/public.git" "$clone"
git -C "$clone" remote add staging https://github.com/release-tests/private-stage.git
git -C "$clone" config "url.$t/staging.git.insteadOf" https://github.com/release-tests/private-stage.git
git -C "$clone" config user.email 'release''@users.noreply.github.com'
git -C "$work" checkout -qb new
for p in keep maintainer/private tests/test_refresh.sh tests/test_refresh_loop.sh tests/test_research.sh tests/fixtures/refresh/data tests/refresh-git-wrapper.py; do
  printf 'new\n' > "$work/$p"
done
printf 'keep this too\n' > "$work/tests/test_refresh_extra.sh"
git -C "$work" add .; git -C "$work" commit -qm change
export GH_CALLS="$t/gh-calls"
stage() {
  (cd "$work" && PATH="$t/bin:$PATH" RK_RELEASE_CLONE="$clone" ROUTING_KIT_PRIVATE_LIST="${stage_list:-$t/list}" bash scripts/stage-release "$@") > "$t/out" 2>&1
  rc=$?; out=$(cat "$t/out")
}
printf 'dirty\n' > "$work/untracked"
stage 1.2.3
assert_eq 1 "$rc" 'dirty work tree refused'
assert_contains "$out" dirty 'dirty refusal explains why'
rm "$work/untracked"
cp "$work/.git/index" "$t/work-index"
printf bad > "$work/.git/index"
stage 1.2.3
assert_eq 1 "$rc" 'unknown work tree state refused'
assert_contains "$out" 'cannot inspect work tree' 'unknown work state explained'
cp "$t/work-index" "$work/.git/index"
cp "$clone/.git/index" "$t/clone-index"
printf bad > "$clone/.git/index"
stage 1.2.3
assert_eq 1 "$rc" 'unknown clone state refused'
assert_contains "$out" 'cannot inspect release clone' 'unknown clone state explained'
cp "$t/clone-index" "$clone/.git/index"
stage 9.9.9
assert_eq 1 "$rc" 'wrong version refused'
assert_contains "$out" version 'version refusal explains why'
git -C "$clone" config user.email 'release''@example.invalid'
stage 1.2.3
assert_eq 1 "$rc" 'non-noreply identity refused'
assert_contains "$out" noreply 'identity refusal explains why'
git -C "$clone" config user.email 'release''@users.noreply.github.com'
stage_list="$t/missing"
stage 1.2.3
assert_eq 1 "$rc" 'missing staging private list refused'
assert_contains "$out" 'private list' 'missing staging list explains why'
unset stage_list
printf 'local clone work\n' > "$clone/untracked"
stage 1.2.3
assert_eq 1 "$rc" 'dirty release clone refused'
assert_contains "$out" dirty 'dirty clone explains why'
rm "$clone/untracked"
git -C "$clone" branch candidate-1.2.3
stage 1.2.3
assert_eq 1 "$rc" 'existing candidate refused'
assert_contains "$out" 'exists' 'branch refusal explains why'
git -C "$clone" branch -D candidate-1.2.3 >/dev/null
# A remote release branch must not be replaced, even when it has another commit.
git -C "$clone" push -q staging HEAD:refs/heads/release-1.2.3
stage 1.2.3
assert_eq 1 "$rc" 'existing staging branch refused'
assert_contains "$out" exists 'remote branch refusal explains why'
git -C "$clone" push -q staging :refs/heads/release-1.2.3
# A privacy hit must stop before any staging push or workflow dispatch.
printf 'not-in-the-fixtures\n' > "$work/privacy-hit"
git -C "$work" add privacy-hit; git -C "$work" commit -qm 'private fixture'
stage 1.2.3
assert_eq 1 "$rc" 'candidate privacy hit refused'
assert_eq '' "$(git --git-dir="$t/staging.git" for-each-ref --format='%(refname)')" 'privacy hit never reaches staging'
assert_eq no "$([ -f "$GH_CALLS" ] && echo yes || echo no)" 'privacy hit never dispatches'
# Keep the failed candidate intact, reset only this test fixture for the next case.
git -C "$clone" checkout -q main
git -C "$clone" branch -D candidate-1.2.3 >/dev/null 2>&1
git -C "$work" rm -q privacy-hit; git -C "$work" commit -qm 'remove fixture'
git -C "$clone" push -q staging :refs/heads/release-1.2.3 2>/dev/null || :
rm -f "$GH_CALLS"
stage 1.2.3
assert_eq 0 "$rc" 'candidate stages successfully'
assert_eq 'keep
tests/test_refresh_extra.sh' "$(git -C "$clone" diff --name-only origin/main HEAD)" 'only exact private paths excluded'
assert_eq new "$(git -C "$clone" show HEAD:keep)" 'candidate contains new work'
assert_eq 1 "$(git -C "$clone" rev-list --count origin/main..HEAD)" 'candidate is one commit'
assert_eq 'release''@users.noreply.github.com' "$(git -C "$clone" show -s --format=%ae)" 'candidate author uses clone noreply identity'
assert_eq 'release''@users.noreply.github.com' "$(git -C "$clone" show -s --format=%ce)" 'candidate committer overrides ambient identity'
id=$(git -C "$clone" rev-parse HEAD)
assert_eq "$id" "$(git --git-dir="$t/staging.git" rev-parse refs/heads/release-1.2.3 2>/dev/null)" 'candidate pushed to staging'
assert_contains "$out" 'https://example.invalid/run/42' 'workflow URL printed'
assert_contains "$out" 'CHECK: GREEN' 'workflow result printed'
assert_contains "$(cat "$GH_CALLS" 2>/dev/null)" 'run watch 42 --exit-status' 'workflow completion required'
assert_eq "git -C '$clone' push origin $id:refs/heads/main" "$(tail -1 "$t/out")" 'exact public command printed, quoted for spaces'
# Remote workflow errors must not print a usable publish instruction.
for failure in dispatch list watch; do
  case "$failure" in dispatch) v=1.2.4;; list) v=1.2.5;; watch) v=1.2.6;; esac
  printf '{"version":"%s"}\n' "$v" > "$work/plugins/routing-kit/.claude-plugin/plugin.json"
  git -C "$work" add .; git -C "$work" commit -qm "version $v"
  export GH_FAIL=$failure
  stage "$v"
  assert_eq 1 "$rc" "workflow $failure failure refuses release"
  case "$out" in *':refs/heads/main'*) fail "workflow $failure printed publish command";; *) pass;; esac
  assert_eq "$(git -C "$clone" rev-parse HEAD)" "$(git --git-dir="$t/staging.git" rev-parse "refs/heads/release-$v")" "workflow $failure keeps private candidate"
done
unset GH_FAIL
assert_eq "$public_before" "$(git --git-dir="$t/public.git" for-each-ref --format='%(refname) %(objectname)')" 'origin never changes'

echo "PASS $PASS_COUNT / FAIL $FAIL_COUNT"
[ "$FAIL_COUNT" -eq 0 ]
