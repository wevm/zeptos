// Six providers on one client, and a session on any of them, as
// `bindings/ts/examples/providers.ts` does. Each `<VENDOR>_BASE_URL` points one at another origin.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let client = try await Client.create(
  .init(providers: [
    anthropic(
      .init(
        apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
        baseUrl: environment["ANTHROPIC_BASE_URL"])),
    openai(
      .init(
        apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
        baseUrl: environment["OPENAI_BASE_URL"])),
    google(
      .init(
        apiKey: environment["GEMINI_API_KEY"].map { .value($0) },
        baseUrl: environment["GOOGLE_BASE_URL"])),
    // Any server that speaks Chat Completions, such as vLLM or llama.cpp.
    openaiCompatible(
      .init(baseUrl: environment["COMPATIBLE_BASE_URL"] ?? "http://localhost:8080/v1")),
    ollama(.init(baseUrl: environment["OLLAMA_BASE_URL"])),
    xai(
      .init(
        apiKey: environment["XAI_API_KEY"].map { .value($0) }, baseUrl: environment["XAI_BASE_URL"])),
    // A gateway in front of Anthropic, with its own credential.
    Provider.from(
      baseUrl: environment["GATEWAY_BASE_URL"] ?? "https://gateway.example", id: "gateway",
      transport: http(),
      headers: { _ in [("x-api-key", environment["GATEWAY_API_KEY"] ?? "")] }),
  ]))
// The first provider, on the claude harness.
let claude = try await client.session.create()
let codex = try await client.session.create(
  .init(harness: "codex", model: "gpt-6.1-sol", provider: "openai"))

let args = Array(CommandLine.arguments.dropFirst())
let name = args.count > 0 ? args[0] : "anthropic"
let model = args.count > 1 ? args[1] : "claude-opus-5-5"
let prompt = args.count > 2 ? args[2] : "ping"
let session: Session
switch name {
case "anthropic": session = claude
case "plain":
  session = try await client.session.create(
    .init(harness: "plain", model: model, system: "Answer in one line."))
case "openai":
  session =
    model == "gpt-6.1-sol"
    ? codex
    : try await client.session.create(.init(harness: "codex", model: model, provider: "openai"))
case "compatible":
  session = try await client.session.create(
    .init(harness: "generic", model: model, provider: "openaiCompatible"))
case "ollama":
  session = try await client.session.create(
    .init(harness: "generic", model: model, provider: "ollama"))
case "xai":
  session = try await client.session.create(
    .init(harness: "grok", model: model, provider: "xai"))
case "google":
  session = try await client.session.create(
    .init(harness: "gemini", model: model, provider: "google"))
case "gateway":
  session = try await client.session.create(.init(model: model, provider: "gateway"))
default:
  FileHandle.standardError.write(Data("unknown provider \(name)\n".utf8))
  exit(2)
}

let finished = try await session.wait(
  requestId: try await session.send(.init(prompt: prompt)).requestId)
await client.dispose()
if let ok = finished.result?.ok {
  print(ok.message)
} else {
  FileHandle.standardError.write(Data("zeptos: \(finished.result?.error ?? "")\n".utf8))
  exit(1)
}
