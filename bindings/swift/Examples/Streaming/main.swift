// Prints each piece of text and tool input as the model writes it, as
// `bindings/ts/examples/stream.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let weather = Plugin.Tool(
  description: "Returns the weather in a city.", effect: "none",
  inputSchema: try JSON.parse(
    #"{"properties":{"city":{"type":"string"}},"required":["city"],"type":"object"}"#),
  name: "weather")

let client = try await Client.create(
  .init(
    plugins: [
      // A real host would look the city up.
      tools(.init(call: { _ in "Sunny, 21 °C" }, definitions: [weather])),
      stream(.init(toolInput: true)),
    ],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

// Live pieces print as they arrive. The log keeps the rest.
await session.on(.live) { events in
  for event in events {
    switch event.payload {
    case let .toolInputDelta(_, _, text, _): print("input: \(text)")
    case let .assistantDelta(text): print("text: \(text.text)")
    default: break
    }
  }
}

let request = try await session.send(.init(prompt: "What is the weather in Paris?"))
_ = try await session.wait(requestId: request.requestId)
try await session.settle()
let log = try await client.store.read("log/\(await session.id)", 0, 100)
print("logged: \(log.count)")

await client.dispose()
