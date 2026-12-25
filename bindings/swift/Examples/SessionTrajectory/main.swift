// Writes a session as a Harbor ATIF-v1.8 trajectory, the document `zeptos exec --trajectory` writes,
// as `bindings/ts/examples/trajectory.ts` does: the `trajectory()` plugin folds the session's log,
// with each agent it starts embedded as `agent-N`, once the request ends, and the result prints as
// one JSON line.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// A session as one Harbor ATIF trajectory.
let client = try await Client.create(
  .init(
    plugins: [trajectory()],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

// The trajectory shows each direct tool call, so Code Mode is off.
let session = try await client.session.create(.init(id: "main", orchestration: "direct"))

let request = try await session.send(.init(prompt: "Run both checks"))
_ = try await session.wait(requestId: request.requestId)

let document = try await session.actions("trajectory", as: Trajectory.Actions.self)!.get(
  version: "1.0.0")

print(document.text)
await client.dispose()
