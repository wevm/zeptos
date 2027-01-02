// A session that reads the rules and skills of a repository and its user, as
// `bindings/ts/examples/rules.ts` does. `ANTHROPIC_BASE_URL` points it at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let arguments = CommandLine.arguments
let client = try await Client.create(
  .init(
    plugins: [
      try workspace(
        .init(root: arguments.count > 2 ? arguments[2] : ".", rules: true, sharedSkills: true))
    ],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

let request = try await session.send(
  .init(prompt: arguments.count > 1 ? arguments[1] : "Run the checks"))
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? "")

await client.dispose()
