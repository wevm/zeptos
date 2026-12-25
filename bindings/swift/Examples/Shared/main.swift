// Shows one session on two devices of a server, as `bindings/ts/examples/shared.ts` does. Swift
// has no server, so `zeptos serve` keeps the sessions and runs them:
// `zeptos serve --listen 127.0.0.1:7979 --token "$ZEPTOS_SERVE_TOKEN"`. The phone has no API key. Its
// prompt shows on it at once and runs on the server, and the laptop shows the same turn.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment
let token = environment["ZEPTOS_SERVE_TOKEN"] ?? ""
let access = Store.RemoteOptions(
  headers: { Headers([("authorization", "Bearer \(token)")]) },
  url: environment["ZEPTOS_SERVE_URL"] ?? "http://127.0.0.1:7979")

let phone = try await Client.create(
  .init(channel: relay(access), providers: [], remote: .remote(access), store: .memory()))
let laptop = try await Client.create(
  .init(channel: relay(access), providers: [], remote: .remote(access), store: .memory()))

let session = try await phone.session.create(.init(id: "main"))
let other = try await laptop.session.create(.init(id: "main"))

let (shown, done) = AsyncStream<Void>.makeStream()
await other.on(.events) { events in
  for event in events {
    switch event.payload {
    case .inputAccepted(let accepted):
      print("laptop: \(accepted.meta?["by"]?.string ?? ""): \(accepted.input)")
    case .assistantMessage(let message): print("laptop: \(message.text)")
    case .runCompleted: done.finish()
    default: break
    }
  }
}

let request = try await session.send(.init(meta: .object([("by", "ana")]), prompt: "ping"))
print("phone: \(request.status.rawValue), \(await session.pending().count) unconfirmed")

for await _ in shown {}
_ = try await session.wait(requestId: request.requestId)
print("phone: \(await session.pending().count) unconfirmed")

await phone.dispose()
await laptop.dispose()
