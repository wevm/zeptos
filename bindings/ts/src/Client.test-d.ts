/**
 * Type tests for clients, checked by `pnpm check:types`: a client's type holds the namespaces its
 * plugins' `clientActions` add, and only those, and each hook reads its own event's input.
 * @module
 */
import { Client, Plugin, Store } from 'zeptos'
import { login, server, trajectory } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const counter = Plugin.from({ clientActions: () => ({ count: (): number => 0 }), id: 'counter' })

test('a plugin with client actions adds its namespace to the client', () => {
  const client = Client.create({ plugins: [counter], providers: [anthropic()] })

  expectTypeOf(client.counter.count).returns.toEqualTypeOf<number>()
  expectTypeOf(client.inbox.send).returns.resolves.toMatchTypeOf<string>()
})

test('`server()` puts its handler on the client, and reads what a request touches', () => {
  const client = Client.create({
    plugins: [
      server({
        authorize(_, touched) {
          // @ts-expect-error A read carries no rows.
          if (touched.action === 'read') void touched.rows
          if (touched.action === 'send') expectTypeOf(touched.session).toEqualTypeOf<string>()
          return { caller: 'ana', namespace: 'viem' }
        },
      }),
    ],
    providers: [],
    store: Store.memory(),
  })

  expectTypeOf(client.server.fetch).toEqualTypeOf<(request: Request) => Promise<Response>>()
})

test('a client without the plugin, or with session actions only, has no namespace', () => {
  const client = Client.create({ plugins: [trajectory()], providers: [anthropic()] })

  // @ts-expect-error Without the plugin, the client has no `counter`.
  void client.counter
  // @ts-expect-error `trajectory()` adds its namespace to sessions, not the client.
  void client.trajectory
})

test("`login()` puts its issuer's login on the client", () => {
  const claude = login({ issuer: 'claude' })
  const client = Client.create({ plugins: [claude], providers: [anthropic({ plan: claude.plan })] })

  expectTypeOf(client.login.plan).returns.resolves.toEqualTypeOf<string>()
  expectTypeOf(client.login.issuer).toEqualTypeOf<'claude'>()
})

test("each listener reads its own event, and returns that event's answer", () => {
  const client = Client.create({ providers: [anthropic()] })

  client.on('tool.call', (event) => {
    expectTypeOf(event.tool).toEqualTypeOf<string>()
    expectTypeOf(event.command).toEqualTypeOf<string | undefined>()
    expectTypeOf(event.agentId).toEqualTypeOf<number | undefined>()
    // @ts-expect-error A call has no result yet.
    void event.result
    if (event.tool === 'Bash') return { deny: 'Not here.' }
  })
  client.on('tool.result', async (event) => {
    expectTypeOf(event.result).toEqualTypeOf<unknown>()
    return { context: 'Checked.', result: 'ok' }
  })
  client.on('turn.end', (event) => {
    expectTypeOf(event.continued).toEqualTypeOf<boolean>()
    if (!event.continued) return { continue: 'Run the tests first.' }
  })
  client.on('error', (failure) => {
    expectTypeOf(failure.error).toEqualTypeOf<unknown>()
    expectTypeOf(failure.event).toEqualTypeOf<string | undefined>()
  })
  client.on('session.start', () => {})

  // @ts-expect-error `stop` is no decision.
  client.on('tool.call', () => ({ decision: 'stop' }))
  // @ts-expect-error A denied call takes no input.
  client.on('tool.call', () => ({ deny: 'No.', input: {} }))
  // @ts-expect-error A turn's end takes no context.
  client.on('turn.end', () => ({ context: 'More.' }))
  // @ts-expect-error No event has this name.
  client.on('tool.before', () => {})
})
