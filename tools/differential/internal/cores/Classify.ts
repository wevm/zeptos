/**
 * Scripts that hold one failure each: statuses, headers that ask to wait, and error bodies of every
 * provider, whole, damaged, and with escaped strings near the room that the Zig has for them.
 * @module
 */
import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

const codes = [
  'context_length_exceeded', 'insufficient_quota', 'usage_not_included', 'cyber_policy', 'invalid_prompt',
  'misalignment_policy_violation', 'bio_policy', 'server_is_overloaded', 'slow_down', 'rate_limit_exceeded', 'server_error',
  'websocket_connection_limit_reached', 'quota_exceeded', 'too_many_requests', 'api_error',
  'deadline_exceeded', 'gateway_timeout', 'service_unavailable', 'overloaded_error', 'rate_limit_error',
  'timeout_error', 'error', 'AI_APICallError', 'response.failed', 'response.incomplete', '', 'x',
  '/reference#description/payment-failed', 'https://paymentauth.org/problems/verification-failed',
  'https://paymentauth.org/problems/session/delta-too-small',
] as const
const statuses = [400, 402, 408, 409, 429, 499, 500, 501, 502, 503, 504, 505, 529, 599, 600] as const
const waits = [
  '1200', '1500.5', '0', '-0', '+5', '.5', '5.', '1e3', '1E-3', '2.5e+2', '-1', '1e', 'e3', '.', '', '1.2.3',
  '999.999999999999', '18446744073709551615', '18446744073709551616000', '18446744073709551615999', '1e400',
  '-1E-400', '-2e-324', '-3e-324', '-24703282292062327e-340', '-24703282292062328e-340', '18446744073709551.999e6',
  '-0.0000024703282292062327999e-318', '00000000000000000000000000000000012', '12345678901234567890123456789012e-10', '1e99999999999999999999',
  ' 7 ', '\t8', '9\n', 'Wed, 21 Oct 2026 07:28:00 GMT', '18446744073709551616', '٣',
] as const

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const code = () => (random.chance(6) ? random.json(1) : random.chance(8) ? random.quote(random.pick(codes)) : JSON.stringify(random.pick(codes)))
  // Strings whose escapes fill the room.
  const long = () => random.pick(['\\n', '\\\\n', '\\/a', '\\u00e9', 'ab\\t', '\\ud83d\\ude00', 'x'.repeat(40) + '\\"']).repeat(random.below(random.pick([20, 700, 2800])))
  const upstream = () => {
    const status = random.chance(9) ? random.json(0) : `${random.pick(statuses)}`
    const key = random.chance(9) ? `"c\\u006fde"` : '"code"'
    const extra = random.chance(6) ? `,"${long()}":1` : ''
    return `${random.pick(['400', '1', '', 'a', '4'])}${random.pick([': ', ': ', ':', ''])}{${random.chance(5) ? '"code":1,' : ''}${key}:${status}${extra}}`
  }
  const message = () =>
    random.chance(random.pick([3, 30])) ? `"${long()}"` : random.chance(6) ? random.json(1) : JSON.stringify(random.chance(2) ? upstream() : random.text())
  const key = (name: string) => (random.chance(12) ? random.quote(name) : `"${name}"`)
  const names = ['type', 'code', 'message', 'error', 'detail', 'response', 'providerError', 'other'] as const
  const object = (depth: number): string =>
    `{${Array.from({ length: random.below(5) }, () => {
      const name = random.pick(names)
      const value =
        name === 'type' || name === 'code'
          ? code()
          : name === 'message' || name === 'detail'
            ? message()
            : name === 'other'
              ? random.chance(4) ? `"${long()}"` : random.json(1)
              : random.chance(10) || depth === 0
                ? random.pick(['null', '1', '[]', '"a"', '{}'])
                : object(depth - 1)
      return `${random.chance(40) ? `"${long()}"` : key(name)}${random.chance(9) ? ' ' : ''}:${value}${random.chance(9) ? '\n' : ''}`
    }).join(random.chance(9) ? ' , ' : ',')}}`
  const body = () => {
    const whole = (random.chance(9) ? ' ' : '') + (random.chance(20) ? random.json(1) : object(3))
    const bytes = new TextEncoder().encode(whole)
    return random.chance(25) ? random.damage(bytes) : bytes
  }
  const wait = () => {
    if (random.chance(2)) return undefined
    if (random.chance(2)) return random.pick(waits)
    const digits = (most: number) => Array.from({ length: random.below(most) }, () => random.below(10)).join('')
    return `${random.pick(['', '', '-', '+'])}${digits(random.pick([4, 26]))}${random.pick(['', '.'])}${digits(random.pick([3, 20]))}${random.pick(['', `e${random.pick(['', '-'])}${random.pick([random.below(30), 300 + random.below(50)])}`])}`
  }
  // A whole error body, as a provider sends one with a 429.
  const plain = () => {
    const error = `{"type":${JSON.stringify(random.pick(codes))},"code":${JSON.stringify(random.pick(codes))},"message":${message()}}`
    return new TextEncoder().encode(random.chance(4) ? error : `{"error":${error}}`)
  }
  const http = () => [
    ...Script.int(random.chance(20) ? random.below(65_536) : random.chance(3) ? 429 : random.pick(statuses), 2),
    ...Script.text(random.chance(3) ? plain() : body()),
    ...Script.maybe(random.chance(5) ? random.pick(['true', 'false', 'True', ' true']) : undefined),
    ...Script.maybe(wait()),
    ...Script.maybe(wait()),
  ]
  const kind = random.below(random.chance(4) ? 11 : 7)
  if (kind < 4) return Uint8Array.from([kind, ...http()])
  if (kind === 4) return Uint8Array.from([4, ...Script.text(body())])
  if (kind === 5) return Uint8Array.from([5, ...Script.text(random.pick(codes))])
  if (kind === 6) {
    const text = random.chance(3) ? random.pick(codes) : upstream()
    return Uint8Array.from([6, ...Script.text(random.pick(codes)), ...Script.text(text)])
  }
  return Uint8Array.from([kind, ...Array.from({ length: 4 }, () => random.below(2))])
}
