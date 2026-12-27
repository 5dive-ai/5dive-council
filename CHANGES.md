# Changes

## 1.1.1 (DIVE-11877) — the owner's message says it in plain words

- The Telegram message a passed vote sends the owner now reads: what was voted on, the count and who was
  against, and "It goes ahead in 15 minutes unless you tap Stop." The minutes are the real time left. The
  button says "🛑 Stop". No receipt code or UTC time; both stay in the button's data and the records.
- A vote on a seat, on the rules or on a waiting question says what it decides, not the text written for
  the seats. A vote about a task shows the task's title.
- Words only: the button's data, the window, the records and the commands are as they were.

## 1.1.0 (DIVE-11840) — the owner's stop really stops a passed vote

- **A passed motion waits.** promote, demote, expel, amend and gate-clear used to take effect about two
  seconds after the owner was told they had 15 minutes to stop it. They are now sealed as waiting and
  change nothing until that window is over. `council settle` applies them; the server runs it every
  minute, only while something waits.
- **One vote at a time on the same thing.** While a passed vote on a seat, a gate or the constitution
  waits, a second one is refused, so a stop cannot be got around by voting again.
- **Every vote keeps its own record.** Two votes started in the same second used to share one receipt
  file, so the owner's stop of one of them found nothing. Receipt names now carry the vote's digest and
  are never written over; the old names are still read. A waiting change whose receipt is missing or
  altered is not applied, and the seats are told.
- **A late stop undoes.** Until 48 hours after the vote, a stop takes that one change back as a
  new sealed record, or says what is left to undo.
- **People are told.** The employee who asked and every seat get a message; if the asker cannot be
  reached they get a task. The log, the receipt file and later votes show it as stopped.
- **A vote nobody could stop is refused.** A caller who cannot seal the result gets a plain refusal
  before any seat is asked. It used to print a result with no record and no offer.
- An employee called Theo or Lilbro is that employee, not our own marketing or creative seat.
- Fixed: after any stop, the next promote, demote or amend failed with "cannot read the current roster".
- `--json`: a carried motion now returns `applied` and `state` (`waiting` or `applied`), with
  `executeAfter` while it waits. A convene returns `waitUntil`.

## Unreleased before 1.1.0 (DIVE-4893)

- Test shim: `5dive --json council …` now reaches this plugin. The shim routed on `$1`, so a
  leading `--json` sent the call to core, which answered with its own built-in council — part of
  `council_roster_class_thresholds_e2e` and `council_schedule_e2e` was grading core, and both go
  red against a core without council. `council_plugin_unit` P8 pins the routing.

## 1.0.0 — 2026-09-23 (DIVE-4891)

- Council moves out of the 5dive core CLI into this repository (DIVE-4869 phase 2).
  The engine, CLI and bash body are core's `src/council/` at fcd81d73, carried
  verbatim apart from seven marked `PLUGIN DIVERGENCE` sites, each replacing an
  in-process call into core with a core CLI verb.
- Existing `/var/lib/5dive/council/` state is read and written in place; a lineage
  sealed by the built-in council verifies here and the reverse.
- 29 of core's 30 `tests/council_*` harnesses move here with core's pass counts
  unchanged; the 30th (`council_unit.sh`) was an aggregator and is replaced by
  `tests/run_all.sh`.
