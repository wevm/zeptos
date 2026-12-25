/**
 * A session accepts only the hand ids its client declares.
 * @module
 */
import { Client, Session } from 'zeptos'
import { hand } from 'zeptos/plugins'
import { openai } from 'zeptos/providers'

test('a default and each turn select among the configured hands', async () => {
  const cloud = hand({ command: 'zeptos hand --stdio', id: 'cloud' })
  const local = hand({ command: 'zeptos hand --stdio', id: 'local' })
  const client = Client.create({ plugins: [cloud, local], providers: [openai()] })

  // @ts-expect-error Multiple hands need a default.
  await client.session.create()
  // @ts-expect-error The client has no such hand.
  await Session.create(client, { hand: 'other' })
  const session = await client.session.create({ hand: 'cloud' })
  expectTypeOf(session.send)
    .parameter(0)
    .toHaveProperty('hand')
    .toEqualTypeOf<'cloud' | 'local' | undefined>()
  await session.send({ hand: 'local', prompt: 'pwd' })
  // @ts-expect-error The client has no such hand.
  await Session.send(session, { hand: 'other', prompt: 'pwd' })

  const single = Client.create({ plugins: [cloud], providers: [openai()] })
  await single.session.create()
  // @ts-expect-error A single hand still checks its id.
  await single.session.create({ hand: 'local' })
})
