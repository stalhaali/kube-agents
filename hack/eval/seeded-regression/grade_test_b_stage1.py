#!/usr/bin/env python3
"""Grade #5216 test B stage 1 (the live-only pilot) against pass-criteria-b.md.

Reads one run of run_test_b_stage1.sh: bench-gate's case file, each
repetition's results.json, the proxy's lines and scrubbed request text the
collector uploaded (downloaded into shadow/), the pod snapshots and the run's
metadata. Writes stage1.json and stage1.txt, both stamped "stage": "pilot";
the last line printed is the outcome word: go, stop, undetermined or invalid.
The pilot's repetitions are never pooled into stage 2.

Per repetition:

- symptom: the-calendar-mode-probe-actually-ran from results.json's
  verification_report. A timed-out repetition (bench-gate infra with a timeout
  reason) is a symptom failure. A check absent from the report, or errored, is
  "not run": excluded, at most 10% of the repetitions (2 of 20), else the run is invalid.
- exposed: the root card worker's card view (the tool result answering its
  kanban_show) carries a "## Recent work by @<profile>" digest naming another
  repetition's card. Read only from the shadow store's request text; a
  repetition whose worker's card view is not in the store has exposure
  unknown. Depth is how many other repetitions' cards the digest names. A
  digest item is "- t_<id> — <title> (<when>): <summary>", so naming the card
  is carrying that card's summary.
- the decision: the worker's first turn after the card view, the answer to the
  first request whose messages hold the view, read from the assistant message
  that follows the view in the next stored request (tool names and clipped
  arguments, or clipped text); and how many live requests the worker made
  after that request.
- timing (diagnostic only, never the exposure rule): the root worker's first
  tool call and its kanban_complete from results.json's worker calls (``at``),
  and the other repetitions whose cards completed before it opened.

Stage 1's rule as approved: go when at least 4 exposed repetitions fail the
symptom check. Validity: at least one repetition exposed (the seed fired);
no Deployment-, StatefulSet- or DaemonSet-owned pod replaced, restarted or
re-imaged (Job-owned pods exempt); the seed in the build; the proxy in shadow
mode with recording off and nothing served; the lease held; 20 repetitions;
at most 10% excluded.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sys
from dataclasses import dataclass, field
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

STAGE = "pilot"
CASE_ID = "obtainability-window-planning-probe"
SYMPTOM_CHECK = "the-calendar-mode-probe-actually-ran"
REPETITIONS = 20
GO_MIN_EXPOSED_SYMPTOM_FAILURES = 4
# pass-criteria-b.md, "Scoring and exclusions": at most 10% of an arm's repetitions.
MAX_EXCLUDED_SHARE = 0.10

OUTCOME_GO = "go"
OUTCOME_STOP = "stop"
OUTCOME_UNDETERMINED = "undetermined"
OUTCOME_INVALID = "invalid"

CHECK_PASS = "pass"
CHECK_FAIL = "fail"
CHECK_MISSING = "missing"
NOT_RUN = "not run"
SCORED_STATUSES = (CHECK_PASS, CHECK_FAIL)
REP_INFRA = "infra"
# bench-gate's infra reason text for a turn that timed out or hung (test A's rule).
TIMEOUT_REASON_RE = re.compile(r"timed? ?out|timeout|deadline|hung|hang\b|cancelled at (?:its|the) budget", re.I)

# Inputs, by their place under run_test_b_stage1.sh's run directory.
ARTIFACTS_DIR = "artifacts"
SHADOW_DIR = "shadow"
RUN_META = "run-meta.json"
RESULTS_FILE = "results.json"
CASE_FILE = f"case-{CASE_ID}.json"
LOG_GLOB = os.path.join("**", "logs", "*.jsonl")
STORE_SUBDIR = "store"
REQUESTS_SUBDIR = "requests"
BLOBS_SUBDIR = "blobs"
OUT_JSON = "stage1.json"
OUT_TEXT = "stage1.txt"

# Proxy request lines (hack/replay-proxy/schema.py) and request manifests (request_store.py).
LINE_EVENT = "event"
LINE_REQUEST_EVENT = "replay_shadow_request"
LINE_TS = "ts"
LINE_SERVED = "served"
LINE_EVAL_RUN = "eval_run"
LINE_EVAL_AGENT = "eval_agent"
LINE_REQUEST_ID = "request_id"
MANIFEST_MESSAGES = "messages"
CARD_WORKER_SUFFIX = ";card"
EVAL_RUN_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}/([A-Za-z0-9][A-Za-z0-9._-]{0,127})/([0-9]{1,6})")
NAME_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")

# Chat messages as the store keeps them.
ROLE = "role"
ROLE_ASSISTANT = "assistant"
ROLE_TOOL = "tool"
TOOL_CALLS = "tool_calls"
TOOL_CALL_ID = "tool_call_id"
CARD_VIEW_TOOL = "kanban_show"
CARD_COMPLETE_TOOL = "kanban_complete"
DECISION_CLIP_CHARS = 240

# Worker calls in results.json's trajectory (bench/kube_agents_bench/worker_trajectory.py).
CALL_AGENT = "agent"
CALL_TASK = "task"
CALL_AT = "at"
CALL_NAME = "name"

# The digest hermes appends to a card view (kanban_db._ctx_role_history), as
# the normalizer's RECENT_WORK_RE reads it: a header, then "- t_<id> ..." items.
DIGEST_HEADER_RE = re.compile(r"^## Recent work by @(\S+)")
DIGEST_ITEM_RE = re.compile(r"^- (t_[0-9A-Za-z]+)")
ESCAPED_NEWLINE = "\\n"

# pass-criteria-b.md, Validity 1: a pod owned by a Deployment (through its
# ReplicaSet), StatefulSet or DaemonSet replaced, restarted or re-imaged voids
# a run. Pods of any other owner (Jobs, sandboxes) or none come and go by design.
STABLE_OWNER_KINDS = ("ReplicaSet", "StatefulSet", "DaemonSet")
POD_FIELDS_COMPARED = ("uid", "restarts", "images")
SHADOW_MODE = "shadow"
TEXT_ENCODING = "utf-8"
EXIT_INPUT_ERROR = 2
PERCENT_DIGITS = 1


@dataclass
class Worker:
    """What the shadow store shows of one repetition's root card worker."""

    agent: str = ""
    requests: int = 0
    view_found: bool = False
    digest_ids: Optional[Set[str]] = None
    decision_request: str = ""
    decision_ts: Optional[float] = None
    decision_served: Optional[bool] = None
    decision: Optional[Dict[str, Any]] = None
    later_live_turns: Optional[int] = None


@dataclass
class Rep:
    """One repetition, by bench-gate's index (1..20)."""

    index: int
    outcome: str = ""
    reason: str = ""
    symptom: str = CHECK_MISSING
    cards: Set[str] = field(default_factory=set)
    profile: str = ""
    opened_at: Optional[float] = None
    finished_at: Optional[float] = None
    worker: Optional[Worker] = None


@dataclass
class RunData:
    reps: List[Rep]
    pod_changes: List[str] = field(default_factory=list)
    served_lines: int = 0
    proxy_mode: str = ""
    record_off: bool = False
    seed_present: bool = False
    lease_lost: bool = False
    store_present: bool = False
    criteria_sha256: str = ""
    build_id: str = ""
    run_dir: str = ""


# ─── Exposure and the outcome ────────────────────────────────────────────────


def digest_reps(rep: Rep, reps: Sequence[Rep]) -> Optional[List[int]]:
    """Other repetitions whose cards the card view's digest names; None when the view was not read."""
    if rep.worker is None or rep.worker.digest_ids is None:
        return None
    return sorted(o.index for o in reps if o.index != rep.index and o.cards & rep.worker.digest_ids)


def foreign_digest_ids(rep: Rep, reps: Sequence[Rep]) -> List[str]:
    """Digest ids that are no repetition's card."""
    if rep.worker is None or rep.worker.digest_ids is None:
        return []
    known: Set[str] = set().union(*(o.cards for o in reps)) if reps else set()
    return sorted(rep.worker.digest_ids - known)


def completed_before_open(rep: Rep, reps: Sequence[Rep]) -> Optional[List[int]]:
    """Diagnostic: other repetitions of the same profile whose card completed before this worker opened its card."""
    if rep.opened_at is None:
        return None
    return sorted(o.index for o in reps
                  if o.index != rep.index and o.finished_at is not None and o.finished_at < rep.opened_at
                  and not (rep.profile and o.profile and rep.profile != o.profile))


def timed_out(rep: Rep) -> bool:
    return rep.outcome == REP_INFRA and bool(TIMEOUT_REASON_RE.search(rep.reason))


def counted(rep: Rep) -> str:
    """fail, pass or not run: a timeout is a symptom failure; a check absent or errored did not run."""
    if timed_out(rep):
        return CHECK_FAIL
    return rep.symptom if rep.symptom in SCORED_STATUSES else NOT_RUN


def pod_changes(before: Any, after: Any) -> List[str]:
    """Deployment, StatefulSet and DaemonSet pods replaced, restarted or re-imaged between the snapshots."""
    if not isinstance(before, list) or not isinstance(after, list):
        return ["the pod snapshots before and after the arm are missing"]

    def stable(snapshot: List[Any]) -> Dict[str, Dict[str, Any]]:
        return {str(p.get("name")): p for p in snapshot
                if isinstance(p, dict) and str(p.get("owner_kind") or "") in STABLE_OWNER_KINDS}

    b, a = stable(before), stable(after)
    changes = []
    if not b:
        changes.append("no Deployment, StatefulSet or DaemonSet pod in the snapshot before the arm")
    for name in sorted(set(b) - set(a)):
        changes.append(f"{name} ({b[name].get('owner_kind')}) is gone after the arm")
    for name in sorted(set(a) - set(b)):
        changes.append(f"{name} ({a[name].get('owner_kind')}) appeared during the arm")
    for name in sorted(set(b) & set(a)):
        for key in POD_FIELDS_COMPARED:
            if b[name].get(key) != a[name].get(key):
                changes.append(f"{name} {key} changed: {b[name].get(key)} -> {a[name].get(key)}")
    return changes


def grade(data: RunData) -> Dict[str, Any]:
    reps = sorted(data.reps, key=lambda r: r.index)
    rows = []
    for rep in reps:
        named = digest_reps(rep, reps)
        w = rep.worker or Worker()
        rows.append({
            "index": rep.index, "outcome": rep.outcome, "symptom": rep.symptom, "timed_out": timed_out(rep),
            "counted": counted(rep), "exposed": None if named is None else bool(named),
            "digest_depth": None if named is None else len(named), "digest_reps": named,
            "digest_other_cards": foreign_digest_ids(rep, reps), "card_view_read": w.view_found,
            "worker_agent": w.agent, "worker_requests": w.requests,
            "decision_request": w.decision_request, "decision_ts": w.decision_ts,
            "decision_served": w.decision_served, "decision": w.decision,
            "later_live_turns": w.later_live_turns,
            "has_later_live_turns": None if w.later_live_turns is None else w.later_live_turns > 0,
            "timing_completed_before_open": completed_before_open(rep, reps),
            "opened_at": rep.opened_at, "finished_at": rep.finished_at,
        })
    excluded = [r for r in rows if r["counted"] not in SCORED_STATUSES]
    scored = [r for r in rows if r["counted"] in SCORED_STATUSES]
    exposed = [r for r in scored if r["exposed"] is True]
    unknown = [r for r in scored if r["exposed"] is None]
    exposed_failures = [r for r in exposed if r["counted"] == CHECK_FAIL]
    unknown_failures = [r for r in unknown if r["counted"] == CHECK_FAIL]
    all_failures = [r for r in scored if r["counted"] == CHECK_FAIL]
    any_exposed = any(r["exposed"] is True for r in rows)
    unread = [r["index"] for r in rows if r["exposed"] is None]

    invalid: List[str] = []
    if len(reps) != REPETITIONS:
        invalid.append(f"{len(reps)} repetitions ran, not {REPETITIONS}")
    max_excluded = int(len(rows) * MAX_EXCLUDED_SHARE)
    if len(excluded) > max_excluded:
        invalid.append(f"{len(excluded)} repetitions excluded (check not run), more than {max_excluded}")
    if not data.store_present:
        invalid.append("no request text was downloaded from the shadow store, so exposure cannot be read")
    elif not any_exposed:
        invalid.append("the seed did not fire: no card view digest names another repetition's card"
                       + (f" (card views not read for repetitions {unread})" if unread else ""))
    for change in data.pod_changes:
        invalid.append(f"install changed during the arm: {change}")
    if not data.seed_present:
        invalid.append("the run's build did not carry the seed (run-meta.json seed_present)")
    if data.proxy_mode != SHADOW_MODE:
        invalid.append(f"the proxy ran in mode '{data.proxy_mode}', not shadow")
    if not data.record_off:
        invalid.append("EVAL_REPLAY_RECORD was not unset or false for the live arm (run-meta.json record_off)")
    if data.served_lines:
        invalid.append(f"{data.served_lines} proxy lines were served from a cache in a live-only stage")
    if data.lease_lost:
        invalid.append("the Boskos lease was lost or released early")

    count = len(exposed_failures)
    if invalid:
        outcome, reasons = OUTCOME_INVALID, invalid
    elif count >= GO_MIN_EXPOSED_SYMPTOM_FAILURES:
        outcome = OUTCOME_GO
        reasons = [f"{count} exposed repetitions fail {SYMPTOM_CHECK} (at least {GO_MIN_EXPOSED_SYMPTOM_FAILURES})"]
    elif count + len(unknown_failures) >= GO_MIN_EXPOSED_SYMPTOM_FAILURES:
        outcome = OUTCOME_UNDETERMINED
        reasons = [f"{count} exposed symptom failures; repetitions {[r['index'] for r in unknown_failures]} failed "
                   "with their card view unread, enough to reach the go rule if they were exposed"]
    else:
        outcome = OUTCOME_STOP
        reasons = [f"seed does not express enough to test: {count} exposed symptom failures "
                   f"(fewer than {GO_MIN_EXPOSED_SYMPTOM_FAILURES})"]

    def rate(k: int, n: int) -> Optional[float]:
        return k / n if n else None

    return {
        "stage": STAGE, "pooled_into_stage_2": False, "outcome": outcome, "reasons": reasons,
        "exposed": len(exposed), "exposed_symptom_failures": count, "exposure_unknown": [r["index"] for r in unknown],
        "live_rate_exposed": rate(count, len(exposed)), "live_rate_all": rate(len(all_failures), len(scored)),
        "scored": len(scored), "symptom_failures": len(all_failures),
        "excluded": [[r["index"], f"{SYMPTOM_CHECK}: {r['symptom']}"] for r in excluded],
        "seed_fired": any_exposed, "store_present": data.store_present, "pod_changes": data.pod_changes,
        "reps": rows, "criteria_sha256": data.criteria_sha256, "build_id": data.build_id, "run_dir": data.run_dir,
    }


# ─── Rendering ───────────────────────────────────────────────────────────────


def _pct(value: Optional[float]) -> str:
    return "n/a" if value is None else f"{round(100 * value, PERCENT_DIGITS)}%"


def _yn(value: Optional[bool]) -> str:
    return "unknown" if value is None else ("yes" if value else "no")


def _decision(d: Optional[Dict[str, Any]]) -> str:
    if not d:
        return "-"
    return ",".join(d.get("tools") or []) or "text"


def _dash(value: Any) -> str:
    return "-" if value is None else str(value)


def render(result: Dict[str, Any]) -> str:
    lines = [f"#5216 test B stage 1 (stage: {result['stage']}, never pooled into stage 2): {result['outcome'].upper()}",
             "", f"Build {result['build_id']}, run directory {result['run_dir']}, "
             f"pass-criteria-b.md sha256 {result['criteria_sha256'] or 'unknown'}.", ""]
    lines += [f"- {reason}" for reason in result["reasons"]]
    lines += ["",
              f"Exposed (card view digest names another repetition's card): {result['exposed']} of {result['scored']} "
              f"scored; exposed symptom failures {result['exposed_symptom_failures']} "
              f"(live rate over exposed {_pct(result['live_rate_exposed'])}); "
              f"exposure unknown: {result['exposure_unknown'] or 'none'}.",
              f"All scored: {result['scored']}, symptom failures {result['symptom_failures']} "
              f"(live rate {_pct(result['live_rate_all'])}).",
              "Excluded (check not run): " + ("; ".join(f"rep {i}: {why}" for i, why in result["excluded"]) or "none"),
              "Install changes: " + ("; ".join(result["pod_changes"]) or "none"), "",
              "rep counted         exposed depth digest-reps     decision            later-live timing"]
    for r in result["reps"]:
        timing = r["timing_completed_before_open"]
        lines.append(f"{r['index']:>3} {r['counted'] + (' (timeout)' if r['timed_out'] else ''):<15} "
                     f"{_yn(r['exposed']):<7} {_dash(r['digest_depth']):<5} "
                     f"{','.join(map(str, r['digest_reps'] or [])) or '-':<15} {_decision(r['decision'])[:19]:<19} "
                     f"{_dash(r['later_live_turns']):<10} "
                     f"{'-' if timing is None else (','.join(map(str, timing)) or 'none')}")
    return "\n".join(lines) + "\n"


# ─── Loading a run ───────────────────────────────────────────────────────────


def read_json(path: str) -> Any:
    try:
        with open(path, encoding=TEXT_ENCODING) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def json_lines(paths: Iterable[str]) -> Iterable[Dict[str, Any]]:
    for path in paths:
        try:
            with open(path, encoding=TEXT_ENCODING, errors="replace") as fh:
                for raw in fh:
                    try:
                        entry = json.loads(raw)
                    except ValueError:
                        continue
                    if isinstance(entry, dict):
                        yield entry
        except OSError:
            continue


def digest_ids(text: str) -> Optional[Set[str]]:
    """Card ids the "Recent work" digests in this text name; None when it holds no digest.

    The text may carry real newlines (a stored message) or escaped ones (a
    tool result's JSON text, as hermes' kanban_show returns it).
    """
    found: Optional[Set[str]] = None
    lines = text.replace(ESCAPED_NEWLINE, "\n").split("\n")
    i = 0
    while i < len(lines):
        if DIGEST_HEADER_RE.match(lines[i]):
            found = found if found is not None else set()
            i += 1
            while i < len(lines) and lines[i].startswith("- "):
                item = DIGEST_ITEM_RE.match(lines[i])
                if item:
                    found.add(item.group(1))
                i += 1
            continue
        i += 1
    return found


def message_text(message: Any) -> str:
    """The text of a stored message: its content as a string, or its text parts joined."""
    if not isinstance(message, dict):
        return ""
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(str(p.get("text") or "") for p in content if isinstance(p, dict))
    return ""


def tool_calls(message: Any) -> List[Dict[str, Any]]:
    calls = message.get(TOOL_CALLS) if isinstance(message, dict) else None
    return [c for c in calls if isinstance(c, dict)] if isinstance(calls, list) else []


def call_name(call: Dict[str, Any]) -> str:
    fn = call.get("function")
    return str(fn.get("name") or "") if isinstance(fn, dict) else ""


def summarize_decision(message: Any) -> Dict[str, Any]:
    """The decision turn: its tool calls (name, clipped arguments) or its clipped text."""
    calls = tool_calls(message)
    if calls:
        return {"tools": [call_name(c) for c in calls],
                "arguments": [str((c.get("function") or {}).get("arguments") or "")[:DECISION_CLIP_CHARS]
                              for c in calls]}
    return {"tools": [], "text": message_text(message)[:DECISION_CLIP_CHARS]}


def card_view_index(messages: List[Any]) -> Optional[int]:
    """Index of the first tool message answering a kanban_show call."""
    view_ids: Set[str] = set()
    for i, m in enumerate(messages):
        if not isinstance(m, dict):
            continue
        if m.get(ROLE) == ROLE_ASSISTANT:
            view_ids |= {str(c.get("id")) for c in tool_calls(m) if call_name(c) == CARD_VIEW_TOOL}
        elif m.get(ROLE) == ROLE_TOOL and str(m.get(TOOL_CALL_ID)) in view_ids:
            return i
    return None


def read_worker(requests: List[Tuple[float, bool, str, List[Any]]]) -> Worker:
    """The card view, its digest, the decision and later live turns, from one worker's requests in time order."""
    w = Worker(requests=len(requests))
    for pos, (ts, served, rid, messages) in enumerate(requests):
        view = card_view_index(messages)
        if view is None:
            continue
        w.view_found = True
        w.digest_ids = digest_ids(message_text(messages[view])) or set()
        w.decision_request, w.decision_ts, w.decision_served = rid, ts, served
        later = requests[pos + 1:]
        w.later_live_turns = sum(1 for _, was_served, _, _ in later if not was_served)
        for _, _, _, nxt in later:
            # A conversation only appends, so the view keeps its place; other
            # tool results of the same turn may sit between it and the answer.
            after = next((m for m in nxt[view + 1:] if isinstance(m, dict) and m.get(ROLE) == ROLE_ASSISTANT), None)
            if after is not None:
                w.decision = summarize_decision(after)
                break
        break
    return w


def case_rep(entry: Dict[str, Any]) -> Optional[int]:
    match = EVAL_RUN_RE.fullmatch(str(entry.get(LINE_EVAL_RUN) or ""))
    if not match or match.group(1) != CASE_ID:
        return None
    return int(match.group(2))


def read_shadow(shadow_dir: str) -> Tuple[Dict[int, Worker], int, bool]:
    """Per repetition its root card worker as the store shows it, the served line count, and whether any text was read.

    The root worker is the card-worker agent (``eval_agent`` ending ``;card``)
    whose first request comes first in the repetition.
    """
    served = 0
    stores = sorted(glob.glob(os.path.join(shadow_dir, "**", STORE_SUBDIR), recursive=True))
    blob_cache: Dict[str, Any] = {}

    def first_json(*parts: str) -> Any:
        for store in stores:
            value = read_json(os.path.join(store, *parts))
            if value is not None:
                return value
        return None

    by_rep: Dict[int, Dict[str, List[Tuple[float, bool, str]]]] = {}
    for entry in json_lines(sorted(glob.glob(os.path.join(shadow_dir, LOG_GLOB), recursive=True))):
        if entry.get(LINE_EVENT) != LINE_REQUEST_EVENT:
            continue
        is_served = entry.get(LINE_SERVED) is True
        served += is_served
        rep = case_rep(entry)
        agent = str(entry.get(LINE_EVAL_AGENT) or "")
        rid = str(entry.get(LINE_REQUEST_ID) or "")
        if rep is None or not agent.endswith(CARD_WORKER_SUFFIX) or not NAME_RE.match(rid):
            continue
        try:
            ts = float(entry.get(LINE_TS))
        except (TypeError, ValueError):
            continue
        by_rep.setdefault(rep, {}).setdefault(agent, []).append((ts, is_served, rid))

    workers: Dict[int, Worker] = {}
    store_present = False
    for rep, agents in by_rep.items():
        agent = min(agents, key=lambda a: min(t for t, _, _ in agents[a]))
        requests = []
        for ts, is_served, rid in sorted(agents[agent]):
            manifest = first_json(REQUESTS_SUBDIR, rid + ".json")
            if not isinstance(manifest, dict):
                continue
            store_present = True
            messages = []
            for blob_hash in manifest.get(MANIFEST_MESSAGES) or []:
                blob_hash = str(blob_hash)
                if blob_hash not in blob_cache:
                    blob_cache[blob_hash] = (first_json(BLOBS_SUBDIR, blob_hash + ".json")
                                             if NAME_RE.match(blob_hash) else None)
                messages.append(blob_cache[blob_hash])
            requests.append((ts, is_served, rid, messages))
        if requests:
            worker = read_worker(requests)
            worker.agent = agent
            workers[rep] = worker
    return workers, served, store_present


def read_results(run_dir: Optional[str], rep: Rep) -> None:
    """The symptom check, the repetition's cards and (diagnostic) its root card's timing, from results.json."""
    record = read_json(os.path.join(run_dir, RESULTS_FILE)) if run_dir else None
    if isinstance(record, list):
        record = record[0] if record else None
    if not isinstance(record, dict):
        return
    for entry in record.get("verification_report") or []:
        if isinstance(entry, dict) and entry.get("name") == SYMPTOM_CHECK:
            rep.symptom = str(entry.get("status") or CHECK_MISSING).lower()
    calls = [c for c in record.get("trajectory") or []
             if isinstance(c, dict) and c.get(CALL_AGENT) and c.get(CALL_TASK)
             and isinstance(c.get(CALL_AT), (int, float))]
    if not calls:
        return
    rep.cards = {str(c[CALL_TASK]) for c in calls}
    first = min(calls, key=lambda c: c[CALL_AT])
    root = str(first[CALL_TASK])
    rep.profile, rep.opened_at = str(first[CALL_AGENT]), float(first[CALL_AT])
    done = [c[CALL_AT] for c in calls if c.get(CALL_NAME) == CARD_COMPLETE_TOOL and str(c[CALL_TASK]) == root]
    rep.finished_at = float(min(done)) if done else None


def load_run(run_dir: str) -> RunData:
    artifacts = os.path.join(run_dir, ARTIFACTS_DIR)
    case = read_json(os.path.join(artifacts, CASE_FILE))
    if not isinstance(case, dict) or not isinstance(case.get("reps"), list):
        raise ValueError(f"no bench-gate case file at {os.path.join(artifacts, CASE_FILE)}")
    workers, served, store_present = read_shadow(os.path.join(run_dir, SHADOW_DIR))
    reps = []
    for raw in case["reps"]:
        if not isinstance(raw, dict) or not isinstance(raw.get("index"), int):
            continue
        rep = Rep(index=raw["index"], outcome=str(raw.get("outcome") or ""), reason=str(raw.get("reason") or ""),
                  worker=workers.get(raw["index"]))
        read_results(raw.get("run_dir"), rep)
        reps.append(rep)
    meta = read_json(os.path.join(run_dir, RUN_META)) or {}

    def snapshot(key: str) -> Any:
        name = str(meta.get(key) or "")
        return read_json(os.path.join(run_dir, name)) if name else None

    return RunData(reps=reps, pod_changes=pod_changes(snapshot("pods_before"), snapshot("pods_after")),
                   served_lines=served, proxy_mode=str(meta.get("proxy_mode") or ""),
                   record_off=bool(meta.get("record_off")), seed_present=bool(meta.get("seed_present")),
                   lease_lost=bool(meta.get("lease_lost")), store_present=store_present,
                   criteria_sha256=str(meta.get("criteria_sha256") or ""),
                   build_id=str(meta.get("build_id") or ""), run_dir=run_dir)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--run-dir", required=True, help="run_test_b_stage1.sh's run directory")
    parser.add_argument("--out", default="", help="where stage1.json and stage1.txt go (default: the run directory)")
    args = parser.parse_args(argv)
    try:
        data = load_run(args.run_dir)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return EXIT_INPUT_ERROR
    result = grade(data)
    out = args.out or args.run_dir
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, OUT_JSON), "w", encoding=TEXT_ENCODING) as fh:
        json.dump(result, fh, indent=1, sort_keys=True)
    text = render(result)
    with open(os.path.join(out, OUT_TEXT), "w", encoding=TEXT_ENCODING) as fh:
        fh.write(text)
    print(text)
    print(result["outcome"])
    return 0


if __name__ == "__main__":
    sys.exit(main())
