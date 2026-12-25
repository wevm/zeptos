// One agent at a time: the second agent starts once the first has finished, as
// `bindings/ts/examples/drives.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    plugins: [try workspace(.init(root: "."))],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))
let session = try await client.session.create(.init(maxDepth: 1, maxDrives: 1))
await session.on(.request) { request in
  if let ok = request.result?.ok { print(ok.message) }
}

let prompt = CommandLine.arguments.dropFirst().first ?? "Start two helpers at once"
_ = try await session.send(.init(prompt: prompt))
try await session.settle()

await client.dispose()
