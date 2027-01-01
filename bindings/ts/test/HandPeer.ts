/**
 * The hand side of `tests/golden/hand-direct-exec` over the stdio transport, played from its
 * recorded frames, as the peer in `bindings/zig/host/hand.zig`'s test plays it over a socket: it sends the
 * recorded catalog, answers each request with the next recorded reply under the request's id, and
 * publishes the brain's frames, one per line, when its input closes.
 * Run as `node test/HandPeer.ts OUT`.
 * @module
 */
import * as Fs from 'node:fs'
import * as Readline from 'node:readline'

const golden = new URL('../../../tests/golden/hand-direct-exec/frames.jsonl', import.meta.url)
const lines = Fs.readFileSync(golden, 'utf8').trimEnd().split('\n')
const hand = lines
  .map((line) => JSON.parse(line) as { frame?: { type: string }; from: string })
  .filter((line) => line.from === 'hand' && line.frame)
  .map((line) => JSON.stringify(line.frame))

// The brain ends its input and then signals the group, so the peer ends at the end of its input,
// after it kept the last frames the brain wrote.
process.on('SIGTERM', () => {})
process.stdout.write(`${hand[0]}\n`)
const replies = hand.slice(1)
const out = process.argv[2]!
const pending = `${out}.pending`

Readline.createInterface({ input: process.stdin })
  .on('line', (line) => {
    Fs.appendFileSync(pending, `${line}\n`)
    const request = JSON.parse(line) as { id?: number; type: string }
    if (request.type !== 'request') return
    // `"<id-N>"` marks where the hand put the request's id.
    process.stdout.write(`${replies.shift()!.replace(/"<id-\d+>"/, String(request.id))}\n`)
  })
  .on('close', () => Fs.renameSync(pending, out))
