// A session whose model spends high effort, as `bindings/ts/examples/effort.ts` does.
// `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"]))
  ]))

// Opus 5.5 spends medium effort by default.
let session = try await client.session.create(.init(effort: "high", model: "claude-opus-5-5"))

let arguments = CommandLine.arguments
let request = try await session.send(
  .init(prompt: arguments.count > 1 ? arguments[1] : "Prove that there are infinitely many primes"))
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
