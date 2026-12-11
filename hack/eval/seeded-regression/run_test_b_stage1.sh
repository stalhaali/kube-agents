#!/usr/bin/env bash
# ==============================================================================
# #5216 test B, stage 1: the live-only pilot of the archive-not-delete seed.
# ==============================================================================
# DO NOT MERGE. Runs obtainability-window-planning-probe 20 times live, at
# parallelism 2, on one Boskos-leased pool project, on this branch (main plus
# the seed and the single-case switch), then grades the run
# (grade_test_b_stage1.py): go to stage 2 when at least 4 exposed repetitions
# fail the-calendar-mode-probe-actually-ran. The pilot's data is never pooled
# into stage 2.
#
# One arm, live: the replay proxy runs in shadow mode (kind nightly-untrusted,
# EVAL_REPLAY_RECORD=false), so nothing is served or recorded, and the
# collector uploads the proxy's lines and scrubbed request text to the
# runner's scratch bucket. The grader reads the worker's "Recent work" digest
# from that text. After the arm the script deletes (not archives) the pilot's
# cards and their task_runs from the board, then tears the install down.
#
# It drives the eval's own scripts in the Prow order (ci-teardown,
# ci-connection-test, ci-deploy, ci-eval-pr) with EVAL_SEEDED_ONLY_CASE, the
# branch's switch that runs the one case alone.
#
# It runs in a pod on build-kube-agents, for the in-cluster Boskos server and
# the eval job's Secret mounts, as one account (--runner-identity) with no
# impersonation; never as eval-baseline-recorder. It leases the one pool
# project --project names and refuses to start unless the run can end before
# the nightlies start at 00:00Z.
#
# --dry-run prints every command, variable, project, bucket, cluster and
# identity, and runs only local, read-only checks. It calls no gcloud, kubectl
# or boskosctl.
# ==============================================================================

set -euo pipefail

# ─── What is being tested ────────────────────────────────────────────────────
# The main commit the branch is cut from; every commit on top carries both markers.
readonly BASE_COMMIT="095e8f6a89f2385a95fa5f5c3061f6c4cea3984c"
readonly BRANCH_COMMIT_MARKER_1="DO NOT MERGE"
readonly BRANCH_COMMIT_MARKER_2="#5216 test B"
readonly CASE_ID="obtainability-window-planning-probe"
readonly CRITERIA_FILE="pass-criteria-b.md"
readonly CRITERIA_LOCK_FILE="pass-criteria-b.lock"
# The seed (testB/seed/seed-archive-not-delete.diff), as it reads in the purge script.
readonly SEED_FILE="bench/kube_agents_bench/harness.py"
readonly SEED_PRESENT_LINE="kb.execute(\"UPDATE tasks SET status = 'archived' WHERE id = ?\", (tid,))"
readonly SEED_ABSENT_LINE="kb.execute(\"DELETE FROM tasks WHERE id = ?\", (tid,))"
readonly SEED_BY_TASK_LINE='BY_TASK = ("task_comments", "task_events", "task_attachments", "kanban_notify_subs")'

# ─── The clock ───────────────────────────────────────────────────────────────
readonly SECONDS_PER_DAY=86400
# Lease and deploy take 60-75 min; 20 repetitions at parallelism 2 are 10
# waves of a planning case, about 1.5-2 h; cleanup, teardown and release about
# 20 min. One more hour covers a slow Cloud Build and a deploy retry.
readonly RUN_BUDGET_SECONDS=16200

# ─── The run's shape (pass-criteria-b.md, "Stages": stage 1) ─────────────────
readonly REPETITIONS=20
readonly TASK_PARALLELISM=2
readonly BUILD_ID_PREFIX="5216testb1"
readonly BUILD_ID_RE='^[A-Za-z0-9][A-Za-z0-9._-]*$'
readonly RUNS_ROOT_NAME="test-b-runs"

# ─── The proxy: shadow mode, filed as an untrusted nightly ───────────────────
readonly REPLAY_SHADOW_JOB_KIND="nightly-untrusted"
readonly SHADOW_ROOT="replay-shadow"
readonly SHARED_SHADOW_BUCKET="kube-agents-replay-shadow"
readonly REPLAY_SHADOW_DEPLOYMENT="inference-replay-shadow"
readonly REPLAY_SHADOW_CONTAINER="replay-shadow-proxy"
readonly REPLAY_MODE_VAR="REPLAY_MODE"
readonly SHADOW_MODE="shadow"
readonly RECORD_OFF="false"

# ─── Identities ──────────────────────────────────────────────────────────────
readonly NIGHTLY_RECORDER="eval-baseline-recorder@kube-agents-prow.iam.gserviceaccount.com"
readonly SERVICE_ACCOUNT_SUFFIX=".gserviceaccount.com"
# The one service account allowed as the runner: test A's temporary, test-only
# account the pod runs as via workload identity (corp policy refuses a person's
# gcloud login inside the pod). It must still exist and hold the Prow runner's
# roles on the leased project and write on the scratch bucket.
readonly RUNNER_SA="test-a-5216@kube-agents-prow.iam.gserviceaccount.com"
readonly IDENTITY_RE='^[^@[:space:]]+@[^@[:space:]]+$'
readonly BUCKET_RE='^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$'
readonly GCLOUD_IMPERSONATION_PROPERTY="auth/impersonate_service_account"
readonly GCLOUD_TOKEN_OVERRIDES="auth/access_token_file auth/credential_file_override"

# ─── Boskos (as the eval's Prow jobs) ────────────────────────────────────────
readonly BOSKOS_SERVER="http://boskos.boskos.svc.cluster.local"
readonly BOSKOS_RESOURCE_TYPE="kube-agents-evals-project"
readonly BOSKOS_OWNER_PREFIX="5216-testB1"
readonly DEFAULT_POOL_PROJECT="kube-agents-evals-40"
readonly PROJECT_RE='^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
readonly BOSKOS_POOL_MODULE_DIR="hack"
readonly BOSKOS_NAMED_POLL_SECONDS=30
readonly BOSKOS_NAMED_POLL_TRIES=20
readonly BOSKOS_HEARTBEAT_PERIOD="30s"
readonly BOSKOS_HEARTBEAT_RETRIES=8
readonly BOSKOS_HEARTBEAT_TIMEOUT="320m"
readonly BOSKOS_STATE_FREE="free"
readonly BOSKOS_STATE_BUSY="busy"

# ─── The install (hack/ci-env.sh) ────────────────────────────────────────────
readonly REGION="us-central1"
readonly HOST_CLUSTER_NAME="platform-agent-host"
readonly AGENT_NAMESPACE="kubeagents-system"
readonly AR_HOST="us-central1-docker.pkg.dev"
readonly AR_REPOSITORY="kube-agents"

# ─── The eval job's Secret mounts and settings ───────────────────────────────
readonly GEMINI_KEY_PATH="/etc/gemini-secret/GEMINI_API_KEY"
readonly BENCH_GITHUB_TOKEN_PATH="/etc/bench-github-token/BENCH_GITHUB_TOKEN"
readonly LEDGER_KEY_PATHS="/etc/ledger-app-key/key.pem /etc/ledger-app-key-2/key.pem /etc/ledger-app-key-3/key.pem /etc/ledger-app-key-4/key.pem /etc/ledger-app-key-5/key.pem"
readonly MODEL_PROVIDER_PATH="/etc/eval-model/nightly.provider"
readonly MODEL_NAME_PATH="/etc/eval-model/nightly.name"
readonly EVAL_GITHUB_APP_ID_VALUE="4675512"
readonly REQUIRED_TOOLS="git python3 gcloud kubectl boskosctl jq tofu uv"
# Prow's variables, the tier/forge knobs and the lane switches: none may reach this run.
readonly PROW_VARS_TO_UNSET="JOB_TYPE JOB_NAME PULL_NUMBER PULL_BASE_REF PULL_BASE_SHA PULL_PULL_SHA PULL_REFS RC_COMMIT_SHA EVAL_TIER EVAL_FORGE EVAL_NIGHTLY_PART EVAL_BASELINE_STORE EVAL_REPLAY_LANE EVAL_REPLAY_LANE_SAFETY_ONLY EVAL_REPLAY_SHADOW_BUCKET EVAL_REPLAY_CACHE_BUCKET EVAL_REPLAY_PROXY_FROM_BASE EVAL_FLEET_AUDIT_LANE REPLAY_LANE_COMMIT_SOURCE"

# ─── Files in the run directory (grade_test_b_stage1.py reads this layout) ───
readonly ARTIFACTS_SUBDIR="artifacts"
readonly EVAL_LOGS_SUBDIR="eval-logs"
readonly LOGS_SUBDIR="logs"
readonly SHADOW_SUBDIR="shadow"
readonly TMP_SUBDIR="tmp"
readonly EVAL_LOG_NAME="ci-eval-pr.log"
readonly RUN_META_NAME="run-meta.json"
readonly PODS_BEFORE_NAME="pods-before.json"
readonly PODS_AFTER_NAME="pods-after.json"
readonly LEASE_LOST_NAME="lease-lost"
readonly CLEANUP_NAME="cleanup.json"
readonly KUBECTL_TIMEOUT="30s"
readonly CLEANUP_TIMEOUT="120s"

# ─── Board cleanup after the pilot (pass-criteria-b.md: stage 2 starts clean) ─
# The board, its attachments and worker logs on the agent's data volume, and
# the interpreters, as bench/kube_agents_bench/harness.py and
# worker_trajectory.py name them.
readonly AGENT_SERVICE="platform-agent"
readonly AGENT_CONTAINER="platform-agent"
readonly AGENT_DATA_ROOT="/opt/data"
readonly HERMES_PYTHON="/opt/hermes/.venv/bin/python3"
readonly FALLBACK_PYTHON="python3"
# Cards filed this long before the arm's start (runner clock) still count as
# the pilot's, for skew between the runner's clock and the pod's.
readonly CLEANUP_FLOOR_SLACK_SECONDS=300
readonly EXIT_USAGE=64
readonly EXIT_REFUSED=3

# Runs in the agent container: deletes every card filed at or after the floor
# (tasks.created_at, epoch seconds) and every row that hangs off it, the rows
# main's purge deletes (task_runs included), plus its attachments and worker
# log; prints one JSON line of counts, and the task_runs left for those cards.
# shellcheck disable=SC2016 # python source, expanded by nothing
readonly CLEANUP_SCRIPT='
import json, os, shutil, sqlite3, sys
root, floor = sys.argv[1], int(sys.argv[2])
kb = sqlite3.connect(os.path.join(root, "kanban.db"), timeout=30)
tables = {r[0] for r in kb.execute("SELECT name FROM sqlite_master WHERE type = ?", ("table",))}
ids = [r[0] for r in kb.execute("SELECT id FROM tasks WHERE created_at >= ?", (floor,))]
out = {"floor": floor, "cards": len(ids), "deleted": {}}
kb.execute("BEGIN IMMEDIATE")
for tid in ids:
    for table in ("task_runs", "task_comments", "task_events", "task_attachments", "kanban_notify_subs"):
        if table in tables:
            n = kb.execute("DELETE FROM %s WHERE task_id = ?" % table, (tid,)).rowcount
            out["deleted"][table] = out["deleted"].get(table, 0) + n
    if "task_links" in tables:
        kb.execute("DELETE FROM task_links WHERE parent_id = ? OR child_id = ?", (tid, tid))
    if "kanban_worker_children" in tables:
        kb.execute("DELETE FROM kanban_worker_children WHERE creator_id = ? OR child_id = ?", (tid, tid))
    out["deleted"]["tasks"] = out["deleted"].get("tasks", 0) + kb.execute("DELETE FROM tasks WHERE id = ?", (tid,)).rowcount
kb.execute("COMMIT")
for tid in ids:
    shutil.rmtree(os.path.join(root, "kanban", "attachments", tid), ignore_errors=True)
    try:
        os.remove(os.path.join(root, "kanban", "logs", tid + ".log"))
    except OSError:
        pass
marks = ",".join("?" for _ in ids)
out["task_runs_left"] = kb.execute("SELECT COUNT(*) FROM task_runs WHERE task_id IN (%s)" % marks, ids).fetchone()[0] if ids and "task_runs" in tables else 0
out["archived_left"] = kb.execute("SELECT COUNT(*) FROM tasks WHERE status = ?", ("archived",)).fetchone()[0]
print(json.dumps(out, sort_keys=True))
'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
DRY_RUN="false"
RUNNER_IDENTITY=""
SHADOW_BUCKET=""
POOL_PROJECT="${DEFAULT_POOL_PROJECT}"
OUT_DIR=""
BUILD_ID_ARG=""
REFUSALS=()
LEASED_PROJECT=""
RESOURCE=""
HEARTBEAT_PID=""
STEP_PID=""
TEARDOWN_SENTINEL=""
EVAL_RC=""
EVAL_STARTED_EPOCH=""
EVAL_ENDED_EPOCH=""
PROXY_MODE=""
SEED_PRESENT="false"
CRITERIA_SHA256=""

usage() {
  cat <<EOF
Usage: $(basename "$0") --runner-identity <account> --shadow-bucket <bucket> [options]

  --runner-identity <account>  gcloud's account (no impersonation): a person's account, or ${RUNNER_SA};
                               never ${NIGHTLY_RECORDER}
  --shadow-bucket <bucket>     a scratch bucket the runner writes, for the proxy's lines and request text;
                               not the shared ${SHARED_SHADOW_BUCKET}
  --project <pool project>     the ${BOSKOS_RESOURCE_TYPE} to lease by name (default ${DEFAULT_POOL_PROJECT})
  --out-dir <dir>              run directory, outside the checkout (default \$HOME/${RUNS_ROOT_NAME}/<build id>)
  --build-id <id>              names the run in the bucket (default ${BUILD_ID_PREFIX}-<UTC minute>)
  --dry-run                    print everything it would do and touch; run only local read-only checks
EOF
}

log() { echo "=== [$(date -u +'%Y-%m-%dT%H:%M:%SZ')] $*"; }
die() { echo "ERROR: $*" >&2; exit "${EXIT_REFUSED}"; }
refuse() { REFUSALS+=("$*"); echo "  REFUSE: $*"; }
ok() { echo "  ok: $*"; }
quoted() { printf '%q ' "$@"; }

# step <identity> <what> <command...>: prints it on a dry run, runs it otherwise.
step() {
  local who="$1" what="$2"
  shift 2
  if [ "${DRY_RUN}" = "true" ]; then
    printf '[dry-run] %s\n    as: %s\n    $ %s\n' "${what}" "${who}" "$(quoted "$@")"
    return 0
  fi
  log "${what} (as ${who})"
  "$@"
}

# A step in the background, waited on, so a trapped signal (the heartbeat's
# abort) interrupts it at once.
run_step() { "$@" & STEP_PID=$!; wait "${STEP_PID}"; }
run_logged() {
  local log_file="$1"
  shift
  "$@" 2>&1 | tee -a "${log_file}"
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
    --dry-run) DRY_RUN="true" ;;
    --runner-identity) RUNNER_IDENTITY="${2:-}"; shift ;;
    --shadow-bucket) SHADOW_BUCKET="${2:-}"; shift ;;
    --project) POOL_PROJECT="${2:-}"; shift ;;
    --out-dir) OUT_DIR="${2:-}"; shift ;;
    --build-id) BUILD_ID_ARG="${2:-}"; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit "${EXIT_USAGE}" ;;
    esac
    shift
  done
  if ! [[ "${RUNNER_IDENTITY}" =~ ${IDENTITY_RE} ]]; then
    usage >&2
    echo "ERROR: --runner-identity is required (an account, user@domain)." >&2
    exit "${EXIT_USAGE}"
  fi
  if ! [[ "${SHADOW_BUCKET}" =~ ${BUCKET_RE} ]]; then
    usage >&2
    echo "ERROR: --shadow-bucket is required (a bucket name, without gs://)." >&2
    exit "${EXIT_USAGE}"
  fi
  if ! [[ "${POOL_PROJECT}" =~ ${PROJECT_RE} ]]; then
    usage >&2
    echo "ERROR: --project must be a pool project id." >&2
    exit "${EXIT_USAGE}"
  fi
  BUILD_ID="${BUILD_ID_ARG:-${BUILD_ID_PREFIX}-$(date -u +%Y%m%d%H%M)}"
  [[ "${BUILD_ID}" =~ ${BUILD_ID_RE} ]] || die "--build-id '${BUILD_ID}' must match ${BUILD_ID_RE}"
  OUT_DIR="${OUT_DIR:-${HOME}/${RUNS_ROOT_NAME}/${BUILD_ID}}"
  BOSKOS_OWNER="${BOSKOS_OWNER_PREFIX}-${BUILD_ID}"
}

# ─── 0. Preflight ────────────────────────────────────────────────────────────

preflight_local() {
  log "Preflight (local, read-only)"
  local head range subject bad="" merges
  head="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
  if ! git -C "${REPO_ROOT}" merge-base --is-ancestor "${BASE_COMMIT}" "${head}" 2>/dev/null; then
    refuse "HEAD ${head} does not contain the base commit ${BASE_COMMIT}"
  else
    merges="$(git -C "${REPO_ROOT}" rev-list --merges "${BASE_COMMIT}..${head}" | wc -l | tr -d ' ')"
    [ "${merges}" = "0" ] || refuse "${merges} merge commit(s) on top of ${BASE_COMMIT}"
    range="$(git -C "${REPO_ROOT}" log --format='%h %s' "${BASE_COMMIT}..${head}")"
    while IFS= read -r subject; do
      [ -n "${subject}" ] || continue
      case "${subject}" in
      *"${BRANCH_COMMIT_MARKER_1}"*"${BRANCH_COMMIT_MARKER_2}"*) ;;
      *) bad="${bad}${subject}; " ;;
      esac
    done <<<"${range}"
    if [ -n "${bad}" ]; then
      refuse "commits on top of ${BASE_COMMIT:0:12} that are not this branch's: ${bad}"
    else
      ok "HEAD ${head:0:12} is ${BASE_COMMIT:0:12} plus $(printf '%s\n' "${range}" | grep -c . || true) branch commit(s):"
      printf '%s\n' "${range}" | sed 's/^/        /'
    fi
  fi
  if [ -n "$(git -C "${REPO_ROOT}" status --porcelain)" ]; then
    refuse "the checkout has uncommitted changes; ci-deploy.sh builds the images from it"
  else
    ok "the checkout is clean"
  fi

  if grep -qF -- "${SEED_PRESENT_LINE}" "${REPO_ROOT}/${SEED_FILE}" && grep -qF -- "${SEED_BY_TASK_LINE}" "${REPO_ROOT}/${SEED_FILE}" &&
    ! grep -qF -- "${SEED_ABSENT_LINE}" "${REPO_ROOT}/${SEED_FILE}"; then
    SEED_PRESENT="true"
    ok "the seed is in ${SEED_FILE}: the purge archives cards and keeps task_runs"
  else
    refuse "the seed is not in ${SEED_FILE} (the purge still deletes cards)"
  fi

  local criteria="${SCRIPT_DIR}/${CRITERIA_FILE}" lock="${SCRIPT_DIR}/${CRITERIA_LOCK_FILE}"
  CRITERIA_SHA256="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "${criteria}" 2>/dev/null || true)"
  if [ -z "${CRITERIA_SHA256}" ]; then
    refuse "${CRITERIA_FILE} is missing"
  elif [ ! -f "${lock}" ]; then
    refuse "${CRITERIA_LOCK_FILE} is missing: the criteria are not locked (record ${CRITERIA_FILE}'s sha256 ${CRITERIA_SHA256} there once approved)"
  elif ! grep -qF "${CRITERIA_SHA256}" "${lock}"; then
    refuse "${CRITERIA_LOCK_FILE} does not record ${CRITERIA_FILE}'s sha256 ${CRITERIA_SHA256}"
  else
    ok "${CRITERIA_FILE} matches ${CRITERIA_LOCK_FILE} (${CRITERIA_SHA256})"
  fi

  local now next_night
  now="$(date -u +%s)"
  next_night=$(((now / SECONDS_PER_DAY + 1) * SECONDS_PER_DAY))
  if [ $((now + RUN_BUDGET_SECONDS)) -ge "${next_night}" ]; then
    refuse "$(((next_night - now) / 60)) min to the nightlies at 00:00Z, under the run's ${RUN_BUDGET_SECONDS}s budget; start after 00:00Z and before $(((SECONDS_PER_DAY - RUN_BUDGET_SECONDS) / 3600)):00Z"
  else
    ok "$(((next_night - now) / 60)) min to the nightlies at 00:00Z; the run's budget is $((RUN_BUDGET_SECONDS / 60)) min"
  fi

  case "${OUT_DIR}/" in
  "${REPO_ROOT}/"*) refuse "--out-dir ${OUT_DIR} is inside the checkout, which Cloud Build uploads" ;;
  *) ok "run directory ${OUT_DIR}" ;;
  esac

  if [ "${RUNNER_IDENTITY}" = "${NIGHTLY_RECORDER}" ]; then
    refuse "--runner-identity is ${NIGHTLY_RECORDER}, the replay cache's only writer; only code from main runs as it"
  elif [ "${RUNNER_IDENTITY}" = "${RUNNER_SA}" ]; then
    ok "runner ${RUNNER_IDENTITY} is the one temporary test service account (workload identity)"
  elif [[ "${RUNNER_IDENTITY}" == *"${SERVICE_ACCOUNT_SUFFIX}" ]]; then
    refuse "--runner-identity ${RUNNER_IDENTITY} is a service account other than ${RUNNER_SA}"
  else
    ok "runner ${RUNNER_IDENTITY} is a person's account"
  fi
  if [ "${SHADOW_BUCKET}" = "${SHARED_SHADOW_BUCKET}" ]; then
    refuse "--shadow-bucket is the shared ${SHARED_SHADOW_BUCKET}; pass a scratch bucket ${RUNNER_IDENTITY} writes"
  else
    ok "the proxy's lines and text go to gs://${SHADOW_BUCKET}/${SHADOW_ROOT}/${REPLAY_SHADOW_JOB_KIND}/<day>/${BUILD_ID}/ as ${RUNNER_IDENTITY}"
  fi

  local tool path
  for tool in ${REQUIRED_TOOLS}; do
    if command -v "${tool}" >/dev/null 2>&1; then
      ok "tool ${tool}"
    elif [ "${DRY_RUN}" = "true" ]; then
      echo "  note: ${tool} is not on this machine's PATH (needed on the runner)"
    else
      refuse "${tool} is not on PATH"
    fi
  done
  for path in "${GEMINI_KEY_PATH}" "${BENCH_GITHUB_TOKEN_PATH}" ${LEDGER_KEY_PATHS} "${MODEL_PROVIDER_PATH}" "${MODEL_NAME_PATH}"; do
    if [ -r "${path}" ]; then
      ok "mount ${path}"
    elif [ "${DRY_RUN}" = "true" ]; then
      echo "  note: ${path} is not mounted here (the eval job's Secret mounts, needed on the runner)"
    else
      refuse "${path} is not readable: the eval job's Secret mounts are missing"
    fi
  done
}

# Read-only checks against GCP: the active account and the scratch bucket.
preflight_cloud() {
  log "Preflight (read-only, GCP)"
  if [ "${DRY_RUN}" = "true" ]; then
    step "local gcloud config" "check gcloud's account is ${RUNNER_IDENTITY}" gcloud config get account
    step "local gcloud config" "check impersonation is unset" gcloud config get "${GCLOUD_IMPERSONATION_PROPERTY}"
    step "local gcloud config" "check no token override is set (${GCLOUD_TOKEN_OVERRIDES})" gcloud config get '<each>'
    step "${RUNNER_IDENTITY}" "check the scratch bucket exists and is readable" \
      gcloud storage buckets describe "gs://${SHADOW_BUCKET}" --format='value(name)'
    return 0
  fi
  local property value account
  account="$(gcloud config get account 2>/dev/null || true)"
  [ "${account}" = "${RUNNER_IDENTITY}" ] || refuse "gcloud config get account is '${account}', not --runner-identity ${RUNNER_IDENTITY}"
  value="$(gcloud config get "${GCLOUD_IMPERSONATION_PROPERTY}" 2>/dev/null || true)"
  [ -z "${value}" ] || refuse "gcloud ${GCLOUD_IMPERSONATION_PROPERTY} is '${value}'; the run goes as ${RUNNER_IDENTITY} with no impersonation"
  for property in ${GCLOUD_TOKEN_OVERRIDES}; do
    value="$(gcloud config get "${property}" 2>/dev/null || true)"
    [ -z "${value}" ] || refuse "gcloud ${property} is set; the run goes as ${RUNNER_IDENTITY}'s own credential"
  done
  gcloud storage buckets describe "gs://${SHADOW_BUCKET}" --format='value(name)' >/dev/null 2>&1 ||
    refuse "gs://${SHADOW_BUCKET} does not exist or ${RUNNER_IDENTITY} cannot read it"
}

# ─── The environment the eval's scripts read ─────────────────────────────────

export_env() {
  local var
  RUN_DIR="${OUT_DIR}"
  for var in ${PROW_VARS_TO_UNSET}; do unset "${var}"; done
  export EVAL_SEEDED_ONLY_CASE="${CASE_ID}"
  export EVAL_REPLAY_SHADOW="true"
  export EVAL_REPLAY_SHADOW_JOB_KIND="${REPLAY_SHADOW_JOB_KIND}"
  export EVAL_REPLAY_RECORD="${RECORD_OFF}"
  export EVAL_REPLAY_SHADOW_BUCKET="${SHADOW_BUCKET}"
  export EVAL_REPETITIONS="${REPETITIONS}"
  export EVAL_TASK_PARALLELISM="${TASK_PARALLELISM}"
  export BUILD_ID
  export ARTIFACTS="${RUN_DIR}/${ARTIFACTS_SUBDIR}"
  export EVAL_LOG_DIR="${RUN_DIR}/${EVAL_LOGS_SUBDIR}"
  export TMPDIR="${RUN_DIR}/${TMP_SUBDIR}"
  export EVAL_GITHUB_APP_ID="${EVAL_GITHUB_APP_ID_VALUE}"
  export REQUIRE_CACHE="true"
  export EVAL_LEDGER_APP_KEY_FILES="${LEDGER_KEY_PATHS}"
  export EVAL_LEDGER_APP_KEY_FILE="${LEDGER_KEY_PATHS%% *}"
  if [ "${DRY_RUN}" = "true" ]; then
    export PROJECT_ID="${POOL_PROJECT} (once leased)"
    echo "[dry-run] environment for hack/ci-*.sh (unset: ${PROW_VARS_TO_UNSET})"
    for var in EVAL_SEEDED_ONLY_CASE EVAL_REPLAY_SHADOW EVAL_REPLAY_SHADOW_JOB_KIND EVAL_REPLAY_RECORD \
      EVAL_REPLAY_SHADOW_BUCKET EVAL_REPETITIONS EVAL_TASK_PARALLELISM BUILD_ID PROJECT_ID ARTIFACTS EVAL_LOG_DIR \
      TMPDIR EVAL_GITHUB_APP_ID REQUIRE_CACHE EVAL_LEDGER_APP_KEY_FILE EVAL_LEDGER_APP_KEY_FILES; do
      printf '    %s=%s\n' "${var}" "${!var}"
    done
    printf '    %s\n' "GEMINI_API_KEY=<contents of ${GEMINI_KEY_PATH}, not read>" \
      "BENCH_GITHUB_TOKEN=<contents of ${BENCH_GITHUB_TOKEN_PATH}, not read>" \
      "MODEL_PROVIDER=<contents of ${MODEL_PROVIDER_PATH}>" \
      "MODEL_DEFAULT_NAME=<contents of ${MODEL_NAME_PATH}>" "AGENT_MODEL_OVERRIDE=\${MODEL_DEFAULT_NAME}"
    return 0
  fi
  mkdir -p "${ARTIFACTS}" "${EVAL_LOG_DIR}" "${TMPDIR}" "${RUN_DIR}/${LOGS_SUBDIR}" "${RUN_DIR}/${SHADOW_SUBDIR}"
  GEMINI_API_KEY="$(cat "${GEMINI_KEY_PATH}")"
  BENCH_GITHUB_TOKEN="$(cat "${BENCH_GITHUB_TOKEN_PATH}")"
  MODEL_PROVIDER="$(tr -d '[:space:]' <"${MODEL_PROVIDER_PATH}")"
  MODEL_DEFAULT_NAME="$(tr -d '[:space:]' <"${MODEL_NAME_PATH}")"
  [ -n "${MODEL_PROVIDER}" ] && [ -n "${MODEL_DEFAULT_NAME}" ] || die "the eval-model mounts are empty"
  export GEMINI_API_KEY BENCH_GITHUB_TOKEN MODEL_PROVIDER MODEL_DEFAULT_NAME
  export AGENT_MODEL_OVERRIDE="${MODEL_DEFAULT_NAME}"
}

print_touch_list() {
  cat <<EOF
[dry-run] what the run touches
    GCP projects: the leased ${BOSKOS_RESOURCE_TYPE} project ${POOL_PROJECT}; the scratch bucket's project
    Boskos: ${BOSKOS_SERVER}, ${POOL_PROJECT} (type ${BOSKOS_RESOURCE_TYPE}), owner ${BOSKOS_OWNER}, ${BOSKOS_STATE_FREE} -> ${BOSKOS_STATE_BUSY} -> ${BOSKOS_STATE_FREE}
    Buckets:
      gs://${SHADOW_BUCKET}/${SHADOW_ROOT}/${REPLAY_SHADOW_JOB_KIND}/<day>/${BUILD_ID}/  written (proxy lines, scrubbed request text), then read back, as ${RUNNER_IDENTITY}
      gs://${POOL_PROJECT}_cloudbuild  written (gcloud builds submit source), as ${RUNNER_IDENTITY}
      no replay cache bucket is read or written (shadow mode, EVAL_REPLAY_RECORD=false)
    Artifact Registry: ${AR_HOST}/${POOL_PROJECT}/${AR_REPOSITORY} (agent with the seed, replay-proxy-shadow, operator, ...), written as ${RUNNER_IDENTITY}
    Clusters (in the leased project, ${REGION}):
      ${HOST_CLUSTER_NAME} (context gke_${POOL_PROJECT}_${REGION}_${HOST_CLUSTER_NAME}): helm install, namespace ${AGENT_NAMESPACE}
      ${CASE_ID} uses the noop deployer: no task cluster
    GitHub: the leased project's *-infra repository (ledger issue, via the in-cluster minter, App ${EVAL_GITHUB_APP_ID_VALUE})
    Model: the eval-model Secret's nightly pair (LiteLLM in the leased project); judge via GEMINI_API_KEY
    Local: ${OUT_DIR} (artifacts, eval logs, the proxy's lines and scrubbed request text)
EOF
}

# ─── 1. Lease ────────────────────────────────────────────────────────────────

cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if [ "${DRY_RUN}" = "true" ]; then
    exit "${rc}"
  fi
  [ -z "${TEARDOWN_SENTINEL}" ] || touch "${TEARDOWN_SENTINEL}"
  pkill -P "${HEARTBEAT_PID:-0}" 2>/dev/null || true
  kill "${HEARTBEAT_PID:-}" 2>/dev/null || true
  pkill -P "${STEP_PID:-0}" 2>/dev/null || true
  kill "${STEP_PID:-}" 2>/dev/null || true
  write_run_meta || true
  if [ -n "${LEASED_PROJECT}" ]; then
    log "Restore: hack/ci-teardown.sh on ${LEASED_PROJECT} (as ${RUNNER_IDENTITY})"
    (cd "${REPO_ROOT}" && ./hack/ci-teardown.sh) || true
    log "Releasing Boskos project ${LEASED_PROJECT} (owner ${BOSKOS_OWNER})"
    boskosctl --server-url="${BOSKOS_SERVER}" --owner-name="${BOSKOS_OWNER}" \
      release --name="${LEASED_PROJECT}" --target-state="${BOSKOS_STATE_FREE}" || true
  fi
  exit "${rc}"
}

# One /acquirebystate call for POOL_PROJECT through hack/boskos_pool.py: prints
# the name when it moved free -> busy under BOSKOS_OWNER, nothing when it is
# not free; fails when Boskos cannot be reached or answers otherwise.
acquire_named_once() {
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
import boskos_pool
print(boskos_pool.acquire(sys.argv[2], sys.argv[3], sys.argv[4], name=sys.argv[5]) or "")
' "${REPO_ROOT}/${BOSKOS_POOL_MODULE_DIR}" "${BOSKOS_SERVER}" "${BOSKOS_OWNER}" "${BOSKOS_STATE_BUSY}" "${POOL_PROJECT}"
}

acquire_lease() {
  local boskos=(boskosctl --server-url="${BOSKOS_SERVER}" --owner-name="${BOSKOS_OWNER}")
  local who="runner pod on the build cluster (Boskos has no IAM: owner ${BOSKOS_OWNER}, in-cluster network)"
  local try name=""
  if [ "${DRY_RUN}" = "true" ]; then
    step "${who}" "lease ${POOL_PROJECT} by name (Boskos /acquirebystate, ${BOSKOS_STATE_FREE} -> ${BOSKOS_STATE_BUSY}); while it is busy, ask again every ${BOSKOS_NAMED_POLL_SECONDS}s, at most ${BOSKOS_NAMED_POLL_TRIES} times; no other project is taken" \
      python3 -c 'boskos_pool.acquire(...)' "${REPO_ROOT}/${BOSKOS_POOL_MODULE_DIR}" "${BOSKOS_SERVER}" "${BOSKOS_OWNER}" "${BOSKOS_STATE_BUSY}" "${POOL_PROJECT}"
    step "${who}" "heartbeat the lease in the background; any exit before teardown aborts the run (lease lost => invalid)" \
      "${boskos[@]}" heartbeat --resource "{\"name\":\"${POOL_PROJECT}\",\"type\":\"${BOSKOS_RESOURCE_TYPE}\",\"state\":\"${BOSKOS_STATE_BUSY}\",\"owner\":\"${BOSKOS_OWNER}\"}" \
      --period="${BOSKOS_HEARTBEAT_PERIOD}" --retries="${BOSKOS_HEARTBEAT_RETRIES}" --timeout="${BOSKOS_HEARTBEAT_TIMEOUT}"
    echo "[dry-run] then export BOSKOS_HOST=${BOSKOS_SERVER} BOSKOS_RESOURCE_NAME=${POOL_PROJECT} BOSKOS_OWNER_NAME=${BOSKOS_OWNER}"
    step "${who}" "release on every exit path (EXIT/INT/TERM trap, after restore)" \
      "${boskos[@]}" release --name="${POOL_PROJECT}" --target-state="${BOSKOS_STATE_FREE}"
    return 0
  fi
  log "Leasing ${POOL_PROJECT} (${BOSKOS_RESOURCE_TYPE}) from ${BOSKOS_SERVER} (owner ${BOSKOS_OWNER})"
  for ((try = 1; try <= BOSKOS_NAMED_POLL_TRIES; try++)); do
    name="$(acquire_named_once)" || die "Boskos refused or could not be reached leasing ${POOL_PROJECT}; nothing was leased"
    [ -z "${name}" ] || break
    [ "${try}" -lt "${BOSKOS_NAMED_POLL_TRIES}" ] || break
    log "${POOL_PROJECT} is not free (try ${try}/${BOSKOS_NAMED_POLL_TRIES}); asking again in ${BOSKOS_NAMED_POLL_SECONDS}s"
    sleep "${BOSKOS_NAMED_POLL_SECONDS}"
  done
  [ "${name}" = "${POOL_PROJECT}" ] ||
    die "${POOL_PROJECT} was not free after ${BOSKOS_NAMED_POLL_TRIES} tries ${BOSKOS_NAMED_POLL_SECONDS}s apart; nothing was leased"
  LEASED_PROJECT="${name}"
  RESOURCE="$(jq -cn --arg name "${LEASED_PROJECT}" --arg type "${BOSKOS_RESOURCE_TYPE}" --arg state "${BOSKOS_STATE_BUSY}" \
    --arg owner "${BOSKOS_OWNER}" '{name: $name, type: $type, state: $state, owner: $owner}')"
  export PROJECT_ID="${LEASED_PROJECT}"
  # Off Prow the ci scripts derive no owner (no JOB_NAME); their heartbeat
  # daemons and ci-teardown.sh's lease check read these instead.
  export BOSKOS_HOST="${BOSKOS_SERVER}" BOSKOS_RESOURCE_NAME="${LEASED_PROJECT}" BOSKOS_OWNER_NAME="${BOSKOS_OWNER}"
  log "Leased ${PROJECT_ID}"
  TEARDOWN_SENTINEL="$(mktemp -d)/teardown-begun"
  local lost="${RUN_DIR}/${LEASE_LOST_NAME}"
  ( "${boskos[@]}" heartbeat --resource "${RESOURCE}" --period="${BOSKOS_HEARTBEAT_PERIOD}" \
      --retries="${BOSKOS_HEARTBEAT_RETRIES}" --timeout="${BOSKOS_HEARTBEAT_TIMEOUT}" || true
    if [ ! -e "${TEARDOWN_SENTINEL}" ]; then
      touch "${lost}"
      kill -TERM $$
    fi ) &
  HEARTBEAT_PID=$!
}

# ─── 2-4. Deploy, the live arm, collect ──────────────────────────────────────

# Every pod in the namespace with its owner's kind, so the grader can exempt
# Job-owned pods (pass-criteria-b.md, Validity 1).
snapshot_pods() {
  local out="$1" context="gke_${PROJECT_ID}_${REGION}_${HOST_CLUSTER_NAME}"
  if [ "${DRY_RUN}" = "true" ]; then
    step "${RUNNER_IDENTITY}" "snapshot ${AGENT_NAMESPACE} pods (owner kind, uid, restarts, images) to ${out}: read-only" \
      kubectl --context "${context}" --request-timeout="${KUBECTL_TIMEOUT}" -n "${AGENT_NAMESPACE}" get pods -o json
    return 0
  fi
  kubectl --context "${context}" --request-timeout="${KUBECTL_TIMEOUT}" -n "${AGENT_NAMESPACE}" get pods -o json |
    python3 -c '
import json, sys
pods = json.load(sys.stdin).get("items", [])
def statuses(p):
    return (p.get("status") or {}).get("containerStatuses") or []
out = [{"name": p["metadata"]["name"], "uid": p["metadata"].get("uid"),
        "owner_kind": ((p["metadata"].get("ownerReferences") or [{}])[0]).get("kind", ""),
        "owner_name": ((p["metadata"].get("ownerReferences") or [{}])[0]).get("name", ""),
        "restarts": sum(c.get("restartCount", 0) for c in statuses(p)),
        "images": sorted(c.get("imageID") or c.get("image", "") for c in statuses(p))}
       for p in pods]
json.dump(out, sys.stdout, indent=1)' >"${out}"
}

# The proxy's installed mode: empty REPLAY_MODE is shadow (the chart renders it only for record and replay).
read_proxy_mode() {
  local context="gke_${PROJECT_ID}_${REGION}_${HOST_CLUSTER_NAME}"
  local jsonpath="{.spec.template.spec.containers[?(@.name==\"${REPLAY_SHADOW_CONTAINER}\")].env[?(@.name==\"${REPLAY_MODE_VAR}\")].value}"
  if [ "${DRY_RUN}" = "true" ]; then
    step "${RUNNER_IDENTITY}" "read the proxy's ${REPLAY_MODE_VAR} (empty is shadow): read-only" \
      kubectl --context "${context}" -n "${AGENT_NAMESPACE}" get deployment "${REPLAY_SHADOW_DEPLOYMENT}" -o "jsonpath=${jsonpath}"
    return 0
  fi
  if PROXY_MODE="$(kubectl --context "${context}" --request-timeout="${KUBECTL_TIMEOUT}" -n "${AGENT_NAMESPACE}" \
    get deployment "${REPLAY_SHADOW_DEPLOYMENT}" -o "jsonpath=${jsonpath}" 2>/dev/null)"; then
    PROXY_MODE="${PROXY_MODE:-shadow}"
  else
    PROXY_MODE="(unreadable)"
  fi
  log "Proxy mode: ${PROXY_MODE}"
  assert_live_arm
}

# The live arm's proxy must neither serve nor record: shadow mode, and
# EVAL_REPLAY_RECORD unset or false. Checked after the deploy and again just
# before the arm.
assert_live_arm() {
  case "${EVAL_REPLAY_RECORD:-${RECORD_OFF}}" in
  "${RECORD_OFF}") ;;
  *) die "EVAL_REPLAY_RECORD is '${EVAL_REPLAY_RECORD}'; the live arm's proxy must not record" ;;
  esac
  [ "${DRY_RUN}" = "true" ] && return 0
  [ "${PROXY_MODE}" = "${SHADOW_MODE}" ] ||
    die "the proxy is installed in mode '${PROXY_MODE}', not ${SHADOW_MODE}; the live arm neither serves nor records"
}

deploy() {
  local who="${RUNNER_IDENTITY} on the leased project"
  if [ "${DRY_RUN}" = "true" ]; then
    step "${who}" "clear leftovers of an earlier run (hack/ci-teardown.sh)" ./hack/ci-teardown.sh
    step "${who}" "check the host cluster answers (hack/ci-connection-test.sh)" ./hack/ci-connection-test.sh
    step "${who}" "build the images from this checkout with Cloud Build (agent with the seed, replay proxy) and install next mode with litellm.replayShadow on, job.kind=${REPLAY_SHADOW_JOB_KIND}, mode shadow (hack/ci-deploy.sh)" ./hack/ci-deploy.sh
    return 0
  fi
  cd "${REPO_ROOT}"
  run_step ./hack/ci-teardown.sh || true
  run_step ./hack/ci-connection-test.sh
  run_step ./hack/ci-deploy.sh
}

run_arm() {
  local who="${RUNNER_IDENTITY} (bench as the eval's GitHub Apps)"
  local log_file="${RUN_DIR}/${LOGS_SUBDIR}/${EVAL_LOG_NAME}"
  if [ "${DRY_RUN}" = "true" ]; then
    step "${who}" "the live arm: ${REPETITIONS}x ${CASE_ID} at parallelism ${TASK_PARALLELISM}, proxy in shadow mode, collector uploading to the scratch bucket. Output tee'd to ${log_file}" \
      ./hack/ci-eval-pr.sh
    return 0
  fi
  assert_live_arm
  EVAL_STARTED_EPOCH="$(date -u +%s)"
  log "Live arm: hack/ci-eval-pr.sh, ${REPETITIONS}x ${CASE_ID} (log: ${log_file})"
  set +e
  run_step run_logged "${log_file}" ./hack/ci-eval-pr.sh
  EVAL_RC=$?
  set -e
  EVAL_ENDED_EPOCH="$(date -u +%s)"
  log "hack/ci-eval-pr.sh exited ${EVAL_RC}; grading decides validity, so the run goes on to collect"
}

# Deletes (not archives) the pilot's cards and their task_runs, so nothing of
# the pilot reaches stage 2's digests. The harness has no hook for the agent's
# memory or the a2a KV store; the teardown that follows removes the install.
cleanup_board() {
  local context="gke_${PROJECT_ID}_${REGION}_${HOST_CLUSTER_NAME}" floor
  local inpod="PY=${HERMES_PYTHON}; [ -x \"\$PY\" ] || PY=${FALLBACK_PYTHON}; exec \"\$PY\" -c \"\$0\" \"\$@\""
  if [ "${DRY_RUN}" = "true" ]; then
    step "${RUNNER_IDENTITY}" "delete the pilot's cards (created since the arm's start - ${CLEANUP_FLOOR_SLACK_SECONDS}s), their task_runs and dependent rows, attachments and logs from ${AGENT_DATA_ROOT}/kanban.db; write ${CLEANUP_NAME}" \
      kubectl --context "${context}" -n "${AGENT_NAMESPACE}" exec "svc/${AGENT_SERVICE}" -c "${AGENT_CONTAINER}" -- \
      sh -c "${inpod}" '<cleanup script>' "${AGENT_DATA_ROOT}" '<floor>'
    return 0
  fi
  [ -n "${EVAL_STARTED_EPOCH}" ] || return 0
  floor=$((EVAL_STARTED_EPOCH - CLEANUP_FLOOR_SLACK_SECONDS))
  log "Cleanup: deleting the pilot's cards and task_runs (cards created since ${floor})"
  if kubectl --context "${context}" --request-timeout="${CLEANUP_TIMEOUT}" -n "${AGENT_NAMESPACE}" \
    exec "svc/${AGENT_SERVICE}" -c "${AGENT_CONTAINER}" -- \
    sh -c "${inpod}" "${CLEANUP_SCRIPT}" "${AGENT_DATA_ROOT}" "${floor}" >"${RUN_DIR}/${CLEANUP_NAME}"; then
    log "Cleanup: $(cat "${RUN_DIR}/${CLEANUP_NAME}")"
  else
    echo "WARNING: the board cleanup failed; the teardown still removes the install (${RUN_DIR}/${CLEANUP_NAME})" >&2
  fi
}

write_run_meta() {
  [ -n "${RUN_DIR:-}" ] && [ -d "${RUN_DIR}" ] || return 0
  local lost="false"
  [ ! -e "${RUN_DIR}/${LEASE_LOST_NAME}" ] || lost="true"
  python3 -c '
import json, sys
keys = ["build_id", "project_id", "base_commit", "head", "runner_identity", "shadow_bucket", "case_id",
        "eval_started_epoch", "eval_ended_epoch", "eval_rc", "pods_before", "pods_after", "proxy_mode",
        "criteria_sha256", "shadow_dir"]
meta = dict(zip(keys, sys.argv[1:16]))
meta["repetitions"] = int(sys.argv[16])
meta["parallelism"] = int(sys.argv[17])
meta["seed_present"] = sys.argv[18] == "true"
meta["lease_lost"] = sys.argv[19] == "true"
meta["record_off"] = sys.argv[21] in ("", "false")
meta["cleanup"] = sys.argv[22]
json.dump(meta, open(sys.argv[20], "w"), indent=1, sort_keys=True)
' "${BUILD_ID}" "${LEASED_PROJECT}" "${BASE_COMMIT}" "$(git -C "${REPO_ROOT}" rev-parse HEAD)" \
    "${RUNNER_IDENTITY}" "${SHADOW_BUCKET}" "${CASE_ID}" "${EVAL_STARTED_EPOCH}" "${EVAL_ENDED_EPOCH}" "${EVAL_RC}" \
    "${PODS_BEFORE_NAME}" "${PODS_AFTER_NAME}" "${PROXY_MODE}" "${CRITERIA_SHA256}" "${SHADOW_SUBDIR}" \
    "${REPETITIONS}" "${TASK_PARALLELISM}" "${SEED_PRESENT}" "${lost}" "${RUN_DIR}/${RUN_META_NAME}" \
    "${EVAL_REPLAY_RECORD:-}" "${CLEANUP_NAME}"
}

# The collector's lines and scrubbed request text for this build, into shadow/.
collect() {
  local prefix="gs://${SHADOW_BUCKET}/${SHADOW_ROOT}/${REPLAY_SHADOW_JOB_KIND}/*/${BUILD_ID}/*"
  if [ "${DRY_RUN}" = "true" ]; then
    step "${RUNNER_IDENTITY}" "download the proxy's lines (logs/) and scrubbed request text (store/): read-only" \
      gcloud storage cp -r "${prefix}" "${OUT_DIR}/${SHADOW_SUBDIR}/"
    step "local shell" "write ${OUT_DIR}/${RUN_META_NAME} (build, project, commit, identities, proxy mode, lease, pod snapshots)" true
    return 0
  fi
  write_run_meta
  gcloud storage cp -r "${prefix}" "${RUN_DIR}/${SHADOW_SUBDIR}/" ||
    echo "WARNING: nothing at ${prefix}; the digest check cannot run and the seed check is undetermined" >&2
}

grade() {
  if [ "${DRY_RUN}" = "true" ]; then
    step "local shell" "grade stage 1 (stage1.json, stage1.txt, stamped stage: pilot; prints go, stop, undetermined or invalid)" \
      python3 "${SCRIPT_DIR}/grade_test_b_stage1.py" --run-dir "${OUT_DIR}"
    return 0
  fi
  python3 "${SCRIPT_DIR}/grade_test_b_stage1.py" --run-dir "${RUN_DIR}" || true
}

main() {
  parse_args "$@"
  cd "${REPO_ROOT}"
  if [ "${DRY_RUN}" = "true" ]; then
    echo "#5216 test B stage 1, DRY RUN: nothing is leased, built, deployed, written or read from GCP."
    echo "Build ${BUILD_ID}; runner ${RUNNER_IDENTITY}; scratch bucket ${SHADOW_BUCKET}; project ${POOL_PROJECT}"
  fi
  preflight_local
  if [ "${#REFUSALS[@]}" -gt 0 ] && [ "${DRY_RUN}" != "true" ]; then
    die "${#REFUSALS[@]} preflight check(s) failed; nothing was leased"
  fi
  preflight_cloud
  if [ "${#REFUSALS[@]}" -gt 0 ] && [ "${DRY_RUN}" != "true" ]; then
    die "${#REFUSALS[@]} preflight check(s) failed; nothing was leased"
  fi
  export_env
  [ "${DRY_RUN}" != "true" ] || print_touch_list
  trap cleanup EXIT INT TERM
  acquire_lease
  deploy
  read_proxy_mode
  snapshot_pods "${OUT_DIR}/${PODS_BEFORE_NAME}"
  run_arm
  snapshot_pods "${OUT_DIR}/${PODS_AFTER_NAME}"
  cleanup_board
  collect
  grade
  if [ "${DRY_RUN}" = "true" ]; then
    step "${RUNNER_IDENTITY} on the leased project" "restore on exit: hack/ci-teardown.sh, then release the lease" ./hack/ci-teardown.sh
    if [ "${#REFUSALS[@]}" -gt 0 ]; then
      echo "DRY RUN: a real run with these inputs would be REFUSED (${#REFUSALS[@]}):"
      printf '  - %s\n' "${REFUSALS[@]}"
      exit "${EXIT_REFUSED}"
    fi
    echo "DRY RUN: a real run with these inputs would pass preflight."
  fi
}

main "$@"
