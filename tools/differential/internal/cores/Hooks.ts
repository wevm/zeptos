/**
 * Scripts that hold the answers of an event's hooks: every field, now and then twice, of another kind
 * or for another event.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

const events = ['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'Stop'] as const

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const event = random.below(5)
  const object = (members: readonly (readonly [string, () => string])[]) => {
    const held = members.filter(() => random.chance(2))
    if (random.chance(15)) held.push(random.pick(members))
    return `{${held
      .map(([name, value]) => {
        const text = random.chance(25) ? random.json(1) : random.chance(25) ? 'null' : value()
        return `${random.chance(9) ? random.quote(name) : `"${name}"`}:${text}`
      })
      .join(random.chance(9) ? ' , ' : ',')}}`
  }
  const text = () => random.quote(random.text())
  const specific = () =>
    object([
      ['hookEventName', () => `"${random.chance(6) ? random.pick(events) : events[event]}"`],
      ['permissionDecision', () => `"${random.pick(['allow', 'ask', 'deny', 'deny', 'other'])}"`],
      ['permissionDecisionReason', text],
      ['updatedInput', () => (random.chance(5) ? random.json(1) : `{"a": ${random.json(1)}}`)],
      ['additionalContext', text],
      ['updatedToolOutput', text],
      ['other', () => random.json(1)],
    ])
  const answer = () =>
    random.chance(20)
      ? random.json(1)
      : object([
          ['decision', () => `"${random.pick(['block', 'approve', 'other'])}"`],
          ['reason', text],
          ['hookSpecificOutput', specific],
          ['hookSpecificOutput', specific],
          ['continue', () => 'true'],
        ])
  const answers = new TextEncoder().encode(
    random.chance(20) ? random.json(2) : `[${Array.from({ length: random.below(5) }, answer).join(', ')}]`,
  )
  return Uint8Array.from([
    event,
    ...Script.text(random.chance(20) ? random.damage(answers) : answers),
    ...Script.text(random.chance(5) ? random.text() : random.pick(events)),
    random.below(32),
  ])
}
