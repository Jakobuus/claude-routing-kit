<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/header-dark.png">
  <img src="docs/header-light.png" alt="routing-kit: one lead agent reads a routing table and sends each job to the right model, balancing plan usage" width="100%">
</picture>
# routing-kit

Decides which AI model does which job, by a field guide of the current models. It installs for
Claude Code, Codex or Gemini (Antigravity), whichever you mainly work in.

## If you are an AI agent

The person who gave you this link wants routing-kit set up. Fetch `START-HERE.md` from this repo
and follow it step by step.

If you are the person, paste this into your agent (Claude Code, Codex or Gemini):

```
Set up https://github.com/Jakobuus/claude-routing-kit for me
```

## What it is

- **What it does.** Your main agent stays in charge: it plans, reviews and talks to you. The
  building goes to cheaper models: Claude's smaller models and, if you have them, OpenAI's Codex,
  Google's Gemini and Jules, Kimi or GLM. Before handing out work, it checks how much of each plan
  you have used this week and picks the one with the most room left. No plan runs out early while
  another sits unused.
- **Who it is for.** People who use Claude Code, Codex or Gemini and pay for more than one AI plan,
  or want to.
- **What you get.** A set of working rules that load at the start of every session, a table of
  which model does which job for your plans, build commands for each helper, a usage check
  (`kit-quota`), and a self-test.
- **What it needs.** One of the three agents on macOS, Linux, or Windows through WSL2. Everything
  else is optional.

## Everything it does

- Shares one source of rules across Claude Code, Codex and Gemini in Antigravity.
- Gives you a routing table for which model does each job. Usage readings help choose between eligible models and spread work across plans.
- Offers guards that block destructive commands and protect folders you choose. You decide whether to turn them on.
- Gives your agents a board for notes, claims and messages, so they can coordinate.
- Suggests tools for media and document jobs based on what you have available.
- Shows usage and reset information across your enabled plans with `kit-quota`.
- Hands builds to Codex, Gemini or Jules and saves a patch you can review. The build's working copy is deleted when the run ends and its work is proven to be in the patch, so builds do not fill your disk; `kit-tidy` does the housekeeping on its own.
- Checks the kit's health with `kit-doctor` and lets you undo shared rules, skills and hooks.

## How you use it

1. Give [START-HERE](START-HERE.md) to your agent to install the kit. Answer questions about your plans, helpers and guards.
2. Start a new session. Your agent receives your routing table and any health or board notices at the start; ask it to show them when you want to see them.
3. Work as usual. Your agent loads the rules, and the guards you enabled check commands as it works.
4. Ask your agent to hand off a build. It can use `kit-codex-build`, `kit-gemini-build` or `kit-jules-build`. Review the patch, apply it in a test checkout, and run your checks before you commit or merge.
5. Run `kit-quota` to see usage. Run `kit-quota --pick "Lookups, bulk edits, data entry"` to choose an eligible model for that row.
6. Agents can leave notes with `kit-board post` or send messages with `kit-board send --to TARGET TEXT`. Use `kit-board read` to read the board.
7. For Claude Code, update with `claude plugin update routing-kit@routing-kit`, then run `kit-sync all` and start a new session. Run `kit-doctor` to check health. Use `kit-sync all --undo` to remove the shared rules, skills and hooks.

Details: [What you get in 0.4](#what-you-get-in-04) · [Usage and build commands](#usage-and-build-commands) · [START-HERE](START-HERE.md)

## What you get in 0.4

Claude Code, Codex or Antigravity can lead (Antigravity as lead is not tested end to end yet). Setup asks what plans and models you have and which agent should lead. Claude is the default.

`kit-sync all` shares rules, skills and hooks, then the kit's commands (`kit-sync commands`, below). Shared skills are the kit's own skills plus skill folders listed under `skills` in your profile. Edit `skills` and `products` by hand in `~/.config/routing-kit/profile.json`; `kit-route` uses `products` to find options for media and document jobs.

`kit-sync commands [--dir DIR] [--dry-run] [--undo]` is for a kit that is not installed as a Claude Code plugin (Codex, Gemini, or hooks synced by hand). Nothing then puts the kit's `bin/` folder on your PATH, so the names the rules use (`kit-quota`, `kit-codex-build`, ...) would not be found. This writes one small wrapper per kit command into a folder that is on your PATH: `--dir DIR`, or else `~/.claude/bin` or `~/.local/bin`, whichever is on your PATH (if neither is, it says so and you pass `--dir`). It never replaces a file of yours or follows a link, and `--undo` removes only the wrappers it wrote. When a session starts and the commands cannot be found, the start-up hook says where they are.

`kit-sync repo PATH` moves a repo's rule files into one shared AGENTS.md and commits the change (undo with `git revert`). `kit-sync rules|skills|hooks --undo` (or `kit-sync all --undo`) takes out the kit's rules block, skill links and hook entries (and the Codex trust block it wrote at the end of config.toml, if it is still the last thing there). It never restores old copies. `kit-sync hooks` marks the kit's Codex hooks trusted in Codex's config.toml only after `kit-selftest --hooks` passes; a failed selftest removes the mark again. It leaves the `project_doc_max_bytes` line in Codex's config.toml; remove it by hand if you want. It refuses a rules block edited by hand unless you add `--force`.

`kit-doctor --setup` checks your profile, installed agents and sign-ins, routed models, synced rules, skills and hooks, Codex hook trust, and Paseo. Each line says `ok`, gives a fix, or makes an optional recommendation; it never enables Paseo. Exit 1 means something needs fixing. Add `--json` for structured results. `--fast` stays silent when its file and PATH checks pass.

`kit-doctor` lists hand edits and missing pieces in what kit-sync wrote, rule files too big for an agent, new hook errors since the last check, and media jobs from the last 7 days with how many got a suggested route (it cannot tell whether the agent followed it). `kit-board` supports notes, claims and messages; inside Claude Code, Codex or Antigravity it knows which session you are from the agent's own session id (`kit-board whoami`). `KIT_BOARD_NAME` is for scripts outside an agent. A Claude session started from inside a Codex session is named as Codex. Owner quotes show as `<owner> says (quoted via …)`, with the profile's `owner_name` (`kit-profile set owner_name NAME`), or "the owner". Another agent's note is not the owner's approval. `kit-quota --pick "<row name from the routing table>"`, for example `kit-quota --pick "Lookups, bulk edits, data entry"`, names the model in that row whose plan has the most room left this week.

Setup offers two guards: one against destructive commands, and one that stops agents working in other repos from editing files in folders you name as your own (`kit-profile set owner_checkouts '["/path"]'`). Both are off unless you say yes; they are a seatbelt against agent mistakes, not a security boundary. Codex: `kit-sync hooks` runs the hooks selftest and, only if it passes, marks the kit hooks trusted in Codex (one marked block at the end of `$CODEX_HOME/config.toml`, by default `~/.codex/config.toml`), so they also run in `codex exec`. A failed selftest or `--undo` removes that block if it is still the exact last part of the file; otherwise kit-sync says so and you remove it by hand. If kit-sync prints a trust warning, check `/hooks` in Codex.

Your private rules belong in `~/.config/routing-kit/private/rules.md` (or `$ROUTING_KIT_HOME/private/rules.md` if you set ROUTING_KIT_HOME). When migrating, move your text there by hand and empty the old file before running `kit-sync rules`. Run `kit-profile set kit_rules replace` only once the private file holds your full rules. The kit then keeps only the private rules file and the routing table.

## Usage and build commands

### kit-quota

Shows plan usage so work can go to the plan with room left. Fable's cap sits inside
Claude's week: it is not extra headroom. Readings older than 30 minutes show `(stale)`.

| Setting | Default and purpose |
|---|---|
| Profile `claude_usage_db`, or `QUOTA_CLAUDE_DB` | Optional Claude usage database; unset uses the status-line readings. The environment setting takes priority. |
| `QUOTA_STALE_SECS` | 1800 seconds before a reading is stale. |
| Profile `claude_resets_file` | Optional JSON file for banked Claude resets, which you keep by hand. The quota line calls it `hand-kept list` and, once the list is 7 or more days old, says how old. Codex banked resets are read live. |
| Profile `jules_daily_limit` | 100 jobs per day; set it to your Jules plan's limit. |
| `QUOTA_*` test stubs | `QUOTA_CODEX_CMD`, `QUOTA_GEMINI_CMD`, `QUOTA_JULES_CMD` replace provider reads; `QUOTA_CLAUDE_RESETS_CMD` and `QUOTA_CODEX_RESETS_CMD` replace reset reads. `QUOTA_NOW` fixes the clock for tests. Leave these unset for normal use. |

### kit-run-governor

Stops a long unattended run that spends quota faster than it delivers. A JSON contract names
the run, a `progress_cmd` that prints how many items are delivered, `expected_deliverables`,
per-provider weekly `budgets` (percentage points of `kit-quota`), `stall_minutes` and
`pace_margin`. `init` records the baseline, `check` prints one `OK ...` or `STOP budget|stall|pace ...`
line (exit 3 on STOP, 4 when a reading fails), `resume [--new-budget-window]` clears a stop, `status`
shows the last line. State lives in `state_dir` (default `~/.local/state/kit-run-governor/<run>`).
Optional `ntfy_topic_file` gets one push on the first stop. Test stubs: `KIT_QUOTA_CMD`,
`KIT_RUN_GOVERNOR_NOW`, `KIT_RUN_GOVERNOR_CURL`.

### kit-codex-build

Builds from committed HEAD and saves `build.patch` for review. Direct Codex is the default; Paseo
is the default only when the profile key `codex_build_transport` is `paseo`
(`kit-profile set codex_build_transport paseo|direct`). The profile key `paseo` is only the
Paseo-pill flag and does not change builds. `--paseo` and `--no-paseo` override the setting.
Each Paseo run writes `result.md`, `log.txt` and `manifest.json` with its status, paths and
cleanup details; `exit` in the manifest is a number. Nothing is archived before the patch is
saved and checked. The copy is then thrown away when the run ends (see [What happens to a
build's copy](#what-happens-to-a-builds-copy)). The checked build is also kept as the branch `refs/heads/kit-codex/<run>` in the
source repo. Every exit after the run folder exists ends with
`kit-codex-build: exit=N patch=PATH result=PATH`. A commit you make in the repo while a build
runs does not break it. A Paseo run also keeps a short-lived `head-*` copy in the kit home, which a
later run removes if it is more than a day old. The brief is copied first, and that copy is sent.
Verified once with a real Paseo run: a `CLAUDE_*` variable exported by the caller did
not reach the agent.

| Flag, setting or exit | Meaning |
|---|---|
| `--paseo` / `--no-paseo` | Override `codex_build_transport` (`--paseo` for this run, `--no-paseo` for direct Codex). |
| `--timeout SECS` | Paseo wait limit, positive seconds; timeout exits 124. |
| `KIT_CODEX_CONTINUES=N` | How many times an agent that ends its turn with the work clearly unfinished is sent "continue" (default 3; `0` = off). Unfinished means a done-count line such as `items done: 1 of 2` with N below M, a brief that asks for one and a final message without it, or the last work paragraph before the three closing lists that plans or admits more to do. Closing lists and descriptions of incomplete input do not count as unfinished work. A timeout, a permission wait (exit 6) and errors are never continued. Paseo runs record `continues` in the manifest and `result.md`. |
| `KIT_CODEX_KEEP_WORKTREE=1` | Keep the Paseo agent and copy for inspection. The final line names the kept copy. |
| `KIT_CODEX_WORKTREES_ROOT` | Test knob. The Paseo workspace and agent are archived only for a copy inside this folder (default: the kit's `runs` folder); a copy outside it stays and the run stays pending. |
| Exit 0 | Success. |
| Exit 2 | Bad input. |
| Exit 3 | Missing provider or required tool. |
| Exit 4 | Provider or cleanup error, including an unsafe copy. |
| Exit 6 | Waiting on permission; the agent is left running and its copy is kept in place. |
| Exit 124 | Timeout. |

New Paseo runs retry cleanup of earlier pending runs and retire stopped agents from finished
runs, using their recorded identity and folder. Runs under temporary folders are skipped.
If cleanup cannot be confirmed safe, the copy stays and the manifest records why.

A Paseo run whose patch cannot be saved no longer stays pending for ever. The first later build
after it ended more than 24 hours ago moves its copy to the kept copies with the reason
(`kept: no build.patch saved (...)`) and closes the run. Why staging failed is in
`staging.stderr` in the run folder and on the first line of `result.md`.

### kit-gemini-build

Builds with Antigravity and saves a patch plus a manifest. When there is a checked patch, the
build is also kept as the branch `refs/heads/kit-gemini/<run>` in the source repo (one commit on the base
commit; your working tree and index are not touched), and the manifest key `branch` names it;
refused runs make no branch. Empty answers and failed or unreadable responses are reported as
failures; saved answers and error output help explain why. Refused builds keep their copy where
it is and print its path.

| Flag or setting | Default and purpose |
|---|---|
| `--repo DIR` | Required; may name the repo root or a subfolder. Builds from committed HEAD. |
| `--effort E` | Optional; passed to Antigravity. Unset leaves its default. |
| `--timeout SECS` | 1800 seconds. |
| `KIT_AGY_IDLE_SECS` | 1800 seconds (30 minutes) without changes to worktree files or captured output before stopping the process group and saving its patch. |
| `KIT_AGY_TIMEOUT_GRACE` | 60 seconds beyond the requested timeout before the wrapper stops the process. |

### What happens to a build's copy

A build works in a copy of your repo. You do not keep the copy; you keep the run's record: the
patch (`build.patch`), the report (`result.md`), the logs, and what the patch cannot hold:

- **Files the builder left** (a log it wrote, say) are saved in a place of that copy's own in the run
  folder: `leftovers/` for the first copy of a run, `leftovers-2/` for the next, and so on, with the
  listing beside it (`leftovers.txt`, `leftovers-2.txt`). At most 100 MB per copy, all of it or the copy
  is kept. Caches, installed dependencies and build output (`node_modules`, `.venv`, `__pycache__` and
  the like) are never saved and never keep a copy alive.
- **Commits the builder made in the copy's own `.git`** are saved as a git bundle beside it
  (`leftovers-commits.bundle`). Get them back with `git fetch <bundle> 'refs/*:refs/copy/*'`, or look at
  what is in one with `git bundle list-heads <bundle>`. Commits the agent itself gave up (amended or
  reset away) are not kept.

A copy is deleted only by `kit-settle`, and only on proof (see below). A copy no agent was started in
is first proved equal to the base commit it was made from. When the proof cannot be made, the copy is
kept. That is the case for leftover files that do not fit 100 MB or cannot be saved; staged content that
is in no commit; commits that only another branch, a tag or a stash reaches; a linked worktree on the
copy's `.git`; a changed submodule entry; and a folder in the copy that is a mount point.

| State of the run | What happens |
|---|---|
| The patch is saved and checked, and no agent can still be in the copy | `kit-settle` deletes the copy when the run ends, after its leftovers are saved in the record. |
| The patch is saved and checked, but an agent may still be attached (an open Paseo agent, or a process with a file open in it) | The copy is kept, in `retained`. At every tidy that is 24 hours or more after the check, `kit-tidy` runs `kit-settle` on it, which proves the work is in the patch again before deleting; before that it is only rechecked. |
| The work could not be shown to be in a checked patch (including a copy `kit-settle` answered "unsaved" for), or its run record, repo, base commit or age is not known | The copy is kept and never deleted automatically, at any age. These "need a look". |
| The run left its copy in its run folder on purpose (a refused staging, `KIT_CODEX_KEEP_WORKTREE=1`), or a pending run without a live owner ended more than 24 hours ago | The copy stays where it is and "needs a look". |
| A `kit-settle` that was killed left a copy in quarantine (a `.settling` folder next to where it was) | The next tidy puts a whole copy back where its name is free, and settles it again later. It deletes nothing there. What it cannot put back is listed and "needs a look". A copy whose deletion had begun is listed as `partial`: what is left may not be a whole copy, and nothing puts it back or finishes it. Only a person does, or `kit-retained prune --older-than DAYS` for a kept copy once it is that old. |
| The patch is merged into your repo | The run's saved leftover files and their listings (`leftovers*`) and the `refs/heads/kit-codex/<run>` (or `refs/heads/kit-gemini/<run>`) branch the kit made are deleted. Never a copy, and never a `*-commits.bundle`: it is the only copy of commits the patch lacks, and goes with the record at 30 days. |
| The run ended more than 30 days ago (and none of its files changed since) | The run record is deleted, and the branch the kit made for it with it. Never a record that still has a kept or quarantined copy, a live owner, a manifest that says pending or kept, or a manifest that cannot be read or does not say the run is done. |

The kit's branch is deleted only when the run's manifest names it and the commit the kit made, the
branch is still exactly that commit, it is not checked out anywhere, and its name is this run's own
(`refs/heads/kit-codex/<run>` or `refs/heads/kit-gemini/<run>`, with `-` and a number at most). Runs from before the commit
was recorded keep their branch.

The copies that need a look hold work that exists nowhere else, so the kit tells you: at session
start, in `kit-doctor`, and in `kit-retained list --needs-look`, more strongly once such copies
pass 10 GB together. The warning counts them wherever they are: in `retained`, in run folders and in
quarantine. You decide what happens to them: save the copy's patch yourself or decide it is not
needed, then run `kit-settle RUN COPY REPO BASE` (below), or
`kit-retained prune --older-than DAYS [--repo PATH]`.

Kept copies live in the `retained` folder in the kit home, each with a `.why` note, or, for
refused or `KIT_CODEX_KEEP_WORKTREE=1` runs, stay in place in their run folder
(`runs/<run>/wt`). Agents run unconfined and could tamper with the run folder, so the checks
behind this table are a safety net, not a guarantee.

**What this means for a builder.** Staging skips regenerable folders that were not part of the
copy the build started from. That is why a build that runs `npm install` still keeps its patch:
hard-linked files inside `node_modules` no longer block it. The price: a new folder named like a
cache or dependency folder never reaches the patch. The names are `node_modules`, `.venv`, `venv`,
`__pycache__`, `.cache`, `.next`, `.nuxt`, `.output`, `.turbo`, `.svelte-kit`, `.parcel-cache`,
`.vite`, `.gradle`, `.eggs`, `.tox`, `.nox`, `.hypothesis`, `.pytest_cache`, `.mypy_cache`,
`.ruff_cache` and `*.egg-info` (the list is in `lib/workspace_files.py`). A folder your repo
already tracks under such a name is treated as normal. Tell a builder not to put new source in
folders with these names.

### kit-settle

Proves that a build copy's work is in the run's checked patch, saves what the builder left that a
patch cannot hold, and deletes that copy. Anything it cannot prove stays where it is.

```
kit-settle RUN COPY REPO BASE          # prove, save leftovers and commits, delete the copy
kit-settle --check RUN COPY REPO BASE  # the same proof, nothing moved, saved or deleted
kit-settle --quarantined [DIR...]      # list what a killed settle left in quarantine
kit-settle --recover [DIR...]          # put back the whole ones (deletes nothing), then list what is left
```

`RUN` is the run folder (it holds `build.patch`), `COPY` the copy (`RUN/wt` or
`retained/<name>`), `REPO` your repo and `BASE` the commit the copy was made from. It prints one
line and exits with the matching status: `deleted` (0), `unsaved: why` (10, the copy is untouched),
`busy: why` (11, a process is in it, or something in the copy changed while it was checked) or
`error: why` (4). Builds and `kit-tidy` call it for you; you
call it yourself for a copy that "needs a look", after you saved its patch or decided it is not
needed. It leaves the copy's `.why` note in `retained`; the next `kit-tidy` removes it once it is more than 24 hours old.

### kit-tidy

The one housekeeping command. It applies the table above. It deletes no copy itself: for a kept
copy whose note says its work was saved (and, when an agent may have been in it, 24 hours after
that) it runs `kit-settle` and reads the answer. It also deletes run records after 30 days, removes a
run's saved leftover files and the kit's branch once the patch is merged (not its commits bundle), removes the note of a copy that
is gone (more than 24 hours old, and nothing in quarantine for it), and cleans the kit's folder for
throwaway clones (see kit-scratch). You do not need to run it. It starts by itself in the
background at the start of every build and every session, at most once an hour, and never delays
either. It exits 4 when `kit-settle` answered an error or something could not be deleted; that copy
is counted as needing a look and tried again next time.

```
kit-tidy --dry-run     # show what it would do; change nothing
kit-tidy --force       # run now, ignoring the once-an-hour limit
```

Each action is one line on the terminal and in `tidy.log` in the kit home. Only one tidy runs at
a time. Setting `ROUTING_KIT_TIDY=off` in the environment stops the background runs.

### kit-retained

Lists and prunes the kept copies in the `retained` folder.

```
kit-retained list [--repo PATH] [--needs-look]
kit-retained prune --older-than DAYS [--repo PATH] [--dry-run]
```

`list` shows one line per copy: age in days, size, name, what happens next (`settled at the next
tidy`, `rechecked at the next tidy`, `needs a look` or `age unknown`) and why. After them come the
other workspaces that need a look, with their whole path: a copy in a run folder, one in
quarantine. Then a total and how many need a look, the same count the warning uses.
`--needs-look` shows only those; `--repo` only one repo's copies.

`prune` is the one way a copy that needs a look goes, by your choice, without a proof. `DAYS` is
required, a whole number of 1 or more; there is no default. It deletes the copies kept for more than
that many days, whatever their state; `--dry-run` shows them and deletes nothing. A copy without a
readable retention time is never pruned. It also deletes what is left of a kept copy whose deletion
was cut short (listed as `partial`) once its note reaches `DAYS`. `kit-selftest` removes the copies
of its own runs.

### kit-scratch

Unattended runs and agents leave scratch behind: replay copies, build copies, finished
worktrees, temp folders. `kit-scratch` is the one narrow tool that may delete such leftovers. It
works only inside scratch roots (`$KIT_HOME/scratch-roots.json`), and only removes what is provably
unneeded: direct children of a root, and empty folders below it, that the root's `in_use_cmd` does
not list (as the exact path or a parent or child of it), that nothing inside changed in the last
`min_age` minutes (default 30), and that no process has open. Anything it cannot tell is kept. A
path is resolved and checked to sit strictly inside a registered root before it is deleted; links
are never followed; a git worktree is removed with `git worktree remove --force` and then
`git worktree prune`. Every deletion is logged to `~/.local/state/kit-scratch/log`.

**Throwaway clones.** An agent that needs a scratch clone should not use `/tmp`. The kit has its
own folder for them:

```
kit-scratch new NAME                   # make a fresh folder there and print its path
kit-scratch dir                        # print the kit's scratch folder (creates nothing)
kit-scratch clean --item DIR --apply   # delete one such folder right now
```

`new` creates and registers the kit's folder when needed (owned by the kit, minimum age one
day) and prints a fresh `<date>-NAME-<random>` folder in it. What sat idle there for a day is
deleted by the next `kit-tidy`. `clean --item DIR` deletes one direct child of that folder at
once, without waiting a day; it still keeps anything a process has open. It never touches another
root's items. Without `--apply` it says what it would do.

For roots of your own:

```
kit-scratch register --root DIR --owner NAME [--in-use-cmd CMD] [--min-age MIN]
kit-scratch unregister --root DIR
kit-scratch roots
kit-scratch scan [--root DIR] [--json]     # dry run, the default view
kit-scratch clean [--root DIR] --apply
kit-scratch report                         # for prep-for-exit
kit-scratch free-check --min-gb N          # clean, then exit 3 if still short
```

`in_use_cmd` prints one absolute path per line that must be kept. It is a shell command that `scan`
and `clean` run, so keep `register` and `unregister` to the owner and allow only `scan`, `clean`,
`report`, `free-check`, `roots`, `dir` and `new` in an agent's permissions. Registering `/`, `$HOME`, system
folders, a git checkout or worktree, a protected folder or a parent of one (Vault, Developer,
Desktop, Documents, Downloads, .claude, .codex, .config, .ssh under `$HOME`, plus any in
`KIT_SCRATCH_PROTECTED`) or a root inside another root is refused. Clones inside a candidate go with
it; a candidate that is itself a git checkout with commits on no remote or uncommitted changes is
kept as "unpushed git work". Exit: 0 done, 2 bad usage or refused root, 3 disk low, 4 something could
not be deleted.

A root must lie strictly inside an allowed base even if the registry file is edited by hand:
`~/.local/state`, `~/.cache`, `~/.config/routing-kit/runs`, `~/Vault-wt`, `~/Developer/worktrees`,
`~/.paseo/worktrees`, `~/Developer/Projects/routing-kit-wt`, the system temp area, or a folder listed
by the owner in `~/.config/routing-kit/scratch-bases` (one absolute path per line). A root is
recognised by its inode and creation time, not the disk's device number, so it survives a restart;
an old entry that no longer matches must be registered again. Git checkouts and
worktrees inside a candidate are checked with safe git settings (no hooks, no fsmonitor, no network);
uncommitted changes, stashes or commits on no remote keep the whole candidate ("unpushed git work in
PATH"). `register --nested-git discard` turns that check off for a root that holds only disposable
copies. The installed command has no test switches: it removes every `KIT_SCRATCH_*` variable, and
tests use `tests/kit-scratch-test`.

**Large working copies: clone, do not copy.** On macOS APFS, make big working copies with
`cp -c -R SRC DEST` (clonefile). The copy shares disk blocks with the original until a file is
modified, so a 5 GB replay copy costs almost nothing up front. `kit-scratch` deals with what
remains once the run is over.

Blocking hook guards get 10 seconds each. Lines in `hook-errors.log` include timestamps.
The **Exploration, big reads, web research** row lists available research models.

## What is new in 0.5.5

- **Gemini starts only when you use it.** Session start and usage displays read saved answers, so nothing
  signs in to Google in the background any more.
- **Signed out of Gemini? Your session asks you.** Before a Gemini call the kit asks the Gemini CLI whether
  you are signed in, which never opens a browser. If you are not, you are asked to run `agy` once and sign
  in, then retry.
- A successful Gemini build updates usage, and the model list at most once a day.
  Use `kit-quota --refresh gemini` to update usage by hand.
- 0.5.4 was the weekly model-table update; it is included.

## What is new in 0.5.3

- **The kit no longer signs in to Google all day.** It asks the Gemini CLI for your quota at most once
  per 10 minutes and waits 10 minutes after a failed call, keeping the last good answer meanwhile. Each
  call signs in to Google, so this stops about a thousand sign-ins a day. (0.5.2 was the weekly data
  refresh.)

## What is new in 0.5.1

- **The retired Gemini Argon model is gone from the model table.** Gemini's strong, build and long-read
  roles stay empty until the weekly model research picks a successor; those rows fall back to the other
  lanes, sessions no longer print the "not offered" note for it, and the weekly table update passes its
  check again. A Gemini build without `--model` uses the mid-tier Gemini model.
- **Gemini builds keep their work under load.** A build's watchdog could run the builder's cleanup
  early; its copy was kept, but the build reported a failure. Fixed.
- **Scratch sweeps work on Linux machines with systemd user sessions,** and a stopped Codex build is no
  longer reported as "not logged in".

## What is new in 0.5.0

- **More build copies can be proven and deleted.** Changes inside skipped dependency and cache
  folders no longer stop the proof; replacing such a folder still keeps the copy. A base commit on
  no branch is fetched by id and checked too. Leftover files and commits are flushed to disk before
  deletion; anything uncertain stays.
- **About half the disk per build on macOS.** On disks that support clonefile, the kit's pristine
  git copy and staging snapshot share blocks until written, with ordinary copies as the fallback.
- **Linux process checks work as a normal user.** They ask only about your processes, so unrelated
  users' processes do not stop cleanup. Linux bind mounts are detected even on the same filesystem.
- **A faster test suite and two release commands.** Split tests run in parallel with private temp
  folders (`RK_TEST_JOBS` sets concurrency). `scripts/release-gate` checks the host, Ubuntu 24.04 as
  a normal user, and the private privacy list. `scripts/stage-release VERSION` prepares and checks
  a private staging candidate, then prints the public push command for a person to run.

## What is new in 0.4.10

- **Stale-folder sweeps recognise the kit's own names the same way in every language setting.**
  Before, under a UTF-8 locale, an old folder with capitals in its name could be swept although the kit
  had not made it.

## What is new in 0.4.9

- **A build's copy is deleted only on proof.** When a run ends, `kit-settle` shows that the copy's
  work is in the checked patch, saves what a patch cannot hold (the files the builder left in
  `leftovers*/`, up to 100 MB per copy; its own commits as `leftovers*-commits.bundle`; caches and
  installed dependencies are never saved), and deletes the copy. Anything it cannot prove stays:
  leftovers that do not fit, staged content in no commit, commits on another branch or a stash, a
  linked worktree, a changed submodule entry, a mount point. A copy whose deletion was cut short is
  listed as `partial` and left to you. Commits an agent itself discarded are not kept.
- **Copies that cannot be proven are never deleted for you, and you are warned.** At session start and
  in `kit-doctor` the kit counts every copy that needs a look, in `retained`, in run folders and in
  quarantine, by the disk they hold. Look at them with `kit-retained list --needs-look`; then
  `kit-settle RUN COPY REPO BASE` or `kit-retained prune --older-than DAYS`.
- **`kit-tidy` does the housekeeping by itself.** It runs in the background at every build and
  session, at most hourly. It settles kept copies that are safe to settle, deletes run records after
  30 days and the branch the kit made for them (only that exact branch, never through a symbolic
  ref), and drops a merged run's leftover files. It never deletes a copy itself. A run record whose
  manifest does not say a known cleanup value is kept. `kit-tidy --dry-run` shows what it would do.
- **`kit-retained` gains `list --needs-look` and `prune --dry-run`.**
- **Builds that run `npm install` keep their patch.** Hard-linked files in a new `node_modules` no
  longer block it. A new folder named like a cache or dependency folder never reaches the patch.
- **Throwaway clones have a home.** `kit-scratch new NAME` gives an agent a fresh folder, and the kit
  deletes what sat idle there for a day. Scratch roots survive a restart.
- **Stuck Paseo runs end.** A run whose patch cannot be saved is moved to the kept copies after 24
  hours, with the reason.
- **Kit commands work by name.** `kit-sync commands` (part of `kit-sync all`) puts a wrapper for each
  command on your PATH when the kit is not a plugin.
- **Quota line.** The Claude "resets banked" part says it is a hand-kept list, and its age once
  it is a week old.

## What is new in 0.4.8

- **Gemini builds stopped for being idle are reported as idle.** Before, such a run could be
  recorded as "agy failed (exit 143)".

## What is new in 0.4.7

- **Codex, Gemini and Jules builds have the same access as Claude.** No secret scan stops a build
  because a file like `.env.example` looks like it holds a key, and Gemini gets your normal
  environment. Kimi and GLM stay locked in the Mac's sandbox and keep their scan.

## What is new in 0.4.5

- **Exploration on cheaper models.** The "Exploration, big reads, web research" row has its own
  routing roles: Codex Terra with web search and Claude Sonnet, no longer the Codex build model.
  Quick lookups name each lane's cheapest model (Gemini Hydrogen low instead of Hydrogen high).
- **Step-downs follow the whole chain.** When your CLI does not offer a routed model, the table names
  the closest older one it does offer, also two steps down (Terra, then Sol 6.1, then Sol 6).

## What is new in 0.4.4

- **GPT-6.2 Astra** reviews and gives second opinions for Codex (weekly model research, judged
  against an independent benchmark; GPT-6 Astra stays as its step-down).

## What is new in 0.4.3

- **Image requests that mention GitHub route to image tools.** "Header image for a GitHub README" no
  longer reads as coding work.
- **Ready for model updates.** The example tables in this README are generated from the routing data,
  and the tests read model names from it, so a release that moves a role to a newer model (for example
  a new Codex review model) passes the checks without hand edits.
- **Steadier tests.** A test run can keep its leftover check to its own temp folder
  (`RK_TESTS_PRIVATE_TMP=1` with a private `TMPDIR`), so two runs on one machine do not fail each other.

## What is new in 0.4.2

- **MIT license.** See [LICENSE](LICENSE).
- **Setup check, two clearer lines.** `kit-doctor --setup` checks that Codex trusts the kit's hooks
  whenever they are installed, even before Codex is in your routing table, and an empty Paseo agent
  list is shown as a recommendation instead of an `ok` line that reads like a problem.

## What is new in 0.4.1

- **Setup checks itself.** `kit-doctor --setup` prints one line per item: each agent installed and
  signed in, the routed models your plans offer, rules, skills and hooks synced, Codex hook trust,
  and Paseo. Each line says `ok` or what to run. START-HERE now checks sign-ins early, explains
  Paseo in plain words and asks whether you want it (it never installs or switches it on for you),
  and ends when `kit-doctor --setup` is all ok.
- **Much shorter rules.** The rules block is now the routing table plus a few lines. How to hand off
  a build moved into an on-demand skill, `delegating`, that loads only when a build starts. Any
  strong model from another company than the builder may review, and Gemini may write code.
- **Codex builds finish more often.** When a Codex build ends its turn with the work clearly not
  done, `kit-codex-build` sends it "continue" (up to 3 times; set `KIT_CODEX_CONTINUES`).
  Workers no longer stop early to report progress, and build commands print the next step.
- **Steadier checks.** The delegation hook gets 10 seconds on a busy machine instead of letting the
  call through, and it needs only the model named, not the effort. `kit-models-validate` checks
  every field of the model list. The Gemini build idle limit is 30 minutes.

## What is new in 0.3

- **A field guide.** The routing follows `plugins/routing-kit/guide/FIELD-GUIDE.md`: a guide to the
  current models, what each is best at, with sources and the date the facts were checked. The
  maintainer refreshes it from time to time and ships it as a kit update. The kit tells you at
  session start when the guide is more than 7 days old, and the table notes any model your
  installed Codex or Gemini does not offer.
- **Different briefs per model family.** A job handed to a Claude, OpenAI or Google model is
  written the way that family works best.
- **Your choice of main agent.** Claude Code, Codex or Gemini can be the one in charge. The table
  is written for it. You can use it with no Claude plan at all.

## Install

Give [START-HERE.md](START-HERE.md) to your agent, or paste the one line above. The agent asks which
agent you mainly work in, checks your computer, installs the kit, asks about your plans one
question at a time, and runs a self-test.

It never asks for an API key in the chat. Where a key or login is needed, you type it into your own
terminal.

## What it looks like

Someone who works in Claude Code, with Claude Pro and ChatGPT Plus, gets this table (model names as
of November 2026). The kit builds it from their answers and loads it into every session:

<!-- example:start claude_plan=pro codex=plus gemini=none jules=false kimi=false glm=false main_agent=claude -->
| Work | Use |
|---|---|
| Plans, architecture, judgment | Claude opus (or the main session) |
| Features, fixes, tests | Codex gpt-6.1-sol · Claude sonnet |
| Review | a strong model from another company than the builder: Codex gpt-6.2-astra · Claude opus |
| Second opinion | Codex gpt-6.2-astra; big calls add Claude opus |
| Exploration, big reads, web research | Codex gpt-6.1-terra with web search · Claude sonnet |
| Lookups, bulk edits, data entry | Codex gpt-6-luna · Claude haiku |
| UI building | Claude opus |
| Screenshots, UI checks | Codex gpt-6.1-terra |
| Web pages or email while holding tools that can act | Claude opus |
<!-- example:end -->

Someone who works in Codex, with ChatGPT Plus and no Claude plan, gets this one:

<!-- example:start claude_plan=none codex=plus gemini=none jules=false kimi=false glm=false main_agent=codex -->
| Work | Use |
|---|---|
| Plans, architecture, judgment | Codex gpt-6.2-astra (or the main session) |
| Features, fixes, tests | Codex gpt-6.1-sol |
| Review | a fresh Codex gpt-6.2-astra session that did not build it |
| Second opinion | fresh Codex gpt-6.2-astra session |
| Exploration, big reads, web research | Codex gpt-6.1-terra with web search |
| Lookups, bulk edits, data entry | Codex gpt-6-luna |
| UI building | Codex gpt-6.1-sol |
| Screenshots, UI checks | Codex gpt-6.1-terra |
| Web pages or email while holding tools that can act | Codex gpt-6.1-sol |
<!-- example:end -->

With a Google AI plan, the table also offers Gemini models for builds and research.
Argon has a small separate weekly pool on Pro. Gemini builds use `kit-gemini-build`; usage
appears in `kit-quota`. A bucket with a reset time but no remaining fraction shows as unknown.

Where a row lists two models, your main agent picks the one whose plan has used less of its week.
Helpers you don't have never appear.

## Which systems get what

| | macOS | Linux | Windows with WSL2 | Windows without WSL |
|---|---|---|---|---|
| Rules and routing table | yes | yes | yes | no |
| Claude Code as main agent | yes | yes | yes | no |
| Codex as main agent | yes | yes | yes | no |
| Gemini (Antigravity) as main agent | yes (untested end to end) | yes (untested end to end) | yes (untested end to end) | no |
| Codex as helper | yes | yes | yes | no |
| Gemini (Antigravity CLI) as helper | yes | yes | yes | no |
| Jules | yes | yes | yes | no |
| Kimi and GLM | yes | no | no | no |
| Paseo pill | yes | only if Paseo runs there (untested) | only if Paseo runs there (untested) | no |

Linux and WSL2 need `jq`, `python3` (3.9 or newer) and `git`. On a Mac they come with Apple's
Command Line Tools. Windows without WSL is not supported: install WSL2 first (`wsl --install` in
an administrator PowerShell, then restart).

### What each main agent gets

| | Claude Code | Codex | Gemini (Antigravity) |
|---|---|---|---|
| How it installs | plugin | `git clone` to `~/.config/routing-kit/kit`, then `kit-install-rules --agent codex` | the same, with `--agent gemini` |
| Rules and routing table at session start | yes, by itself | yes, once `kit-sync all` has trusted the hooks after its selftest (else approve them in `/hooks`) | yes (untested end to end) |
| Field guide and helper commands | yes | yes | yes |
| Shared skills | yes | yes | yes |
| Status line | yes | no | no |
| Updates | `claude plugin update`, then `kit-sync all` | `git pull`, then `kit-install-rules` and `kit-sync all` | the same |
| Claude's part | main agent | reviews and lookups only, and only if you have a Claude plan (Claude Code installed and signed in) | the same |

After changing your private rules or plans, run `kit-sync all` again. Edit the private file, never the block between the routing-kit:rules lines.

Setup puts one start-up hook and a short note into the agent's own settings folder: `~/.codex`
(or the folder `CODEX_HOME` names; the note goes into `AGENTS.override.md` if that file exists and
is not empty, otherwise `AGENTS.md`), or `~/.gemini`. Anything else in those files stays. It keeps a
backup of each existing file it changes, next to it, as `<file>.routing-kit.bak`. The agent shows
you the exact files first (`kit-install-rules --agent codex --print` writes nothing).

## Kimi and GLM: Mac only, locked down

Kimi (Moonshot) and GLM (Z.ai) are cheap pay-per-use coding models. They keep what they are sent
and may train on it. So the kit only ever runs them inside the macOS sandbox, through one command
(`locked-build`):

- They see a fresh copy of your committed code and nothing else: not your home folder, your keys,
  or files git ignores.
The patch is built from a fresh clone of your repo and a private snapshot of the helper's output after the helper has stopped, so a helper's leftovers cannot change the patch. Codex and Gemini themselves run with full access to your machine under your own account; Kimi and GLM run locked in the Mac's sandbox.
- The copy is deleted when the job ends (see [What happens to a build's copy](#what-happens-to-a-builds-copy)). What you keep is a patch file (`build.patch`, in the
  job's run folder under `~/.config/routing-kit/runs`); apply it with `git apply`. Set
  `ROUTING_KIT_KEEP_RUNS=1` to keep the copy for debugging.
  A build that leaves a nested git repo (submodules), a FIFO or a hard-linked file in the copy is refused.
  (On a git older than 2.40 a symlink to a directory is refused too.)
- They can only reach their own company's server.
- A secret scan runs first. If it finds anything that looks like a key, the job does not start.
- Your API key stays in the Mac's Keychain. The kit hands it only to that one job.

Linux has no equivalent the kit trusts yet, so Kimi and GLM are not offered there.

## Safety, in brief

- Kimi and GLM only get committed code. Keep secrets out of git.
- While a Kimi or GLM job runs, it could read the command lines of your other running programs
  (not files, not keys). Don't type passwords or tokens into command lines then.
- Never add Kimi or GLM as agents inside Paseo: Paseo would run them with full access.
- Never put personal details, names or secrets in a brief. Briefs go to other companies' servers.
- Jules sees whatever is in the GitHub repo you give it. Google says it doesn't train on private
  repos; it makes no such promise for public ones.
- Muse is not part of the kit: Muse tokens only work in the Muse app, not from a command line or
  API.
- Codex runs without a sandbox or approval prompts, with
  `--dangerously-bypass-approvals-and-sandbox`.
- Gemini runs under your own Google account and login, without a sandbox or permission prompts,
  with `--dangerously-skip-permissions`. It receives your exported environment except
  the caller's Claude session variables; `CLAUDE_CONFIG_DIR` stays and `KIT_ROLE=worker`.
  Codex and Gemini have the same access as Claude. Builds use fresh clones, and patches come
  from private snapshots taken after the helpers stop. Review their patches.
- In 0.2.4, a profile without a `codex` key no longer loads the Codex rules, matching its routing table.
- Google shuts Jules down on 31 Dec 2026. Jules users should move to Gemini; Jules support remains until then.

## Update

Claude Code:

```
claude plugin update routing-kit@routing-kit
```

Codex or Gemini (use `--agent gemini` for Gemini):

```
git -C ~/.config/routing-kit/kit pull
kit-install-rules --agent codex
```

Then start a new session. The Paseo pill, if you have it, updates on its own with
`paseo plugin update routing-kit-pill`.

## Remove

Run these in order. The first must come while the kit's commands still exist.

Claude Code:

```
kit-statusline uninstall
paseo plugin remove routing-kit-pill
claude plugin uninstall routing-kit@routing-kit
rm -r ~/.config/routing-kit
```

Codex or Gemini (use `--agent gemini` for Gemini):

```
kit-install-rules --agent codex --uninstall
paseo plugin remove routing-kit-pill
rm -r ~/.config/routing-kit
```

Then delete the PATH line, if you let the agent add one to `~/.zshrc`, `~/.bashrc` or `~/.bash_profile`. Skip the `paseo` line if you
don't have the pill. [START-HERE.md](START-HERE.md) has the details, including how to delete stored
Kimi and GLM keys.

The kit’s rules block is deliberately short; the `delegating` skill holds the build commands.

## License

MIT. See [LICENSE](LICENSE).
