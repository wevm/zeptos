// A hand, as `bindings/ts/examples/hand-server.ts` and `zeptos hand` serve one: with an `IP:PORT`
// argument it listens on that loopback address for brains that send `ZEPTOS_RUNNER_TOKEN`, and
// without one it serves one brain on stdin and stdout until the brain closes its end, as
// `zeptos exec --hand COMMAND` starts it. The tools run in the working directory.
import Foundation
import Zeptos

let arguments = CommandLine.arguments
let listen = arguments.count > 1 ? arguments[1] : nil
let server = try await HandServer.create(
  listen.map { .init(listen: $0, token: ProcessInfo.processInfo.environment["ZEPTOS_RUNNER_TOKEN"]) }
    ?? .init(stdio: true))
// Stdout carries the frames on stdio, so only a listener prints.
if let address = await server.address {
  print("listening on \(address.host):\(address.port)")
  await server.on(.session) { session in print("brain: \(session.outcome.rawValue)") }
}

await server.closed
