/**
 * The Claude Code provider: each session's turns run in `claude` over stream-json, replayed by
 * `zeptos-mock claude` from the recordings in `tests/fixtures/claude-code`, as the Zig SDK's tests
 * replay them. The mock compares every line the provider writes with the recording, so a line in
 * another shape fails the turn.
 * @module
 */
import { Client } from 'zeptos'
import { claudeCode } from 'zeptos/providers'

const root = new URL('../../../../', import.meta.url)
const mock = process.env.ZEPTOS_MOCK ?? new URL('zig-out/bin/zeptos-mock', root).pathname

/** A provider whose `claude` is `zeptos-mock` replaying `recording`. */
function recorded(recording: string) {
  const path = new URL(`tests/fixtures/claude-code/${recording}`, root).pathname
  return { args: ['claude', path], path: mock }
}

/** Runs `prompt` to its end, canceling it at its first tool call when `cancel` is set. */
async function turn(
  session: Awaited<ReturnType<Client.Client['session']['create']>>,
  prompt: string,
  options: { cancel?: boolean } = {},
) {
  const request = await session.send({ prompt })
  for await (const event of session.events(request)) {
    // Claude Code retried the call already, so the engine must not.
    if (event.type === 'model.attempt.retrying') throw new Error('The engine retried a call.')
    if (options.cancel && event.type === 'tool.call') await session.cancel()
  }
  return session.wait(request)
}

describe('claudeCode', () => {
  test('holds each tool call until the session runs it, and continues one transcript', async () => {
    const client = Client.create({ providers: [claudeCode(recorded('turns.jsonl'))] })
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })

    expect((await turn(session, 'one')).result?.ok?.message).toBe('Done.')
    // The same process continues: a fresh transcript would send a checkpoint the recording lacks.
    expect((await turn(session, 'two')).result?.ok?.message).toBe('Second.')
    // A cancel during `sleep 5` ends the turn, and the next turn follows on the same process.
    expect((await turn(session, 'three', { cancel: true })).status).toBe('cancelled')
    expect((await turn(session, 'four')).result?.ok?.message).toBe('After stop.')
    await client.dispose()
  })

  test('fails the turn with Claude Code status, and is not retried', async () => {
    const client = Client.create({ providers: [claudeCode(recorded('api-error.jsonl'))] })
    const session = await client.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const finished = await turn(session, 'one')
    expect(finished.status).toBe('failed')
    expect(finished.result?.error).toBe(
      'Messages HTTP 400: {"type":"error","error":{"type":"invalid_request_error","message":"Prompt is too long"}}',
    )
    await client.dispose()

    const busy = Client.create({ providers: [claudeCode(recorded('overloaded.jsonl'))] })
    const busySession = await busy.session.create({
      model: 'claude-opus-5-5',
      orchestration: 'direct',
    })
    const overloaded = await turn(busySession, 'one')
    expect(overloaded.status).toBe('failed')
    expect(overloaded.result?.error).toMatch(/^Messages HTTP 529: /)
    await busy.dispose()
  })

  test('probe reads the version and the login with no model call', async () => {
    expect(await claudeCode.probe(recorded('probe-ready.jsonl'))).toMatchObject({
      state: 'ready',
      version: '2.1.337',
    })
    expect(await claudeCode.probe(recorded('probe-signed-out.jsonl'))).toStrictEqual({
      email: undefined,
      state: 'signed-out',
      subscription: undefined,
      version: '2.1.337',
    })
    expect(await claudeCode.probe({ path: 'zeptos-no-such-claude' })).toStrictEqual({
      state: 'missing',
    })
  })
})
