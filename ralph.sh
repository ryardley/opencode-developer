#!/usr/bin/env bash
# ralph.sh: work through tk tickets one at a time.
#
# For each ready (non-epic) ticket it:
#   1. `tk start <id>`
#   2. `opencode run` (implementer)  ->  fresh session
#   3. `opencode run` (verifier)     ->  fresh session, must end VERDICT: PASS
#   4. on pass: `tk close <id>` and `git commit -m "feat: <title>"`
#
# On FAIL it retries up to RALPH_MAX_ATTEMPTS, feeding the verifier's reason
# into the next implementer run. When attempts are exhausted it runs a
# diagnosis pass over the final failure log, saves it to
# .ralph/logs/<ticket>-diagnosis.md, leaves the ticket `in_progress`, and
# aborts the run. A later run of the same ticket feeds that diagnosis into
# its first implementer attempt.
#
# Run this inside the devenv shell (needs `tk` and `opencode` on PATH).
set -euo pipefail

ROOT="$(git rev-parse --show-toplevel)"
cd "$ROOT"

TIMEOUT=1800 # 30 minutes per opencode call (hard-coded)

usage() {
  cat <<'EOF'
usage: ralph.sh [--dry-run] [ticket-id]

Ralph loop over tk tickets. Without a ticket-id it processes `tk ready`
(non-epic) tickets one at a time; with a ticket-id it processes just that one
(it must exist, not be closed or an epic, and have its deps closed).

For each ticket:
  tk start <id>
  opencode run  # implement
  opencode run  # verify (must end "VERDICT: PASS")
  tk close <id> && git commit -m "feat: <title>"

On exhausted attempts:
  opencode run  # diagnose the final failure, saved to .ralph/logs/<id>-diagnosis.md

Env:
  RALPH_MAX_ATTEMPTS   implement+verify attempts per ticket (default 3)
  RALPH_MAX_ITERATIONS total tickets processed before stopping (default 100)
  RALPH_MODEL          model for opencode run (default: opencode default)
  RALPH_AGENT          agent for opencode run (default: opencode default)

Logs: .ralph/logs/<ticket>-<attempt>-<implement|verify>.log
      .ralph/logs/<ticket>-diagnosis.{log,md}
      .ralph/run-<timestamp>.log
EOF
}

die() { echo "error: $*" >&2; exit 1; }

# Bundled opencode skills, shipped in ralph's own store path
# ($out/share/<name>/SKILL.md). Kept in the target repo's
# `.opencode/skills/` so opencode (sandboxed or interactive) discovers them.
SKILLS_DIR="$(dirname "$(readlink -f "$0")")/../share"

sync_skill() {
  local name="$1"
  local src="$SKILLS_DIR/$name/SKILL.md"
  local dst="$ROOT/.opencode/skills/$name/SKILL.md"
  if [[ ! -f "$src" ]]; then
    echo "warning: bundled $name skill not found ($src); skipping install" >&2
    return 0
  fi
  mkdir -p "$(dirname "$dst")"
  if [[ -f "$dst" ]] && cmp -s "$src" "$dst"; then
    return 0
  fi
  # The store source is read-only; recreate with a writable mode so the
  # installed skill stays editable and idempotent overwrites succeed.
  rm -f "$dst"
  install -m 0644 "$src" "$dst"
  # Force-add (in case `.opencode/` is gitignored) and commit only if the
  # working tree actually changed, keeping the tree clean for the ticket loop.
  git add -f "$dst"
  if ! git diff --cached --quiet -- "$dst"; then
    git commit -q -m "chore: sync $name skill"
  fi
}

sync_skills() {
  local name
  for name in tk-tickets podman; do
    sync_skill "$name"
  done
}

ONLY=""
DRY_RUN=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option: $1 (see --help)" ;;
    *) ONLY="$1"; shift ;;
  esac
done

MAX_ATTEMPTS="${RALPH_MAX_ATTEMPTS:-3}"
MAX_ITERATIONS="${RALPH_MAX_ITERATIONS:-100}"
if ! [[ "$MAX_ATTEMPTS" =~ ^[0-9]+$ ]] || (( MAX_ATTEMPTS < 1 )); then
  die "RALPH_MAX_ATTEMPTS must be an integer >= 1"
fi
if ! [[ "$MAX_ITERATIONS" =~ ^[0-9]+$ ]] || (( MAX_ITERATIONS < 1 )); then
  die "RALPH_MAX_ITERATIONS must be an integer >= 1"
fi

for tool in tk opencode git timeout; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool not found on PATH: $tool"
done

export NO_COLOR=1

if (( ! DRY_RUN )); then
  if [[ -n "$(git status --porcelain)" ]]; then
    echo "error: working tree is dirty; commit or stash changes first" >&2
    git status --short >&2
    exit 1
  fi
  sync_skills
fi

LOGDIR="$ROOT/.ralph/logs"
mkdir -p "$LOGDIR"
RUNLOG="$ROOT/.ralph/run-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$RUNLOG") 2>&1

ticket_type()   { tk show "$1" | sed -n 's/^type: *//p' | head -1; }
ticket_status() { tk show "$1" | sed -n 's/^status: *//p' | head -1; }
ticket_title()  { tk show "$1" | sed -n 's/^# //p' | head -1; }

next_ready() {
  local line id
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    id="${line%% *}"
    if [[ "$(ticket_type "$id")" != "epic" ]]; then
      echo "$id"
      return 0
    fi
  done < <(tk ready)
  return 1
}

last_verdict() {
  local log="$1" line
  line=$(grep -E 'VERDICT: (PASS|FAIL)' "$log" 2>/dev/null | tail -1)
  if [[ "$line" == *"VERDICT: PASS"* ]]; then echo "PASS"; else echo "FAIL"; fi
}

verdict_reason() {
  local log="$1" line
  line=$(grep -E 'VERDICT: FAIL' "$log" 2>/dev/null | tail -1)
  if [[ -n "$line" ]]; then
    echo "$line"
    sed -n '/VERDICT: FAIL/,$p' "$log" | tail -30
  else
    tail -30 "$log"
  fi
}

diagnosis_reason() {
  local dlog="$1" flog="$2" line
  line=$(grep -E 'DIAGNOSIS:' "$dlog" 2>/dev/null | tail -1)
  if [[ -n "$line" ]]; then
    echo "$line"
    sed -n '/DIAGNOSIS:/,$p' "$dlog" 2>/dev/null | tail -20
  else
    verdict_reason "$flog"
  fi
  return 0
}

run_opencode() {
  local role="$1" prompt="$2" log="$3" id="$4" attempt="$5"
  local args=(run --auto)
  [[ -n "${RALPH_MODEL:-}" ]] && args+=(--model "$RALPH_MODEL")
  [[ -n "${RALPH_AGENT:-}" ]] && args+=(--agent "$RALPH_AGENT")
  args+=(--title "ralph: $id-$attempt-$role")
  timeout "$TIMEOUT" opencode "${args[@]}" "$prompt" 2>&1 | tee "$log"
  return "${PIPESTATUS[0]}"
}

run_diagnose() {
  local id="$1" title="$2" role="$3" failed_log="$4" attempt="$5"
  local dlog="$LOGDIR/$id-diagnosis.log" dprompt rc
  echo "  [$id] diagnosing $role failure (log: $dlog)" >&2
  dprompt=$(diagnose_prompt "$id" "$title" "$role" "$failed_log")
  set +e
  run_opencode diagnose "$dprompt" "$dlog" "$id" "$attempt" >&2
  rc=$?
  set -e
  if (( rc != 0 )); then
    echo "  [$id] diagnose run exited non-zero/timeout (rc=$rc); falling back to log tail" >&2
  fi
  diagnosis_reason "$dlog" "$failed_log"
}

implementer_prompt() {
  local id="$1" title="$2" attempt="$3" reason="$4" prior_diagnosis="$5"
  cat <<EOF
You are implementing tk ticket $id: $title in this repository.

Steps:
1. Read **/AGENTS.md for orientation if it exists.
2. Run \`tk show $id\` (or read .tickets/$id.md) for the full ticket: Description, Design, Acceptance Criteria, References.
3. Implement per the Design to satisfy every item in the Acceptance Criteria.
4. Run the relevant build/tests (e.g. cargo test, yarn test, bean-check) to confirm your work.
5. Update specs/docs only where the ticket explicitly requires it.
6. Do NOT run tk status commands (start/close/status) and do NOT git commit. The orchestrator handles those.
7. Work only inside the repository root: $ROOT

Diagnosis from a previous ralph run (if any):
$([ "$attempt" -eq 1 ] && printf '%s' "${prior_diagnosis:-none}" || printf 'none')

Verifier feedback from the last attempt:
$([ "$attempt" -gt 1 ] && printf '%s' "$reason" || printf 'none (first attempt)')
EOF
}

verifier_prompt() {
  local id="$1" title="$2"
  cat <<EOF
Independently verify that tk ticket $id: $title is complete in this repository.

Steps:
1. Read **/AGENTS.md for orientation if it exists.
2. Run \`tk show $id\` to read its Acceptance Criteria.
3. Inspect the working tree / git diff and the relevant code; check each acceptance criterion.
4. Run the relevant build/tests named in the ticket.
5. Do NOT modify any files, do NOT run tk status commands, do NOT git commit.
6. End your final message with exactly one line:
   "VERDICT: PASS" if all acceptance criteria are met, otherwise
   "VERDICT: FAIL: <reason>".
EOF
}

diagnose_prompt() {
  local id="$1" title="$2" role="$3" log="$4"
  cat <<EOF
A ralph stage failed for tk ticket $id: $title.

Failed stage: $role
Full output log: $log

Steps:
1. Read the log file above (it may be long; read the tail and search for errors).
2. Read **/AGENTS.md and run \`tk show $id\` for context if useful.
3. Work out the root cause: what failed, the key error lines, and a concrete next step.
4. Do NOT modify any files, do NOT run tk status commands, do NOT git commit.
5. End your final message with exactly one line:
   "DIAGNOSIS: <concise root cause and concrete next step>"
EOF
}

process_ticket() {
  local id="$1" attempt rc iprompt vprompt ilog vlog verdict reason pass
  local title prior_diagnosis diagnosis_file last_role last_log
  title=$(ticket_title "$id")
  diagnosis_file="$LOGDIR/$id-diagnosis.md"

  if (( DRY_RUN )); then
    echo "  (dry-run) would: tk start $id; opencode implement; opencode verify; tk close; git commit -m \"feat: $title\""
    return 0
  fi

  echo "== start $id ($title)"
  tk start "$id" >/dev/null

  prior_diagnosis=""
  if [[ -f "$diagnosis_file" ]]; then
    prior_diagnosis=$(cat "$diagnosis_file")
    echo "  [$id] using diagnosis from a previous failure ($diagnosis_file)"
  fi

  pass=0
  reason=""
  last_role=""
  last_log=""
  for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
    ilog="$LOGDIR/$id-$attempt-implement.log"
    vlog="$LOGDIR/$id-$attempt-verify.log"

    echo "  [$id] attempt $attempt/$MAX_ATTEMPTS: implement (log: $ilog)"
    iprompt=$(implementer_prompt "$id" "$title" "$attempt" "$reason" "$prior_diagnosis")
    set +e
    run_opencode implement "$iprompt" "$ilog" "$id" "$attempt"
    rc=$?
    set -e
    if (( rc != 0 )); then
      echo "  [$id] implementer exited non-zero/timeout (rc=$rc); see $ilog"
      reason="implementer process exited non-zero (rc=$rc) or timed out; see $ilog"
      last_role="implement"
      last_log="$ilog"
      continue
    fi

    echo "  [$id] attempt $attempt/$MAX_ATTEMPTS: verify (log: $vlog)"
    vprompt=$(verifier_prompt "$id" "$title")
    set +e
    run_opencode verify "$vprompt" "$vlog" "$id" "$attempt"
    rc=$?
    set -e
    if (( rc != 0 )); then
      echo "  [$id] verifier exited non-zero/timeout (rc=$rc); treating as FAIL"
    fi

    verdict=$(last_verdict "$vlog")
    if [[ "$verdict" == "PASS" ]]; then
      pass=1
      break
    fi
    reason=$(verdict_reason "$vlog")
    last_role="verify"
    last_log="$vlog"
    echo "  [$id] verification FAILED: $reason"
  done

  if (( pass )); then
    echo "  [$id] PASS"
    rm -f "$diagnosis_file"
    tk close "$id" >/dev/null
    git add -A
    git commit -q -m "feat: $title"
    echo "  [$id] closed and committed: feat: $title"
    CLOSED_COUNT=$((CLOSED_COUNT + 1))
  else
    echo "  [$id] FAILED after $MAX_ATTEMPTS attempts; left in_progress" >&2
    if [[ -n "$last_log" ]]; then
      reason=$(run_diagnose "$id" "$title" "$last_role" "$last_log" "$MAX_ATTEMPTS")
      printf '%s\n' "$reason" > "$diagnosis_file"
      echo "  [$id] diagnosis: $reason" >&2
    fi
    return 1
  fi
}

# ---- positional ticket validation ----
if [[ -n "$ONLY" ]]; then
  if ! tk show "$ONLY" >/dev/null 2>&1; then
    die "ticket '$ONLY' not found"
  fi
  ONLY=$(tk show "$ONLY" | sed -n 's/^id: *//p' | head -1)
  [[ -n "$ONLY" ]] || die "could not resolve ticket id"
  if [[ "$(ticket_type "$ONLY")" == "epic" ]]; then
    die "$ONLY is an epic; run it via its children instead"
  fi
  if [[ "$(ticket_status "$ONLY")" == "closed" ]]; then
    die "$ONLY is already closed"
  fi
  if ! tk ready | awk '{print $1}' | grep -qx "$ONLY"; then
    die "$ONLY is not ready (deps unresolved); run 'tk show $ONLY' to see blockers"
  fi
fi

# ---- dry-run: just print the plan ----
if (( DRY_RUN )); then
  echo "Dry run. Would process these ready (non-epic) tickets:"
  n=0
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    id="${line%% *}"
    if [[ "$(ticket_type "$id")" != "epic" ]]; then
      if [[ -n "$ONLY" && "$id" != "$ONLY" ]]; then continue; fi
      n=$((n + 1))
      echo "  $n. $id - $(ticket_title "$id")"
    fi
  done < <(tk ready)
  echo "(each: tk start -> opencode implement -> opencode verify -> tk close -> git commit 'feat: <title>')"
  exit 0
fi

# ---- main loop ----
CLOSED_COUNT=0
ITERATIONS=0
ONLY_DONE=0
while :; do
  ITERATIONS=$((ITERATIONS + 1))
  if (( ITERATIONS > MAX_ITERATIONS )); then
    die "exceeded RALPH_MAX_ITERATIONS ($MAX_ITERATIONS)"
  fi

  if [[ -n "$ONLY" ]]; then
    if (( ONLY_DONE )); then break; fi
    id="$ONLY"
    ONLY_DONE=1
  else
    if ! id=$(next_ready); then
      echo "No ready (non-epic) tickets left after $ITERATIONS iteration(s)."
      break
    fi
  fi

  echo "=== [$ITERATIONS] $id - $(ticket_title "$id")"
  if ! process_ticket "$id"; then
    exit 1
  fi
done

# ---- closing summary ----
echo ""
if [[ -z "$ONLY" ]]; then
  blocked=$(tk blocked || true)
  if [[ -n "$blocked" ]]; then
    echo "Closed $CLOSED_COUNT ticket(s). Blocked tickets remain (deps unresolved):"
    echo "$blocked"
    exit 1
  fi
fi
echo "Done. Closed $CLOSED_COUNT ticket(s)."
exit 0
