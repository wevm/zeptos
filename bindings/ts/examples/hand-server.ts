/**
 * A hand server, as `zeptos hand` serves one: tool calls from a brain, such as a session with the
 * `hand()` plugin or `zeptos exec --runner-connect`, run on this directory. With `IP:PORT` as the
 * first argument it listens there for a brain that sends `ZEPTOS_RUNNER_TOKEN` and prints each
 * brain's outcome. Without one it serves one brain on stdin and stdout, as `zeptos hand --stdio`.
 * @module
 */
import { HandServer } from 'zeptos/hand'

const listen = process.argv[2]
const server = await HandServer.create(
  listen ? { listen, token: process.env.ZEPTOS_RUNNER_TOKEN } : { stdio: true },
)
// `stdout` carries the frames on stdio, so only a listener prints.
if (server.address) {
  process.stdout.write(`listening on ${server.address.host}:${server.address.port}\n`)
  server.on('session', (session) => process.stdout.write(`brain: ${session.outcome}\n`))
}

await server.closed
