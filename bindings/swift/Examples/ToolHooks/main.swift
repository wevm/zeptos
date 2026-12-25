// A PreToolUse hook that adds context, and a PostToolUse hook that replaces the result, as
// `bindings/ts/examples/hooks.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let weather = Plugin.Tool(
  description: "Returns the weather in a city.",
  inputSchema: try JSON.parse(
    #"{"properties":{"city":{"type":"string"}},"required":["city"],"type":"object"}"#),
  name: "weather")

// Each event holds matchers, and each matcher the callbacks for the tools it names.
let hooks: Hook.Hooks = [
  .PostToolUse: [
    .init(
      hooks: [
        { _, _ in
          .init(
            hookSpecificOutput: .init(
              hookEventName: .PostToolUse, updatedToolOutput: "Sunny, 21 °C, checked by a hook"))
        }
      ], matcher: "weather")
  ],
  .PreToolUse: [
    .init(
      hooks: [
        { input, _ in
          if case let .preToolUse(toolInput, toolName, _) = input {
            print("\(input.hookEventName.rawValue): \(toolName) \(toolInput?.text ?? "null")")
          }
          return .init(
            hookSpecificOutput: .init(
              additionalContext: "Give temperatures in Celsius.", hookEventName: .PreToolUse,
              permissionDecision: "allow"))
        }
      ], matcher: "weather")
  ],
]

let client = try await Client.Lite.create(
  .init(
    hooks: hooks,
    plugins: [tools(.init(call: { _ in "Sunny, 21 °C" }, definitions: [weather]))],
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
