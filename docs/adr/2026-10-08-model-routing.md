# Subagent model routing: cheap / standard / critical, enforced by the model-router mod

**Status:** Retired 2026-10-20 (the router's own log showed no savings)
**Date:** 2026-10-08
**Deciders:** Cătălin Friptu (asked for it), Claude (research + implementation)

> Each subagent dispatched in the governed projects is routed to cheap (Haiku / low effort), standard (Opus at a role effort: builder medium, research low) or critical (Opus / high). A deterministic, zero-token classifier in the `model-router` mod (`router/`) decides from the agent type and the task's head, with a risk floor. This supersedes an earlier "everything on Opus, no cost tiering" ruling.

## Context

- Running Opus for every subagent was eating the usage window. The ask: route tasks to models the way experienced users do, e.g. a security task to Opus and a colour change to Haiku.
- The earlier ruling put everything on Opus because a cheaper experimental model burned tokens without progress, and a Haiku agent had once fabricated evidence.
- Research (sources below):
  - **Per-task router classifiers are niche.** Anthropic's own cost levers are, in order: cache, effort, re-running failures at higher effort, the advisor tool, an orchestrator. A router is not among them. Anthropic also measures cost per *solved* task, where a bigger model at low effort often beats a smaller one.
  - **The mainstream practice:** one strong default (Opus); effort tuned first; a fixed tier per role in agent frontmatter, with Haiku for deterministic tasks; escalation on a failure signal.
  - **Claude Code's built-in Explore** used to run on Haiku and now **inherits the main model**, so every exploration in an Opus session runs on Opus. The docs suggest a custom `model: haiku` Explore for cheap search.
  - **Effort:** on coding benchmarks, `medium` costs much less than `high` for a small accuracy drop; on knowledge work the curve is nearly flat.
  - **Failure modes of cheap routing:** a low-effort or small executor stops noticing that it is stuck; self-reports are claims, not evidence; escalation works only with a real checker.
- Measured locally in headless runs: an Explore lookup routed to Haiku cost a small fraction of the Opus main loop of the same run, and a security review routed to Opus/high in the same session was correct. The main session's own context dominates spend.

## Decision

1. **Three levels:**
   - cheap → `haiku`/`low`: lookups and extraction. Its output must be checkable by the caller.
   - standard → `opus` with a role effort: builder `medium`, general-purpose (research) `low`, others `medium`.
   - critical → `opus`/`high`, as a floor:
     - security, auth/secrets, money, migrations or data loss, deploy/release, concurrency/flaky;
     - architecture, review/judgment, ML calibration/eval design, legal/privacy;
     - every `*reviewer*`, `*auditor*`, `*verifier*`, `lead` and `Plan` agent.

   **Sonnet is not a default.** It is cheaper than Opus per token, but Opus at a lower effort usually wins per solved task. A caller can still name it where no floor applies.
2. **Enforcement: the `model-router` mod.** Its `tool.call` hook on the Agent tool rewrites `model` and `effort` before spawn, in sessions whose cwd is under the governed projects (option `projects`).
   - The classifier is deterministic regexes over the description plus the brief's first 400 characters. It costs no tokens and is unit-tested (`router/tests/`). Brief bodies repeat boilerplate ("verify", "security"), which would push every builder to critical, so only the head is read.
   - The **brief's first line states the objective**. This was already the brief format in `orchestrating-agents`.
3. **Caller intent:**
   - An explicit `model` is kept unless a critical floor applies; then it becomes Opus.
   - Fable becomes Opus (owner's ruling).
   - `[route:cheap|standard|critical]` in the prompt forces a level, never below the floor.
   - An explicit effort is kept, raised to `high` under a critical floor.
4. **Evidence stays expensive:** evidence words (verify, screenshot, measure, gate, on-device…) or depth words in the head block the cheap level. Haiku never produces a claim that a gate passed.
5. **Escalate on failure, not up front:** a cheap or standard agent that fails its check is re-dispatched one level up (`[route:standard]` / `[route:critical]`) with the failure output. It is not retried at the same level.
6. **Log:** every decision is kept in the mod store (last 300: agent type, level, model, effort, why, what changed) and optionally mirrored to a JSONL file (option `logFile`). Review it after a week of use.
7. **Not routed:**
   - the main session: per-turn switching breaks the prompt cache, which is model-scoped;
   - Workflow-script agents: a script names its own model per stage;
   - forks: they inherit their parent.

## Consequences

**We commit to:**
- Measuring before widening: after about a week, read the decision log and the cost of each session; re-tune the patterns where a level was wrong; add more projects only after that review.
- Keeping the mod's patterns and this ADR in sync. `route.ts` is the single source of the rules.

**We rule out (without a follow-up ADR):**
- An LLM-based router (it costs tokens per dispatch, publishes no accuracy, and adds latency).
- Haiku for verification, review or any evidence-bearing report.
- Per-turn main-session model switching.

## Alternatives considered

- **Keep everything on Opus and tune only effort:** this is the mainstream answer, and it is partly adopted: standard is Opus at a role effort. It leaves exploration on Opus for no gain, though, and lookups are the high-volume calls.
- **Fixed tiers in agent frontmatter only:** that is the documented, stable way. But one `builder` agent does both colour changes and payment fixes, so a per-call decision is needed. The mod gives that per call while still keying on role.
- **A PreToolUse command hook with `updatedInput`:** issue reports conflict on whether it applies to the Agent tool, and it is undocumented with `permissionDecision` unset. The mod's `tool.call` rewrite of the Agent tool's own `model`/`effort` fields is documented and was verified in a live run.
- **`opusplan` / advisor mode:** those are main-session modes, not subagent routing. Advisor escalation failed to trigger from small executors in Anthropic's own data.

## Revisit when

- The decision log shows misroutes (a cheap agent failing its check, a critical floor on trivial work) more than occasionally.
- Anthropic changes the price ratio or the effort curve, or Explore's default model changes again.
- The main session's effort default is lowered from `high` to `medium`, which is the bigger lever and is the owner's call.

## Sources

- Pricing: https://platform.claude.com/docs/en/about-claude/pricing
- Choosing a model: https://platform.claude.com/docs/en/about-claude/models/choosing-a-model
- Cost vs intelligence: https://platform.claude.com/docs/en/about-claude/models/optimizing-for-cost-and-intelligence
- Model config and effort: https://code.claude.com/docs/en/model-config
- Subagents (model precedence, custom Explore): https://code.claude.com/docs/en/sub-agents
- Costs: https://code.claude.com/docs/en/costs
- Advisor: https://code.claude.com/docs/en/advisor
- Router cost/accuracy caveats: https://docs.litellm.ai/blog/auto-router-harness-aware-classification

## Amendment (same day, 2026-10-08): quality first, cache fixes

The owner's ruling: best quality first; price matters only when the usage window runs out. A transcript analysis of **7.7B tokens** showed the window drains from overhead, not work: **96% of tokens were cache re-reads**. Generation was a small share; subagents, very long main-session contexts, expired-cache rewrites and failed or contended device agents made up most of the rest.

Changes:
1. **Cheap = read-only only.** Haiku gets lookups and extraction. Every edit, colour changes included, stays on Opus (an `EDIT` verb in the head blocks the cheap level, except for read-only search agents).
2. **The router also governs the mobile-app project**, where most of the burn was. The router only lowers read-only lookups and raises risky work.
3. **`subagentPromptCacheTtl: "1h"`** in user settings gives subagents the same 1-hour cache as the main session.
4. **A cache keep-alive mod** sends an idle main session a `[keepalive]` prompt shortly before the cache expires, only above a context-size threshold and a bounded number of times per idle stretch. Each ping re-reads the cached context cheaply instead of a full rewrite on return. RAG prompt hooks ignore keepalive turns. (Not included in this repo.)
5. **`autoCompactWindow`** is a backstop. The primary rule, in `orchestrating-agents` "Token hygiene", is a handoff and `/clear` at natural breaks.
6. **Token-hygiene rules in the skill:** spawn device/GPU workers only when the lock is free, keep tool output small, and give one bounded task per subagent.

Not changed: main-session effort stays `high` (the owner's quality call).

**Outcome:** retired 2026-10-20. The decision log showed no savings; the code stays in `router/` as a record.
