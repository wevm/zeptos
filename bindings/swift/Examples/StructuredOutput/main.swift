// A session whose answers follow a JSON Schema, as `bindings/ts/examples/structured-output.ts`
// does. `ANTHROPIC_BASE_URL` points it at another origin.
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

// The model answers with a StructuredOutput call that the engine checks against the schema.
let schema = try JSON.parse(
  #"{"additionalProperties":false,"properties":{"city":{"type":"string"},"#
    + #""population":{"type":"integer"}},"required":["city","population"],"type":"object"}"#)
let session = try await client.session.create(
  .init(model: "claude-opus-5-5", outputSchema: schema))

let arguments = CommandLine.arguments
let request = try await session.send(
  .init(prompt: arguments.count > 1 ? arguments[1] : "Capital of France?"))
let finished = try await session.wait(requestId: request.requestId)
// Save the request independently of the session journal.
let data = try JSONEncoder().encode(finished)
let restored = try JSONDecoder().decode(Session.Request.self, from: data)
print(restored.result?.ok?.output?.text ?? "null")

await client.dispose()
