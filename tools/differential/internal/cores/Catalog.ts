/**
 * Scripts that look up a provider and its models, route them on each harness, and move the base URL.
 * @module
 */
import * as Fs from 'node:fs'
import * as Path from 'node:path'

import type * as Random from '../Random.ts'
import * as Script from './Script.ts'

const list = Fs.readFileSync(Path.join(import.meta.dirname, '../../../../blood/core/catalog/providers.inc'), 'utf8')
const providers = list.slice(0, list.indexOf('\n\n')).split('\n').map((line) => line.split('\t'))
const lines = list.slice(list.indexOf('\n\n') + 2).split('\n')

/** Writes one script. */
export function script(random: Random.Random): Uint8Array {
  const provider = random.pick(providers)
  const url = () =>
    random.pick([
      'http://proxy', 'http://proxy/v1', 'http://proxy/anthropic', 'https://api.example/v1', 'https://api.example/anthropic', 'https://api.example', 'https://api.example/v10', '/v1', 'v1', `${provider[3]}x`, `http://proxy/${provider[3]?.split('/').pop()}`,
    ])
  const line = () => {
    const word = random.pick(['messages', 'responses', 'chat', 'interactions', 'other', ''])
    return random.chance(3)
      ? [random.pick(['m', '', 'a/b']), random.pick(['1000', '0', '', '+5', '1_0', '4294967296', '-1']), word, random.pick(['1/2', '1', '/', '1/2 3'])].slice(0, 1 + random.below(4)).join(' ')
      : random.pick(lines)
  }
  const query = () => [
    ...Script.int(random.below(65_536), 2),
    ...Script.text(random.chance(4) ? random.pick(['m', 'gpt-5', 'x y', random.pick(lines).split(' ')[0] ?? '', random.pick(lines).slice(0, 12)]) : ''),
    random.below(9),
    ...Script.maybe(random.chance(2) ? url() : undefined),
  ]
  return Uint8Array.from([
    ...Script.text(random.chance(5) ? random.pick(['', 'x', 'openai ', 'ollama', 'OpenAI']) : (provider[0] ?? '')),
    ...Script.text(line()),
    ...Script.text(url()),
    random.below(4),
    random.below(4),
    ...Script.text(url()),
    random.below(64),
    ...Array.from({ length: random.below(5) }, query).flat(),
  ])
}
