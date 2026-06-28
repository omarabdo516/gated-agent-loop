---
name: gated-agent-loop
description: Run an autonomous Ralph-technique coding loop where any cheap model (Sonnet, GLM-5.2, etc.) implements one task increment per iteration, a deterministic per-repo gate verifies it, a strong model reviews the diff behind it and can reject it, and changes are committed locally only — NEVER pushed/merged/deployed. Use to hand a clear, bounded, mechanical coding task to a cheap executor under a safe gate, in any project. Trigger on "/gated-agent-loop", "loop the agent on this task", "run the loop". NOT for nuanced/architectural work, or anything needing live migrations/deploys. Features: single-task + PRD multi-task mode, two-tier memory, model-escalation ladder, in-loop adversarial reviewer (reject→reloop), parallel fan-out via git worktrees, opt-in read-only MCP for the executor, and spec-frozen tests.
---

# gated-agent-loop

**Global, project-agnostic autonomous coding loop.** A cheap model executes → deterministic gate → a strong model reviews → local commit. A human presses merge.

> **Full docs: [README.md](./README.md)** — architecture, configuration reference, and safety model.

## Usage
```bash
bash preflight.sh                  # check setup
bash loop.sh "<task>" [max_iters]  # single task
bash loop.sh "" [max_iters]        # PRD multi-task mode (drop a .gated-agent-loop/prd.json first)
bash fanout.sh [max_iters]         # PRD parallel mode (independent tasks, git worktrees)
bash selftest.sh                   # 8 deterministic control-flow tests (no model calls)
```

## Per-project setup (once per repo)
1. `.gated-agent-loop.yml` — `gate: <deterministic check>` (e.g. `gate: pnpm tsc --noEmit && pnpm build`) + `reviewer: claude --model opus`. See [`.gated-agent-loop.yml.example`](./.gated-agent-loop.yml.example).
2. `.claude/settings.json` deny-list: `{"permissions":{"deny":["Bash(git push*)","Bash(git merge*)","Bash(*migrate*)","Bash(*deploy*)"]}}`.

The loop auto-gitignores `.gated-agent-loop/` + `.gated-agent-loop.yml`.

## Safety (built in)
- `--permission-mode default` + explicit deny-list → push/merge/migrate/deploy blocked.
- **diff-guard** → reverts any iteration touching tests/CI/loop files (anti-gaming) unless `GATED_AGENT_LOOP_ALLOW_TESTS=1`.
- **max-iterations + thrash detection** → no infinite token burn.
- **local commits only** — never pushes. A human gates the merge.

## The draft-not-merge rule
A cheap executor passes tests but ships "plausible partials". The quality comes from the **strong model reviewing behind it** — the loop saves *writing*, not *review*. That is what the `reviewer:` key is for.
