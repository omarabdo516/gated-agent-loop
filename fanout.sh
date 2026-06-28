#!/usr/bin/env bash
# gated-agent-loop fan-out (P2) — run INDEPENDENT prd.json tasks CONCURRENTLY, each in its own git worktree
# driving the UNCHANGED loop.sh (single-task mode), then merge each back SEQUENTIALLY. See README.md §P2.
#
# OPT-IN: only tasks marked  "parallel": true  with all  "deps"  passed run here; everything else stays
# sequential (run loop.sh PRD-mode for the remainder). Merge conflict on merge-back = STOP for the operator.
# NEVER pushes. Worktree config is passed by ENV (worktrees don't get the gitignored .gated-agent-loop.yml/.gated-agent-loop/).
#
# CAVEAT (documented, not hidden): each worktree gate runs in isolation — a real `pnpm build` gate needs
# that worktree's own node_modules/.next. Fan-out fits BUILD-LIGHT / non-visual independent tasks; visual
# docker-render tasks stay sequential (one shared container). Concurrency is bounded to nproc-2.
set -uo pipefail
SKILL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOOP="$SKILL/loop.sh"

REPO="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "not in a git repo"; exit 1; }
cd "$REPO"
PRD="${GATED_AGENT_LOOP_PRD:-$REPO/.gated-agent-loop/prd.json}"
[ -f "$PRD" ] || { echo "fan-out is PRD-only — need $PRD (a tasks array with parallel:true + deps)"; exit 1; }
MAXIT="${1:-15}"
CAP="${GATED_AGENT_LOOP_FANOUT_CAP:-$(( $(nproc 2>/dev/null || echo 4) - 2 ))}"; [ "$CAP" -lt 1 ] && CAP=1

# ── config from the main .gated-agent-loop.yml (forwarded to each worktree's loop.sh as env) ──
yml(){ sed -n "s/^$1:[[:space:]]*//p" "$REPO/.gated-agent-loop.yml" 2>/dev/null | head -1; }
GATE="${GATED_AGENT_LOOP_GATE:-$(yml gate)}";           [ -z "$GATE" ] && { echo "no gate: in .gated-agent-loop.yml"; exit 1; }
LADDER="${GATED_AGENT_LOOP_ESCALATION:-$(yml escalation)}"
EXEC1="${GATED_AGENT_LOOP_EXECUTOR:-$(yml executor)}"
REVIEWER="${GATED_AGENT_LOOP_REVIEWER:-$(yml reviewer)}"
RR="${GATED_AGENT_LOOP_REVIEWER_RETRIES:-$(yml reviewer_retries)}"
PROT="${GATED_AGENT_LOOP_PROTECT:-$(yml protect)}"
EMCP="${GATED_AGENT_LOOP_EXECUTOR_MCP:-$(yml executor_mcp)}"
MT="${GATED_AGENT_LOOP_MAX_TURNS:-$(yml max_turns)}"
MD="${GATED_AGENT_LOOP_MIN_DIFF:-$(yml min_diff_lines)}"

# single-instance: the fan-out lock + the per-worktree loop.sh locks together prevent double-runs.
mkdir -p "$REPO/.gated-agent-loop"
exec 9>"$REPO/.gated-agent-loop/.fanout.lock"
if command -v flock >/dev/null 2>&1 && ! flock -n 9; then echo "⛔ another fan-out is running here"; exit 4; fi
# ensure loop state is gitignored BEFORE making worktrees, so loop.sh's startup guard is a no-op inside
# them (else each worktree commits an identical .gitignore change → spurious add/add merge conflict).
for p in '.gated-agent-loop/' '.gated-agent-loop.yml'; do grep -qxF "$p" "$REPO/.gitignore" 2>/dev/null || echo "$p" >> "$REPO/.gitignore"; done
git add .gitignore >/dev/null 2>&1 || true
git diff --cached --quiet 2>/dev/null || git commit -q -m "chore: gitignore gated-agent-loop state" >/dev/null 2>&1 || true

WTROOT="$REPO/.gated-agent-loop/wt"; STATUS="$REPO/.gated-agent-loop/fanout-status"; LOGD="$REPO/.gated-agent-loop/fanout-log"
mkdir -p "$WTROOT" "$STATUS" "$LOGD"
git worktree prune 2>/dev/null || true

echo "repo: $REPO"; echo "gate: $GATE"; echo "concurrency cap: $CAP"
[ -n "$REVIEWER" ] && echo "reviewer: $REVIEWER"
echo "executor: ${LADDER:-${EXEC1:-claude}}"

run_one(){   # $1=id — runs a single task in its own worktree on branch gated/<id>; writes ok|fail to $STATUS/<id>
  local id="$1" wt="$WTROOT/$id" br="gated/$id" prompt rc
  rm -f "$STATUS/$id"
  prompt="$(node "$SKILL/prd.mjs" prompt-for "$PRD" "$id" 2>/dev/null)" || { echo fail >"$STATUS/$id"; return; }
  git worktree remove --force "$wt" 2>/dev/null || true
  git branch -D "$br" 2>/dev/null || true
  git worktree add -q -b "$br" "$wt" "$BASE" 2>/dev/null || { echo "worktree add failed: $id"; echo fail >"$STATUS/$id"; return; }
  ( cd "$wt" \
    && GATED_AGENT_LOOP_GATE="$GATE" GATED_AGENT_LOOP_ESCALATION="$LADDER" GATED_AGENT_LOOP_EXECUTOR="$EXEC1" \
       GATED_AGENT_LOOP_REVIEWER="$REVIEWER" GATED_AGENT_LOOP_REVIEWER_RETRIES="$RR" \
       GATED_AGENT_LOOP_PROTECT="$PROT" GATED_AGENT_LOOP_EXECUTOR_MCP="$EMCP" \
       GATED_AGENT_LOOP_MAX_TURNS="$MT" GATED_AGENT_LOOP_MIN_DIFF="$MD" \
       bash "$LOOP" "$prompt" "$MAXIT" ) >"$LOGD/$id.log" 2>&1
  rc=$?
  [ "$rc" = 0 ] && echo ok >"$STATUS/$id" || echo fail >"$STATUS/$id"
}

batches=0
while :; do
  BASE="$(git rev-parse HEAD 2>/dev/null)"   # each batch branches from the CURRENT base (prior merges included → deps satisfied)
  read -ra BATCH <<< "$(node "$SKILL/prd.mjs" next-batch "$PRD" 2>/dev/null)"
  [ -z "${BATCH[*]:-}" ] && break
  batches=$((batches+1))
  echo "── fan-out batch $batches: ${BATCH[*]} (base $(git rev-parse --short HEAD)) ──"
  # launch, chunked at CAP. ponytail: chunked wait, not a rolling pool — fine for small batches; a rolling
  # pool only matters when a batch is much larger than CAP.
  running=0
  for id in "${BATCH[@]}"; do
    run_one "$id" &
    running=$((running+1))
    [ "$running" -ge "$CAP" ] && { wait; running=0; }
  done
  wait

  # ── merge back SEQUENTIALLY onto base; conflict = STOP ──
  for id in "${BATCH[@]}"; do
    if [ "$(cat "$STATUS/$id" 2>/dev/null)" != ok ]; then
      echo "⛔ task $id did not finish green (see $LOGD/$id.log) — stopping the fan-out. Nothing pushed."
      exit 3
    fi
    if git merge --no-ff -q -m "merge(gated-agent-loop): $id" "gated/$id" >/dev/null 2>&1; then
      node "$SKILL/prd.mjs" done "$PRD" "$id"
      git worktree remove --force "$WTROOT/$id" 2>/dev/null || true
      git branch -D "gated/$id" >/dev/null 2>&1 || true
      echo "✅ merged + marked done: $id"
    else
      git merge --abort 2>/dev/null || true
      echo "⛔ MERGE CONFLICT on $id — aborted, left worktree+branch for inspection. Resolve manually (the tasks were not truly independent). Nothing pushed."
      exit 5
    fi
  done
done

[ "$batches" -eq 0 ] && { echo "no parallel-ready tasks (none have parallel:true with deps satisfied). Run loop.sh PRD-mode for sequential tasks."; exit 0; }
PENDING="$(node "$SKILL/prd.mjs" count "$PRD" | cut -d' ' -f1)"
echo "🏁 fan-out done ($batches batch(es)). Pending (sequential) tasks left: ${PENDING}. Nothing pushed — the operator gates the merge to main."
