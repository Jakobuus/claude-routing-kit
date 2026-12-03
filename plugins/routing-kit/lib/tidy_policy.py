#!/usr/bin/env python3
"""What happens to a build's copy and to its record. The one place that decides.

A run has a workspace (the copy it worked in: runs/<run>/wt while it runs, retained/<run> when it had to
be kept) and a record (the run folder without wt: brief, patch, report, logs; small). Everything in the
kit that tidies build workspaces or run records on its own asks this module; scratch has its
own registered-root policy. The functions are pure: they take facts (gathered by lib/tidy.py) and return a decision. No file
is read, no clock is looked at.

  decide_workspace(WorkspaceFacts) -> (action, reason)    action: settle | keep | needs_look
  decide_run_copy(RunCopyFacts)    -> (action, reason)    action: keep | needs_look
  decide_record(RecordFacts)       -> (action, reason)    action: delete | drop_extras | keep

No answer about a workspace means "delete it". `settle` means "run kit-settle on it": the one operation
that proves a copy's work is in its run's patch and deletes that very copy on the proof (lib/settle.py).
A note, a class, an age or a marker file only ever decides whether to try.

The table the code below follows:

  kept workspace (retained/<name>)
    record, repo and base all known; hint agent-open; 24 hours or more since the check   -> settle
    record, repo and base all known; hint leftovers (a note that says the work was in
      the patch and only files a patch cannot hold were in the copy)                      -> settle
    hint agent-open, younger than 24 hours                                                -> keep
    hint unsaved, or anything else                                                        -> needs_look
    record missing or unreadable, repo or base unknown, or the age unknown                -> needs_look
  workspace still in its run folder (runs/<run>/wt)
    the run kept it on purpose (manifest cleanup "kept")                                  -> needs_look
    the run is pending, has no live owner and ended more than 24 hours ago (or its end
      cannot be told)                                                                     -> needs_look
    its manifest cannot be read, it has no live owner and its files are more than 24
      hours old (or their age cannot be told)                                             -> needs_look
    anything else (a run at work; what the builders' own sweeps still handle)             -> keep
  record (runs/<run>)
    it has wt; a non-empty .settling; a kept copy in retained names it; its owner is
      alive; its manifest says pending or kept; its manifest is there but cannot be read,
      or its cleanup is not one of the values a builder writes for a finished run         -> keep
    ended 30 days ago or more (the later of its ended time and its newest file)           -> delete
    its patch is merged and it has saved leftovers (files or listing, in any place) or a
      branch of the kit's                                                                 -> drop_extras
      (a commits bundle is the only copy of commits the patch lacks: it is never dropped
      on "merged", it goes with the record)
    anything else, an unknown age included                                                -> keep

needs_look is what the owner is warned about; it is never deleted automatically, at any age. Whatever
cannot be told is "keep" or "needs_look". The numbers are named here and nowhere else. Python 3.9,
standard library only.
"""
from dataclasses import dataclass
from typing import Optional

HOUR = 3600
DAY = 24 * HOUR
AGENT_OPEN_WAIT = 24 * HOUR          # an agent-open copy is tried this long after its check
RUN_OVER_WAIT = 24 * HOUR            # a pending run without an owner is over this long after it ended
RECORD_KEEP = 30 * DAY               # a finished run's small saved results live this long
LEFTOVERS_CAP = 100 * 10 ** 6        # most bytes of leftover files saved per copy (all or nothing)
WARN_BYTES = 10 * 10 ** 9            # work that could not be saved as a patch: above this the owner is told now

CLASSES = ('leftovers', 'agent-open', 'unsaved')   # the class hints a note can carry
# What the builders write as a manifest's cleanup: pending and kept hold a run; done and gone (Paseo's
# recovery of a run whose agent is gone) finish one. Any other value, or none, is not known: keep.
HELD_CLEANUP = ('pending', 'kept')
FINISHED_CLEANUP = ('done', 'gone')

SETTLE, KEEP, NEEDS_LOOK = 'settle', 'keep', 'needs_look'
DELETE, DROP_EXTRAS = 'delete', 'drop_extras'      # records only
AGE_UNKNOWN = 'age unknown'


@dataclass(frozen=True)
class WorkspaceFacts:
    """What is known about one kept workspace. Every field defaults to "not known".

    hint     the class hint from its note ('leftovers', 'agent-open', 'unsaved'); anything else is unreadable
    age      seconds since its check (since it was kept, for a note without a check time); None when unknown
    record   the run's record is a plain folder directly in runs that can be opened
    repo     the repo it was made from is known and is a folder
    base     the commit it was made from is known
    """
    hint: str
    age: Optional[int] = None
    record: bool = False
    repo: bool = False
    base: bool = False


@dataclass(frozen=True)
class RunCopyFacts:
    """What is known about a workspace that is still in its run folder.

    cleanup           the manifest's cleanup value ('' when there is none or it cannot be read)
    owner_alive       owner.pid names a live process
    age               seconds since the run ended (since its files changed, for a manifest that cannot
                      be read); None when unknown
    manifest_unknown  a manifest is there but is a link, unreadable, empty or not valid JSON
    """
    cleanup: str
    owner_alive: bool = False
    age: Optional[int] = None
    manifest_unknown: bool = False


@dataclass(frozen=True)
class RecordFacts:
    """What is known about one run record.

    age               seconds since the run ended; None when unknown
    has_wt            the run folder still holds its copy (wt)
    settling          its .settling holds something: a copy a settle took aside
    kept_copy         a kept copy in retained (or what is left of one: its note, its quarantine entry) names it
    owner_alive       owner.pid names a live process, or cannot be read
    held              its manifest says cleanup is pending or kept on purpose
    manifest_unknown  a manifest is there but is a link, unreadable, empty, not valid JSON, or its cleanup
                      is not one of the values a builder writes
    merged            the run's patch is already in the repo (None: not asked, or not known)
    has_leftovers     it holds saved leftovers a merged patch frees: a leftovers folder or listing, in any
                      place (leftovers, leftovers-2 ...). Not a commits bundle.
    has_branch        the branch its manifest says the kit created is still exactly that
    """
    age: Optional[int]
    has_wt: bool = False
    settling: bool = False
    kept_copy: bool = False
    owner_alive: bool = False
    held: bool = False
    manifest_unknown: bool = False
    merged: Optional[bool] = None
    has_leftovers: bool = False
    has_branch: bool = False


def decide_workspace(f):
    if f.hint not in CLASSES:
        return NEEDS_LOOK, 'its note cannot be read'
    if f.age is None:
        return NEEDS_LOOK, AGE_UNKNOWN
    if f.hint == 'unsaved':
        return NEEDS_LOOK, 'its work is not shown to be saved as a patch'
    if not f.record:
        return NEEDS_LOOK, 'its run record is missing or cannot be read, so nothing can show its work is saved'
    if not f.repo:
        return NEEDS_LOOK, 'the repo it was made from is not known, so nothing can show its work is saved'
    if not f.base:
        return NEEDS_LOOK, 'the commit it was made from is not known, so nothing can show its work is saved'
    if f.hint == 'leftovers':
        return SETTLE, 'its note says only leftover files are in it'
    if f.age >= AGENT_OPEN_WAIT:
        return SETTLE, '24 hours have passed since an agent may have been in it'
    return KEEP, 'an agent may still be attached; looked at again at the next tidy'


def decide_run_copy(f):
    if f.cleanup == 'kept':
        return NEEDS_LOOK, 'its run kept it on purpose'
    if f.cleanup == 'pending' and not f.owner_alive and (f.age is None or f.age > RUN_OVER_WAIT):
        return NEEDS_LOOK, 'its run did not finish and nothing is working on it'
    if f.manifest_unknown and not f.owner_alive and (f.age is None or f.age > RUN_OVER_WAIT):
        return NEEDS_LOOK, 'its run record cannot be read and nothing is working on it'
    return KEEP, 'its run is at work, or its builder still handles it'


def _record_held(f):
    """Why a record is left alone whatever its age, or None."""
    if f.has_wt:
        return 'its copy is still in it'
    if f.settling:
        return 'a copy of it is in quarantine'
    if f.kept_copy:
        return 'a kept copy belongs to it'
    if f.owner_alive:
        return 'its owner process is alive, or cannot be told'
    if f.held:
        return 'it is pending or kept on purpose'
    if f.manifest_unknown:
        return 'its manifest cannot be read, or does not say the run finished'
    return None


def _record_due(f):
    return f.age is not None and f.age >= RECORD_KEEP


def decide_record(f):
    held = _record_held(f)
    if held:
        return KEEP, held
    if _record_due(f):
        return DELETE, 'ended more than 30 days ago'
    if f.merged and (f.has_leftovers or f.has_branch):
        return DROP_EXTRAS, 'its patch is merged'
    return KEEP, 'young enough to keep' if f.age is not None else AGE_UNKNOWN


def asks_merged_record(f):
    """True when the merged answer would change decide_record."""
    return _record_held(f) is None and not _record_due(f) and (f.has_leftovers or f.has_branch)


def state_label(action, reason):
    """The words `kit-retained list` shows for a workspace's decision."""
    if action == SETTLE:
        return 'settled at the next tidy'
    if action == KEEP:
        return 'rechecked at the next tidy'
    return 'age unknown' if reason == AGE_UNKNOWN else 'needs a look'
