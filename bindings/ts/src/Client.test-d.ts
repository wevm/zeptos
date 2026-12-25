/**
 * Type tests for clients, checked by `pnpm check:types`: a client's type holds the namespaces its
 * plugins' `clientActions` add, and only those, and each hook reads its own event's input.
 * @module
 */
import { Client, type Hook, Plugin, Store } from 'zeptos'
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

test("each hook reads its own event's input, and returns Claude Code's output", () => {
  Client.create({
    hooks: {
      PreToolUse: [
        {
          hooks: [
            (input) => {
              expectTypeOf(input.toolName).toEqualTypeOf<string>()
              // @ts-expect-error A PreToolUse hook reads no result.
              void input.toolResponse
              return {
                hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny' },
              }
            },
          ],
          matcher: 'Bash',
        },
      ],
      Stop: [
        {
          hooks: [
            (input) => {
              expectTypeOf(input.stopHookActive).toEqualTypeOf<boolean>()
              return { decision: 'block', reason: 'Run the tests first.' }
            },
          ],
        },
      ],
    },
    providers: [anthropic()],
  })

  // @ts-expect-error `stop` is no decision.
  const invalid: Hook.Output = { decision: 'stop' }
  void invalid
})
