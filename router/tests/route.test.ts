// Pure tests of the routing decision.
import { describe, expect, test } from 'claude-code/testing'

import { decide, governs } from '../hooks/route'

const r = (description: string, subagent_type?: string, extra: Record<string, string> = {}) =>
  decide({ description, prompt: extra.prompt ?? description, subagent_type, model: extra.model, effort: extra.effort })

describe('base tiers by agent type', () => {
  test('reviewers, leads and Plan run on opus/high', () => {
    for (const t of ['app-reviewer', 'classifier-reviewer', 'api-contract-auditor', 'lead', 'Plan']) {
      const d = r('look at the diff', t)
      expect([t, d.model, d.effort]).toEqual([t, 'opus', 'high'])
    }
  })
  test('a cheap word cannot lower a reviewer', () => {
    expect(r('rename check in the diff', 'classifier-reviewer').model).toBe('opus')
  })
  test('builder defaults to opus/medium, research to opus/low', () => {
    const d = r('Add pagination to the orders list', 'builder')
    expect([d.model, d.effort]).toEqual(['opus', 'medium'])
    const g = r('Research how Expo handles OTA rollouts in 2026', 'general-purpose')
    expect([g.model, g.effort]).toEqual(['opus', 'low'])
  })
  test('Explore lookups run on haiku/low', () => {
    const d = r('Find where the auth header is set', 'Explore')
    // "auth header" is not an auth/secrets risk word on its own; lookups stay cheap
    expect([d.model, d.effort]).toEqual(['haiku', 'low'])
  })
  test('a thorough Explore goes to opus/low', () => {
    const d = r('Very thorough: how does the cart sync work across screens', 'Explore')
    expect([d.model, d.effort]).toEqual(['opus', 'low'])
  })
  test('unknown types default to opus/medium', () => {
    const d = r('Wire the regions domain', 'domain-wirer')
    expect([d.model, d.effort]).toEqual(['opus', 'medium'])
  })
})

describe('cheap patterns', () => {
  test('quality first: edits never go to haiku, even trivial ones', () => {
    expect(r('Change the button color to red', 'builder').model).toBe('opus')
    expect(r('Fix typo in README', 'builder').model).toBe('opus')
    expect(r('Rename variable foo to bar in utils.ts', 'builder').model).toBe('opus')
  })
  test('read-only lookups and extraction by a general agent go to haiku', () => {
    expect(r('Look up which files import the cart store', 'general-purpose').model).toBe('haiku')
    expect(r('Summarize the log at reports/run.log', 'general-purpose').model).toBe('haiku')
  })
  test('an Explore lookup mentioning an edit verb stays cheap (it cannot edit)', () => {
    expect(r('Find where we update the cart badge', 'Explore').model).toBe('haiku')
  })
  test('evidence words keep it on opus', () => {
    expect(r('Change the button color and verify with a screenshot', 'builder').model).toBe('opus')
  })
  test('a long brief keeps it on opus', () => {
    const long = 'Change the button color. ' + 'x'.repeat(7000)
    expect(decide({ description: 'Change the button color', prompt: long, subagent_type: 'builder' }).model).toBe('opus')
  })
})

describe('risk floor', () => {
  test('security, money, data and deploy go to opus', () => {
    expect(r('Security review of the upload endpoint', 'general-purpose').model).toBe('opus')
    expect(r('Fix refund rounding in checkout', 'builder').model).toBe('opus')
    expect(r('Write the migration that drops the legacy table', 'builder').model).toBe('opus')
    expect(r('Prepare the production deploy bundle', 'builder').model).toBe('opus')
    expect(r('Store the refresh token in SecureStore', 'builder').model).toBe('opus')
    expect(r('Retune the auto-assign threshold calibration', 'builder').model).toBe('opus')
  })
  test('classifier inference, preprocessing, training and export are critical', () => {
    expect(r('Fix the inference batching bug', 'builder').level).toBe('critical')
    expect(r('Change preprocessing of the title field', 'builder').level).toBe('critical')
    expect(r('Set up the retraining job', 'builder').level).toBe('critical')
    expect(r('Run the ONNX export for v6', 'builder').level).toBe('critical')
  })
  test('risk beats a cheap word', () => {
    expect(r('Rename the password field', 'builder').model).toBe('opus')
  })
  test('a path that merely mentions production is not a deploy', () => {
    expect(r('Add a docstring to production/app/config.py', 'builder').effort).toBe('medium')
  })
  test('only the head is classified, not boilerplate in the body', () => {
    const prompt = 'Change the badge color on the cart tab.\n' + 'filler '.repeat(80) + '\nRules: never touch auth, payments or production deploys.'
    const d = decide({ description: 'Badge color', prompt, subagent_type: 'builder' })
    expect([d.model, d.level]).toEqual(['opus', 'standard'])
  })
})

describe('caller intent', () => {
  test('an explicit model above the decision is kept', () => {
    expect(r('Fix typo in README', 'builder', { model: 'opus' }).model).toBe('opus')
  })
  test('an explicit model below the floor is raised', () => {
    const d = r('Fix refund rounding', 'builder', { model: 'haiku' })
    expect(d.model).toBe('opus')
    expect(d.why).toContain('raised to floor')
  })
  test('fable becomes opus', () => {
    expect(r('Design the module boundary', 'general-purpose', { model: 'fable' }).model).toBe('opus')
  })
  test('[route:x] forces a level, but not below the floor', () => {
    expect(decide({ description: 'Big refactor', prompt: '[route:cheap] Big refactor of screens', subagent_type: 'builder' }).model).toBe('haiku')
    expect(decide({ description: 'Refund fix', prompt: '[route:cheap] refund fix', subagent_type: 'builder' }).model).toBe('opus')
  })
  test('an explicit cheaper model is kept where no floor applies', () => {
    expect(r('Add pagination', 'builder', { model: 'sonnet' }).model).toBe('sonnet')
    const h = r('Add pagination', 'builder', { model: 'haiku' })
    expect([h.model, h.effort]).toEqual(['haiku', 'low'])
  })
  test('an explicit low effort is raised under a critical floor', () => {
    expect(r('Fix refund rounding', 'builder', { effort: 'low' }).effort).toBe('high')
  })
  test('an explicit effort is kept', () => {
    expect(r('Add pagination', 'builder', { effort: 'high' }).effort).toBe('high')
  })
  test('no change is reported when the call already matches', () => {
    expect(r('Add pagination', 'builder', { model: 'opus', effort: 'medium' }).changed).toEqual([])
  })
  test('forks are skipped', () => {
    expect(r('anything', 'fork').skip).toBe(true)
  })
})

describe('governed projects', () => {
  const P = ['E:/kb', 'E:/video-pipeline', 'E:/work/project-b']
  test('matches roots and subdirectories, any slash or case', () => {
    expect(governs('E:\\kb', P)).toBe(true)
    expect(governs('e:/video-pipeline/ui', P)).toBe(true)
    expect(governs('E:\\work\\Project-B\\src', P)).toBe(true)
  })
  test('leaves other projects alone', () => {
    expect(governs('E:\\work\\mobile app', P)).toBe(false)
    expect(governs('E:/kbx', P)).toBe(false)
  })
  test('governs nothing by default', () => {
    expect(governs('E:/kb', [])).toBe(false)
  })
})

describe('verifier briefs', () => {
  test('a general-purpose verifier routes critical by its description', () => {
    const d = r('Verify the rendered episode audio', 'general-purpose')
    expect([d.model, d.effort]).toEqual(['opus', 'high'])
    expect(r('Review the target ledger and output', 'general-purpose').model).toBe('opus')
  })
})
