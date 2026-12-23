# Architecture: the build-copy lifecycle

A **run** has a disposable **workspace** and a **record**: brief, manifest, patch, report, logs and
saved leftovers. The workspace starts at `$KIT_HOME/runs/<run>/wt`. When work ends, `kit-settle`
proves it saved and deletes it, or the builder keeps it in `$KIT_HOME/retained/<name>` with a `.why`
note. An uncertain copy stays. Records expire after 30 days only when the policy's checks allow it.

## Modules

Paths below are under `plugins/routing-kit/`. Lifecycle imports go only to earlier rows;
`scratch` is independent of that chain and imports only `safe_fs`, `in_use` and `hardened_git`.

| Module | Owns |
|---|---|
| `lib/safe_fs.py` | Descriptor opens, identity, atomic no-replace moves, seals, one deletion walk. |
| `lib/in_use.py` | Current-user lsof queries and parsing: busy, idle, unknown. |
| `lib/hardened_git.py` | Git options, isolated environment, config checks and local transport. |
| `lib/workspace_copy.py` | Independent copies of kit-owned trees; clonefile, then plain-copy fallback. |
| `lib/tidy_policy.py` | Pure workspace/record decisions, classes and age thresholds. |
| `lib/workspace_files.py` | Regenerable names, base paths, leftover discovery and durable saves. |
| `lib/quarantine.py` | Locked `.settling` records, identity checks, deleting markers and recovery. |
| `lib/retained.py` | Moving copies into retained with notes, and the owner's explicit prune. |
| `lib/settle.py` | Base availability, patch proof, saved commits, seals and automatic deletion. |
| `lib/tidy.py` | Gathering facts, applying policy, retiring records and reporting kept copies. |
| `lib/scratch.py` | Registered scratch roots, stale candidates, holding folders and explicit clean. |
| `lib/export.sh`, builders | Exporting committed code, staging patches, recording facts, calling cleanup. |

## Interfaces and flow

- `safe_fs.open_dir(path)`, `same(fd_or_stat, seen)`, `rename_noreplace(...)`,
  `tree_seals(parent_fd, name, skipped)` and `first_difference(a, b)` are the shared primitives.
  `delete_sealed(parent_fd, name, seal, skipped)` requires a matching root identity and tree seal.
  `delete_disposable(parent_fd, name)` is for scratch, explicit prune, expired records and kit temps.
  Both use the same descriptor walk: links are removed without following them; mounts are refused.
  Linux descriptor mount ids detect bind mounts even when device numbers match.
- Copies are taken aside into a private `.settling/` beside their old location. `quarantine.Taken`
  writes and locks a durable record, moves atomically without replacement, and checks identity.
  Before deletion it fsyncs a `deleting` marker. Whole copies can return under a free old name;
  interrupted deletion stays `partial`. Other listed states are `settling`, `stranded`, `unknown`.
  Scratch and tidy's run-record holding folders have separate protocols using the same primitives.
- `in_use.below(path, timeout)` checks current-user working folders and open files with `lsof +D`
  for a directory; `item(path, timeout)` checks the entry only. Both return `(state, reason)`.
  `working_folders(timeout)` returns a current-user cwd snapshot or `None`; a miss cannot prove idle.
  Warnings, incomplete output, missing lsof and timeouts mean unknown. Matching rows from other
  processes mean busy; the checking process's own rows are ignored. There is no all-user scan.
- `hardened_git.inspect(repo, args)` checks configuration under an isolated environment.
  `clone_from(source, dest)` and `fetch_commit(source, repo, id)` allow only the named local source;
  `stage(repo, index, args)` uses a private index. Hooks, filters, external diff/text conversion,
  host configuration and configured transports cannot launch programs. Unreadable config fails closed.
  `kit_git` is a bash fast path reading this module's own `OPTIONS`, `ENV` and `DEFER` lists.
  Config groups that can name programs or includes defer to Python, as do clone/fetch and init or
  capability checks; deferred staging uses `stage` with its private index. Ordinary staging can
  use the same bash path. There is no blanket git deadline. Settle bounds questions to the copy's
  own `.git` (120 seconds; bundle creation 900); other callers can choose their own limits.
  A timeout kills the whole process group.
- `workspace_copy.copy_file(src_fd, dst_dir_fd, dst_name, *, max_bytes)` returns `cloned` or `copied`;
  the required bound is the caller's checked size. `copy_tree(src, dst)` copies kit-owned trees.
  macOS clonefile shares blocks until writes; unavailable cloning falls back to ordinary copying.
  The pristine `.git` and staging snapshot use it; source checkout files still arrive through git.
- `run_export` exports a clean source HEAD. `run_build_patch_fresh` stages a private snapshot using
  source git metadata, not the agent's `.git`. Builders delegate process checks to settle; they do
  not run a second check themselves. Attached-agent information can request a read-only proof and keep.
- `settle.base_clone` verifies the exact base, fetching it by id when missing, including on reuse.
  A base on no branch can therefore be proven; patch applicability is a separate check.
- `kit-settle RECORD COPY REPO BASE` prints `deleted` (0), `unsaved: why` (10), `busy: why` (11),
  or `error: why` (4). It checks processes before the move and again after taking the copy aside.
  Busy or unknown keeps the copy; a failure before deletion tries to put the whole copy back.
  `--check` proves only: no move, process check, leftover save or deletion. It prints `saved` (0),
  `unsaved: why` (10) or `error: why` (4). `--quarantined` lists; `--recover` restores whole copies.
- `tidy_policy.decide_workspace`, `decide_run_copy`, `decide_record` take facts and return action/reason.
  Tidy delegates workspace deletion to settle, retries eligible kept copies, retires eligible records
  after 30 days, and can drop merged leftover files sooner. Commit bundles stay until record expiry.
  Explicit `kit-retained prune --older-than DAYS` can discard work; age never authorizes automatic loss.

## Invariants

1. Unproven build work is never deleted automatically, at any age; every unknown means keep.
   Enforcer: `settle.settle`, which deletes only with the seal returned by its own proof.
2. Only committed source files enter an exported workspace; fast copies touch only kit-owned trees.
   Enforcer: `run_export`, which exports through git.
3. Deletion follows descriptors, removes links without following them and never crosses a mount.
   Enforcer: `safe_fs._empty`, the shared recursive walk (including Linux mount-id checks).
4. The proof is about the copy taken aside: processes must be absent, identity must fit, and seals
   before and after proof must agree. Enforcer: `settle.judge`.
5. A skipped folder is an exact relative path bound to kind/device/inode. One list feeds staging,
   leftovers, both seals and deletion. Contents may change; a replaced folder, link or mount stops it.
   `.git` is never skipped. Enforcer: `settle.judge`, which binds and passes that one skip map.
6. The patch must equal a fresh staging byte for byte; leftover files, listings, commits and their
   folders must be fsynced before deletion. Enforcer: `settle.judge`, which requires both results.
7. Git configuration cannot launch a program. Enforcer: `hardened_git._inspect`; the bash fast path
   applies its option lists and defers configuration needing that inspection.
8. Recovery restores only a whole copy with a matching record/identity, by atomic no-replace move;
   a deleting marker forbids restoration. Enforcer: `quarantine.look_at`.
9. An inconclusive process query never means idle. Enforcer: `in_use._query`.

## Limits and release checks

- Reflog-only and `ORIG_HEAD` history is deliberately not saved. Stashes, changed submodule entries,
  staged-only content and commits reachable only through another ref keep the copy.
- Case-only and Unicode-form renames on insensitive disks remain limits; a forged run record defeats proof.
- A mode-000 folder keeps a copy: lsof cannot walk it; macOS has no safe descriptor to open it for
  deletion. Descriptor-open refusals name the folder and mode; permission changes by path are refused.
- Only this user's processes are checked; another user's holder is outside that proof.
- This user's processes whose working folder the kernel will not show (non-dumpable, such as
  systemd --user) are not seen by the snapshot or the deep check.
- `tests/run` uses split shell files in parallel, each with private temp space, ordered complete output
  and a final `PASS n / FAIL n`. `RK_TEST_JOBS` sets concurrency (default: CPU count).
- `scripts/release-gate [--skip-linux]` runs the host suite in a bare environment, Ubuntu 24.04 as a
  normal user, then privacy with the required private list; it reports log paths and one gate verdict.
- `scripts/stage-release VERSION` requires clean trees and matching plugin version, builds a filtered
  candidate in the release clone, scans privacy, pushes to staging and waits for its check workflow.
  It prints the exact public push command for a person; it never pushes to public origin itself.

### Gemini sign-in and cached readings

agy runs only on real Gemini use or a check requested by hand. Session start, usage displays and
routing tables read cached readings. Before a real call `lib/agy_signin.py` asks `agy login --status`
(20 second limit; no browser). agy's token file is only its fallback for the keyring: never judge by it.
Signed out returns exit 3; the calling session asks the owner to run `agy` once and sign in.
If Google cannot answer, exit 4 asks the session to retry later. After a successful Gemini build,
usage refreshes with its 10 minute cache and failure back-off, and the model list refreshes at
most once per 24 hours. `kit-quota --refresh gemini` fetches usage by hand regardless of those marks.
