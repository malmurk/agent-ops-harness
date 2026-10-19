---
name: orchestrating-agents
description: Use when deciding whether to do work yourself or hand it to subagents, and on which model and effort — a change spanning several files, a wide investigation, multi-page research, a long serial device/browser loop, parallel independent tracks, or a multi-day campaign.
---

# Orchestrating agents

## The model

You are the one agent the user talks to. You hold the project understanding, make the decisions, and delegate bounded chunks by size, each on the cheapest model that can do it reliably. Subagents return conclusions, not transcripts.

Your context window is a budget, not a scarcity: current Opus models have a very large window and steady instruction following across it. But **you are also the biggest cost**: every turn re-reads your whole context on Opus. Read what you need to understand and decide (the files you'll change, a screenshot, a gate's output). Delegate work whose raw material you'd only need the conclusion of, especially reading-heavy search, to a cheap agent. Delegation still multiplies time and tokens, and Opus delegates more readily than needed. When unsure, pick the smaller row below.

## Route by size

| Size | Examples | Who does it |
|---|---|---|
| Small: a handful of tool calls, files known | config edit, one-file fix, a lookup, judging a screenshot or diff | you, inline |
| Medium: one change over a few files, or a search whose raw output you don't need | bug fix + test, one component, "find every caller of X", one research question | one subagent: `builder` (code), `Explore` (search), `general-purpose` (web research) |
| Parallel: 2–3 genuinely independent tracks | three screens, each in its own worktree | 2–3 builders at once, launched in one message |
| Serial resource: one device, one logged-in browser, one GPU, one release build | device runs, release checks, training, long screenshot loops | ONE executor that owns the resource (a lock) and appends to a checkpoint file per unit |
| Campaign: many rounds over days that would eat most of your window | a multi-stream UI redesign | optional `lead` with `TARGET.md` + `LEDGER.md` |

Code subagents each get their own worktree, made the way the project's CLAUDE.md says. Run long work in the background and keep talking with the user meanwhile.

## Route by model and effort

Three levels (ADR `docs/adr/2026-10-08-model-routing.md`):

| Level | Model / effort | Use for |
|---|---|---|
| cheap | `haiku` / `low` | read-only lookups ("find where X", "which files"), extraction/summaries of a known file: output you will check. **Never edits**: quality first, so even a colour change runs on Opus |
| standard | `opus` / role effort: builder `medium`, research `low` | normal implementation, bug fixes, web research, anything not clearly cheap or critical |
| critical | `opus` / `high` | security, auth/secrets, money, migrations/data loss, deploy/release, concurrency/flaky, architecture, review/verification, ML calibration, legal; every reviewer, auditor, verifier, `lead`, `Plan` |

- **In governed projects the `model-router` mod applies this automatically** to every Agent call (`router/` in this repo). It reads the description and the brief's first ~400 characters, so **put the objective first** and keep boilerplate (rules, "never touch auth") below it. Override with `[route:cheap|standard|critical]` in the prompt or an explicit `model`. Neither goes below a critical floor. Elsewhere, set `model`/`effort` on the Agent call yourself by the same table.
- **Sonnet is not a default:** it is cheaper per token, but Opus at lower effort usually wins per solved task.
- **Haiku never produces evidence.** No gate verdicts, reviews or "it works" claims from a cheap agent; you or an Opus agent check its output.
- **Escalate on a failure signal, not up front.** When a cheap or standard agent's result fails its check (gate red, wrong answer, BLOCKED), re-dispatch one level up with the failure output. Don't retry at the same level, and don't pre-emptively send everything to critical.
- **Effort is the first lever.** `xhigh`/`max` only for unattended multi-hour runs or a measured gain.
- **Your own effort** is the session setting (`/effort`). Main-session model switching per turn is out: the prompt cache is model-scoped.
- Workflow scripts name a model per `agent()` stage. Use the same table there.

## Token hygiene (what actually burns the usage window)

A transcript analysis of 7.7B tokens found **96% of tokens were cache re-reads of context**, not generation. The window drains in proportion to context size × number of requests, so the waste is long-lived contexts and idle caches, not hard thinking. Quality-neutral rules:

- **Reset the main loop at natural breaks.** Between tasks, or when context passes ~250k, write the handoff (`.orchestration/HANDOFF-<date>.md` or the project's state file), then ask the user to `/clear`. Auto-compaction (`autoCompactWindow`) is only the backstop.
- **Caches:** give subagents the same 1-hour prompt-cache TTL as the main session (`subagentPromptCacheTtl`). A subagent should not sit in one blocking wait longer than the Bash cap; long builds run detached and are polled.
- **Spawn a device/GPU worker only when its lock is free.** Agents that wait on, or lose, a contended slot mostly end BLOCKED and still bill their context.
- **Keep tool output small:** `head`/`tail`, narrow greps, `--stat` before full diffs, cropped or downscaled screenshots. Every line of output is re-read on every later turn of that agent.
- **Short agents beat long ones:** one bounded task per subagent. Start a fresh agent for the next step rather than continuing one past ~200k.

## Briefs

Write each brief so a fresh agent can rerun it verbatim after a crash:

1. **First line: the objective in one sentence** (it is also what the router classifies), plus what done looks like (the observable result).
2. Inputs as paths or URLs; never paste file contents.
3. The project rules that matter for this task. Agents load CLAUDE.md/AGENTS.md but not your conversation.
4. Report contract: verdict first, then `file:line`/URL findings, with a line cap.
5. Stop condition: an issue that survives 3 attempts → report BLOCKED with the real error output.
6. Any device, build or network wait runs under `timeout`, and the whole run gets a wall-clock cap. A hung worker blocks its parent.

For long unattended runs, put the task, the guardrails and the exit criteria in one message, then "don't stop until done". The exit criteria must be something the agent can check itself by running the thing. Keep the task list in a file.

## Verification: once, by the consequence

- The builder runs the gates and pastes their summary lines. You read the diff and the gate lines. Re-run a gate yourself only when a claim looks off.
- For UI, look at the rendered screenshot yourself. Pixels catch defects that workers and leads mark PASS.
- Device evidence must prove which binary ran: install output plus the on-device build hash, compared with the build.
- One reviewer pass only for risky diffs: auth, payments, money, checkout, inference/calibration, cross-cutting refactors, or anything over ~300 changed lines. Don't review every change, and don't review the reviewer.
- Don't add "double-check" or "verify again" steps. The model already checks its own work, and extra rounds add time without catching more. The check that pays is consuming the real artifact.
- A gate that can only pass is not a gate.

## Steering running agents

- Steer a running agent with SendMessage. Messages queue until its next tool round, so an agent blocked on a foreground child reads them late. Put any ruling that must stick into the LEDGER or brief as well.
- SendMessage to a FINISHED agent restarts it in the background, and its result comes to you, not to whoever launched it. Inside a lead, follow-ups are fresh foreground workers.
- A hung foreground worker blocks its parent: find it and `TaskStop` it. `TaskStop` is also how you halt an agent; a STOP message waits behind its current call.
- A session-limit reset kills every agent. Wait for the reset, then relaunch from the checkpoint/LEDGER and the brief file, not from memory of the run. A resume that fails twice gets a fresh relaunch instead.

## Ledgers and handoff

- Campaigns and serial phases keep `LEDGER.md` with three sections: **Completed / Remaining / Next steps**. Each line names a path, branch, sha or agent id; no prose.
- Keep ledgers short: every fresh agent re-reads them in full. Fold closed rounds into a short CLOSED block.
- Before a session ends with work in flight, refresh `.orchestration/HANDOFF-<date>.md`: state, rules in force, resume prompt.

## Concurrency and shared resources

- At most 2–3 agents doing heavy work at once. More hits the account rate limit, and killed agents cost more to resume than queueing would have. Cheap (Haiku) lookups don't count against this.
- One owner per serial resource lock (devices, GPU, a logged-in browser), machine-wide. The agent acquires the lock itself; a lock held by a lead covers its workers.

## Leads (optional)

Use a lead only for a campaign that would otherwise fill your window over days. Dispatch it with the `TARGET.md` path and nothing pasted. The lead runs at most 3 foreground workers, routes them by the same model table, keeps the ledger, reports verdict-first, and never pushes or merges. Close the target on your own look at the artifact, not on the lead's word. Never go deeper than lead → worker.

Platform facts (checked on the Claude Code version in use when this was written; re-check on upgrade):
- A background worker's completion goes to the top-level session, so leads dispatch workers in the foreground (several Agent calls in one message for parallelism).
- Subagents can't Write report-style `.md` files; reports come back as text and you write them to disk.
- Leads don't have the Workflow tool.
- The Agent tool's `isolation: "worktree"` clones the session's repo, and a worktree never contains gitignored data/models.

## Workflow tool

Depth comes from dynamic workflows Claude builds per task, not from standing role layers. The Workflow tool runs only when the user opts in ("use a workflow"). It suits a fan-out with a known shape (N files × review → verify): put cheap stages (scan, extract) on `haiku` and judgment stages on `opus`. It is token-heavy, so save it for the biggest jobs. It runs from the main session; leads can't call it.
