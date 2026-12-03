# model-router (Claude Code mod)

> **Retired 2026-10-20.** Kept for reference: its own decision log showed it saved nothing, so it no longer runs. Everything below describes it as it was in October 2026.

Picks the model and effort for every subagent dispatched through the Agent tool, before it spawns. Pure regex rules, no LLM call, so routing costs zero tokens. Rationale: `docs/adr/2026-10-08-model-routing.md`.

| Level | Model / effort | Typical work |
|---|---|---|
| cheap | haiku / low | read-only lookups and extraction, never edits |
| standard | opus / role effort (builder medium, research low) | everything else |
| critical | opus / high (a floor) | security, secrets, money, data loss, deploy, concurrency, architecture, review, ML calibration, legal; reviewer/auditor/verifier/lead/Plan agents |

## Files

- `hooks/route.ts`: the pure decision function `decide()` and `governs()`. All rules live here.
- `hooks/register.ts`: the `tool.call` hook on the Agent tool. It rewrites `model`/`effort` in `enforce` mode, keeps the last 300 decisions in the mod store and optionally mirrors them to a JSONL file. A router bug falls through to the original call.
- `tests/route.test.ts`: unit tests of every rule.
- `.claude-plugin/plugin.json`: options `projects` (semicolon-separated roots; empty = govern nothing), `mode` (`enforce` | `log` | `off`), `logFile`.

## Use

```bash
claude plugin test router        # run the tests
claude --plugin-dir ./router     # load it for one session
```

To load it in every session, copy the directory to `~/.claude/skills/model-router/` (skills-dir plugins auto-load), then set `projects` with `claude plugin configure model-router`.

Only the description plus the brief's first 400 characters are classified, so write the objective on the brief's first line. `[route:cheap|standard|critical]` in a prompt forces a level, never below a critical floor.
