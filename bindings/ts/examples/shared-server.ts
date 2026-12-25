/**
 * The server of `shared.ts` and `channels.ts`: it keeps a user's sessions in Postgres and runs
 * them while no device does. `bun shared-server.ts`, `deno serve shared-server.ts`, and a Worker
 * serve its default export. Reads `BRAIN_TOKEN`, `DATABASE_URL`, and `ANTHROPIC_API_KEY`.
 * @module
 */
// server.ts: keep the sessions of every device, and run them while no device does.
import { Client, Store } from 'zeptos'
import { server } from 'zeptos/plugins'
import { anthropic } from 'zeptos/providers'
import { Pool } from 'pg'

const client = Client.create({
  plugins: [
    server({
      // Check the app's own login here. The namespace is whose sessions the request reaches.
      authorize(request) {
        const token = request.headers.get('authorization')
        if (token !== `Bearer ${process.env.BRAIN_TOKEN}`) return undefined
        return { caller: 'ana', namespace: 'ana' }
      },
    }),
  ],
  providers: [anthropic({ apiKey: process.env.ANTHROPIC_API_KEY })],
  store: Store.postgres(new Pool({ connectionString: process.env.DATABASE_URL })),
})

export default { fetch: client.server.fetch }
