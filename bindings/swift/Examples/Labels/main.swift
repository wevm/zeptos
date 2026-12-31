// With `agentLabels`, the model says what kind of agent it starts, as
// `bindings/ts/examples/labels.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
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

// The model reads the labels from its `spawn_agent` tool, and what they mean from its prompts.
let session = try await client.session.create(
  .init(agentLabels: ["thread", "helper"], maxDepth: 1))

let arguments = CommandLine.arguments
_ = try await session.send(
  .init(
    prompt: arguments.count > 1
      ? arguments[1] : "Label big tasks thread and lookups helper. Fix the test in the log."))
try await session.settle()

for child in await session.child.list() {
  print("agent \(child.id): \(child.label ?? "no label")")
}

await client.dispose()
