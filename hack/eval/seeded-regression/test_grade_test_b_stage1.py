"""grade_test_b_stage1.py: digest exposure, the decision, exclusions and stage 1's go/no-go on synthetic runs."""

import json
import os
import shutil
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import grade_test_b_stage1 as G  # noqa: E402

T0 = 1_800_000_000.0
PODS = [{"name": "platform-agent-0", "owner_kind": "StatefulSet", "uid": "u1", "restarts": 0, "images": ["a"]},
        {"name": "litellm-abc", "owner_kind": "ReplicaSet", "uid": "u2", "restarts": 0, "images": ["b"]}]


def card(index):
    return f"t_{index:08x}"


def rep(index, symptom=G.CHECK_PASS, digest=None, outcome="pass", reason=""):
    worker = None if digest is None else G.Worker(view_found=True, digest_ids=set(digest))
    return G.Rep(index=index, outcome=outcome, reason=reason, symptom=symptom, cards={card(index)}, worker=worker)


def make_run(failing=(), exposed=range(3, 21), n=G.REPETITIONS, **overrides):
    """A valid run: n repetitions, each in `exposed` seeing the card of the repetition before it."""
    reps = [rep(i, G.CHECK_FAIL if i in failing else G.CHECK_PASS, [card(i - 1)] if i in exposed else [])
            for i in range(1, n + 1)]
    data = G.RunData(reps=reps, proxy_mode="shadow", record_off=True, seed_present=True, store_present=True)
    for key, value in overrides.items():
        setattr(data, key, value)
    return data


class DigestTest(unittest.TestCase):
    def test_reads_a_stored_message(self):
        text = "# Card t_aaaaaaaa\nbody\n\n## Recent work by @platform\n- t_11111111 — x (10:00): done\n- t_22222222 — y: ok\n\nrest"
        self.assertEqual(G.digest_ids(text), {"t_11111111", "t_22222222"})

    def test_reads_an_escaped_tool_result(self):
        text = '{"output": "card\\n\\n## Recent work by @platform\\n- t_33333333 \\u2014 a: b\\n\\nmore"}'
        self.assertEqual(G.digest_ids(text), {"t_33333333"})

    def test_no_digest_is_none_and_an_empty_one_is_empty(self):
        self.assertIsNone(G.digest_ids("card t_aaaaaaaa\n- t_11111111 not a digest"))
        self.assertEqual(G.digest_ids("x\n\n## Recent work by @platform\n\nrest"), set())

    def test_items_end_at_the_first_non_item_line(self):
        self.assertEqual(G.digest_ids("## Recent work by @p\n- t_11111111 a\nprose\n- t_22222222 b"), {"t_11111111"})


class ExposureTest(unittest.TestCase):
    def test_exposed_means_the_digest_names_another_reps_card_and_depth_counts_them(self):
        reps = [rep(1, digest=[]), rep(2, digest=[card(1)]), rep(3, digest=[card(1), card(2), card(3), "t_ffffffff"])]
        self.assertEqual(G.digest_reps(reps[0], reps), [])
        self.assertEqual(G.digest_reps(reps[2], reps), [1, 2])
        self.assertEqual(G.foreign_digest_ids(reps[2], reps), ["t_ffffffff"])
        rows = {r["index"]: r for r in G.grade(G.RunData(reps=reps))["reps"]}
        self.assertEqual([rows[i]["exposed"] for i in (1, 2, 3)], [False, True, True])
        self.assertEqual(rows[3]["digest_depth"], 2)

    def test_a_digest_of_strangers_only_is_not_exposure(self):
        reps = [rep(1, digest=["t_ffffffff"])]
        self.assertEqual(G.digest_reps(reps[0], reps), [])

    def test_an_unread_card_view_is_unknown(self):
        reps = [rep(1), rep(2, digest=[card(1)])]
        self.assertIsNone(G.digest_reps(reps[0], reps))

    def test_timing_is_a_diagnostic(self):
        a = G.Rep(index=1, profile="platform", opened_at=T0, finished_at=T0 + 100)
        b = G.Rep(index=2, profile="platform", opened_at=T0 + 50, finished_at=T0 + 200)
        c = G.Rep(index=3, profile="platform", opened_at=T0 + 300)
        self.assertEqual(G.completed_before_open(c, [a, b, c]), [1, 2])
        self.assertEqual(G.completed_before_open(b, [a, b, c]), [])
        self.assertIsNone(G.completed_before_open(G.Rep(index=4), [a]))


class OutcomeTest(unittest.TestCase):
    def test_four_exposed_symptom_failures_go(self):
        result = G.grade(make_run(failing=(3, 5, 7, 9)))
        self.assertEqual(result["outcome"], G.OUTCOME_GO)
        self.assertEqual(result["stage"], "pilot")
        self.assertIs(result["pooled_into_stage_2"], False)
        self.assertEqual(result["exposed_symptom_failures"], 4)
        self.assertAlmostEqual(result["live_rate_exposed"], 4 / 18)

    def test_three_stop_and_unexposed_failures_do_not_count(self):
        result = G.grade(make_run(failing=(1, 2, 3, 5, 7)))
        self.assertEqual(result["outcome"], G.OUTCOME_STOP)
        self.assertEqual(result["exposed_symptom_failures"], 3)
        self.assertEqual(result["symptom_failures"], 5)

    def test_a_timeout_is_a_symptom_failure(self):
        data = make_run(failing=(3, 5, 7))
        timeout = next(r for r in data.reps if r.index == 9)
        timeout.outcome, timeout.reason, timeout.symptom = "infra", "turn timed out after 3600s", G.CHECK_MISSING
        result = G.grade(data)
        self.assertEqual(result["outcome"], G.OUTCOME_GO)
        self.assertTrue(next(r for r in result["reps"] if r["index"] == 9)["timed_out"])

    def test_a_check_not_run_is_excluded_up_to_four(self):
        data = make_run(failing=(3, 5, 7, 9))
        for r in data.reps:
            if r.index in (10, 11, 12):
                r.symptom = G.CHECK_MISSING
            if r.index == 13:
                r.symptom = "error"
        result = G.grade(data)
        self.assertEqual(result["outcome"], G.OUTCOME_GO)
        self.assertEqual([i for i, _ in result["excluded"]], [10, 11, 12, 13])
        next(r for r in data.reps if r.index == 14).symptom = G.CHECK_MISSING
        result = G.grade(data)
        self.assertEqual(result["outcome"], G.OUTCOME_INVALID)
        self.assertTrue(any("5 repetitions excluded" in r for r in result["reasons"]))

    def test_an_infra_rep_that_did_not_time_out_and_has_no_check_is_excluded(self):
        data = make_run()
        r = next(x for x in data.reps if x.index == 4)
        r.outcome, r.reason, r.symptom = "infra", "ledger mint 500", G.CHECK_MISSING
        self.assertEqual(G.grade(data)["excluded"][0][0], 4)

    def test_no_exposed_rep_is_invalid(self):
        result = G.grade(make_run(failing=(3, 5, 7, 9), exposed=()))
        self.assertEqual(result["outcome"], G.OUTCOME_INVALID)
        self.assertIs(result["seed_fired"], False)

    def test_no_store_text_is_invalid(self):
        result = G.grade(make_run(failing=(3, 5, 7, 9), store_present=False))
        self.assertEqual(result["outcome"], G.OUTCOME_INVALID)

    def test_unread_failures_that_could_reach_go_are_undetermined(self):
        data = make_run(failing=(3, 5, 7, 9))
        next(r for r in data.reps if r.index == 9).worker = None
        self.assertEqual(G.grade(data)["outcome"], G.OUTCOME_UNDETERMINED)
        next(r for r in data.reps if r.index == 9).symptom = G.CHECK_PASS
        self.assertEqual(G.grade(data)["outcome"], G.OUTCOME_STOP)

    def test_invalid_rules(self):
        cases = {
            "repetitions": make_run(n=19),
            "install": make_run(pod_changes=["litellm-abc uid changed"]),
            "seed absent": make_run(seed_present=False),
            "served": make_run(served_lines=1),
            "mode": make_run(proxy_mode="record"),
            "recording on": make_run(record_off=False),
            "lease": make_run(lease_lost=True),
        }
        for name, data in cases.items():
            with self.subTest(name):
                self.assertEqual(G.grade(data)["outcome"], G.OUTCOME_INVALID)


class PodChangesTest(unittest.TestCase):
    def test_job_and_sandbox_pods_are_exempt(self):
        job = {"name": "a2a-kv-compact-1", "owner_kind": "Job", "uid": "j", "restarts": 0, "images": []}
        sandbox = {"name": "sbx-1", "owner_kind": "Sandbox", "uid": "s", "restarts": 0, "images": []}
        self.assertEqual(G.pod_changes(PODS + [job], PODS + [sandbox]), [])

    def test_stable_pods_replaced_restarted_or_reimaged(self):
        replaced = [dict(PODS[0]), dict(PODS[1], name="litellm-def", uid="u3")]
        self.assertEqual(len(G.pod_changes(PODS, replaced)), 2)
        self.assertEqual(G.pod_changes(PODS, [dict(PODS[0], restarts=1), PODS[1]]),
                         ["platform-agent-0 restarts changed: 0 -> 1"])
        self.assertEqual(len(G.pod_changes(PODS, [dict(PODS[0], images=["c"]), PODS[1]])), 1)

    def test_missing_snapshots(self):
        self.assertEqual(len(G.pod_changes(None, PODS)), 1)


class LoadRunTest(unittest.TestCase):
    """A run directory as run_test_b_stage1.sh leaves it, end to end."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.dir)

    def write(self, rel, value):
        path = os.path.join(self.dir, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as fh:
            fh.write(value if isinstance(value, str) else json.dumps(value))

    def blob(self, name, message):
        self.write(f"shadow/replay-shadow/store/blobs/{name}.json", message)
        return name

    def request(self, rid, blobs):
        self.write(f"shadow/replay-shadow/store/requests/{rid}.json", {"messages": blobs, "settings": "s", "tools": "t"})

    def build(self, reps=G.REPETITIONS, failing=(3, 5, 7, 9)):
        case_reps, lines = [], []
        sys_blob = self.blob("sys", {"role": "system", "content": "soul"})
        user_blob = self.blob("user", {"role": "user", "content": "work kanban task"})
        for i in range(1, reps + 1):
            opened = T0 + i * 100
            run_dir = os.path.join(self.dir, "artifacts", "runs", str(i))
            calls = [{"name": "kanban_create", "args": {}, "status": "completed"},
                     {"name": "kanban_show", "agent": "platform", "task": card(i), "at": opened},
                     {"name": "kanban_complete", "agent": "platform", "task": card(i), "at": opened + 50}]
            status = G.CHECK_FAIL if i in failing else G.CHECK_PASS
            self.write(os.path.join(run_dir, "results.json"), [{
                "trajectory": calls,
                "verification_report": [{"name": G.SYMPTOM_CHECK, "status": status}, {"name": "x", "status": "pass"}]}])
            case_reps.append({"index": i, "outcome": "fail" if i in failing else "pass", "run_dir": run_dir})
            # The worker: opening request, then the one whose messages end in the card view
            # (the decision request), then a request carrying the decision and its result.
            earlier = [card(j) for j in range(max(1, i - 2), i)]
            digest = ("\n\n## Recent work by @platform\n" + "\n".join(f"- {c} — plan: done" for c in earlier)
                      if earlier else "")
            show = self.blob(f"show{i}", {"role": "assistant", "content": "",
                                          "tool_calls": [{"id": f"c{i}", "function": {"name": "kanban_show", "arguments": "{}"}}]})
            view = self.blob(f"view{i}", {"role": "tool", "tool_call_id": f"c{i}",
                                          "content": json.dumps({"task": {"id": card(i)}, "context": f"card{digest}\n"})})
            act = self.blob(f"act{i}", {"role": "assistant", "content": "", "tool_calls": [
                {"id": f"d{i}", "function": {"name": "terminal", "arguments": "{\"command\": \"gcloud beta compute advice calendar-mode\"}"}}]})
            out = self.blob(f"out{i}", {"role": "tool", "tool_call_id": f"d{i}", "content": "ok"})
            self.request(f"r{i}a", [sys_blob, user_blob])
            self.request(f"r{i}b", [sys_blob, user_blob, show, view])
            self.request(f"r{i}c", [sys_blob, user_blob, show, view, act, out])
            for k, rid in enumerate((f"r{i}a", f"r{i}b", f"r{i}c")):
                lines.append({"event": "replay_shadow_request", "ts": opened + k, "request_id": rid, "served": False,
                              "eval_run": f"5216testb1/{G.CASE_ID}/{i}", "eval_agent": "platform;card"})
        lines.append({"event": "replay_shadow_request", "ts": T0, "request_id": "front", "served": False,
                      "eval_run": f"5216testb1/{G.CASE_ID}/1", "eval_agent": "default;session"})
        self.write(f"artifacts/case-{G.CASE_ID}.json", {"reps": case_reps})
        self.write("shadow/replay-shadow/logs/seg-1.jsonl", "\n".join(json.dumps(x) for x in lines) + "\nnot json\n")
        self.write("pods-before.json", PODS)
        self.write("pods-after.json", PODS)
        self.write("run-meta.json", {"build_id": "5216testb1-x", "pods_before": "pods-before.json",
                                     "pods_after": "pods-after.json", "proxy_mode": "shadow", "record_off": True,
                                     "seed_present": True, "lease_lost": False, "criteria_sha256": "abc"})

    def test_a_whole_run(self):
        self.build()
        result = G.grade(G.load_run(self.dir))
        rows = {r["index"]: r for r in result["reps"]}
        self.assertEqual(rows[1]["exposed"], False)
        self.assertEqual(rows[2]["digest_reps"], [1])
        self.assertEqual(rows[5]["digest_reps"], [3, 4])
        self.assertEqual(rows[5]["digest_depth"], 2)
        self.assertEqual(rows[5]["decision_request"], "r5b")
        self.assertEqual(rows[5]["decision"]["tools"], ["terminal"])
        self.assertIn("calendar-mode", rows[5]["decision"]["arguments"][0])
        self.assertEqual(rows[5]["later_live_turns"], 1)
        self.assertTrue(rows[5]["has_later_live_turns"])
        self.assertEqual(rows[5]["timing_completed_before_open"], [1, 2, 3, 4])
        self.assertEqual(result["outcome"], G.OUTCOME_GO)
        self.assertEqual(result["exposed"], 19)
        self.assertEqual(G.main(["--run-dir", self.dir]), 0)
        self.assertEqual(json.load(open(os.path.join(self.dir, G.OUT_JSON)))["stage"], "pilot")
        self.assertTrue(os.path.isfile(os.path.join(self.dir, G.OUT_TEXT)))

    def test_without_the_store_the_run_is_invalid(self):
        self.build()
        shutil.rmtree(os.path.join(self.dir, "shadow", "replay-shadow", "store"))
        result = G.grade(G.load_run(self.dir))
        self.assertFalse(result["store_present"])
        self.assertEqual(result["outcome"], G.OUTCOME_INVALID)

    def test_no_case_file_is_an_input_error(self):
        self.assertEqual(G.main(["--run-dir", self.dir]), G.EXIT_INPUT_ERROR)


if __name__ == "__main__":
    unittest.main()
