#!/usr/bin/env bash
# gated-agent-loop preflight — verify the loop can run here. See README.md.
ok=1
check(){ if eval "$2" >/dev/null 2>&1; then echo "✅ $1"; else echo "❌ $1"; ok=0; fi; }
note(){  if eval "$2" >/dev/null 2>&1; then echo "✅ $1"; else echo "➖ $1 (optional)"; fi; }

check "claude on PATH"                "command -v claude"
check "node on PATH (for prd.mjs)"    "command -v node"
check "inside a git repo"             "git rev-parse --show-toplevel"
check "gate defined (.gated-agent-loop.yml or \$GATED_AGENT_LOOP_GATE)" \
      "test -n \"\${GATED_AGENT_LOOP_GATE:-}\" || grep -q '^gate:' \"\$(git rev-parse --show-toplevel 2>/dev/null)/.gated-agent-loop.yml\" 2>/dev/null"
check "deny-list present (.claude/settings.json)" \
      "grep -q 'deny' \"\$(git rev-parse --show-toplevel 2>/dev/null)/.claude/settings.json\" 2>/dev/null"
# Optional: a configured non-default executor (e.g. a claude-glm wrapper). The loop defaults to plain `claude`.
note "custom executor on PATH (claude-glm)" "command -v claude-glm"

echo ""
if [ "$ok" = 1 ]; then echo "preflight: READY"; else
  echo "preflight: NOT READY — fix ❌ above. (README 'Per-project setup' for details.)"; exit 1
fi
