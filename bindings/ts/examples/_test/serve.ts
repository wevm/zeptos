/**
 * Serves an example's default export, as `bun` and `deno serve` do, for the example that is its
 * app. Prints `{"port":N}` once it listens.
 *
 * Usage: `node --import ./examples/_test/setup.ts examples/_test/serve.ts FILE`
 * @module
 */
import * as Path from 'node:path'
import * as Url from 'node:url'
import * as Http from '../../test/Http.js'

const file = Url.pathToFileURL(Path.resolve(process.argv[2]!)).href
const example = (await import(file)) as { default: Pick<Http.Handler, 'fetch'> }
const server = await Http.serve({ connect: () => {}, fetch: example.default.fetch })
process.stdout.write(`${JSON.stringify({ port: Number(new URL(server.url).port) })}\n`)
