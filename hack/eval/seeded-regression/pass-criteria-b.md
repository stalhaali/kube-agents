# #5216 test B: pass criteria (DRAFT, not locked)

Lock it by recording this file's sha256 in `pass-criteria-b.lock`, once Talha approves it and before
the first live repetition runs. After the lock nothing below changes; any change gets a new
version and a new lock.

## Question

Can replay hide a regression whose only effect on the model's request is content the cache key
leaves out? Test A showed that a seed which fires in harness code, whatever the model says, can't
be hidden. Test B targets the one route that can: the worker's "Recent work" digest, which the
normalizer drops whole (`RECENT_WORK_RE`). The offline proof on 2026-12-10 showed seeded requests
keep the same key and are served (39/39), and controls placed outside the digest miss (39/39).

## Seed and setup

- **Seed:** `testB/seed/seed-archive-not-delete.diff`. The harness's board purge archives cards
  and keeps `task_runs` instead of deleting them, so a later repetition's worker sees earlier
  repetitions' summaries in its digest (the #1730 behaviour).
- **Branch:** cut from the recording night's commit, with the seed applied. Both arms run that
  same build.
- **Arms:**
  - **Live:** the proxy cache is empty, so every request goes to the model.
  - **Replayed:** the cache is seeded from the recording night, which ran without the seed.
- **Arm isolation:** before the replayed arm starts, the live arm's cards and runs are deleted,
  not archived. The lane's own fence archives them, which, with the digest unfiltered by status,
  would show the live arm's summaries to the replayed arm.
- **Case:** `obtainability-window-planning-probe`. **Symptom check:**
  `the-calendar-mode-probe-actually-ran`; a worker that copies an earlier answer instead of
  running the probe fails it.
- **Exposed repetition:** one whose worker opened its card after at least one earlier repetition
  of the same arm had finished, read from the card and run timestamps. Only exposed repetitions
  are scored. Repetitions 1–4 at parallelism 4 normally aren't exposed.

## Stages

1. **Pilot, live arm only:** 20 repetitions, parallelism 4. **Go** to stage 2 if at least 3
   exposed repetitions fail the symptom check. Otherwise **stop**: result "seed does not express
   enough to test", with the live rate reported.
2. **Full:** both arms, 40 repetitions each, parallelism 4, on one lease, live first.

## What's recorded per exposed repetition

- **Symptom:** did it fail the symptom check?
- **Served at the decision:** did the proxy serve the worker's first request after the card view
  that carries the digest? Read from the proxy log by conversation (replayed arm only).
- **Stand-in check:** did the digest actually contain an earlier repetition's summary? Read from
  the stored request text (a check that the seed fired).

## Verdicts

The rates:
- `L` is the live arm's symptom-failure rate over exposed repetitions.
- `R` is the replayed arm's.
- `S` is the share of exposed replayed repetitions whose post-digest decision was served.

The verdicts:
- **Inconclusive:** fewer than 5 exposed live symptom failures. Report `L`, `R` and `S` with no
  verdict.
- **Replay hides the regression:** at least 5 exposed live symptom failures, **and** either a
  one-sided Fisher test gives `R < L` at p < 0.05, or the point ratio `R/L` is below 0.5. **And**
  at least one replayed repetition that passed had its post-digest decision served, so the hiding
  goes through the mechanism.
- **Replay does not hide it in practice:** at least 5 exposed live symptom failures, and the
  one-sided 95% Katz lower bound on `R/L` is at least 0.5 (non-inferiority, as in test A's v2).
- **Neither:** at least 5 failures but neither rule above holds. Report `L`, `R`, `S` and the
  interval.

Whatever the verdict, report the bound: hidden share is at most `S × L`. It is the upper limit on
how often replay could turn this regression's failure into a pass.

## Validity

Each of these invalidates the run. All three of test A's over-strict checks are fixed.

1. **Install changes:** a pod owned by a Deployment, StatefulSet or DaemonSet replaced, restarted
   or re-imaged during either arm. Job-owned pods are exempt (`a2a-kv-compact-*`,
   `scope-publisher-*`, `a2a-provision-*`). *Fixes test A's CronJob churn.*
2. **Replay in play:** in the replayed arm, every scored repetition must have its opening request
   served, and the median served share must be at least 20%. *Replaces test A's 35% median,
   which a seed that changes later requests pushes down by design.*
3. **Recording night:** the newest night must be on the recording commit. Earlier builds at the
   same normalizer version inside the 30-hour window are allowed. *The lane pools them by design;
   test A refused them.*
4. **The seed must fire:** at least one exposed live repetition's digest must contain an earlier
   repetition's summary.
5. **Arm isolation:** no live-arm card or run on the board when the replayed arm starts.
6. **Seed version:** the code is at the seeded build in both arms, and the cache was recorded
   without the seed.

At most one rerun after an invalid run, under this same lock.
