/**
 * `tool()` infers each `run`'s input from its schema's output.
 * @module
 */
import { tool } from 'zeptos/plugins'
import { z } from 'zod'

test('run reads its schema output', () => {
  tool({
    input: z.object({ city: z.string(), days: z.string().transform(Number) }),
    name: 'weather',
    run: (input, context) => {
      expectTypeOf(input).toEqualTypeOf<{ city: string; days: number }>()
      expectTypeOf(context.callId).toEqualTypeOf<string>()
      expectTypeOf(context.operationId).toEqualTypeOf<string | undefined>()
    },
  })

  // Without a schema, `run` reads the model's JSON as `unknown`.
  tool({ name: 'ping', run: (input) => expectTypeOf(input).toEqualTypeOf<unknown>() })
})

test('each action reads its own schema output', () => {
  tool({
    actions: {
      sidechain: {
        input: z.object({ amount: z.number() }),
        run: (input) => expectTypeOf(input).toEqualTypeOf<{ amount: number }>(),
      },
      stop: () => 'stopped',
      track: {
        description: "Returns a player's track.",
        input: z.object({ player: z.string() }),
        run: (input) => expectTypeOf(input).toEqualTypeOf<{ player: string }>(),
      },
    },
    name: 'music',
  })

  tool({
    actions: {
      track: {
        input: z.object({ player: z.string() }),
        // @ts-expect-error The input has no `name`.
        run: (input) => input.name,
      },
    },
    name: 'music',
  })
})
