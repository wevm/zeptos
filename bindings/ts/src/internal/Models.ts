/**
 * What a provider's definition says of one model: its context window, its protocol, and its price.
 * @module
 */
import type * as Provider from '../Provider.js'

/** The protocol each word of a model's line stands for. */
const words: Readonly<Record<string, Provider.Protocol>> = {
  chat: 'openai-chat-completions',
  interactions: 'gemini-interactions',
  messages: 'anthropic-messages',
  responses: 'openai-responses',
}

/** What `models` knows of the model `id`, as `readModel` in `src/core/catalog.zig` reads a line. */
export function find(
  models: Provider.define.Options['models'],
  id: string,
): Provider.define.Model | undefined {
  if (typeof models !== 'string')
    return models && Object.hasOwn(models, id) ? models[id] : undefined
  // The first and the last line may lack the break that ends every other one.
  const lines = `\n${models}\n`
  const at = lines.indexOf(`\n${id} `)
  // An id with a line break names no model, and would match across lines.
  if (at < 0 || id.includes('\n')) return undefined
  const start = at + id.length + 2
  const [window, ...rest] = lines.slice(start, lines.indexOf('\n', start)).split(' ')
  return {
    contextWindow: Number(window),
    // Only a price holds a slash.
    price: rest.find((part) => part.includes('/')),
    protocol: words[rest[0] ?? ''],
  }
}
