/**
 * Type tests for logins, checked by `pnpm check:types`: a login's `plan` returns what its
 * issuer's provider takes as `plan`.
 * @module
 */
import { Login } from 'zeptos/login'
import { anthropic, openai } from 'zeptos/providers'

test('`plan` returns a token for Claude and credentials for ChatGPT', () => {
  const claude = Login.create({ issuer: 'claude' })
  const chatgpt = Login.create({ issuer: 'chatgpt' })

  expectTypeOf(claude.plan).returns.resolves.toEqualTypeOf<string>()
  expectTypeOf(chatgpt.plan).returns.resolves.toEqualTypeOf<{
    accessToken: string
    accountId: string
  }>()
  anthropic({ plan: claude.plan })
  openai({ plan: chatgpt.plan })
  // @ts-expect-error A Claude login's token is not a ChatGPT login's credentials.
  openai({ plan: claude.plan })
})
