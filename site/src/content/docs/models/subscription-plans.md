# Subscription plans

With `plan`, `anthropic()` and `openai()` send requests on a Claude or ChatGPT subscription, shaped as Claude Code and Codex CLI send them. The `login()` plugin puts the login `zeptos login` saves on the client, and refreshes its token:

```ts
// Sign in to a Claude subscription once, then send each request on the saved login.
import { Client } from 'zeptos'
import { login } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'

const claude = login({ issuer: 'claude' })
const client = Client.create({ plugins: [claude], providers: [anthropic({ plan: claude.plan })] })

if (!(await client.login.read()))
  await client.login.signIn({ open: (url) => void process.stderr.write(`Visit ${url}\n`) })

const session = await client.session.create()
```

In Zig, `plan` names the directory of a saved login. In Swift, `login()` returns the plugin with `plan` for `anthropic` and `credentials` for `openai`. Examples: [`plan.ts`](https://github.com/wevm/zeptos/blob/main/bindings/ts/examples/plan.ts), [`plan.zig`](https://github.com/wevm/zeptos/blob/main/examples/plan.zig), and the [Swift example](https://github.com/wevm/zeptos/blob/main/bindings/swift/Examples/Plan/main.swift).
