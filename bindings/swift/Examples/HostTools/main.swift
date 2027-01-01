// A host tool the model may call, and a permit that allows only it, as
// `bindings/ts/examples/tools.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let weather = Plugin.Tool(
  description: "Returns the weather in a city.",
  effect: "external",  // asks for a permit in ask mode, where 'none' never does
  inputSchema: try JSON.parse(
    #"{"properties":{"city":{"type":"string"}},"required":["city"],"type":"object"}"#),
  name: "weather",
  waits: true)  // the call lasts until it ends, past any deadline

// `Client.Lite` adds no default workspace, so the harness offers none of its own tools.
let client = try await Client.Lite.create(
  .init(
    permissionMode: "ask",
    permit: { call in call.name == "weather" ? nil : "Only the weather tool is allowed." },
    plugins: [
      // A real host would look the city up.
      tools(.init(call: { _ in "Sunny, 21 °C" }, definitions: [weather]))
    ],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

let request = try await session.send(.init(prompt: "What is the weather in Paris?"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .toolResult(_, result, _, tool) = event.payload { print("\(tool): \(result)") }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
