// Pure routing decision for one Agent tool call: which model and effort a
// subagent runs on. No `$` here, so tests can cover every rule directly.
//
// Three levels (ADR docs/adr/2026-10-08-model-routing.md):
//   cheap    → haiku/low    read-only lookups and extraction: checkable output, no edits
//                           (quality first, owner's ruling 2026-10-08: every edit, even a
//                           colour change, stays on Opus)
//   standard → opus/<role>  the default; effort by role (builder medium, research low)
//   critical → opus/high    risk floor: security, money, data loss, deploy, review,
//                           architecture, ML calibration; reviewers/leads/Plan always
// Sonnet is no default: it is cheaper than Opus per token, but Opus at lower
// effort usually wins on cost per solved task (Anthropic cost guide). A caller
// may still ask for it explicitly where no risk floor applies.
//
// How it decides:
//   1. The agent type sets the level (reviewers/leads/Plan: critical, as a floor;
//      Explore and helpers: cheap; the rest: standard).
//   2. Cheap patterns in the task's head (description + the brief's first 400
//      chars) lower standard work to cheap, unless evidence words, depth words
//      or a long brief forbid it; those also lift a cheap agent to standard.
//   3. Risk patterns in the head set a critical floor (for read-only search
//      agents only a review/judgment task does).
//   4. An explicit caller model is kept unless a critical floor applies; Fable
//      becomes Opus (owner's ruling). `[route:cheap|standard|critical]` in the
//      prompt forces a level, never below the floor. An explicit effort is kept
//      (raised to high under a critical floor).
// Only the head is classified: briefs repeat boilerplate ("verify", "security")
// in their bodies, which would push every builder to critical.

export type Tier = 'haiku' | 'sonnet' | 'opus'
export type Effort = 'low' | 'medium' | 'high' | 'xhigh' | 'max'
export type Level = 'cheap' | 'standard' | 'critical'

export type AgentCall = {
  description?: string
  prompt?: string
  subagent_type?: string
  model?: string
  effort?: string
}

export type Decision = {
  model: Tier
  effort: Effort
  level: Level
  /** what the router changed vs the call; empty when it changed nothing */
  changed: string[]
  /** one-line reason, for the log */
  why: string
  skip?: true
}

const LRANK: Record<Level, number> = { cheap: 0, standard: 1, critical: 2 }
const maxL = (a: Level, b: Level): Level => (LRANK[a] >= LRANK[b] ? a : b)
const ERANK: Record<Effort, number> = { low: 0, medium: 1, high: 2, xhigh: 3, max: 4 }

/** Agent type → [level, effort when standard]. Globs: `*` matches any run. */
export const AGENT: [string, Level, Effort][] = [
  ['*reviewer*', 'critical', 'high'],
  ['*auditor*', 'critical', 'high'],
  ['*verifier*', 'critical', 'high'],
  ['lead', 'critical', 'high'],
  ['Plan', 'critical', 'high'],
  ['Explore', 'cheap', 'low'],
  ['claude-code-guide', 'cheap', 'low'],
  ['statusline-setup', 'cheap', 'low'],
  ['builder', 'standard', 'medium'],
  ['general-purpose', 'standard', 'low'], // research: effort curve is flat on knowledge work
  ['claude', 'standard', 'medium'],
]
const DEFAULT_AGENT: [Level, Effort] = ['standard', 'medium']
/** Agent types whose level is also a floor (a cheap word can't lower them). */
const LEVEL_IS_FLOOR = /reviewer|auditor|verifier|^lead$|^Plan$/
const SEARCH_ONLY = /^(Explore|claude-code-guide)$/

/** Critical floor: getting these wrong is expensive or irreversible. */
export const RISK: [RegExp, string][] = [
  [/\b(security|vulnerab\w*|exploit|cve-|xss|csrf|injection|sanitiz\w*)\b/, 'security'],
  [/\b(auth|authn|authz|authenticat\w*|authoriz\w*|oauth|jwt|otp|session token|access token|refresh token|api key|password|secrets?|credentials?|encrypt\w*|permissions? (model|check|policy)|keychain|keystore|securestore)\b/, 'auth/secrets'],
  [/\b(payment|checkout|billing|refund|invoice|money|currency conversion|price calculation)\b/, 'money'],
  [/\b(migration|schema change|alter table|drop table|data loss|destructive|backfill|irreversible|rm -rf|force[- ]push)\b/, 'data/irreversible'],
  [/\b(deploy\w*|production (deploy|db|database|server|traffic|data)|prod db|release build|eas (build|submit|update)|rollout|rollback|docker image|handoff tar)\b/, 'deploy/release'],
  [/\b(race condition|concurren\w*|deadlock|memory leak|thread safety|flaky)\b/, 'concurrency/flaky'],
  [/\b(architecture|architect|design (doc|decision)|adr\b|cross-cutting|refactor across|system design)\b/, 'architecture'],
  [/\b(review|audit|adversarial|verif(y|ication) (the|that|whether)|root cause|post-?mortem|investigate why)\b/, 'review/judgment'],
  [/\b(calibrat\w*|threshold|inference|preprocess\w*|onnx export|retrain\w*|fine-?tun\w*|training|train(ing)? (run|config|pipeline)|label leakage|data leakage|loss function|held-out|eval (design|metric))\b/, 'ML judgment'],
  [/\b(legal|gdpr|privacy|terms of service|license compliance)\b/, 'legal/privacy'],
]

/** Cheap candidates: read-only and checkable. Edits are never cheap. */
export const CHEAP: [RegExp, string][] = [
  [/\b(find (where|all|every|the file)|locate|where is|which files?|list (all|every|the)|count (the|all|how many)|grep for|look ?up)\b/, 'lookup'],
  [/\b(summari[sz]e (this|the) (file|log|doc|page|output)|extract (the )?(text|list|table)|convert (to|into) (json|csv|markdown))\b/, 'extraction'],
]

/** A task that edits anything: never cheap (quality first). */
const EDIT = /\b(change|edit|fix|add|remove|delete|rename|replace|update|implement|refactor|write|create|move|bump|format|reword|apply|set up)\b/
/** The result will be trusted as evidence, or needs depth: never cheap. */
const EVIDENCE = /\b(verify|confirm|prove|evidence|screenshot|measure|benchmark|reproduce|test results?|gate|on-device|smoke)\b/
const DEEP = /\b(very thorough|thorough|deep|exhaustive|why|how does|analy[sz]e|compare|trade-?offs?)\b/

const HEAD_CHARS = 400
const LONG_BRIEF = 6000

export function globMatch(glob: string, s: string): boolean {
  const re = new RegExp('^' + glob.split('*').map(p => p.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('.*') + '$')
  return re.test(s)
}

export function normTier(model?: string): Tier | 'fable' | undefined {
  if (!model) return undefined
  const m = model.toLowerCase()
  if (m.includes('fable') || m.includes('mythos')) return 'fable'
  if (m.includes('opus') || m === 'best') return 'opus'
  if (m.includes('sonnet')) return 'sonnet'
  if (m.includes('haiku')) return 'haiku'
  return undefined // inherit / unknown: the router decides
}

export function decide(call: AgentCall): Decision {
  const type = call.subagent_type ?? 'general-purpose'
  if (type === 'fork') {
    return { model: 'opus', effort: 'high', level: 'standard', changed: [], why: 'fork inherits the parent', skip: true }
  }
  const prompt = call.prompt ?? ''
  const head = `${call.description ?? ''}\n${prompt.slice(0, HEAD_CHARS)}`.toLowerCase()

  // 1. level from the agent type
  const row = AGENT.find(([g]) => globMatch(g, type))
  let level: Level = row?.[1] ?? DEFAULT_AGENT[0]
  const roleEffort: Effort = row?.[2] ?? DEFAULT_AGENT[1]
  const reasons: string[] = [`${type}→${level}`]
  let floor: Level = LEVEL_IS_FLOOR.test(type) ? level : 'cheap'

  // 3. risk floor first, so a cheap word can't undercut it
  const readOnly = SEARCH_ONLY.test(type)
  const risk = RISK.find(([re, why]) => (!readOnly || why === 'review/judgment') && re.test(head))
  if (risk) {
    floor = 'critical'
    reasons.push(`risk:${risk[1]}`)
  }

  // 2. cheap patterns lower standard work, unless evidence/depth/length forbid it
  const blocker = EVIDENCE.test(head) ? 'evidence' : !readOnly && EDIT.test(head) ? 'edit' : DEEP.test(head) || prompt.length > LONG_BRIEF ? 'deep/long' : undefined
  const cheap = CHEAP.find(([re]) => re.test(head))
  if (cheap && !risk && level === 'standard') {
    if (blocker) reasons.push(`cheap:${cheap[1]} blocked by ${blocker}`)
    else {
      level = 'cheap'
      reasons.push(`cheap:${cheap[1]}`)
    }
  } else if (level === 'cheap' && blocker) {
    level = 'standard'
    reasons.push(`${blocker}→standard`)
  }
  level = maxL(level, floor)

  // 4. caller intent
  const forced = /\[route:(cheap|standard|critical)\]/i.exec(prompt)?.[1]?.toLowerCase() as Level | undefined
  const explicit = normTier(call.model)
  let model: Tier | undefined
  if (forced) {
    level = maxL(forced, floor)
    reasons.push(forced === level ? `forced:${forced}` : `forced:${forced} refused (floor ${floor})`)
  } else if (explicit === 'fable') {
    level = maxL(level, 'standard')
    reasons.push('fable→opus (ruling: no Fable)')
  } else if (explicit && floor === 'critical' && explicit !== 'opus') {
    reasons.push(`caller:${explicit} raised to floor critical`)
  } else if (explicit) {
    model = explicit
    level = explicit === 'haiku' ? maxL('cheap', floor) : maxL(level === 'cheap' ? 'standard' : level, floor)
    reasons.push(`caller:${explicit}`)
  }
  model ??= level === 'cheap' ? 'haiku' : 'opus'
  if (level === 'critical') model = 'opus'

  const byLevel: Effort = level === 'cheap' ? 'low' : level === 'critical' ? 'high' : roleEffort
  let effort: Effort = byLevel
  const asked = call.effort as Effort | undefined
  if (asked && asked in ERANK) effort = level === 'critical' && ERANK[asked] < ERANK.high ? 'high' : asked

  const changed: string[] = []
  if (normTier(call.model) !== model) changed.push(`model ${call.model ?? '(default)'}→${model}`)
  if (call.effort !== effort) changed.push(`effort ${call.effort ?? '(default)'}→${effort}`)
  return { model, effort, level, changed, why: reasons.join(', ') }
}

/** Is this session's project one the router governs? Paths compared case- and slash-insensitively. */
export function governs(cwd: string, projects: string[]): boolean {
  const n = (p: string) => p.replace(/\\/g, '/').replace(/\/+$/, '').toLowerCase()
  const c = n(cwd)
  return projects.some(p => c === n(p) || c.startsWith(n(p) + '/'))
}

/** No project is governed unless configured (plugin option `projects`). */
export const DEFAULT_PROJECTS: string[] = []
