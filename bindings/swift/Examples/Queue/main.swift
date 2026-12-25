// Sends a prompt while another runs: it waits as queued, or with `steer` joins the running
// request, as `bindings/ts/examples/queue.ts` does. `ANTHROPIC_BASE_URL` points it elsewhere.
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

let session = try await client.session.create()

let first = try await session.send(.init(prompt: "Run the slow check", requestId: "first"))
// Once the first request runs a tool, send the second beside it.
for try await event in try await session.events(.init(requestId: first.requestId)) {
  if case .toolCall = event.payload { break }
}

let steer = CommandLine.arguments.dropFirst().first == "steer"
let second = try await session.send(
  .init(prompt: "Then summarize it", requestId: "second", steer: steer))

let finished = try await session.wait(requestId: "first")
print("second: \(second.status.rawValue)")

for request in [finished, try await session.wait(requestId: "second")] {
  if let ok = request.result?.ok {
    print("\(request.requestId): \(ok.message)")
  } else {
    let steered = request.result?.steered == true ? ", steered" : ""
    print("\(request.requestId): \(request.status.rawValue)\(steered)")
  }
}

await client.dispose()
