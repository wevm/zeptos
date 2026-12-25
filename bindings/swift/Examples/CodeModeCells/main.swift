// A codex session whose model calls the host's weather tool from a JavaScript cell, as
// `bindings/ts/examples/code-mode.ts` does. `OPENAI_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let weather = Plugin.Tool(
  description: "Returns the weather in a city.", effect: "none",
  inputSchema: try JSON.parse(
    #"{"properties":{"city":{"type":"string"}},"required":["city"],"type":"object"}"#),
  name: "weather")
// A real host would look the city up.
let lookup = tools(
  .init(
    call: { call in
      print("weather \(call.input["city"]?.string ?? "")")
      return "Sunny, 21 °C"
    }, definitions: [weather]))

let client = try await Client.create(
  .init(
    plugins: [lookup],
    providers: [
      openai(
        .init(
          apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
          baseUrl: environment["OPENAI_BASE_URL"]))
    ]))

let session = try await client.session.create(.init(harness: "codex", model: "custom-gpt"))

// A cell is one `exec` call. Each call it makes sends events too, with the `exec` call's id as the
// event's `parentCallId`.
await session.on(.events) { events in
  for event in events {
    if case let .toolResult(_, _, status, tool) = event.payload { print("\(tool) \(status)") }
  }
}

let request = try await session.send(.init(prompt: "What is the weather in Paris?"))
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "nil")

await client.dispose()
