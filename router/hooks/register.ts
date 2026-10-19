// model-router: picks the model and effort for every subagent the main session
// (or a lead) dispatches through the Agent tool, in the projects it governs.
// Rules live in ./route.ts; the decision log is the last 300 routes in
// $.store "decisions", mirrored to the JSONL file named by the `logFile`
// option (unset = store only).
// Workflow agents don't go through the Agent tool (a Workflow script names its
// own model per stage); forks always inherit the parent.
import type { Register } from 'claude-code'

import { DEFAULT_PROJECTS, decide, governs } from './route'

const KEEP = 300

export const register: Register = (on, options) => {
  const fromOption = String(options['projects'] ?? '').split(';').map(s => s.trim()).filter(Boolean)
  const projects = fromOption.length ? fromOption : DEFAULT_PROJECTS
  const mode = String(options['mode'] ?? 'enforce') // enforce | log | off
  const logFile = String(options['logFile'] ?? '').trim()

  on('tool.call', { tool: 'Agent' }, async ($, e, next) => {
    if (mode === 'off') return next(e)
    const cwd = await $.session.cwd()
    if (!governs(cwd, projects)) return next(e)

    const d = decide({
      description: e.description,
      prompt: e.prompt,
      subagent_type: e.subagent_type,
      model: e.model,
      effort: e.effort,
    })
    if (d.skip) return next(e)

    const entry = {
      at: new Date(await $.clock.now()).toISOString(),
      cwd,
      type: e.subagent_type ?? 'general-purpose',
      desc: (e.description ?? '').slice(0, 80),
      model: d.model,
      effort: d.effort,
      level: d.level,
      changed: d.changed,
      why: d.why,
      mode,
    }
    try {
      const log = ((await $.store.get('decisions')) as unknown[] | undefined) ?? []
      const kept = [...log, entry].slice(-KEEP)
      await $.store.set('decisions', kept)
      if (logFile) {
        await $.fs.write(
          logFile,
          kept.map(x => JSON.stringify(x)).join('\n') + '\n',
        )
      }
    } catch {
      // logging must never block a dispatch
    }
    $.ui.status(`route: ${entry.type} → ${d.model}/${d.effort}`)

    if (mode !== 'enforce' || d.changed.length === 0) return next(e)
    return next({ ...e, model: d.model, effort: d.effort })
  }).catch(($, e, next) => next(e)) // a router bug must never stop an agent
}
