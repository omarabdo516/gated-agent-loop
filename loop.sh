#!/usr/bin/env bash
# gated-agent-loop — hand-rolled Ralph-technique loop (Option B). See README.md (same dir).
# ── STATUS: v2, 2026-06-27. v1 flags validated 2026-06-26. v2 adds PRD multi-task mode,
#    two-tier memory (durable inject + run log), and a model-escalation ladder. ──
# Executor runs one increment per iteration → deterministic gate → local commit. NEVER pushes.
set -uo pipefail

SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DONE_MARK="LOOP_COMPLETE"
# In -p (non-interactive) mode, anything NOT in this allow-list is auto-DENIED (no prompt to hang on).
ALLOWED='Read,Edit,Write,Bash(git add:*),Bash(git commit:*),Bash(git status:*),Bash(git diff:*),Bash(git log:*),Bash(ls:*),Bash(cat:*),Bash(grep:*),Bash(rg:*),Bash(find:*),Bash(npm run:*),Bash(pnpm:*),Bash(node:*)'
# Explicit deny (defense-in-depth — irreversible ops blocked even if a broad allow would match).
DENY='Bash(git push:*),Bash(git merge:*),Bash(git rebase:*),Bash(git reset:*),Bash(*deploy*),Bash(*migrate*),Bash(npx:*),Bash(pnpm dlx:*),Bash(pnpm exec:*)'
# diff-guard: iterations may not touch these unless GATED_AGENT_LOOP_ALLOW_TESTS=1
PROTECT='(^|/)(tests?/|__tests__/|[^/]+\.(test|spec)\.[jt]sx?$|\.github/|[^/]+\.config\.[jt]s$|\.gated-agent-loop/|\.claude/settings)'
ESCALATE_AFTER="${GATED_AGENT_LOOP_ESCALATE_AFTER:-2}"   # consecutive unproductive iterations before climbing the ladder

usage(){ echo "usage: loop.sh \"<task>\" [max_iters]   (PRD mode: set GATED_AGENT_LOOP_PRD or drop .gated-agent-loop/prd.json — <task> then optional)"; exit 1; }

REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "not in a git repo"; exit 1; }
cd "$REPO"

GATE="${GATED_AGENT_LOOP_GATE:-}"
[ -z "$GATE" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && GATE="$(sed -n 's/^gate:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
[ -z "$GATE" ] && { echo "no gate: set \$GATED_AGENT_LOOP_GATE or add 'gate: <cmd>' to .gated-agent-loop.yml"; exit 1; }

# ── task source: PRD multi-task file, or a single <task> argument ──
PRD="${GATED_AGENT_LOOP_PRD:-}"
[ -z "$PRD" ] && [ -f "$REPO/.gated-agent-loop/prd.json" ] && PRD="$REPO/.gated-agent-loop/prd.json"
TASK="${1:-}"
[ -z "$PRD" ] && [ -z "$TASK" ] && usage

# ── EXECUTOR ladder (model-escalation). Model-agnostic by design — any model CLI works:
#   claude                → portable default floor (works out of the box)
#   claude --model sonnet → a cheap/mid executor
#   claude --model opus   → strongest (usually better spent as the reviewer, below)
#   claude-glm            → optional: a GLM-5.2 wrapper, if you have one [cheapest floor]
# The whole point: the EXECUTOR is any cheap model; a STRONG model reviews behind it.
# Single rung: .gated-agent-loop.yml 'executor:' / $GATED_AGENT_LOOP_EXECUTOR (back-compat).
# Ladder: .gated-agent-loop.yml 'escalation:' / $GATED_AGENT_LOOP_ESCALATION = comma-separated rungs, cheapest first.
# Shared safety flags are appended below regardless of rung.
LADDER="${GATED_AGENT_LOOP_ESCALATION:-}"
[ -z "$LADDER" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && LADDER="$(sed -n 's/^escalation:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
if [ -n "$LADDER" ]; then
  IFS=',' read -ra EXECUTORS <<< "$LADDER"
  for idx in "${!EXECUTORS[@]}"; do
    EXECUTORS[$idx]="$(echo "${EXECUTORS[$idx]}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  done
else
  EXEC1="${GATED_AGENT_LOOP_EXECUTOR:-}"
  [ -z "$EXEC1" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && EXEC1="$(sed -n 's/^executor:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
  [ -z "$EXEC1" ] && EXEC1="claude"
  EXECUTORS=("$EXEC1")
fi
for e in "${EXECUTORS[@]}"; do
  command -v "${e%% *}" >/dev/null || { echo "executor '${e%% *}' not on PATH (see DESIGN §4)"; exit 1; }
done

# ── in-loop adversarial REVIEWER (P1, optional). Absent → old deterministic-only behavior (back-compat).
#   reviewer:         <cmd>  e.g. `claude --model opus` (or $GATED_AGENT_LOOP_REVIEWER)
#   reviewer_retries: <n>    reject→reloop budget per task (default 2; or $GATED_AGENT_LOOP_REVIEWER_RETRIES)
REVIEWER="${GATED_AGENT_LOOP_REVIEWER:-}"
[ -z "$REVIEWER" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && REVIEWER="$(sed -n 's/^reviewer:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
REVIEWER_RETRIES="${GATED_AGENT_LOOP_REVIEWER_RETRIES:-}"
[ -z "$REVIEWER_RETRIES" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && REVIEWER_RETRIES="$(sed -n 's/^reviewer_retries:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
[ -z "$REVIEWER_RETRIES" ] && REVIEWER_RETRIES=2
[ -n "$REVIEWER" ] && { command -v "${REVIEWER%% *}" >/dev/null || { echo "reviewer '${REVIEWER%% *}' not on PATH"; exit 1; }; }

# ── P4 — spec-frozen tests: extend the diff-guard to operator-frozen files (spec-derived tests/contracts
#   the executor must NOT edit). The gate's tests then come from a spec the executor physically can't touch
#   → test-gaming is structurally impossible. `protect: <regex>` in .gated-agent-loop.yml (or $GATED_AGENT_LOOP_PROTECT).
PROTECT_EXTRA="${GATED_AGENT_LOOP_PROTECT:-}"
[ -z "$PROTECT_EXTRA" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && PROTECT_EXTRA="$(sed -n 's/^protect:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
[ -n "$PROTECT_EXTRA" ] && PROTECT="$PROTECT|$PROTECT_EXTRA"

# ── P3 — selective READ-ONLY MCP for the executor: today it runs with NO MCP (--strict-mcp-config alone)
#   and GUESSES library APIs. `executor_mcp: context7.mcp.json` (or $GATED_AGENT_LOOP_EXECUTOR_MCP) hands it ONE
#   read-only reference desk (Context7 docs). All write/dangerous MCP stays off. Reviewer stays no-MCP.
EXEC_MCP="${GATED_AGENT_LOOP_EXECUTOR_MCP:-}"
[ -z "$EXEC_MCP" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && EXEC_MCP="$(sed -n 's/^executor_mcp:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
EXEC_MCP_ARGS=(); EXEC_ALLOWED="$ALLOWED"
if [ -n "$EXEC_MCP" ]; then
  EXEC_MCP_RESOLVED=""
  for cand in "$EXEC_MCP" "$REPO/$EXEC_MCP" "$SKILL/$EXEC_MCP"; do [ -f "$cand" ] && { EXEC_MCP_RESOLVED="$cand"; break; }; done
  [ -z "$EXEC_MCP_RESOLVED" ] && { echo "executor_mcp '$EXEC_MCP' not found (looked in cwd, repo, skill dir)"; exit 1; }
  EXEC_MCP_ARGS=(--mcp-config "$EXEC_MCP_RESOLVED")
  EXEC_ALLOWED="$ALLOWED,mcp__context7__resolve-library-id,mcp__context7__query-docs"   # read-only docs only
fi

# ── P5 — spend cap + diff-quality (both opt-in; absent → unchanged behavior). max_turns caps the per-call
#   agentic grind (the real cheap-model tail-cost driver — a single -p can otherwise grind 100s of turns);
#   min_diff_lines blocks a trivial no-op commit from claiming "done". (A hard $ cap on the executor itself
#   lives on your model-provider account quota — that is your real backstop, see README "Safety model".)
MAX_TURNS="${GATED_AGENT_LOOP_MAX_TURNS:-}"
[ -z "$MAX_TURNS" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && MAX_TURNS="$(sed -n 's/^max_turns:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"
TURNS_ARGS=(); [ -n "$MAX_TURNS" ] && TURNS_ARGS=(--max-turns "$MAX_TURNS")
MIN_DIFF="${GATED_AGENT_LOOP_MIN_DIFF:-}"
[ -z "$MIN_DIFF" ] && [ -f "$REPO/.gated-agent-loop.yml" ] && MIN_DIFF="$(sed -n 's/^min_diff_lines:[[:space:]]*//p' "$REPO/.gated-agent-loop.yml" | head -1)"

echo "repo: $REPO"; echo "gate: $GATE"
echo "ladder: ${EXECUTORS[*]}  (escalate after ${ESCALATE_AFTER} stuck iterations)"
[ -n "$REVIEWER" ] && echo "reviewer: $REVIEWER  (reject→reloop budget ${REVIEWER_RETRIES}/task)"
[ -n "$PROTECT_EXTRA" ] && echo "frozen (extra protect): $PROTECT_EXTRA"
[ -n "$EXEC_MCP" ] && echo "executor MCP (read-only): ${EXEC_MCP_RESOLVED:-$EXEC_MCP}"
[ -n "$MAX_TURNS" ] && echo "max_turns (per-call cap): $MAX_TURNS"
[ -n "$MIN_DIFF" ] && echo "min_diff_lines (no-op gate): $MIN_DIFF"
[ -n "$PRD" ] && echo "PRD: $PRD ($(node "$SKILL/prd.mjs" count "$PRD" 2>/dev/null) pending/total)"
MAX="${2:-15}"; echo "max iterations: $MAX"

mkdir -p "$REPO/.gated-agent-loop"
# Loop state must never be committable by the executor — else a stray `git add -A` commits
# .gated-agent-loop/ (prd.json + run logs), the diff-guard reverts it, and the loop wipes its own state.
# Root-cause guard: ensure it's gitignored (an existing repo may already have it; fresh repos won't). If we have
# to add it, commit that change immediately so the tree stays clean (the completion check below
# requires a clean tree). No-op when already ignored.
_ign_changed=0
for _pat in '.gated-agent-loop/' '.gated-agent-loop.yml'; do
  if ! { [ -f "$REPO/.gitignore" ] && grep -qxF "$_pat" "$REPO/.gitignore"; }; then
    echo "$_pat" >> "$REPO/.gitignore"; _ign_changed=1
  fi
done
if [ "$_ign_changed" = 1 ]; then
  git -C "$REPO" add .gitignore >/dev/null 2>&1 \
    && git -C "$REPO" commit -q -m "chore: gitignore gated-agent-loop state" >/dev/null 2>&1 || true
fi
# single-instance lock per repo — two loops on one tree race the gate's build (.next ENOENT) + double-commit.
exec 9>"$REPO/.gated-agent-loop/.lock"
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
  echo "⛔ another gated-agent-loop is already running in this repo (.gated-agent-loop/.lock). Refusing to start a second."; exit 4
fi
PROMPT="$REPO/.gated-agent-loop/PROMPT.md"
RUNLOG="$REPO/.gated-agent-loop/run-$(date +%Y%m%d-%H%M%S).log"   # transient memory (tier 2) — gitignored, per-run
LEARN="$REPO/.gated-agent-loop/LEARNINGS.md"                      # durable memory (tier 1) — operator/reviewer-curated, injected each iteration
log_run(){ printf '%s\tit=%s\texec=%s\ttask=%s\t%s\thead=%s\n' \
  "$(date +%H:%M:%S)" "$1" "$2" "$3" "$4" "$(git rev-parse --short HEAD 2>/dev/null)" >> "$RUNLOG"; }

# ── in-loop adversarial reviewer (P1). Returns 0=approved · 1=rejected(retry) · 2=stop(no verdict).
# Reads ONLY this task's diff (TASK_HEAD..HEAD) vs the task+acceptance+LEARNINGS. READ-ONLY: no
# Edit/Write/commit/MCP — the LOOP owns every git mutation (stronger than the reviewer-commits pattern).
# Side effects: appends any reviewer LEARNING: lines to LEARNINGS.md; sets $REVIEW_FEEDBACK on reject.
REVIEW_ALLOWED='Read,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git status:*),Bash(cat:*),Bash(grep:*),Bash(rg:*),Bash(ls:*),Bash(find:*)'
run_review(){   # args: <task_head> <cur_task>
  local task_head="$1" cur_task="$2" rlog="/tmp/loop-review.$$.log" rp="$REPO/.gated-agent-loop/REVIEW.md" verdict
  cat > "$rp" <<EOF
You are an ADVERSARIAL code reviewer inside an autonomous coding loop. JUDGMENT ONLY — you never edit, commit, or change any file.

TASK that was implemented (it is "done" ONLY if these acceptance criteria fully hold):
$cur_task

Inspect EXACTLY this task's work (run these — they are the only thing you judge):
  git -P log --oneline $task_head..HEAD
  git -P diff $task_head..HEAD
Be skeptical — a diff that COMPILES can still be incomplete, off-spec, or architecturally wrong.
EOF
  [ -f "$LEARN" ] && { echo ""; echo "DURABLE INVARIANTS (never-violate, from prior reviews):"; cat "$LEARN"; } >> "$rp"
  cat >> "$rp" <<'EOF'

Output EXACTLY one verdict line (only ISSUES/LEARNING lines matter after it):
  REVIEW: APPROVED   — only if it fully satisfies the task AND breaks no invariant
  REVIEW: REJECTED   — if anything is wrong, incomplete, or off-spec
If REJECTED, also output:  ISSUES: <precise, actionable — what is wrong and what to fix>
Optionally append durable lessons (one per line):  LEARNING: <short rule for future iterations>
EOF
  $REVIEWER -p "$(cat "$rp")" --permission-mode default --strict-mcp-config "${TURNS_ARGS[@]}" \
    --allowedTools "$REVIEW_ALLOWED" --disallowedTools "$DENY,Edit,Write" >"$rlog" 2>&1 || true
  grep -E '^LEARNING:' "$rlog" 2>/dev/null | sed 's/^LEARNING:[[:space:]]*/- /' >> "$LEARN" || true
  verdict="$(grep -oE 'REVIEW: (APPROVED|REJECTED)' "$rlog" | tail -1)"
  REVIEW_FEEDBACK="$(sed -n 's/^ISSUES:[[:space:]]*//p' "$rlog" | tail -1)"
  echo "   reviewer verdict: ${verdict:-<none>}"
  rm -f "$rlog"
  case "$verdict" in
    "REVIEW: APPROVED") return 0 ;;
    "REVIEW: REJECTED") return 1 ;;
    *) REVIEW_FEEDBACK="reviewer returned no REVIEW: verdict marker"; return 2 ;;
  esac
}

LAST_DIFF=""; LAST_ID="__none__"; stuck=0; rung=0; rev_tries=0; REVIEW_FEEDBACK=""
TASK_HEAD="$(git rev-parse HEAD 2>/dev/null || echo none)"
# Pre-existing tracked-but-uncommitted files are NOT this loop's work. Snapshot them so the per-task
# completion check (clean-tree) measures only NEW uncommitted changes — else prior dirt wedges the loop
# (every task commits + gate green, but tree never "clean" → stuck-at-top exit 3). Root fix for that.
BASELINE_DIRTY="$(git status --porcelain --untracked-files=no 2>/dev/null | sort)"
[ -n "$BASELINE_DIRTY" ] && { echo "ℹ️ tree started dirty (these tracked changes are ignored for completion):"; echo "$BASELINE_DIRTY" | sed 's/^/    /'; }
i=0
while [ "$i" -lt "$MAX" ]; do
  i=$((i+1)); echo "── gated-agent-loop iteration $i/$MAX ──"

  # ── resolve current task (PRD multi-task, else the single argument) ──
  if [ -n "$PRD" ]; then
    CUR_ID="$(node "$SKILL/prd.mjs" next-id "$PRD" 2>/dev/null)"
    [ -z "$CUR_ID" ] && { echo "🏁 all PRD tasks pass — nothing pending. Nothing pushed."; exit 0; }
    CUR_TASK="$(node "$SKILL/prd.mjs" next-prompt "$PRD" 2>/dev/null)"
  else
    CUR_ID="single"; CUR_TASK="$TASK"
  fi
  # new task → fresh per-task baseline + reset ladder/stuck (the next task starts cheap again)
  if [ "$CUR_ID" != "$LAST_ID" ]; then
    TASK_HEAD="$(git rev-parse HEAD 2>/dev/null || echo none)"
    rung=0; stuck=0; LAST_DIFF=""; LAST_ID="$CUR_ID"; rev_tries=0; REVIEW_FEEDBACK=""
    [ -n "$PRD" ] && echo "▶ PRD task: $CUR_ID"
  fi
  EXEC="${EXECUTORS[$rung]}"
  echo "   executor[$rung]: $EXEC"
  BEFORE="$(git rev-parse HEAD 2>/dev/null || echo none)"

  # ── build the prompt: task + protocol + durable learnings ──
  cat > "$PROMPT" <<EOF
TASK: $CUR_TASK

PROTOCOL (Ralph-technique loop — you are the executor):
- Do ONE concrete increment toward the task, then stop.
- Stage ONLY the files you changed (git add <paths>) and git commit with a clear message.
- NEVER run git push / merge / rebase / migrate / deploy (they are blocked).
- Do NOT modify tests, CI config, *.config.*, or .gated-agent-loop/* (unless the task explicitly says "write tests").
- When the WHOLE task is fully done and the project's checks should pass, output exactly: $DONE_MARK
EOF
  if [ -f "$LEARN" ]; then
    { echo ""; echo "DURABLE LEARNINGS (curated from prior reviews — respect these):"; cat "$LEARN"; } >> "$PROMPT"
  fi
  if [ -n "$REVIEW_FEEDBACK" ]; then
    { echo ""; echo "⚠️ YOUR PREVIOUS ATTEMPT WAS REJECTED BY THE REVIEWER and DISCARDED (hard reset). Redo the task and fix EXACTLY this:"; echo "$REVIEW_FEEDBACK"; } >> "$PROMPT"
  fi

  # ── execute (word-split intentional: "claude --model sonnet"); -p auto-denies unknown + explicit deny + no MCP ──
  OUT="$($EXEC -p "$(cat "$PROMPT")" \
        --permission-mode default --strict-mcp-config "${EXEC_MCP_ARGS[@]}" "${TURNS_ARGS[@]}" \
        --allowedTools "$EXEC_ALLOWED" --disallowedTools "$DENY" 2>&1 | tail -40)" || true
  echo "$OUT" | tail -8

  AFTER="$(git rev-parse HEAD 2>/dev/null || echo none)"
  CHANGED="$(git diff --name-only "$BEFORE" "$AFTER" 2>/dev/null || true)"

  # ── diff-guard — inspect what THIS iteration committed ──
  if [ "${GATED_AGENT_LOOP_ALLOW_TESTS:-0}" != "1" ] && echo "$CHANGED" | grep -qE "$PROTECT"; then
    echo "⛔ diff-guard: iteration touched protected test/CI/loop files — reverting to $BEFORE"
    git reset --hard "$BEFORE" >/dev/null 2>&1
    log_run "$i" "$EXEC" "$CUR_ID" "diff-guard-revert"
    continue
  fi

  # ── productivity (drives stuck/escalation): a NEW commit with a NEW file-set = progress ──
  if [ "$AFTER" = "$BEFORE" ]; then
    stuck=$((stuck+1)); productive="no(no-commit)"
  elif [ "$CHANGED" = "$LAST_DIFF" ]; then
    stuck=$((stuck+1)); productive="no(thrash)"; LAST_DIFF="$CHANGED"
  else
    stuck=0; productive="yes"; LAST_DIFF="$CHANGED"
  fi

  # ── GATE (deterministic) — subshell from $REPO so a `cd` inside the gate doesn't leak cwd ──
  if ( cd "$REPO" && eval "$GATE" ) >/tmp/loop-gate.$$.log 2>&1; then
    GATE_RES="green"; echo "✅ gate green"
    NOW_HEAD="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo none)"
    # Only TRACKED-but-uncommitted changes count as "not done" — untracked scratch (configs, logs,
    # build output) must not block completion, or real repos loop forever. The real-commit check
    # (NOW_HEAD != TASK_HEAD) still guarantees the executor actually committed something.
    DIRTY="$(git -C "$REPO" status --porcelain --untracked-files=no 2>/dev/null | sort)"
    NEW_DIRTY="$(comm -13 <(printf '%s\n' "$BASELINE_DIRTY") <(printf '%s\n' "$DIRTY"))"
    # Completion = DONE_MARK printed + a REAL commit since this task started + no NEW tracked changes left
    # (pre-existing dirt from BASELINE_DIRTY is excluded so it can't wedge an otherwise-finished task).
    if echo "$OUT" | grep -q "$DONE_MARK" && [ -z "$NEW_DIRTY" ] && [ "$NOW_HEAD" != "$TASK_HEAD" ]; then
      rm -f /tmp/loop-gate.$$.log
      # ── P5 diff-quality (no-op gate): a real commit can still be a trivial no-op that compiles. Count
      #   substantive (non-blank, non-header) changed lines since task start; below threshold = surface it. ──
      if [ -n "$MIN_DIFF" ]; then
        SUBST="$(git -C "$REPO" diff "$TASK_HEAD"..HEAD --unified=0 2>/dev/null | grep -E '^[+-]' | grep -vE '^(\+\+\+|---)' | grep -cvE '^[+-][[:space:]]*$')"
        if [ "${SUBST:-0}" -lt "$MIN_DIFF" ]; then
          echo "⛔ diff-quality gate: only ${SUBST:-0} substantive line(s) since task start (< $MIN_DIFF) — no-op/trivial 'done'. Stopping for review. Nothing pushed."
          log_run "$i" "$EXEC" "$CUR_ID" "noop-diff-exit3"; exit 3
        fi
      fi
      # ── in-loop adversarial review: gate-green + committed is necessary, NOT sufficient (P1) ──
      if [ -n "$REVIEWER" ]; then
        run_review "$TASK_HEAD" "$CUR_TASK"; rv=$?
        if [ "$rv" = 1 ]; then
          if [ "$rev_tries" -lt "$REVIEWER_RETRIES" ]; then
            rev_tries=$((rev_tries+1)); LAST_DIFF=""   # the redo is new work, not thrash
            git reset --hard "$TASK_HEAD" >/dev/null 2>&1
            echo "↩️ review REJECTED (retry $rev_tries/$REVIEWER_RETRIES) — reverted to $TASK_HEAD, re-looping with feedback: ${REVIEW_FEEDBACK:0:120}"
            log_run "$i" "$EXEC" "$CUR_ID" "review-reject retry=$rev_tries"
            continue
          fi
          echo "⛔ review REJECTED + retries exhausted ($REVIEWER_RETRIES) — stopping for review. Nothing pushed. (work is committed at HEAD for inspection.)"
          log_run "$i" "$EXEC" "$CUR_ID" "review-reject-exhausted-exit3"; exit 3
        elif [ "$rv" = 2 ]; then
          echo "⛔ reviewer returned no verdict — stopping for review (won't auto-ship unreviewed work). Nothing pushed."
          log_run "$i" "$EXEC" "$CUR_ID" "review-inconclusive-exit3"; exit 3
        fi
        echo "✅ review APPROVED"
      fi
      if [ -n "$PRD" ]; then
        node "$SKILL/prd.mjs" done "$PRD" "$CUR_ID"
        echo "🏁 PRD task $CUR_ID done (committed, clean$([ -n "$REVIEWER" ] && printf ', reviewed')) — advancing to the next."
        log_run "$i" "$EXEC" "$CUR_ID" "task-done"
        continue
      fi
      echo "🏁 $DONE_MARK after $i iterations — committed, clean tree$([ -n "$REVIEWER" ] && printf ', reviewed'), nothing pushed."
      log_run "$i" "$EXEC" "$CUR_ID" "all-done"; exit 0
    elif echo "$OUT" | grep -q "$DONE_MARK"; then
      echo "⚠️ $DONE_MARK seen but NOT really done — $([ "$NOW_HEAD" = "$TASK_HEAD" ] && printf 'no commit since task start; '; [ -n "$NEW_DIRTY" ] && printf 'new uncommitted changes present; ')forcing another iteration."
    fi
  else
    GATE_RES="red"; echo "🔴 gate red (tail):"; tail -8 /tmp/loop-gate.$$.log
  fi
  rm -f /tmp/loop-gate.$$.log
  log_run "$i" "$EXEC" "$CUR_ID" "productive=$productive gate=$GATE_RES stuck=$stuck"

  # ── escalation — current executor stuck (no productive progress) → climb the ladder ──
  if [ "$stuck" -ge "$ESCALATE_AFTER" ]; then
    if [ "$rung" -lt $(( ${#EXECUTORS[@]} - 1 )) ]; then
      rung=$((rung+1)); stuck=0; LAST_DIFF=""
      echo "⬆️ stuck ${ESCALATE_AFTER}× — escalating to executor[$rung]: ${EXECUTORS[$rung]}"
      log_run "$i" "$EXEC" "$CUR_ID" "escalate→${EXECUTORS[$rung]}"
    else
      echo "⛔ stuck ${ESCALATE_AFTER}× at top of ladder — stopping for review. Nothing pushed."
      log_run "$i" "$EXEC" "$CUR_ID" "stuck-at-top-exit3"; exit 3
    fi
  fi
done
echo "⚠️ hit max iterations ($MAX) without finishing — review .gated-agent-loop/ state. Nothing was pushed."
exit 2
