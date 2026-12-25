/**
 * Type tests for sessions, checked by `pnpm check:types`: a session's type holds its plugins'
 * namespaces, and `provider` takes only the client's provider ids.
 * @module
 */
import { Client, Plugin, type Session, type Tree } from 'zeptos'
import { anthropic } from 'zeptos/providers'
import { tools } from '../test/Tools.js'

const clock = Plugin.from({ actions: () => ({ now: (): number => 0 }), id: 'clock' })
const host = tools({ call: () => '', definitions: [] })

test('a plugin with actions adds its namespace', async () => {
  const client = Client.create({ plugins: [clock, host], providers: [anthropic()] })
  const session = await client.session.create({ provider: 'anthropic' })

  expectTypeOf(session.clock.now).returns.toEqualTypeOf<number>()
  // @ts-expect-error `tools()` has no actions, so it adds no namespace.
  void session.tools
})

test('a session without the plugin has no namespace', async () => {
  const session = await Client.create({ providers: [anthropic()] }).session.create()

  // @ts-expect-error Without the plugin, the session has no `clock`.
  void session.clock
})

test('`provider` takes only the client provider ids', async () => {
  const client = Client.create({ providers: [anthropic()] })

  // @ts-expect-error The client has no `openai` provider.
  await client.session.create({ provider: 'openai' })
})

test('`steer` names a request and resolves with what became of it', async () => {
  const session = await Client.create({ providers: [anthropic()] }).session.create()

  expectTypeOf(session.steer).returns.resolves.toEqualTypeOf<
    'not-queued' | 'not-running' | 'queue-full' | 'steered'
  >()
  expectTypeOf<Session.RequestStatus>().toEqualTypeOf<
    'cancelled' | 'completed' | 'failed' | 'pending' | 'queued' | 'running'
  >()
  // @ts-expect-error `steer` needs the queued request's id.
  await session.steer({})
})

test('`compact` resolves with `busy` or `compacted`, and a window is a number of tokens', async () => {
  const client = Client.create({
    compaction: { windowTokens: 400_000 },
    providers: [anthropic()],
  })
  const session = await client.session.create({ compaction: { windowTokens: 100_000 } })

  expectTypeOf(session.compact).returns.resolves.toEqualTypeOf<'busy' | 'compacted'>()
  // @ts-expect-error A window is a number of tokens.
  await client.session.create({ compaction: { windowTokens: '100k' } })
})

test('`replace` names an edit and resolves with what became of it', async () => {
  const session = await Client.create({ providers: [anthropic()] }).session.create()

  expectTypeOf(session.replace).returns.resolves.toEqualTypeOf<
    'conflict' | 'not-queued' | 'replaced'
  >()
  // @ts-expect-error `replace` needs the edit's id.
  await session.replace({ prompt: 'Hi', requestId: 't1' })
})

test('`live` listeners receive only deltas, each with its text', async () => {
  const session = await Client.create({ providers: [anthropic()] }).session.create()

  session.on('live', (events) => {
    expectTypeOf(events[0]!.type).toEqualTypeOf<'assistant.delta' | 'tool.input.delta'>()
    expectTypeOf(events[0]!.payload.text).toEqualTypeOf<string>()
  })
})

test('child requests and cursors retain their public types', async () => {
  const session = await Client.create({ providers: [anthropic()] }).session.create()
  expectTypeOf(session.tree().nodes[0]!.sessionId).toEqualTypeOf<string>()
  expectTypeOf(session.history).returns.resolves.toEqualTypeOf<Session.History>()
  expectTypeOf(session.child.history).returns.resolves.toEqualTypeOf<Session.History>()
  expectTypeOf(session.child.create).returns.resolves.toEqualTypeOf<Tree.Node>()
  expectTypeOf(session.child.retain).returns.toEqualTypeOf<Promise<void>>()
  const child = await session.child.create({ mode: 'foreground' })
  expectTypeOf(child.mode).toEqualTypeOf<'background' | 'foreground'>()
  expectTypeOf(child.prompt).toEqualTypeOf<string>()
  const completion = ['parent', child.id] as const
  await session.child.create({ completion, prompt: 'Read the changes.' })
  await session.child.create({ completion: child.id, mode: 'foreground', prompt: 'Review.' })
  // @ts-expect-error A background agent needs a prompt.
  await session.child.create({})
  // @ts-expect-error Only the host may receive results without an initial prompt.
  await session.child.create({ completion: 'parent', mode: 'foreground' })
  expectTypeOf(session.child.list({ after: 1, limit: 3 })).toEqualTypeOf<readonly Tree.Node[]>()
  // @ts-expect-error The model tool's role and task do not belong to SDK calls.
  await session.child.create({ prompt: 'Hi', role: 'helper', task: 'Read the changes.' })
  expectTypeOf(session.child.get).returns.resolves.toEqualTypeOf<Session.Request | undefined>()
  expectTypeOf(session.child.wait).returns.resolves.toEqualTypeOf<Session.Request>()
  expectTypeOf(session.child.cancel).returns.resolves.toEqualTypeOf<Session.Request | undefined>()
  expectTypeOf(session.child.send).returns.toEqualTypeOf<Promise<Session.Request>>()
  await session.child.send({ completion, id: 2, prompt: 'Hi' })
})
