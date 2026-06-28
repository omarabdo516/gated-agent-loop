#!/usr/bin/env node
// gated-agent-loop PRD task tracker. Lets the loop walk a whole spec autonomously.
//
// prd.json schema = a JSON array of tasks:
//   [{ "id":"US1", "title":"…", "priority":1, "acceptance":"…", "passes":false }, …]
// `passes` flips true when the loop finishes that task (gate green + committed).
// `priority` ascending (1 = first). Authored by Claude/operator from a spec/tasks.md.
//
// Commands (called by loop.sh):
//   next-id     <file>  → prints the id of the next pending task (empty if none)
//   next-prompt <file>  → prints title + acceptance for that task
//   done        <file> <id> → marks the task passes:true (writes back)
//   count       <file>  → "<pending> <total>"
//   --selftest          → runs an assertion check, no file needed
import { readFileSync, writeFileSync } from "node:fs";

const pending = (tasks) =>
  tasks.filter((t) => !t.passes).sort((a, b) => (a.priority ?? 99) - (b.priority ?? 99));

const [cmd, file, id] = process.argv.slice(2);

if (cmd === "--selftest") {
  const t = [
    { id: "B", priority: 2, passes: false },
    { id: "A", priority: 1, passes: false },
    { id: "C", priority: 1, passes: true },
  ];
  const p = pending(t);
  if (!(p.length === 2 && p[0].id === "A")) throw new Error("next must pick lowest-priority pending");
  console.log("prd.mjs selftest ok");
  process.exit(0);
}

if (!cmd || !file) {
  console.error("usage: prd.mjs next-id|next-prompt|done|count <file> [id]");
  process.exit(1);
}

const tasks = JSON.parse(readFileSync(file, "utf8"));

if (cmd === "next-id") {
  const p = pending(tasks)[0];
  if (p) process.stdout.write(String(p.id));
} else if (cmd === "next-prompt") {
  const p = pending(tasks)[0];
  if (p) {
    let s = p.title ?? p.id;
    if (p.acceptance) s += "\n\nACCEPTANCE CRITERIA (the task is done only when these hold):\n" + p.acceptance;
    process.stdout.write(s);
  }
} else if (cmd === "done") {
  const t = tasks.find((x) => String(x.id) === String(id));
  if (!t) {
    console.error("no task with id " + id);
    process.exit(1);
  }
  t.passes = true;
  writeFileSync(file, JSON.stringify(tasks, null, 2) + "\n");
} else if (cmd === "count") {
  process.stdout.write(`${pending(tasks).length} ${tasks.length}`);
} else if (cmd === "next-batch") {
  // P2 fan-out: pending tasks that opt into parallelism (parallel:true) AND whose deps all pass.
  // `parallel:true` is the operator's independence assertion; overlapping files surface as a
  // merge conflict at merge-back (fanout.sh STOPs) — the backstop, so we don't compute glob overlap here.
  const passed = new Set(tasks.filter((t) => t.passes).map((t) => String(t.id)));
  const batch = tasks
    .filter((t) => !t.passes && t.parallel === true && (t.deps ?? []).every((d) => passed.has(String(d))))
    .sort((a, b) => (a.priority ?? 99) - (b.priority ?? 99))
    .map((t) => String(t.id));
  process.stdout.write(batch.join(" "));
} else if (cmd === "prompt-for") {
  const t = tasks.find((x) => String(x.id) === String(id));
  if (!t) { console.error("no task with id " + id); process.exit(1); }
  let s = t.title ?? t.id;
  if (t.acceptance) s += "\n\nACCEPTANCE CRITERIA (the task is done only when these hold):\n" + t.acceptance;
  process.stdout.write(s);
} else {
  console.error("unknown command: " + cmd);
  process.exit(1);
}
