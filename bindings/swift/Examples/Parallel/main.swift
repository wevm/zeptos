// Runs the tool calls of one reply beside each other, as `bindings/ts/examples/parallel.ts`
// does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(
    parallelTools: true,
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

// `parallelTools` runs a reply's direct calls together, so the session opts out of Code Mode.
let session = try await client.session.create(.init(orchestration: "direct"))

let started = Date()
let request = try await session.send(.init(prompt: "Run both checks"))
var calls: [String] = []
var results: [String: String] = [:]
var answer = ""
for try await event in try await session.events(.init(requestId: request.requestId)) {
  switch event.payload {
  case let .toolCall(_, callId, _, _): calls.append(callId)
  case let .toolResult(callId, result, _, _):
    results[callId] = String(result.reversed().drop { $0.isWhitespace }.reversed())
  case let .assistantMessage(text): answer = text.text
  default: break
  }
}
for id in calls { print(results[id] ?? "") }
print(answer)
print("together: \(Date().timeIntervalSince(started) < 0.9)")

await client.dispose()
