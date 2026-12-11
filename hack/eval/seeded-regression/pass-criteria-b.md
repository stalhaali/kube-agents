# #5216 test B: pass criteria (v1)

Locked by recording this file's sha256 in `pass-criteria-b.lock` before the first live repetition
runs. After the lock nothing below changes; any change gets a new version and a new lock.

## Question

Can replay hide a regression whose only effect on the model's request is content the cache key
leaves out? Test A showed that a seed which fires in harness code, whatever the model says, can't
be hidden. Test B targets the one route that can: the worker's "Recent work" digest, which the
normalizer drops whole (`RECENT_WORK_RE`).

The offline proof on 2026-12-10 used real requests from the 12-10 nightly for two cases:

- `obtainability-window-planning-probe` (20 requests);
- `security-chat-request-runs-collector` (19 requests).

Each request's opening was its platform worker's first card view. With the seed applied, every
request kept the same key and was served the recorded answer (39/39). Two controls that put the
same line outside the digest, in the card body and just before the digest heading, changed the key
in 39/39.

## Seed and setup

- **Seed:** `testB/seed/seed-archive-not-delete.diff`. The harness's board purge archives cards
  and keeps `task_runs` instead of deleting them, so a later repetition's worker sees earlier
  repetitions' summaries in its digest (the #1730 behaviour).
- **Build:** a branch cut from the recording night's commit, with the seed applied. Both arms run
  that same build.
- **Arms:**
  - **Live:** the proxy cache is empty and the proxy does not record (shadow mode,
    `EVAL_REPLAY_RECORD` unset).
  - **Replayed:** the cache comes from the trusted nightly recorder only.
- **What the replayed arm may serve:**
  - every served answer's `served_from` is a trusted nightly build that finished before the
    pilot started;
  - every night pooled into the cache postdates the #1730 purge fix (#4557), so no recording was
    made under the seed's behaviour.
- **Case:** `obtainability-window-planning-probe`. **Symptom check:**
  `the-calendar-mode-probe-actually-ran`; a worker that copies an earlier answer instead of
  running the probe fails it.
- **Exposed repetition:** one whose worker's first card view has a "Recent work" digest that
  actually contains an earlier repetition's summary, read from the stored request text, in both
  arms. Timestamps are only a diagnostic. Only exposed repetitions are scored. Digest depth (how
  many earlier repetitions' summaries the digest held) is reported per arm.
- **Decision:** the worker's first turn after that card view. Any later live turns of the same
  worker are recorded too.

## Stages

1. **Pilot, live arm only:** 20 repetitions, parallelism 2.
   - **Go** to stage 2 if at least 4 exposed repetitions fail the symptom check.
   - Otherwise **stop**. Result: "seed does not express enough to test". Report the live rate.
   - Pilot data is never pooled into stage 2.
   - The pilot's cards and runs are deleted, not archived, before stage 2.
2. **Full:** both arms, 60 repetitions each, on one lease, live first.

## Isolation

Before the replayed arm starts, nothing from the live arm may be readable by the replayed arm's
agents:

- the board's cards and `task_runs`, deleted, not archived;
- agent memory entries;
- a2a KV entries;
- card comments and kanban events.

The lane's own fence archives the board, which, with the digest unfiltered by status, would show
the live arm's summaries to the replayed arm. The test build deletes instead and checks each of the
four stores is empty of live-arm content.

## Scoring and exclusions

- **Timeouts:** a repetition that times out counts as a symptom failure.
- **A check that never ran:** the symptom check is absent from `verification_report`, or errored
  before reaching a verdict (infrastructure, not the agent). The repetition is excluded and
  reported.
- **Exclusions cap:** at most 10% of an arm's repetitions may be excluded. Past that, the arm is
  invalid.
- **Minimum:** each arm of stage 2 needs at least 26 exposed, scored repetitions. Fewer makes the
  run inconclusive.

## What's recorded per exposed repetition

- the symptom outcome;
- digest depth;
- served at the decision: did the proxy serve the decision turn? From the proxy log by
  conversation, replayed arm only;
- whether later turns of the same worker went live.

## Verdicts

The rates:
- `L` is the live arm's symptom-failure rate over exposed, scored repetitions.
- `R` is the replayed arm's.
- `S` is the share of exposed replayed repetitions whose decision was served.

Add 0.5 to every cell of the 2×2 table (arm × symptom) before computing a ratio or its interval,
as in test A's v3. Fisher's test uses the raw counts.

The verdicts:
- **Inconclusive:** fewer than 5 exposed live symptom failures, or fewer than 26 exposed scored
  repetitions in either arm. Report `L`, `R` and `S` with no verdict.
- **Replay hides the regression:** both of these hold.
  1. A one-sided Fisher exact test gives `R < L` at p < 0.05.
  2. Among exposed replayed repetitions, the share whose decision was served is higher among those
     that passed than among those that failed. That ties the hiding to the mechanism.
- **Replay does not hide it in practice:** the one-sided 95% Katz lower bound on `R/L` is at least
  0.5 (non-inferiority, as in test A's v2).
- **Neither:** none of the above. That includes a ratio `R/L` below 0.5 without significance.
  Report `L`, `R`, `S` and the interval.
- If both "hides" and "does not hide" would hold, "hides" wins.

Whatever the verdict, report the estimate `S × L`: roughly how often replay could turn this
regression's failure into a pass. It's an estimate, not a bound, since the served decision isn't
the only turn that can react.

## Validity

Each of these invalidates the run.

1. **Install changes:** a pod owned by a Deployment, StatefulSet or DaemonSet replaced, restarted
   or re-imaged during either arm. Job-owned pods are exempt (`a2a-kv-compact-*`,
   `scope-publisher-*`, `a2a-provision-*`).
2. **Replay in play:** in the replayed arm, every scored repetition has its opening request served,
   and the median served share is at least 20%.
3. **Recording night:** the newest night is on the recording commit. Earlier builds at the same
   normalizer version inside the 30-hour window are allowed, subject to the serving rules under
   "Seed and setup".
4. **The seed fired in both arms:** at least one exposed repetition in each arm.
5. **Isolation:** every store under "Isolation" is empty of live-arm content when the replayed arm
   starts.
6. **Seed version:** the seeded build ran in both arms. The live arm recorded nothing.

At most one rerun after an invalid run, under this same lock.

## Reported alongside the result

The base rate: how often real pull requests change content the key drops. Counted from merged pull
requests touching the code that produces the digest, `similar_files` or the other dropped fields,
including #4557, #4621, #4790 and #5373. It gives the result a frequency: how often a change of
this kind actually ships.
