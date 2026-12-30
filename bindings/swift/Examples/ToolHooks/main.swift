// A listener that adds context before a tool call, and one that replaces the result, as
// `bindings/ts/examples/hooks.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let weather = Plugin.Tool(
  description: "Returns the weather in a city.",
  inputSchema: try JSON.parse(
    #"{"properties":{"city":{"type":"string"}},"required":["city"],"type":"object"}"#),
  name: "weather")

let client = try await Client.Lite.create(
  .init(
    plugins: [tools(.init(call: { _ in "Sunny, 21 °C" }, definitions: [weather]))],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

await client.on(.toolCall) { event in
  // A guard returns `.init(deny: "why")`, and nil leaves the call as it is.
  if event.tool != "weather" { return nil }
  print("tool.call: \(event.tool) \(event.input.text)")
  return .init(context: "Give temperatures in Celsius.")
}
await client.on(.toolResult) { event in
  event.tool == "weather" ? .init(result: "Sunny, 21 °C, checked by a hook") : nil
}

let session = try await client.session.create()

let request = try await session.send(.init(prompt: "What is the weather in Paris?"))
for try await event in try await session.events(.init(requestId: request.requestId)) {
  if case let .toolResult(_, result, _, tool) = event.payload { print("\(tool): \(result)") }
}
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
