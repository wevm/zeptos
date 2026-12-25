// A Gemini Live voice in front of a session, as `bindings/ts/examples/voice-gemini.ts` does: the
// voice hands each request the user speaks to the agent and speaks the agent's answer. The voice
// mints a one-use ephemeral token with its own Gemini key, and the app opens Gemini's WebSocket
// with it, here played as the messages Gemini sends for one spoken request.
// `ANTHROPIC_BASE_URL` and `GEMINI_BASE_URL` point it at other origins, such as a replay server.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// The agent runs on Anthropic, and each voice on Gemini Live with its own key.
let live = gemini(
  .init(
    apiKey: environment["GEMINI_API_KEY"].map { .value($0) },
    baseUrl: environment["GEMINI_BASE_URL"]))
let client = try await Client.create(
  .init(
    plugins: [voice(.init(provider: live))],
    providers: [
      anthropic(
        .init(
          apiKey: environment["ANTHROPIC_API_KEY"].map { .value($0) },
          baseUrl: environment["ANTHROPIC_BASE_URL"]))
    ]))

let session = try await client.session.create()

let speaker = try await session.actions("voice", as: VoicePlugin.Actions.self)!.create(
  .init(voice: "Kore"))

// Mints the ephemeral token. The app opens `url` and sends `setup` first.
let connected = try await speaker.connect()
print("token: \(connected.token ?? "")")

// A host sends each event on the socket, and passes each message it gets to `receive`.
await speaker.on(.send) { _ in }
await speaker.on(.delegated) { delegation in
  print("delegated: \(delegation.prompt ?? "")")
}

// Gemini's messages for one spoken request, as the socket delivers them.
await speaker.receive(#"{"setupComplete":{}}"#)
await speaker.receive(#"{"serverContent":{"inputTranscription":{"text":"ping"}}}"#)
await speaker.receive(
  #"{"toolCall":{"functionCalls":[{"id":"call_1","name":"delegate"}]}}"#)

// Returns once the agent's answer goes back as the call's response.
let outcome = try await speaker.wait(id: "call_1")
print("spoken under call_1: \(outcome.answered ?? outcome.failed ?? "")")

// Gemini has no close event, so the voice ends here and the host closes the socket.
print("ended: \(await speaker.close().reason)")

await client.dispose()
