// Sends one prompt to a vendor of the package, or to one `Provider.define` adds as data, as
// `bindings/ts/examples/vendors.ts` does. The model picks its harness and its context window.
import Foundation
import Zeptos

let acme = Provider.define(
  .init(
    id: "acme", baseUrl: "https://api.acme.example/v1",
    models: ["acme-large": .init(contextWindow: 200_000)]))

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    groq(
      .init(
        apiKey: environment["GROQ_API_KEY"].map { .value($0) },
        baseUrl: environment["GROQ_BASE_URL"])),
    acme(
      .init(
        apiKey: environment["ACME_API_KEY"].map { .value($0) },
        baseUrl: environment["ACME_BASE_URL"])),
  ]))

let args = Array(CommandLine.arguments.dropFirst())
let session = try await client.session.create(
  .init(
    model: args.count > 1 ? args[1] : "openai/gpt-oss-120b",
    provider: args.first ?? "groq"))

let finished = try await session.wait(
  requestId: try await session.send(.init(prompt: args.count > 2 ? args[2] : "ping")).requestId)
await client.dispose()
if let ok = finished.result?.ok {
  print(ok.message)
} else {
  FileHandle.standardError.write(Data("zeptos: \(finished.result?.error ?? "")\n".utf8))
  exit(1)
}
