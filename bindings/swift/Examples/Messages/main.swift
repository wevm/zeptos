// The host creates an agent and follows its assignment with a private prompt, as
// `bindings/ts/examples/messages.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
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
let session = try await client.session.create(.init(maxDepth: 1))
await session.on(.request) { request in
  if let ok = request.result?.ok { print(ok.message) }
}

let child = try await session.child.create(
  requestId: "greeting", prompt: CommandLine.arguments.dropFirst().first ?? "Say hello.",
  mode: .foreground)
try await session.settle()

// Read the assigned turn without a live listener.
let page = try await session.child.history(id: child.id, limit: 1)
if let first = page.events.first { print("first request: \(first.requestId)") }
let request = try await session.child.send(id: child.id, prompt: "Now say bye.")
let answer = try await session.child.wait(id: child.id, requestId: request.requestId)
if let ok = answer.result?.ok {
  print("agent \(child.id): \(ok.message)")

  // Node numbers repeat across trees. The host authorizes one pair of session IDs.
  let other = try await client.session.create(.init(maxDepth: 1))
  let receiver = try await other.child.create(mode: .foreground)
  let notice = "farewell-notice"
  func relay(_ sourceId: String, _ destinationId: String) async throws {
    guard sourceId == child.sessionId, destinationId == receiver.sessionId else { return }
    // Send host-selected text, never the source transcript or its tools.
    _ = try await other.child.send(
      id: receiver.id, prompt: "The greeter finished its farewell.", requestId: notice)
  }

  try await relay(session.id, receiver.sessionId)
  try await relay(child.sessionId, other.id)
  let denied = try await other.child.get(id: receiver.id, requestId: notice)
  guard denied == nil else { throw BaseError("A denied notice reached the receiver.") }
  print("denied: no request")

  try await relay(child.sessionId, receiver.sessionId)
  let receipt = try await other.child.wait(id: receiver.id, requestId: notice)
  if let ok = receipt.result?.ok { print("receiver: \(ok.message)") }
}

await client.dispose()

// Continue from the cursor without opening another session.
_ = try await Store.history(client.store, sessionId: child.sessionId, after: page.next)
