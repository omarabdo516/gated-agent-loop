# gated-agent-loop

**A hardened autonomous coding loop.** Any cheap model (Sonnet, GLM-5.2, whatever you've got) implements one task increment per iteration, a **deterministic per-repo gate** verifies it, a **strong model reviews the diff behind it and can reject it**, and changes are committed **locally only** — never pushed, merged, or deployed. You press merge.

> **The one idea worth stealing:** don't pay a top-tier model to *write* — pay it to *review*. A cheap executor does the typing; a strong reviewer reads the diff against the acceptance criteria and resets anything that doesn't actually hold. Tests going green is not a feature being correct. **The loop saves you the writing, not the reviewing.**

This is the [Ralph technique](https://ghuntley.com/ralph/) (loop one agent on one task until done) with the parts that make it safe to actually run unattended: a gate, a strong reviewer, an escalation ladder, anti-gaming guards, and a local-commits-only rule.

---

## The split that makes it work

| Role | Model | Job |
|---|---|---|
| **Executor** | any cheap model — `claude`, `claude --model sonnet`, a GLM-5.2 wrapper, anything | write the increment |
| **Gate** | none (deterministic) | `tsc`/`build`/`tests` — mechanical truth |
| **Reviewer** | a strong model — e.g. `claude --model opus` | read the diff vs acceptance, **reject → reset** |

The executor is interchangeable and disposable. The reviewer is where the quality comes from. You can run the cheapest thing you have as the executor precisely *because* a strong model is checking every commit behind it.

---

## Why

Hand a bounded, mechanical coding task to a cheap executor and it will happily:

- make the tests pass without making the feature correct ("plausible partial"),
- edit the tests instead of the code,
- declare victory on a no-op,
- or thrash forever burning tokens.

`gated-agent-loop` closes each hole with a deterministic mechanism, not a vibe:

| Failure mode | The guard |
|---|---|
| Plausible partial passes the gate | **Adversarial reviewer** reads `git diff` vs the acceptance criteria; reject → `git reset --hard` + reloop |
| Executor games the tests/CI | **diff-guard** reverts any iteration that touches test/CI/loop files |
| "Done" on a no-op | **`min_diff_lines`** — a done task must change ≥ N substantive lines |
| Infinite token burn | **max-iterations + thrash detection + `max_turns`** |
| Accidental ship | **local commits only** + deny-list (`push`/`merge`/`migrate`/`deploy` blocked) |
| Cheap executor stuck | **escalation ladder** climbs to a stronger model after N unproductive iterations |

---

## How it works

```
            ┌─────────────────────────────────────────────┐
            │  read task + LEARNINGS.md                    │
            ▼                                              │
   ┌──────────────┐   gate    ┌──────────────┐  reject     │
   │   executor   │──green──▶ │   reviewer   │──reset──────┘
   │ (cheap model)│           │ (strong, RO) │
   └──────────────┘           └──────┬───────┘
        ▲   │ gate red               │ approve
        │   └──reloop                ▼
        │                      local commit  →  you press merge
        └── escalation ladder (after N unproductive iters)
```

1. **Executor** (cheapest model) gets the task + accumulated `LEARNINGS.md`, makes a change.
2. **Gate** — your deterministic check (e.g. `tsc --noEmit && build && tests`). Red → reloop with the failure.
3. **Reviewer** (a fresh, read-only, stronger model) reads **only the task's diff** vs its acceptance criteria. Reject → `git reset --hard` + reloop with the issues injected (bounded by `reviewer_retries`).
4. **Commit** locally. Never pushed.
5. **Ladder** — if the executor produces N unproductive iterations (no commit, or an identical diff), climb to the next model.

The loop owns all git operations; the reviewer is pure judgment + curates `LEARNINGS.md`.

---

## Quickstart

```bash
bash preflight.sh                  # check your setup
bash loop.sh "<task>" [max_iters]  # run a single task to completion
bash selftest.sh                   # 8 deterministic control-flow tests (no model calls)
```

Multi-task and parallel modes:

```bash
# Drop a .gated-agent-loop/prd.json (a JSON array of tasks), then run with an empty task:
bash loop.sh "" [max_iters]        # walks the whole list sequentially, lowest priority first
bash fanout.sh [max_iters]         # runs parallel:true tasks concurrently in git worktrees
```

```json
// .gated-agent-loop/prd.json
[ { "id": "US1", "title": "what to build", "priority": 1, "acceptance": "done when…", "passes": false } ]
```

Author the PRD from any spec or `tasks.md`: one task per acceptance-testable increment, ordered by priority.

---

## Per-project setup (once per repo)

**1. `.gated-agent-loop.yml`** — at minimum a gate. See [`.gated-agent-loop.yml.example`](./.gated-agent-loop.yml.example).

```yaml
gate: pnpm tsc --noEmit && pnpm build && pnpm test
reviewer: claude --model opus     # the strong model behind the cheap executor
```

**2. Deny-list** in `.claude/settings.json` — the loop refuses to ship even if the model tries:

```json
{ "permissions": { "deny": ["Bash(git push*)", "Bash(git merge*)", "Bash(*migrate*)", "Bash(*deploy*)"] } }
```

The loop also auto-gitignores `.gated-agent-loop/` and `.gated-agent-loop.yml` so its own state is never committed.

---

## Configuration reference (`.gated-agent-loop.yml`)

| Key | What it does |
|---|---|
| `gate` | **(required)** deterministic verify command; non-zero = reloop |
| `executor` | single model command (default: `claude`) |
| `escalation` | comma-separated ladder, cheapest first; overrides `executor` |
| `reviewer` | strong model for the read-only adversarial review (omit = no review) |
| `reviewer_retries` | max reject→reloop cycles before stopping for a human (default 2) |
| `executor_mcp` | a read-only MCP config handed to the executor (e.g. `context7.mcp.json` for live library docs) |
| `protect` | regex of spec-derived files (tests/contracts) the executor must not edit |
| `max_turns` | cap per executor/reviewer call (the real cost driver); omit = uncapped |
| `min_diff_lines` | a "done" task must change ≥ N substantive lines; omit = off |

Everything except `gate` is opt-in. Each key also has a `GATED_AGENT_LOOP_*` env-var override.

---

## Safety model

- **`--permission-mode default`** — anything outside the allow-list is auto-denied, plus an explicit deny-list blocks push/merge/migrate/deploy.
- **diff-guard** — reverts any iteration touching tests, CI, or loop files (set `GATED_AGENT_LOOP_ALLOW_TESTS=1` to opt out).
- **local commits only** — the loop never pushes. A human gates the merge.
- **Set a hard spend cap on your model-provider account** too — the in-loop `max_turns` bounds each call, but the account quota is your real backstop.

The threat model here is a **trusted internal tool**, not untrusted code execution. An OS sandbox is deliberately not built in — the rails above are the practical boundary. If you run this against untrusted input, add your own sandbox.

---

## Use it as a Claude Code skill

This repo doubles as a [Claude Code](https://docs.claude.com/en/docs/claude-code) skill. Clone it into your skills directory and the `/gated-agent-loop` trigger works:

```bash
git clone https://github.com/omarabdo516/gated-agent-loop ~/.claude/skills/gated-agent-loop
```

The scripts are plain bash + Node — they also run standalone without Claude Code, driving whatever model CLI you put in `executor`/`reviewer`.

---

## When NOT to use

Nuanced or architectural work → drive it yourself with a strong model; the loop is for **bounded, mechanical, acceptance-testable** increments. Anything needing live migrations, deploys, or stateful side effects is out of scope by design.

---

## License

[MIT](./LICENSE) — do what you want, keep the notice.

PRs welcome. This is a **reference implementation** shared as-is; no support is promised, but improvements are.
