/**
 * Type tests for providers, checked by `pnpm check:types`: a session's `model` completes the ids
 * its provider lists, and a base URL that names an account is required.
 * @module
 */
import { Client, Provider } from 'zeptos'
import { databricks, groq } from 'zeptos/providers'

test('`define` keeps the id and the model ids', () => {
  const acme = Provider.define({
    baseUrl: 'https://acme.test/v1',
    id: 'acme',
    models: { 'acme-large': {}, 'acme-small': { contextWindow: 32_000 } },
  })

  expectTypeOf(acme.id).toEqualTypeOf<'acme'>()
  expectTypeOf(acme).returns.toEqualTypeOf<Provider.Provider<'acme', 'acme-large' | 'acme-small'>>()
  // @ts-expect-error The engine speaks no such protocol.
  Provider.define({ baseUrl: 'https://acme.test/v1', id: 'acme', protocol: 'grpc' })
})

test('`model` takes a listed id or any other', async () => {
  const client = Client.create({ providers: [groq({ apiKey: 'key' })] })

  type Model = Provider.ModelId<ReturnType<typeof groq>>
  expectTypeOf<'openai/gpt-oss-120b'>().toExtend<Model>()
  await client.session.create({ model: 'a-model-added-later', provider: 'groq' })
  // @ts-expect-error A model is a string.
  await client.session.create({ model: 1 })
})

test('a base URL that names an account is required', () => {
  // @ts-expect-error `databricks` needs the workspace's URL.
  databricks({ apiKey: 'key' })
})
