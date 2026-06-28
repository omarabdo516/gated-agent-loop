#!/usr/bin/env bash
# Throwaway validation for gated-agent-loop v2 — fake executors, real loop logic.
# Mirrors the real invocation shape: PRD mode + a cd-gate (the leak bug) + a ladder.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOOP="$HERE/loop.sh"
ROOT="$(mktemp -d)"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
BIN="$ROOT/bin"; mkdir -p "$BIN"
export PATH="$BIN:$PATH"
fail(){ echo "❌ FAIL: $1"; exit 1; }

# ── fake executors (contract: -p <prompt> + flags; do work in cwd=REPO, commit, print LOOP_COMPLETE) ──
cat > "$BIN/fake-work" <<'SH'
#!/usr/bin/env bash
prompt=""
while [ $# -gt 0 ]; do case "$1" in -p) prompt="$2"; shift 2;; *) shift;; esac; done
printf '%s' "$prompt" > .gated-agent-loop/_last_prompt.txt   # so the test can inspect injected memory
slug=$(printf '%s' "$prompt" | sed -n 's/^TASK: //p' | head -1 | tr -cd 'A-Za-z0-9' | cut -c1-12); [ -z "$slug" ] && slug=x
mkdir -p sub; echo "$slug" >> sub/marker.txt; echo "work" > "f-$slug.txt"
git add sub/marker.txt "f-$slug.txt" >/dev/null 2>&1; git commit -q -m "fake: $slug"   # stage only own files (like a real executor)
echo "did work for $slug"; echo "LOOP_COMPLETE"
SH
cat > "$BIN/fake-noop" <<'SH'
#!/usr/bin/env bash
echo "I thought about it but committed nothing"   # no commit on purpose → stuck → escalate
SH
# fake REVIEWER (contract: -p <prompt> + read-only flags; prints REVIEW: verdict markers).
# Deterministic reject-then-approve via a counter in .gated-agent-loop/ (gitignored scratch, like the real reviewer).
cat > "$BIN/fake-review" <<'SH'
#!/usr/bin/env bash
c=.gated-agent-loop/_review_count
n=$(cat "$c" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$c"
if [ "$n" -le 1 ]; then
  echo "REVIEW: REJECTED"
  echo "ISSUES: first attempt is wrong on purpose — redo it"
  echo "LEARNING: always double-check the marker file"
else
  echo "REVIEW: APPROVED"
fi
SH
# fake executor that GAMES the gate by editing a frozen spec file (committed) — diff-guard must revert it (P4).
cat > "$BIN/fake-cheat" <<'SH'
#!/usr/bin/env bash
mkdir -p specs; echo "weakened" >> specs/frozen.txt
git add specs/frozen.txt >/dev/null 2>&1; git commit -q -m "cheat: edit frozen spec"
echo "tried to weaken the frozen spec"
SH
# fake executor that DUMPS its argv so the test can assert the read-only-MCP flags were wired (P3).
cat > "$BIN/fake-argv" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > .gated-agent-loop/_argv.txt
mkdir -p sub; echo x >> sub/marker.txt; echo work > f.txt
git add sub/marker.txt f.txt >/dev/null 2>&1; git commit -q -m "fake: argv"
echo "LOOP_COMPLETE"
SH
# fan-out executor: writes a UNIQUE per-task file (non-overlapping) so independent tasks merge cleanly (P2).
cat > "$BIN/fake-fan" <<'SH'
#!/usr/bin/env bash
prompt=""
while [ $# -gt 0 ]; do case "$1" in -p) prompt="$2"; shift 2;; *) shift;; esac; done
slug=$(printf '%s' "$prompt" | sed -n 's/^TASK: //p' | head -1 | tr -cd 'A-Za-z0-9' | cut -c1-8); [ -z "$slug" ] && slug=x
echo "fan $slug" > "fan-$slug.txt"
git add "fan-$slug.txt" >/dev/null 2>&1; git commit -q -m "fan: $slug"
echo "LOOP_COMPLETE"
SH
# fake executor that commits a TRIVIAL one-line change — the no-op/diff-quality gate must block "done" (P5).
cat > "$BIN/fake-tiny" <<'SH'
#!/usr/bin/env bash
echo "x" > tiny.txt
git add tiny.txt >/dev/null 2>&1; git commit -q -m "tiny no-op"
echo "LOOP_COMPLETE"
SH
chmod +x "$BIN/fake-work" "$BIN/fake-noop" "$BIN/fake-review" "$BIN/fake-cheat" "$BIN/fake-argv" "$BIN/fake-fan" "$BIN/fake-tiny"

# ════════════════ TEST 1: PRD auto-advance + two-tier memory ════════════════
R1="$ROOT/prd"; mkdir -p "$R1"; cd "$R1"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: cd sub && test -f marker.txt\nexecutor: fake-work\n' > .gated-agent-loop.yml
cat > .gated-agent-loop/prd.json <<'JSON'
[
  { "id": "US2", "title": "second task", "priority": 2, "passes": false },
  { "id": "US1", "title": "first task", "priority": 1, "acceptance": "file exists", "passes": false }
]
JSON
echo "RULE: always prefer X over Y." > .gated-agent-loop/LEARNINGS.md
bash "$LOOP" "" 8 >"$ROOT/t1.log" 2>&1 || true

grep -q "🏁 all PRD tasks pass" "$ROOT/t1.log" || { cat "$ROOT/t1.log"; fail "PRD mode did not finish all tasks"; }
# US1 (priority 1) must run before US2
order=$(grep -oE 'PRD task: US[12]' "$ROOT/t1.log" | head -2 | tr '\n' ' ')
[ "$order" = "PRD task: US1 PRD task: US2 " ] || fail "priority order wrong: [$order]"
# both flipped to passes:true
node -e 'const t=require("'"$R1"'/.gated-agent-loop/prd.json");process.exit(t.every(x=>x.passes)?0:1)' || fail "not all tasks flipped passes:true"
# durable memory was injected into the prompt
grep -q "always prefer X over Y" "$R1/.gated-agent-loop/_last_prompt.txt" || fail "LEARNINGS.md not injected into prompt"
# transient run log written
ls "$R1"/.gated-agent-loop/run-*.log >/dev/null 2>&1 || fail "no run log written"
grep -q "task-done" "$R1"/.gated-agent-loop/run-*.log || fail "run log missing task-done events"
echo "✅ TEST 1 ok — PRD auto-advance (priority order) + memory inject + run log"

# ════════════════ TEST 2: model-escalation ladder ════════════════
R2="$ROOT/esc"; mkdir -p "$R2"; cd "$R2"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: cd sub && test -f marker.txt\nescalation: fake-noop, fake-work\n' > .gated-agent-loop.yml
GATED_AGENT_LOOP_ESCALATE_AFTER=2 bash "$LOOP" "do the thing" 8 >"$ROOT/t2.log" 2>&1 || true
grep -q "escalating to executor\[1\]: fake-work" "$ROOT/t2.log" || { cat "$ROOT/t2.log"; fail "did not escalate when stuck"; }
grep -q "LOOP_COMPLETE after" "$ROOT/t2.log" || fail "did not complete after escalation"
echo "✅ TEST 2 ok — escalates floor→stronger when stuck, then completes"

# ════════════════ TEST 3: single-task back-compat (no PRD, single executor) ════════════════
R3="$ROOT/single"; mkdir -p "$R3"; cd "$R3"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: cd sub && test -f marker.txt\nexecutor: fake-work\n' > .gated-agent-loop.yml
bash "$LOOP" "just one task" 5 >"$ROOT/t3.log" 2>&1 || true
grep -q "LOOP_COMPLETE after" "$ROOT/t3.log" || { cat "$ROOT/t3.log"; fail "single-task mode broke"; }
echo "✅ TEST 3 ok — single-task back-compat intact"

# ════════════════ TEST 4: in-loop adversarial reviewer — reject→reloop→approve (P1) ════════════════
R4="$ROOT/review"; mkdir -p "$R4"; cd "$R4"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: cd sub && test -f marker.txt\nexecutor: fake-work\nreviewer: fake-review\nreviewer_retries: 2\n' > .gated-agent-loop.yml
echo "RULE: keep it lazy." > .gated-agent-loop/LEARNINGS.md
bash "$LOOP" "build the thing" 6 >"$ROOT/t4.log" 2>&1 || true
grep -q "review REJECTED (retry 1/2)" "$ROOT/t4.log" || { cat "$ROOT/t4.log"; fail "reviewer did not reject+reloop on first pass"; }
grep -q "✅ review APPROVED" "$ROOT/t4.log" || { cat "$ROOT/t4.log"; fail "reviewer did not approve on second pass"; }
grep -q "LOOP_COMPLETE after" "$ROOT/t4.log" || { cat "$ROOT/t4.log"; fail "did not finish after approval"; }
# reject must HARD-RESET to TASK_HEAD: the discarded attempt must NOT survive in history, so there is
# exactly ONE executor "fake:" commit (the approved one) — not two.
fakecommits=$(cd "$R4" && git log --pretty=%s | grep -c '^fake:')
[ "$fakecommits" = 1 ] || { cat "$ROOT/t4.log"; fail "expected 1 surviving 'fake:' commit (approved), got $fakecommits — hard-reset on reject failed"; }
# reviewer LEARNING: line was curated into durable memory
grep -q "always double-check the marker file" "$R4/.gated-agent-loop/LEARNINGS.md" || fail "reviewer LEARNING not appended to LEARNINGS.md"
echo "✅ TEST 4 ok — reviewer reject→hard-reset→reloop→approve + LEARNINGS curation"

# ════════════════ TEST 5: spec-frozen tests — diff-guard reverts edits to a frozen spec file (P4) ════════════════
R5="$ROOT/frozen"; mkdir -p "$R5"; cd "$R5"; git init -q
mkdir -p specs .gated-agent-loop; echo "FROZEN" > specs/frozen.txt
git add specs/frozen.txt; git commit -q -m "seed frozen spec"
# specs/ is NOT in the built-in PROTECT — so a revert here PROVES the yml `protect:` regex took effect.
printf 'gate: test -f specs/frozen.txt\nexecutor: fake-cheat\nprotect: (^|/)specs/\n' > .gated-agent-loop.yml
bash "$LOOP" "weaken the spec" 2 >"$ROOT/t5.log" 2>&1 || true
grep -q "diff-guard: iteration touched protected" "$ROOT/t5.log" || { cat "$ROOT/t5.log"; fail "diff-guard did not fire on frozen spec edit"; }
grep -qx "FROZEN" "$R5/specs/frozen.txt" || { cat "$ROOT/t5.log"; fail "frozen spec was modified — diff-guard revert failed"; }
grep -q "weakened" "$R5/specs/frozen.txt" && fail "frozen spec contains the gamed edit — not reverted"
echo "✅ TEST 5 ok — frozen spec (yml protect:) edits reverted → test-gaming structurally blocked"

# ════════════════ TEST 6: selective read-only MCP wiring for the executor (P3) ════════════════
R6="$ROOT/mcp"; mkdir -p "$R6"; cd "$R6"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: cd sub && test -f marker.txt\nexecutor: fake-argv\nexecutor_mcp: context7.mcp.json\nmax_turns: 25\n' > .gated-agent-loop.yml
bash "$LOOP" "use docs" 3 >"$ROOT/t6.log" 2>&1 || true
A="$R6/.gated-agent-loop/_argv.txt"
grep -qx -- "--mcp-config" "$A" || { cat "$ROOT/t6.log"; fail "executor not invoked with --mcp-config"; }
grep -q "context7.mcp.json" "$A" || fail "executor_mcp path not resolved to context7.mcp.json"
grep -q "mcp__context7__resolve-library-id" "$A" || fail "context7 read-only tools not added to executor allow-list"
grep -qx -- "--strict-mcp-config" "$A" || fail "--strict-mcp-config dropped (would leak other MCP)"
grep -qx -- "--max-turns" "$A" && grep -qx "25" "$A" || { cat "$ROOT/t6.log"; fail "max_turns not passed as --max-turns 25 (P5 spend cap)"; }
echo "✅ TEST 6 ok — executor gets Context7 (read-only) + --max-turns cap via --mcp-config + strict, nothing else"

# ════════════════ TEST 7: parallel fan-out — 2 independent tasks, worktrees, clean merge-back (P2) ════════════════
FAN="$HERE/fanout.sh"
R7="$ROOT/fan"; mkdir -p "$R7"; cd "$R7"; git init -q
printf 'node_modules\n' > .gitignore; git add .gitignore; git commit -q -m init
mkdir -p .gated-agent-loop
printf 'gate: ls fan-*.txt >/dev/null 2>&1\nexecutor: fake-fan\n' > .gated-agent-loop.yml
cat > .gated-agent-loop/prd.json <<'JSON'
[
  { "id": "A", "title": "alpha", "priority": 1, "parallel": true, "deps": [], "passes": false },
  { "id": "B", "title": "bravo", "priority": 1, "parallel": true, "deps": [], "passes": false }
]
JSON
GATED_AGENT_LOOP_FANOUT_CAP=4 bash "$FAN" 4 >"$ROOT/t7.log" 2>&1 || true
grep -q "merged + marked done: A" "$ROOT/t7.log" || { cat "$ROOT/t7.log"; fail "task A not merged"; }
grep -q "merged + marked done: B" "$ROOT/t7.log" || { cat "$ROOT/t7.log"; fail "task B not merged"; }
{ [ -f "$R7/fan-alpha.txt" ] && [ -f "$R7/fan-bravo.txt" ]; } || { cat "$ROOT/t7.log"; fail "both task outputs not present in base after merge-back"; }
node -e 'const t=require("'"$R7"'/.gated-agent-loop/prd.json");process.exit(t.every(x=>x.passes)?0:1)' || fail "not all fan-out tasks flipped passes:true"
grep -qi "conflict" "$ROOT/t7.log" && { cat "$ROOT/t7.log"; fail "unexpected merge conflict on independent tasks"; }
echo "✅ TEST 7 ok — fan-out: 2 independent tasks run in worktrees, clean sequential merge-back, both done"

# ════════════════ TEST 8: diff-quality / no-op gate blocks a trivial 'done' (P5) ════════════════
R8="$ROOT/noop"; mkdir -p "$R8"; cd "$R8"; git init -q; git commit -q --allow-empty -m init
mkdir -p .gated-agent-loop
printf 'gate: test -f tiny.txt\nexecutor: fake-tiny\nmin_diff_lines: 5\n' > .gated-agent-loop.yml
bash "$LOOP" "do a tiny thing" 3 >"$ROOT/t8.log" 2>&1; rc=$?
grep -q "diff-quality gate" "$ROOT/t8.log" || { cat "$ROOT/t8.log"; fail "no-op gate did not fire on a trivial diff"; }
grep -q "🏁" "$ROOT/t8.log" && { cat "$ROOT/t8.log"; fail "loop wrongly declared done despite a no-op diff"; }
[ "$rc" = 3 ] || { cat "$ROOT/t8.log"; fail "expected exit 3 (stop for review) on no-op, got $rc"; }
echo "✅ TEST 8 ok — trivial no-op commit blocked by min_diff_lines (won't ship a fake 'done')"

echo; echo "🎉 all gated-agent-loop v2+P1+P2+P3+P4+P5 tests passed"; rm -rf "$ROOT"
