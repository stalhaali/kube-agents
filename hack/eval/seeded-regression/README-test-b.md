# #5216 test B, stage 1: live-only pilot

DO NOT MERGE. Stage 1 asks whether the archive-not-delete seed expresses often enough to test.
The seed makes the bench purge archive a repetition's cards and keep their `task_runs`, so a later
repetition's worker sees earlier summaries in its card view's "Recent work" digest.
`run_test_b_stage1.sh` runs `obtainability-window-planning-probe` 20 times live, at parallelism 2,
on one leased pool project, with the replay proxy in shadow mode: nothing is served or recorded.
`grade_test_b_stage1.py` grades the run against [`pass-criteria-b.md`](pass-criteria-b.md), whose
hash must be in `pass-criteria-b.lock` before the script will start.

**The pilot's data is never pooled into stage 2.** The grader stamps `"stage": "pilot"` on its
output, and after the arm the script deletes the pilot's cards and their `task_runs` from the board.

## Running it from the test pod

In the runner pod on `build-kube-agents` (`test-pods/test-a-5216-sa`, workload identity as
`test-a-5216@kube-agents-prow.iam.gserviceaccount.com`), with the tools test A's runbook installs
and this branch checked out clean:

```bash
hack/eval/seeded-regression/run_test_b_stage1.sh --dry-run \
  --runner-identity test-a-5216@kube-agents-prow.iam.gserviceaccount.com \
  --shadow-bucket <scratch bucket> --project kube-agents-evals-40
```

It must end with "a real run with these inputs would pass preflight". Drop `--dry-run` to run it.
The script refuses to start within its 4.5-hour budget of 00:00Z, when the nightlies start, so start
between 00:00Z and 19:30Z.

The script leases `kube-agents-evals-40` by name, runs `ci-teardown`, `ci-connection-test` and
`ci-deploy`, checks the proxy is in shadow mode with `EVAL_REPLAY_RECORD` unset or false, then runs
`ci-eval-pr.sh` with `EVAL_SEEDED_ONLY_CASE` (this branch's switch that runs one case alone),
`EVAL_REPETITIONS=20` and `EVAL_TASK_PARALLELISM=2`. After the arm it deletes the pilot's cards,
downloads the proxy's output and grades. On every exit path it tears the install down and releases
the lease.

## Where the outputs land

The run directory defaults to `$HOME/test-b-runs/<build id>`:

- `artifacts/`: bench-gate's `case-obtainability-window-planning-probe.json` and each repetition's
  `results.json`;
- `shadow/`: the proxy's lines (`logs/`) and scrubbed request text (`store/`), copied from
  `gs://<scratch bucket>/replay-shadow/nightly-untrusted/<day>/<build id>/`;
- `cleanup.json`: the board rows the cleanup deleted;
- `run-meta.json`, `pods-before.json`, `pods-after.json`, `logs/ci-eval-pr.log`;
- `stage1.json` and `stage1.txt`: the grade.

`shadow/` holds real run text, so keep it in the pod or the scratch bucket. To regrade, run
`grade_test_b_stage1.py --run-dir <dir>`. Its tests run with
`python3 -m pytest hack/eval/seeded-regression`.

## The go/no-go rule

A repetition is **exposed** when its worker's card view, the result of its first `kanban_show`,
carries a digest naming another repetition's card. The grader reads that from the stored request
text and reports the digest's depth, meaning how many earlier repetitions it names. Timestamps are
a diagnostic only. A repetition that times out counts as a symptom failure. A repetition whose
symptom check never ran is excluded.

- **Go** to stage 2 when at least 4 exposed repetitions fail `the-calendar-mode-probe-actually-ran`.
- **Stop** otherwise: the seed does not express enough to test. The live rate is reported.
- **Undetermined** when failures whose card view wasn't read could still reach 4.
- **Invalid** when no repetition is exposed (the seed didn't fire), more than 10% of the
  repetitions (2 of 20) are excluded, no request text was downloaded, a Deployment-, StatefulSet- or DaemonSet-owned pod was
  replaced, restarted or re-imaged (Job-owned pods are exempt), the build lacked the seed, the
  proxy served or recorded anything, the lease was lost, or fewer than 20 repetitions ran.

For each repetition the grader also records the decision: the worker's first turn after the card
view, with its tool calls. It also records how many live turns came after that.

## What the cleanup does not clear

The cleanup deletes every card filed since the arm started, with its `task_runs`, comments,
events, links, attachments and worker log. The harness has no hook that clears the agent's memory
or the a2a KV entries, so the script relies on the teardown, which uninstalls the release and
deletes the operator's labelled claims and the NATS JetStream claims. Hindsight's claim is
created from a StatefulSet template, so the teardown leaves it behind.
