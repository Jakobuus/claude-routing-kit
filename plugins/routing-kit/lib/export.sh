#!/bin/bash
# lib/export.sh — run_export REPO NAME
# bash 3.2 compatible: no mapfile, no ${x,,}, no associative arrays.
#
# Sourced by callers, not run directly. Depends on kit-common (kit_require_supported,
# kit_die, kit_realpath, KIT_HOME).

EXPORT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# Set to 1 by run_agent_started, in this process. It only ever goes from 0 to 1: sourcing this
# file again does not reset it, and a 1 from outside can only make a cleanup keep more.
[ "${_run_agent_started:-}" = 1 ] || _run_agent_started=0
. "$EXPORT_LIB_DIR/../bin/kit-common"

# _run_export_copy REPO WT — the clone-and-scrub half of run_export. Runs in a
# subshell (see run_export), so a kit_die in here only ends that subshell.
_run_export_copy() {
  local repo="$1" wt="$2" r run_dir
  # --no-local: no object-hardlink sharing with the source .git. --template=
  # (empty): no host clone template (hooks, excludes) copied in.
  # kit_git: no host gitconfig, no hooks, no fsmonitor -- so a clone whose
  # source repo somehow set a smudge/clean filter can't run one during the
  # clone itself either.
  if ! kit_git clone --template= --depth 1 --single-branch --no-local "file://$repo" "$wt" >/dev/null 2>&1; then
    kit_die 2 "clone failed for $repo"
  fi

  # Strip every remote so nothing in wt links back to the source .git: its
  # config, remote URLs, stashes and reflogs stay out (advisers 28/09).
  for r in $(kit_git -C "$wt" remote); do
    kit_git -C "$wt" remote remove "$r" >/dev/null 2>&1 \
      || kit_die 2 "could not remove remote $r from the copy"
  done

  # `git remote remove` only clears the remote's config section and refs; it
  # leaves the reflogs behind, and a fresh clone's reflog always has a
  # "clone: from <source-url>" line -- worse, git stamps that line with the
  # *local machine's* committer identity (name + email from git config), not
  # anything from the source repo, so this can leak real identity as well as
  # a path. Drop every reflog outright (fine for a scratch export tree) and
  # remove FETCH_HEAD too, since some git versions write it during clone.
  rm -rf "$wt/.git/logs"
  rm -f "$wt/.git/FETCH_HEAD"

  # Belt and suspenders: some git versions leave packed remote-tracking refs
  # behind even after `remote remove`. Strip any such lines from packed-refs
  # if present (the ref names themselves never contain the source URL, but
  # nothing here should still be pointing at a "remotes/" namespace either).
  if [ -f "$wt/.git/packed-refs" ]; then
    grep -v 'refs/remotes/' "$wt/.git/packed-refs" > "$wt/.git/packed-refs.tmp" 2>/dev/null
    mv "$wt/.git/packed-refs.tmp" "$wt/.git/packed-refs" \
      || kit_die 2 "could not rewrite packed-refs in the copy"
  fi

  # A pristine copy of the scrubbed .git, kept outside wt. Codex and Gemini
  # run without a sandbox and can write outside wt. Every git step after the
  # build runs against THIS copy with
  # --git-dir/--work-tree (see run_build_patch) and never reads wt/.git, which
  # the build could have rewritten: config, index, objects, hooks, anything.
  # A real copy (cp -R), no hardlinks shared with wt/.git. Also record wt's
  # size, for the growth cap in run_preflight_wt.
  run_dir="$(dirname "$wt")"
  /bin/cp -R "$wt/.git" "$run_dir/git.pristine" \
    || kit_die 2 "could not save a pristine copy of the git directory"
  du -sk "$wt" 2>/dev/null | cut -f1 > "$run_dir/wt-size.kb"
  [ -s "$run_dir/wt-size.kb" ] || kit_die 2 "could not measure the copy"
  # The base commit, for a builder that does not pass it to its cleanup. (What the copy held before any
  # agent touched it is never read from a list in the run dir, which an agent can write: it is the tree
  # of the base commit, asked of git; see lib/workspace_files.py.)
  kit_git -C "$wt" rev-parse HEAD > "$run_dir/export-base" 2>/dev/null \
    || kit_die 2 "could not record the base commit"
}

# run_export REPO NAME — makes a self-contained working copy of REPO's
# current HEAD under $KIT_HOME/runs/<date>-<slug>/wt and prints the
# resolved run dir. Exit 2 if REPO is dirty, has no HEAD, or isn't a repo.
#
# The copy is scratch: callers clean up on exit (run_cleanup_own): wt is deleted when its work is
# proven to be saved (kit-settle) and moved to retained otherwise; the jail's home, cfg and tmp go
# either way, and the small files, build.patch included, stay. Before it makes a new copy, run_export
# also sweeps copies left behind by runs that never got to clean up (see run_sweep_stale).
run_export() {
  local repo name date_str slug run_dir wt r
  repo="$1"
  name="$2"
  kit_require_supported
  if [ -z "${repo:-}" ] || [ -z "${name:-}" ]; then
    kit_die 2 "usage: run_export REPO NAME"
  fi

  repo="$(kit_realpath "$repo")"
  if [ -z "$repo" ]; then
    kit_die 2 "no such repo directory"
  fi
  if ! kit_git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then
    kit_die 2 "not a git repo: $repo"
  fi
  if ! kit_git -C "$repo" rev-parse HEAD >/dev/null 2>&1; then
    kit_die 2 "no HEAD: commit first"
  fi
  if [ -n "$(kit_git -C "$repo" status --porcelain)" ]; then
    kit_die 2 "commit first"
  fi

  date_str="$(date +%Y-%m-%d)"
  slug="$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')"
  [ -n "$slug" ] || slug="run"

  # Every run gets its own fresh, exclusive directory (mktemp -d's atomic
  # create-or-fail), never a reused date+slug path: a second run with the
  # same name on the same day must never see a prior run's wt, home, cfg,
  # tmp or gate-port (advisers 29/09 -- reuse was letting one run's jailed
  # writes and a stale gate-port file leak into the next).
  mkdir -p "$KIT_HOME/runs" || kit_die 2 "could not create $KIT_HOME/runs"
  run_sweep_stale
  run_dir="$(mktemp -d "$KIT_HOME/runs/${date_str}-${slug}-XXXXXX")" \
    || kit_die 2 "could not create a fresh run dir"
  wt="$run_dir/wt"

  # The copy runs in a subshell so any failure inside it -- including a
  # kit_die, which exits -- comes back here as a plain status. The caller
  # never learns run_dir when run_export fails, so this is the only place that
  # can remove the half-made dir (a failed clone, a failed remote removal, a
  # throwaway-HOME failure in kit_git). run_cleanup carries the guard and
  # ROUTING_KIT_KEEP_RUNS; rmdir then only removes the dir if it is empty.
  ( _run_export_copy "$repo" "$wt" )
  r=$?
  if [ "$r" -ne 0 ]; then
    # The one copy that is removed without being settled. It is different from every other: this process
    # made the folder a moment ago under a name of its own choosing (mktemp), the export into it failed
    # half way, and its path was never printed, so no caller, agent or person was ever told that it
    # exists. There is no base it should equal and nothing to prove; what is there is a failed clone.
    _run_cleanup_impl "$run_dir" "export failed" 1 >/dev/null 2>&1
    rmdir "$run_dir" 2>/dev/null
    exit "$r"
  fi

  run_dir="$(kit_realpath "$run_dir")"
  echo "$run_dir"
}

# run_agent_started RUN_DIR — call it right before an agent is started in RUN_DIR/wt, in the
# builder's own shell (not a subshell), and do not start the agent if it fails. It is one-way:
# it sets a flag in this process, which no agent can reach, and creates RUN_DIR/agent-started,
# which the kit never removes. From then on nothing deletes that copy (see run_cleanup_own).
run_agent_started() {
  local run_dir="${1:-}"
  [ -n "$run_dir" ] && [ -d "$run_dir" ] || return 1
  _run_agent_started=1
  : > "$run_dir/agent-started" 2>/dev/null || return 1
  [ -f "$run_dir/agent-started" ] || return 1
  return 0
}

# run_retain RUN_DIR [WHY [CLASS [REPO [BASE [CHECKED_AT]]]]] — move RUN_DIR/wt, whole, to
# $KIT_HOME/retained/<run dir name> and print the new path. One rename on the same file system, under
# a lock on the retained folder, so the copy is never half moved and never lands on another copy;
# nothing is copied or deleted. A small file next to it, <name>.why, says when, from where and why,
# and keeps CLASS (agent-open or unsaved: a hint for kit-tidy, never proof of anything; default unsaved),
# the resolved REPO it was made from, the BASE commit and CHECKED_AT (epoch seconds, taken before the
# checks). If the move cannot be made the copy stays where it is and this returns 1 (lib/retained.py).
# What happens to a kept copy afterwards is decided in lib/tidy_policy.py and done by kit-tidy; any copy
# can be deleted by hand with kit-retained prune --older-than DAYS.
run_retain() {
  local run_dir="${1:-}" why="${2:-}" real dest
  real="$(kit_realpath "$run_dir")"
  [ -n "$real" ] && [ -d "$real/wt" ] && [ ! -L "$real/wt" ] || return 1
  dest="$(kit_python3 "$EXPORT_LIB_DIR/retained.py" retain "$KIT_HOME" "$real" "${why:-run ended}" \
    "${3:-}" "${4:-}" "${5:-}" "${6:-}" 2>/dev/null)" || return 1
  [ -n "$dest" ] || return 1
  # retained.py also wrote $real/retained-at (as a new file renamed into place, never through a link).
  printf '%s\n' "$dest"
  return 0
}

# _run_has_attr_source GIT-OPTIONS... — returns 0 if this git knows the global
# --attr-source option (git 2.40+). run_build_patch uses it so gitattributes
# come from HEAD only, never from the build's worktree. On an older git the
# build still runs, without it, and run_preflight_wt adds one restriction
# instead (no symlink to a directory; see there).
_run_has_attr_source() {
  kit_git --attr-source=HEAD "$@" rev-parse HEAD >/dev/null 2>&1
}

# The folders staging leaves out. A build's copy can hold folders that are not its work: installed
# dependencies and caches (node_modules, .venv, __pycache__ ...), made again by the next install, ignored
# by git, and full of things staging must refuse (esbuild's hard-linked binaries refused the preflight and
# stranded a build's work on 28 Nov). lib/workspace_files.py owns the names and lists, for a copy, the
# folders with such a name that the base commit names nothing in: "skipped" folders. Staging treats
# them as not there: no preflight scan enters one, they are not counted as growth, `git add` is told
# to leave them alone whatever the copy's .gitignore says, and run_build_patch_fresh does not copy them.
# Why that cannot let a foreign file into a patch: the hard-link refusal exists so that staging never
# reads a possibly foreign file, and staging never reads a skipped folder at all. What the repo's own
# files are comes from the base commit, read by git from a place the build did not write (the pristine
# git directory, or a fresh clone of the source), never from a list in the run dir. A folder the base
# commit names a file in is never skipped, and when the commit cannot be read nothing is skipped. The
# accepted cost: a new folder named like a dependency folder (a hand-written venv/, say) is not in the
# patch either, and is not saved as a leftover. Such names are for generated content.
#
# _run_load_skip WT REPO REV — sets _run_skip, an array the CALLER declares local (bash 3.2 has no
# namerefs), to the skipped folders of WT, relative to it; REPO and REV name the base commit (anything
# `git -C` takes). Empty when the list cannot be had.
_run_load_skip() {
  local rel
  _run_skip=()
  [ -n "${1:-}" ] && [ -d "$1" ] && [ -n "${2:-}" ] && [ -n "${3:-}" ] || return 0
  while IFS= read -r -d '' rel; do
    _run_skip+=("$rel")
  done < <(kit_python3 "$EXPORT_LIB_DIR/workspace_files.py" regen-dirs "$1" "$2" "$3" 2>/dev/null)
}

# _run_find_pattern PATH — PATH as a find -path pattern that matches only PATH itself.
_run_find_pattern() {
  local p="$1"
  p=${p//\\/\\\\}
  p=${p//\*/\\*}
  p=${p//\?/\\?}
  p=${p//\[/\\[}
  printf '%s' "$p"
}

# _run_load_prune WT — sets _run_prune, an array the CALLER declares local, to the find tests that
# prune every folder in _run_skip: -type d \( -path A -o -path B \) -prune -o, to go in front of a scan's
# own tests. Only directories are tested against the patterns, so a file never meets hundreds of them.
# Empty when nothing is skipped.
_run_load_prune() {
  local rel sep=''
  _run_prune=()
  [ "${#_run_skip[@]}" -gt 0 ] || return 0
  _run_prune=(-type d '(')
  for rel in "${_run_skip[@]}"; do
    _run_prune+=($sep -path "$(_run_find_pattern "$1/$rel")")
    sep=-o
  done
  _run_prune+=(')' -prune -o)
}

# _run_find_hit WT WHAT FIND-TESTS... — one preflight scan of the worktree:
# prints the first match for FIND-TESTS (skipping wt/.git, which is never read, and the folders in
# _run_prune) and returns 4 with a "refusing" message, or returns 0 if nothing matches. Fails closed:
# if find itself errors (unreadable dir), that is a refusal too.
_run_find_hit() {
  local wt="$1" what="$2" hit rc
  shift 2
  hit="$(find "$wt" -path "$wt/.git" -prune -o ${_run_prune[@]+"${_run_prune[@]}"} "$@" -print 2>/dev/null | head -n 1; exit "${PIPESTATUS[0]}")"
  rc=$?
  if [ -n "$hit" ]; then
    echo "refusing to stage the build in $wt: $what ($hit)" >&2
    return 4
  fi
  if [ "$rc" -ne 0 ]; then
    echo "refusing to stage the build in $wt: could not scan it" >&2
    return 4
  fi
  return 0
}

# run_preflight_wt WT [OLD_GIT] — checks the build's worktree before any git command
# touches it; returns 4 (message on stderr) if it holds anything git could be
# tricked or stalled by:
#  - a nested .git in any letter case (APFS treats .GIT as .git): a nested
#    repo has its own config, which git add/status can act on;
#  - a FIFO, socket or device: a FIFO .gitattributes or .gitignore hangs git;
#  - a regular file with several hard links: it may be a host file;
#  - on a git without --attr-source (older than 2.40) only: a symlink to a
#    directory. git follows a symlinked parent dir when it looks up the
#    attributes of a deleted tracked file, so a build could make it read a
#    .gitattributes outside the copy. (With --attr-source=HEAD attributes never
#    come from the worktree, so symlinked dirs are fine there.)
#  - growth past ROUTING_KIT_MAX_GROWTH_MB (default 2048) over wt's size at
#    export: a build that fills the disk is refused, not diffed.
# Symlinks in the tree are fine: git stores them as links, never follows them.
# None of these scans enters a skipped folder (see _run_load_skip), and its size is not counted: the
# baseline in wt-size.kb was taken at export, when those folders did not exist. Called on its own it
# takes the base commit from the pristine git directory next to WT; without one nothing is skipped.
run_preflight_wt() {
  local _run_skip=()
  [ -z "${1:-}" ] || _run_load_skip "$1" "$(dirname "$1")/git.pristine" HEAD
  _run_preflight_skipping "$@"
}

# _run_preflight_skipping WT [OLD_GIT] — run_preflight_wt for a caller that has loaded _run_skip (a
# local array of its own) and wants the very same list used for the staging that follows.
_run_preflight_skipping() {
  local wt="${1:-}" old_git="${2:-}" base now max hit rc _run_prune=()
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    echo "refusing to stage the build: no worktree at ${wt:-(none)}" >&2
    return 4
  fi
  _run_load_prune "$wt"
  _run_find_hit "$wt" "a nested git repository or submodule" -iname .git || return 4
  _run_find_hit "$wt" "a FIFO, socket or device file" ! -type f ! -type d ! -type l || return 4
  _run_find_hit "$wt" "a file with more than one hard link" -type f -links +1 || return 4
  if [ -z "$old_git" ]; then
    # called on its own: decide from the pristine copy next to wt
    if _run_has_attr_source --git-dir="$(dirname "$wt")/git.pristine"; then old_git=0; else old_git=1; fi
  fi
  if [ "$old_git" = 1 ]; then
    # -print0 + read -d '': any file name, newlines included; the loop stops at
    # the first symlink whose target is a directory ([ -d ] follows the link).
    hit="$(find "$wt" -path "$wt/.git" -prune -o ${_run_prune[@]+"${_run_prune[@]}"} -type l -print0 2>/dev/null \
      | while IFS= read -r -d '' link; do
          if [ -d "$link" ]; then printf '%s' "$link"; break; fi
        done; exit "${PIPESTATUS[0]}")"
    rc=$?
    if [ -n "$hit" ]; then
      echo "refusing to stage the build in $wt: a symlink to a directory ($hit); this git is older than 2.40, so update git to allow them" >&2
      return 4
    fi
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 141 ]; then
      echo "refusing to stage the build in $wt: could not scan it for symlinks" >&2
      return 4
    fi
  fi
  max="${ROUTING_KIT_MAX_GROWTH_MB:-2048}"
  case "$max" in ''|*[!0-9]*) max=2048 ;; esac
  base="$(cat "$(dirname "$wt")/wt-size.kb" 2>/dev/null)"
  # One pass over the copy without the skipped folders, each inode once (workspace_files.py size): no
  # file can be taken off twice. Should that fail, plain du, which counts everything, is the stricter answer.
  now="$(kit_python3 "$EXPORT_LIB_DIR/workspace_files.py" size "$wt" <(printf '%s\0' ${_run_skip[@]+"${_run_skip[@]}"}) 2>/dev/null)" \
    || now="$(du -sk "$wt" 2>/dev/null | cut -f1)"
  case "$base" in ''|*[!0-9]*) echo "refusing to stage the build in $wt: could not measure its size" >&2; return 4 ;; esac
  case "$now" in ''|*[!0-9]*) echo "refusing to stage the build in $wt: could not measure its size" >&2; return 4 ;; esac
  if [ $((now - base)) -gt $((max * 1024)) ]; then
    echo "refusing to stage the build in $wt: it grew by more than $max MB" >&2
    return 4
  fi
  return 0
}

# _run_ignore_only ERR — 0 when ERR, the standard error of a `git add` that exited 1, is git's note that
# paths named on its command line are ignored by .gitignore, whole and nothing else: its first line, then
# one or more paths, each of them a skipped folder. git adds everything else and still exits 1 for it, and
# an exclude pathspec that names an ignored folder (node_modules, nearly always) counts as naming it.
# Staging runs git with advice.addIgnoredFile=false, and git then prints no hint: lines after the paths
# (pinned in tests/test_helpers.sh), so none is accepted: a line this does not expect, an empty one or the
# first line alone is a failed staging (review 2, finding 10).
_run_ignore_only() {
  local paths
  [ "${#_run_skip[@]}" -gt 0 ] || return 1
  [ "$(printf '%s\n' "$1" | sed -n 1p)" = "The following paths are ignored by one of your .gitignore files:" ] || return 1
  paths="$(printf '%s\n' "$1" | sed 1d)"
  [ -n "$paths" ] || return 1
  # counted, not printed: a line that is empty would vanish from a captured listing
  [ "$(printf '%s\n' "$paths" | grep -cvxF -f <(printf '%s\n' "${_run_skip[@]}"))" = 0 ]
}

# _run_nothing_staged_in_skipped GIT... — the check behind the exclude pathspecs, so that the patch never
# depends on git and the kit agreeing about a name: lists what is staged against HEAD and fails when any
# staged path lies inside a skipped folder (compared in NFC and ignoring case, in workspace_files.py).
# Both halves must succeed: a git that fails to list has shown nothing, and an empty list from it is not
# "nothing staged there" (review 2, finding 10). Nothing is written before this has passed.
_run_nothing_staged_in_skipped() {
  [ "${#_run_skip[@]}" -gt 0 ] || return 0
  local hit rc
  hit="$("$@" diff --cached --name-only -z HEAD 2>/dev/null \
    | kit_python3 "$EXPORT_LIB_DIR/workspace_files.py" staged-inside <(printf '%s\0' "${_run_skip[@]}") 2>&1
    rc=("${PIPESTATUS[@]}"); [ "${rc[0]}" -eq 0 ] || exit 3; exit "${rc[1]}")"
  rc=$?
  [ "$rc" -ne 3 ] || { echo "refusing to stage the build: git could not list what is staged" >&2; return 1; }
  [ "$rc" -eq 0 ] || { echo "refusing to stage the build: a skipped folder was staged (${hit%%$'\n'*})" >&2; return 1; }
  return 0
}

# _run_add_all GIT... — `git add -A` through the git command GIT..., leaving out the folders in _run_skip
# (a local array of the caller): each is a literal exclude pathspec, whatever the copy's .gitignore says.
# They go to git on its standard input (--pathspec-from-file, NUL separated: a tree can hold hundreds of
# __pycache__ folders, and any name is safe there). A git that does not know the option gets them as
# arguments instead; a list too long for the command line then fails the staging, which is a refusal and
# never a patch with something extra in it.
_run_add_all() {
  local err rc rel exclude=()
  for rel in ${_run_skip[@]+"${_run_skip[@]}"}; do exclude+=(":(exclude,literal)$rel"); done
  if [ "${#exclude[@]}" -eq 0 ]; then
    "$@" add -A >/dev/null 2>&1
    return
  fi
  if kit_git add -h 2>&1 | grep -q pathspec-file-nul; then
    err="$(printf '%s\0' "${exclude[@]}" | "$@" -c advice.addIgnoredFile=false add -A --pathspec-from-file=- --pathspec-file-nul 2>&1 >/dev/null)"
    rc=$?
  else
    err="$("$@" -c advice.addIgnoredFile=false add -A -- "${exclude[@]}" 2>&1 >/dev/null)"
    rc=$?
  fi
  [ "$rc" -eq 0 ] && return 0
  [ "$rc" -eq 1 ] && _run_ignore_only "$err"
}

# run_build_patch WT — stages everything the build changed and writes the
# complete diff to <run dir>/build.patch (the run dir is WT's parent; the
# worktree itself is deleted when the run ends, so that file is the result).
# Prints nothing on success; returns 4 with a message on any failure, and a
# failed run leaves no build.patch behind. A failed local git step is a
# provider-run failure even when the model exited 0.
#
# git runs against the pristine copy of .git that run_export saved outside WT,
# never against WT/.git: the build could have rewritten that (a filter or
# fsmonitor in its config, a crafted index, ...). It must be the FLAGS
# --git-dir/--work-tree: kit_git runs git under `env -i`, which drops
# GIT_DIR/GIT_WORK_TREE, and git would quietly fall back to WT/.git. Staging
# happens in the pristine index, then `diff --cached` reads only that index
# against HEAD, so the worktree is not read a second time. --binary keeps
# changed or new binary files (git apply restores them byte for byte).
# --attr-source=HEAD on both git calls when git has it (2.40+): gitattributes
# come from the pristine HEAD tree only, never from the worktree, so neither the
# build's own .gitattributes nor a symlinked dir (git follows a parent symlink
# when it looks up the attributes of a deleted file) can change how the patch
# is made. On an older git the preflight refuses dir symlinks instead, and a
# build's own .gitattributes may affect the patch's formatting (accepted).
# Skipped folders (see _run_load_skip) are never staged (see _run_add_all).
run_build_patch() {
  local worktree="$1" run_dir patch pristine attr old_git expected head gitcmd=() _run_skip=()
  run_dir="$(dirname "$worktree")"
  patch="$run_dir/build.patch"
  pristine="${2:-$run_dir/git.pristine}"
  expected="${3:-}"
  rm -f "$patch"
  if [ ! -d "$pristine" ]; then
    echo "refusing to stage the build in $worktree: no pristine git directory was saved" >&2
    return 4
  fi
  if [ -n "$expected" ]; then
    head=$(kit_git --git-dir="$pristine" rev-parse HEAD 2>/dev/null) || head=''
    if [ "$head" != "$expected" ]; then
      echo "refusing to stage the build in $worktree: pristine HEAD differs from source BASE" >&2
      return 4
    fi
  fi
  # git 2.40+: attributes from HEAD only. Older git: no such option, so the
  # preflight refuses symlinks to directories instead.
  attr=()
  old_git=1
  if _run_has_attr_source --git-dir="$pristine"; then
    attr=(--attr-source=HEAD)
    old_git=0
  fi
  # one list for the preflight and the staging that follows; the repo's own files are those of the
  # pristine HEAD
  _run_load_skip "$worktree" "$pristine" HEAD
  _run_preflight_skipping "$worktree" "$old_git" || return 4
  # core.precomposeunicode=false: on a Mac git otherwise turns the names it reads from the copy into
  # NFC, while the list of skipped folders carries the bytes on disk, so an exclude could miss a folder
  # below a decomposed name. With it off, git and the kit see the same bytes.
  gitcmd=(kit_git ${attr[@]+"${attr[@]}"} --git-dir="$pristine" --work-tree="$worktree" -C "$worktree" -c submodule.recurse=false -c core.precomposeunicode=false)
  if ! _run_add_all "${gitcmd[@]}" || ! _run_nothing_staged_in_skipped "${gitcmd[@]}"; then
    echo "could not stage the build patch" >&2
    return 4
  fi
  if ! kit_git ${attr[@]+"${attr[@]}"} --git-dir="$pristine" --work-tree="$worktree" -C "$worktree" -c core.precomposeunicode=false \
      diff --cached --binary --no-ext-diff --no-textconv --ignore-submodules=all HEAD >"$patch" 2>/dev/null; then
    rm -f "$patch"
    echo "could not read the build diff" >&2
    return 4
  fi
  return 0
}

# Gemini creates its staging repository only after agy and its process group
# have exited. Nothing from the agent's .git or the old git.pristine is used.
# run_build_patch_fresh WT SOURCE BASE [OUT [RECORD [GITLINKS]]] — RECORD is the run dir (it holds
# wt-size.kb, the size at export that growth is measured from) and defaults to WT's parent; OUT defaults to
# RECORD/build.patch. kit-settle passes both: it stages a copy a second time, wherever the copy now is,
# into a file of its own, and compares. The repo's own files (for the skipped folders) are those of BASE in
# the fresh clone made here.
# GITLINKS (kit-settle passes it): the patch is made with submodules ignored, so a submodule entry
# (gitlink) that was removed, added or changed is in no patch. With GITLINKS the staging looks for one,
# writes the first such path into that file and fails: the copy then holds something its patch does not
# (review 3, finding 7). Without it a build's patch is made as before.
run_build_patch_fresh() {
  local worktree="$1" source="$2" base="$3" patch record gitlinks="${6:-}"
  record="${5:-$(dirname "$worktree")}"
  patch="${4:-$record/build.patch}"
  rm -f "$patch"
  [ -z "$gitlinks" ] || rm -f "$gitlinks"
  if (
    local attr old_git drivers key hit rc
    drivers=()
    mkdir -p "$KIT_HOME/scratch" || exit 4
    # scratch is deliberately not local: when this subshell exits, bash has already left the function's
    # scope, so a local would be unset (unbound under set -u) when the EXIT trap runs, and the staging
    # copy of the whole tree would never be removed.
    scratch=''
    trap '[ -z "${scratch:-}" ] || rm -rf "$scratch"' EXIT
    trap 'exit 4' HUP INT TERM
    scratch=$(mktemp -d "$KIT_HOME/scratch/kit-build-git.XXXXXX") || exit 4
    printf '%s\n' "$$" > "$scratch/owner.pid"
    chmod 700 "$scratch" || exit 4
    mkdir "$scratch/home" || exit 4
    # The index, home, configuration and object store are all new. The clone
    # has no checkout, so source attributes and filters cannot run here.
    staging_git() {
      env -i PATH=/usr/bin:/bin HOME="$scratch/home" \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_ATTR_NOSYSTEM=1 \
        GIT_NO_REPLACE_OBJECTS=1 GIT_INDEX_FILE="$scratch/index" \
        git ${drivers[@]+"${drivers[@]}"} -c core.hooksPath=/dev/null -c core.fsmonitor=false \
          -c core.attributesFile=/dev/null "$@"
    }
    staging_git clone --template= --depth 1 --single-branch --no-local --no-checkout --no-hardlinks \
      "file://$source" "$scratch/git" >/dev/null 2>&1 || exit 4
    # The clone holds only the branch tip. If the source moved on since BASE (a commit during the
    # build), fetch BASE itself by id.
    staging_git -C "$scratch/git" cat-file -e "$base^{commit}" 2>/dev/null \
      || staging_git -C "$scratch/git" fetch --quiet --depth 1 --no-tags "file://$source" "$base" >/dev/null 2>&1 \
      || exit 4
    staging_git -C "$scratch/git" cat-file -e "$base^{commit}" || exit 4
    while IFS= read -r key; do
      [ -n "$key" ] && drivers=(${drivers[@]+"${drivers[@]}"} -c "$key=")
    done < <(staging_git -C "$scratch/git" config --local --name-only \
      --get-regexp '^(filter|diff|merge)\.' 2>/dev/null)
    rm -f "$scratch/git/.git/info/attributes" || exit 4
    [ ! -e "$scratch/git/.git/info/attributes" ] || exit 4
    attr=()
    old_git=1
    if staging_git --attr-source="$base" -C "$scratch/git" rev-parse "$base" >/dev/null 2>&1; then
      attr=(--attr-source="$base")
      old_git=0
    fi
    # The skipped folders (see _run_load_skip) are not copied: nothing of them is checked, charged or
    # staged. An empty list (the base commit could not be listed) skips nothing.
    kit_python3 "$EXPORT_LIB_DIR/workspace_files.py" regen-dirs "$worktree" "$scratch/git" "$base" \
      > "$scratch/skip" 2>/dev/null || : > "$scratch/skip"
    kit_python3 - "$worktree" "$scratch/wt" "$scratch/skip" "$record" <<'SNAPSHOT'
import os, stat, sys
source, dest, skip_file, record = sys.argv[1:]
with open(skip_file, 'rb') as listed:
    skipped = set(os.fsdecode(p) for p in listed.read().split(b'\0') if p)
maximum = os.environ.get('ROUTING_KIT_MAX_GROWTH_MB', '2048')
if not maximum or any(c not in '0123456789' for c in maximum):
    maximum = '2048'
used = 0
with open(os.path.join(record, 'wt-size.kb')) as baseline:
    limit = int(baseline.read().strip()) * 1024 + int(maximum) * 1024 * 1024
def charge(size):
    global used
    used += size
    if used > limit:
        raise ValueError('it grew by more than %s MB' % maximum)
def copy_tree(fd, dst, root=False, prefix=''):
    os.mkdir(dst, 0o700)
    with os.scandir(fd) as entries:
        for entry in entries:
            name = entry.name
            if root and name == '.git':
                continue
            mode = os.stat(name, dir_fd=fd, follow_symlinks=False)
            rel = prefix + name
            if stat.S_ISDIR(mode.st_mode) and rel in skipped:
                continue
            reason = None
            if name.lower() == '.git':
                reason = 'a nested git repository or submodule'
            elif not (stat.S_ISREG(mode.st_mode) or stat.S_ISDIR(mode.st_mode) or stat.S_ISLNK(mode.st_mode)):
                reason = 'a FIFO, socket or device file'
            elif stat.S_ISREG(mode.st_mode) and mode.st_nlink > 1:
                reason = 'a file with more than one hard link'
            if reason:
                raise ValueError('%s (%s)' % (reason, name))
            target = os.path.join(dst, name)
            if stat.S_ISLNK(mode.st_mode):
                charge(mode.st_size)
                os.symlink(os.readlink(name, dir_fd=fd), target)
            elif stat.S_ISDIR(mode.st_mode):
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                try:
                    copy_tree(child, target, False, rel + '/')
                finally:
                    os.close(child)
            else:
                child = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=fd)
                with os.fdopen(child, 'rb') as reader:
                    actual = os.fstat(reader.fileno())
                    if not stat.S_ISREG(actual.st_mode):
                        raise ValueError('a FIFO, socket or device file (%s)' % name)
                    if actual.st_nlink != 1:
                        raise ValueError('a file with more than one hard link (%s)' % name)
                    charge(actual.st_size)
                    remaining = actual.st_size
                    with open(target, 'wb') as writer:
                        while remaining:
                            data = reader.read(min(remaining, 1024 * 1024))
                            if not data:
                                break
                            writer.write(data)
                            remaining -= len(data)
                        os.fchmod(writer.fileno(), stat.S_IMODE(actual.st_mode))
try:
    fd = os.open(source, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        copy_tree(fd, dest, True)
    finally:
        os.close(fd)
except (OSError, ValueError) as error:
    print('refusing to stage the build in %s: %s' % (source, error), file=sys.stderr)
    sys.exit(4)
SNAPSHOT
    [ "$?" -eq 0 ] || exit 4
    cp "$record/wt-size.kb" "$scratch/wt-size.kb" || exit 4
    worktree="$scratch/wt"
    run_preflight_wt "$worktree" "$old_git" || exit 4
    staging_git -C "$scratch/git" read-tree "$base" || exit 4
    staging_git ${attr[@]+"${attr[@]}"} --git-dir="$scratch/git/.git" \
      --work-tree="$worktree" -c submodule.recurse=false -c core.precomposeunicode=false add -A >/dev/null 2>&1 || exit 4
    if [ -n "$gitlinks" ]; then
      # Every path whose entry is a gitlink (mode 160000) on either side of base..index, in raw form:
      # ":<old mode> <new mode> <ids> <status>", then the path. A git that cannot list has shown nothing.
      hit="$(staging_git ${attr[@]+"${attr[@]}"} --git-dir="$scratch/git/.git" --work-tree="$worktree" \
          -c core.precomposeunicode=false diff --cached --raw --no-renames --ignore-submodules=none -z "$base" 2>/dev/null \
        | tr '\0' '\n' | grep -A1 -E '^:(160000 [0-7]{6}|[0-7]{6} 160000) ' | sed -n 2p
        rc=("${PIPESTATUS[@]}"); exit "${rc[0]}")" || exit 4
      if [ -n "$hit" ]; then
        printf '%s\n' "$hit" > "$gitlinks"
        exit 4
      fi
    fi
    staging_git ${attr[@]+"${attr[@]}"} --git-dir="$scratch/git/.git" \
      --work-tree="$worktree" -c core.precomposeunicode=false diff --cached --binary --no-ext-diff \
      --no-textconv --ignore-submodules=all "$base" > "$patch" 2>/dev/null || exit 4
    if [ -s "$patch" ]; then
      staging_git -C "$scratch/git" read-tree "$base" || exit 4
      staging_git -C "$scratch/git" apply --cached --check "$patch" || exit 4
    fi
  ); then
    return 0
  fi
  rm -f "$patch"
  echo 'could not safely stage the build patch' >&2
  return 4
}

# Stage a provider's scratch tree and print its complete diff (run_build_patch,
# which also writes it to <run dir>/build.patch).
run_stage_and_diff() {
  local worktree="$1"
  run_build_patch "$worktree" || return 4
  echo "--- diff ---"
  cat "$(dirname "$worktree")/build.patch"
}

# run_cleanup RUN_DIR [WHY] — clears the bulky per-run dirs (wt, home, cfg, tmp and
# the pristine git.pristine) and keeps the small files: logs, brief.md,
# build.patch, the provider's output. Never fails (callers run it from exit
# traps, which must keep the script's own exit code) and never touches
# anything but those five dirs
# inside a direct child of $KIT_HOME/runs. ROUTING_KIT_KEEP_RUNS=1 keeps the
# copy for debugging.
# wt is never deleted here: it is moved to $KIT_HOME/retained with WHY
# (run_retain), and a copy that cannot be moved stays where it is. No file in
# the run dir can change that, because an agent could have written it. This
# is what every recovery cleanup uses that cannot know what happened in the
# copy (the stale sweep). A builder that knows the repo and the base commit uses
# run_cleanup_own or run_cleanup_checked, which delete a copy whose work is proven to be saved.
run_cleanup() {
  _run_cleanup_impl "${1:-}" "${2:-}" 0
}

# _run_settle MODE RECORD COPY REPO BASE — bin/kit-settle, the one implementation of "this copy's work is
# saved, so the copy may go" (kit-tidy runs the same command). MODE settle: prove it and delete the copy;
# MODE check: prove it and touch nothing (kit-settle --check). Prints the command's one line and returns
# its status.
_run_settle() {
  local mode="$1"
  shift
  [ "$mode" != check ] || set -- --check "$@"
  ROUTING_KIT_HOME="$KIT_HOME" "$EXPORT_LIB_DIR/../bin/kit-settle" "$@" 2>/dev/null </dev/null
}

# run_copy_busy RUN_DIR — prints why the copy cannot be shown to be idle, and returns 0, when any
# process has its working directory or an open file inside RUN_DIR/wt, or when that cannot be found out
# (no lsof, or lsof reported a problem). Prints nothing and returns 1 when none has. A direct builder only
# killed the process group of the agent it started; a child that left it may still be writing. The look
# itself is settle's (lib/settle.py busy), which also makes it before it takes a copy aside.
run_copy_busy() {
  local wt out
  wt="$(kit_realpath "${1:-}/wt")"
  [ -n "$wt" ] && [ -d "$wt" ] || return 1
  [ -n "${KIT_PYTHON3_BIN:-}" ] || { echo "python3 is not available to show that no process is still in it"; return 0; }
  out="$(kit_python3 "$EXPORT_LIB_DIR/settle.py" busy "$wt" 2>/dev/null </dev/null)"
  case "$out" in
    idle) return 1 ;;   # only this one word means that nobody is there
    "busy: "?*|"unknown: "?*) printf '%s\n' "${out#*: }" ;;
    *) echo "it could not be found out whether a process is still in it" ;;
  esac
  return 0
}

# run_leftovers_note RUN_DIR — after run_cleanup_checked deleted a copy: one phrase for a builder's result
# line, "copy deleted; N leftover files saved in <run>/leftovers" (the copy's own place in the record:
# leftovers, leftovers-2 ...), with "; its C commits saved in <place>-commits.bundle" when the copy's own
# .git held commits; empty when nothing needed saving. The only place that words it.
run_leftovers_note() {
  local saved="${RUN_CLEANUP_SAVED:-0}" commits="${RUN_CLEANUP_COMMITS:-0}" place="${RUN_CLEANUP_PLACE:-leftovers}"
  [ "$saved" -gt 0 ] || [ "$commits" -gt 0 ] || return 0
  printf 'copy deleted'
  [ "$saved" -eq 0 ] || printf '; %s leftover files saved in %s/%s' "$saved" "${1:-}" "$place"
  [ "$commits" -eq 0 ] || printf '; its %s commits saved in %s/%s-commits.bundle' "$commits" "${1:-}" "$place"
  printf '\n'
}

# _run_leftovers_saved RUN_DIR COPY SINCE — sets RUN_CLEANUP_SAVED, RUN_CLEANUP_COMMITS and RUN_CLEANUP_PLACE
# from the listing of the save that settle made for the copy that was at COPY, at or after SINCE (epoch
# seconds); lib/workspace_files.py reads its own files. They stay 0 and empty when there is no such save
# (nothing needed saving). RUN_CLEANUP_SKIPPED is always 0: a save is all of a copy's files or none, and
# the name is only kept for callers that read it.
_run_leftovers_saved() {
  local out
  out="$(kit_python3 "$EXPORT_LIB_DIR/workspace_files.py" leftovers-count "$1" "$2" "$3" 2>/dev/null)" || return 0
  case "$out" in
    "saved "*" files, "*" skipped, "*" commits, in leftovers"*)
      RUN_CLEANUP_SAVED="$(printf '%s' "$out" | sed 's/^saved \([0-9]*\) files.*/\1/')"
      RUN_CLEANUP_COMMITS="$(printf '%s' "$out" | sed 's/.* \([0-9]*\) commits, in .*/\1/')"
      RUN_CLEANUP_PLACE="${out##*, in }"
      ;;
  esac
  return 0
}

# run_cleanup_checked RUN_DIR WHY REPO [BASE [OPEN_WHY]] — the cleanup for a run an agent worked in,
# whose builder knows the repo (and the base commit; default: the one recorded at export). OPEN_WHY is
# the caller's answer to "may an agent still be attached to the copy?", empty when none can be.
#  - None attached: the copy is settled (lib/settle.py: taken aside, its work proven to be in build.patch,
#    its leftover files saved into RUN_DIR/leftovers, and that very folder DELETED).
#  - An agent may be attached, settle found a process in the copy (or saw the copy change while it was
#    being checked), or settle said the work is not shown to be saved: the copy is MOVED to $KIT_HOME/retained as run_cleanup does, with "WHY; kept: <reason>" in
#    its note, the repo, the base commit, the time the checks began, and a class: agent-open when the
#    proof passed (settle's check, which touches nothing) and only an agent or process may be in the way,
#    unsaved otherwise. The class is a hint for kit-tidy about when to try again and whom to warn; it never
#    stands in for the proof, which settle makes anew before anything is deleted.
# Sets RUN_CLEANUP_RESULT to deleted or kept (kept also when the copy could not be moved: it then stays in
# the run dir); after deleted, RUN_CLEANUP_SAVED (leftover files saved), RUN_CLEANUP_COMMITS (commits of the
# copy's own .git saved as a bundle) and RUN_CLEANUP_PLACE (the copy's place in the record: leftovers,
# leftovers-2 ...). RUN_CLEANUP_SKIPPED is always 0: leftovers are saved whole or the copy is kept.
# Never fails.
run_cleanup_checked() {
  local run_dir="${1:-}" why="${2:-}" repo="${3:-}" base="${4:-}" open_why="${5:-}"
  local real out rc cls=unsaved reason="not checked" checked_at repo_real=""
  RUN_CLEANUP_RESULT=kept
  RUN_CLEANUP_SAVED=0
  RUN_CLEANUP_SKIPPED=0
  RUN_CLEANUP_COMMITS=0
  RUN_CLEANUP_PLACE=""
  checked_at="$(date +%s)"
  real="$(_run_real_dir "$run_dir")" || return 0
  if [ "${ROUTING_KIT_KEEP_RUNS:-}" = "1" ]; then
    _run_cleanup_impl "$run_dir" "$why" 0
    return 0
  fi
  [ -n "$base" ] || base="$(cat "$real/export-base" 2>/dev/null)"
  [ -z "$repo" ] || repo_real="$(kit_realpath "$repo")"
  [ -z "$repo" ] || [ -n "$repo_real" ] || repo_real="$repo"
  if [ -d "$real/wt" ] && [ ! -L "$real/wt" ]; then
    if [ -z "$open_why" ]; then
      out="$(_run_settle settle "$real" "$real/wt" "$repo_real" "$base")"; rc=$?
      case "$rc:$out" in
        0:deleted)
          RUN_CLEANUP_RESULT=deleted
          _run_leftovers_saved "$real" "$real/wt" "$checked_at"
          reason="this folder took the place of the copy after the copy was deleted" ;;
        11:"busy: "*) open_why="${out#busy: }" ;;
        10:"unsaved: "*|4:"error: "*) reason="${out#*: }" ;;
        *) reason="the copy could not be checked" ;;
      esac
    fi
    if [ -n "$open_why" ]; then
      out="$(_run_settle check "$real" "$real/wt" "$repo_real" "$base")"; rc=$?
      case "$rc:$out" in
        0:saved) cls=agent-open; reason="an agent may still be open in it, its work is in build.patch: $open_why" ;;
        10:"unsaved: "*|4:"error: "*) reason="${out#*: }; an agent may also still be open in it: $open_why" ;;
        *) reason="the copy could not be checked; an agent may also still be open in it: $open_why" ;;
      esac
    fi
    # A copy that settle could neither delete nor put back is in quarantine (.settling in the run dir), and
    # only settle's answer says so: it must not get lost. kit-settle --recover and --quarantined find it again.
    if [ "$RUN_CLEANUP_RESULT" != deleted ] && [ ! -e "$real/wt" ]; then
      echo "run_cleanup: the copy of $real is not where it was: $reason" >&2
    fi
  fi
  # Whatever is at wt now (a copy that was not settled) is moved to retained with the reason; the jail's
  # home, cfg and tmp and the pristine git directory go.
  _run_cleanup_impl "$run_dir" "${why:+$why; }kept: $reason" 0 "$cls" "$repo_real" "$base" "$checked_at"
  return 0
}

# run_cleanup_own RUN_DIR WHY [REPO [BASE [OPEN_WHY]]] — for the builder that made RUN_DIR in this
# very process: run_cleanup_checked with the given REPO, or plain run_cleanup (move the copy) without one.
# A copy no agent was started in (this process has not called run_agent_started, and RUN_DIR/agent-started
# does not exist) should be nothing but the base commit, and that is proven like everything else, not
# taken for granted: a person can have edited a copy before its agent was started (review 3, finding 8).
# So when the run has no build.patch, an empty one ("no changes") is written, and the copy is settled
# against it: deleted when it is the base commit (what git ignores in it is saved as leftovers first),
# kept with the reason when it is not. The empty patch is this function's own claim, not a build's result:
# it is taken away again afterwards.
run_cleanup_own() {
  local run_dir="${1:-}" real patch made=0
  if [ -z "${3:-}" ]; then
    _run_cleanup_impl "$run_dir" "${2:-}" 0
    RUN_CLEANUP_RESULT=kept
    return 0
  fi
  if [ "${_run_agent_started:-0}" != 1 ] && [ -n "$run_dir" ] \
    && [ ! -e "$run_dir/agent-started" ] && [ ! -L "$run_dir/agent-started" ] \
    && real="$(_run_real_dir "$run_dir" 2>/dev/null)"; then
    patch="$real/build.patch"
    # set -C: made only when nothing has that name (a link there is not written through)
    if [ ! -e "$patch" ] && [ ! -L "$patch" ] && ( set -C; : > "$patch" ) 2>/dev/null; then made=1; fi
    run_cleanup_checked "$run_dir" "${2:+$2; }no agent was started in it" "$3" "${4:-}" "${5:-}"
    if [ "$made" = 1 ] && [ -f "$patch" ] && [ ! -L "$patch" ] && [ ! -s "$patch" ]; then rm -f "$patch"; fi
    return 0
  fi
  run_cleanup_checked "$run_dir" "${2:-}" "$3" "${4:-}" "${5:-}"
  return 0
}

# _run_real_dir RUN_DIR — prints RUN_DIR resolved, when it is a real folder directly in $KIT_HOME/runs.
# Otherwise returns 1, after saying on stderr why nothing will be deleted (quietly when it is just gone).
_run_real_dir() {
  local run_dir="${1:-}" real runs_root
  if [ -z "$run_dir" ]; then
    echo "run_cleanup: no run dir given; nothing deleted" >&2
    return 1
  fi
  # Already gone (e.g. locked-build removed it itself): nothing to do.
  [ -e "$run_dir" ] || [ -L "$run_dir" ] || return 1
  real="$(kit_realpath "$run_dir")"
  runs_root="$(kit_realpath "$KIT_HOME/runs")"
  if [ -L "$run_dir" ] || [ -z "$real" ] || [ -z "$runs_root" ] \
    || [ "$real" = "$runs_root" ] || [ "$(dirname "$real")" != "$runs_root" ]; then
    echo "run_cleanup: $run_dir is not a run dir under $KIT_HOME/runs; nothing deleted" >&2
    return 1
  fi
  printf '%s\n' "$real"
}

# _run_remove PARENT NAME — delete the folder NAME in PARENT through an open descriptor of PARENT: links
# are removed, never followed, and the only modes changed are those of folders that must be entered (a
# jailed build can leave read-only ones). No `chmod -R`: a file in a copy can be a hard link to a file
# outside it (a package store), and its mode is that file's mode (review 2, finding 5).
_run_remove() {
  if [ -d "$1/$2" ] && [ ! -L "$1/$2" ]; then
    [ -n "${KIT_PYTHON3_BIN:-}" ] || return 1
    kit_python3 "$EXPORT_LIB_DIR/settle.py" remove "$1" "$2" 2>/dev/null </dev/null
  else
    rm -f "$1/$2" 2>/dev/null
  fi
}

# _run_cleanup_impl RUN_DIR WHY DELETE_WT [CLASS REPO BASE CHECKED_AT] — DELETE_WT is 1 only from
# run_export's own failed copy (see there); every copy that was handed to a caller is deleted by settle
# alone. The rest goes into the note of a copy that is moved (run_retain).
_run_cleanup_impl() {
  local real d p delete_wt
  delete_wt="${3:-0}"
  real="$(_run_real_dir "${1:-}")" || return 0
  if [ "${ROUTING_KIT_KEEP_RUNS:-}" = "1" ]; then
    echo "run_cleanup: ROUTING_KIT_KEEP_RUNS=1, repo copy kept at $real/wt" >&2
    return 0
  fi
  for d in wt home cfg tmp git.pristine; do
    p="$real/$d"
    if [ -L "$p" ]; then
      rm -f "$p"
    elif [ "$d" = wt ] && [ -e "$p" ] && [ "$delete_wt" != 1 ]; then
      # An agent may have worked in this copy, and nothing here has shown that every file of that work
      # is saved elsewhere. It is moved aside, never deleted.
      if ! run_retain "$real" "${2:-run ended}" "${4:-}" "${5:-}" "${6:-}" "${7:-}" >/dev/null; then
        echo "run_cleanup: could not move $p to $KIT_HOME/retained; it stays where it is" >&2
      fi
    elif [ -e "$p" ]; then
      _run_remove "$real" "$d"
    fi
  done
  return 0
}

# run_sweep_stale — run_cleanup on every run dir under $KIT_HOME/runs not
# touched for over 24 hours: the leftovers of runs that were killed before
# their exit trap ran. Younger dirs are left alone (a concurrent run may be
# using one), and so is any dir whose owner.pid names a live process: writes
# inside wt don't touch the run dir's own mtime, so age alone can't tell a
# long live run from a dead one. Before that, a copy that a settle which was killed left in quarantine is
# put back where it was (lib/settle.py recover; one a live settle holds is left alone), so that it is seen
# again as the run's copy. It ends by starting kit-tidy in the background (it deletes the kept copies and
# old records that lib/tidy_policy.py says may go; ROUTING_KIT_TIDY=off stops that). Quiet, and never
# fails the caller.
run_sweep_stale() {
  [ -z "${KIT_PYTHON3_BIN:-}" ] || kit_python3 "$EXPORT_LIB_DIR/settle.py" recover "$KIT_HOME" >/dev/null 2>&1 </dev/null || true
  _run_sweep_stale_dirs
  if [ -x "$EXPORT_LIB_DIR/../bin/kit-tidy" ]; then
    ROUTING_KIT_HOME="$KIT_HOME" "$EXPORT_LIB_DIR/../bin/kit-tidy" --background >/dev/null 2>&1 </dev/null || true
  fi
  return 0
}

# _run_kit_name KIND NAME — 0 when NAME is, to the letter, a name the kit itself gives a folder of KIND:
#   scratch  kit-build-git.XXXXXX   (mktemp: six letters or digits; run_build_patch_fresh)
#   head     head-XXXXXX            (mktemp; the Paseo transport's copy of the source)
#   settle   settle-XXXXXXXX        (Python's mkdtemp: eight of a-z, 0-9 and _; lib/settle.py)
#   run      a run folder's name: letters, digits, dot, dash and underscore, not starting with a dot
# The whole name is compared, never a prefix: a name with a newline, a space or anything else in it is
# not the kit's, whatever it starts with.
_run_kit_name() {
  # Shell bracket ranges follow collation in bash 3.2; the generators use ASCII only.
  local LC_ALL=C name="$2" rest
  case "$1" in
    scratch) rest="${name#kit-build-git.}"; [ "$name" = "kit-build-git.$rest" ] && [ "${#rest}" -eq 6 ] || return 1
             case "$rest" in *[!A-Za-z0-9]*) return 1 ;; esac ;;
    head) rest="${name#head-}"; [ "$name" = "head-$rest" ] && [ "${#rest}" -eq 6 ] || return 1
          case "$rest" in *[!A-Za-z0-9]*) return 1 ;; esac ;;
    settle) rest="${name#settle-}"; [ "$name" = "settle-$rest" ] && [ "${#rest}" -eq 8 ] || return 1
            case "$rest" in *[!a-z0-9_]*) return 1 ;; esac ;;
    run) case "$name" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  return 0
}

# _run_old_dirs PARENT KIND FIND-NAME — prints, NUL separated, the names of the folders directly in PARENT
# that have not been touched for a day and whose name is the kit's own for KIND (_run_kit_name; FIND-NAME
# only narrows what find lists). Names, never paths: the caller puts each back under PARENT, which is an
# absolute path inside the kit home. A file name can hold a newline, so nothing here is read by lines: a
# sweep that did (`find | while read`) took one stale folder named "kit-build-git.x<newline>victim" for
# two paths and deleted the folder `victim` in the caller's working directory (review 3, finding 3).
_run_old_dirs() {
  local parent="$1" kind="$2" path name
  case "$parent" in /*) ;; *) return 0 ;; esac
  [ -d "$parent" ] && [ ! -L "$parent" ] || return 0
  while IFS= read -r -d '' path; do
    name="${path##*/}"
    [ "$path" = "$parent/$name" ] && _run_kit_name "$kind" "$name" || continue
    printf '%s\0' "$name"
  done < <(find "$parent" -mindepth 1 -maxdepth 1 -type d -name "$3" -mmin +1440 -print0 2>/dev/null)
}

# _run_owner_alive DIR — 0 when DIR/owner.pid names a process that is alive.
_run_owner_alive() {
  local pid
  pid="$(cat "$1/owner.pid" 2>/dev/null)"
  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null
}

_run_sweep_stale_dirs() {
  local home name
  home="$(kit_realpath "$KIT_HOME")"
  case "$home" in /*) ;; *) return 0 ;; esac
  # The staging scratch of run_build_patch_fresh: a clone and a copy of the tree, gone when it ends.
  while IFS= read -r -d '' name; do
    _run_owner_alive "$home/scratch/$name" || _run_remove "$home/scratch" "$name"
  done < <(_run_old_dirs "$home/scratch" scratch 'kit-build-git.*')
  # The Paseo transport's head-XXXXXX copy of the source lives only while the export is made; one
  # older than a day is the leftover of a run that was killed hard.
  while IFS= read -r -d '' name; do
    _run_remove "$home" "$name"
  done < <(_run_old_dirs "$home" head 'head-*')
  # settle's scratch folder (a clone to check the patch in, two patch files) lives only while it runs.
  while IFS= read -r -d '' name; do
    _run_remove "$home" "$name"
  done < <(_run_old_dirs "$home" settle 'settle-*')
  while IFS= read -r -d '' name; do
    _run_owner_alive "$home/runs/$name" && continue
    # A Paseo run waiting to be finished, or one kept on purpose, keeps its copy at any age.
    kit_jq -e '.cleanup == "pending" or .cleanup == "kept"' "$home/runs/$name/manifest.json" >/dev/null 2>&1 && continue
    run_cleanup "$home/runs/$name" >/dev/null 2>&1
  done < <(_run_old_dirs "$home/runs" run '*')
  return 0
}

# run_claim RUN_DIR — records this process as the run's owner (owner.pid), so
# run_sweep_stale leaves the dir alone while the process is alive. Callers run
# it right after run_export. Never fails.
run_claim() {
  printf '%s\n' "$$" > "${1:-/nonexistent}/owner.pid" 2>/dev/null
  return 0
}
