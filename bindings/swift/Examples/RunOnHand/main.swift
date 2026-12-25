// Edits here, and lets the model send heavy commands to a build server, as
// `bindings/ts/examples/run-on-hand.ts` does. Both directories are clones of one git repository.
//
//     RunOnHand PROMPT DIRECTORY COMMAND
//
// COMMAND starts the larger machine's hand. `OPENAI_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let arguments = CommandLine.arguments
let prompt = arguments.count > 1 ? arguments[1] : "Fix the failing test, then run the whole suite."
let directory = arguments.count > 2 ? arguments[2] : "."
let command = arguments.count > 3 ? arguments[3] : "ssh build-server zeptos hand --stdio -C /srv/app"

let client = try await Client.create(
  .init(
    plugins: [
      try hand(.init(command: "zeptos hand --stdio -C \(directory)", id: "laptop")),
      // Starts with the first command the model runs there.
      try hand(
        .init(
          command: command,
          description:
            "A Linux server with 32 cores and Docker. Use it for builds and full test runs.",
          id: "build-server")),
    ],
    providers: [
      openai(
        .init(
          apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
          baseUrl: environment["OPENAI_BASE_URL"]))
    ]))

let session = try await client.session.create(
  .init(hand: "laptop", harness: "codex", model: "gpt-6.1-sol", orchestration: "direct"))
await session.on(.events) { events in
  for event in events {
    if case let .toolResult(_, _, status, tool) = event.payload { print("\(tool) \(status)") }
  }
}

let request = try await session.send(.init(prompt: prompt))
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "nil")

await client.dispose()
