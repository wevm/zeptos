// A subscription plan in place of an API key, as `bindings/ts/examples/plan.ts` does: the
// `login()` plugin puts the Claude login `zeptos login claude` saves in `$HOME/.zeptos` on the client,
// refreshes it past its deadline, and returns its token for each request as the provider's
// `plan`. Without a saved login it signs in first through the browser. Prints the answer.
// `ANTHROPIC_BASE_URL` and `ZEPTOS_CLAUDE_ISSUER_URL` point it at other origins, such as the replay
// server its test starts.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// Sign in to a Claude subscription once, then send each request on the saved login.
let claude = login(
  .init(
    issuer: .claude,
    tokenUrl: environment["ZEPTOS_CLAUDE_ISSUER_URL"].map { "\($0)/v1/oauth/token" }))
let client = try await Client.create(
  .init(
    plugins: [claude.plugin],
    providers: [anthropic(.init(baseUrl: environment["ANTHROPIC_BASE_URL"], plan: claude.plan))]))

let saved = await client.actions("login", as: Login.self)!
if try await saved.read() == nil {
  try await saved.signIn(
    .init(open: { url in FileHandle.standardError.write(Data("Visit \(url)\n".utf8)) }))
}

let session = try await client.session.create()

let request = try await session.send(.init(prompt: "ping"))
let finished = try await session.wait(requestId: request.requestId)
print(finished.result?.ok?.message ?? finished.result?.error ?? "")
await client.dispose()
