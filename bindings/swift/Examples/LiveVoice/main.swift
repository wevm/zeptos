// A GPT-Live voice in front of a session, as `bindings/ts/examples/voice.ts` does: the voice
// hands each request the user speaks to the agent and speaks the agent's answer. The voice names
// its vendor, GPT-Live with its own key, apart from the agent's Anthropic provider. An app relays
// its `oai-events` data channel, here played as the events GPT-Live sends for one spoken request.
// `ANTHROPIC_BASE_URL` and `OPENAI_BASE_URL` point it at other origins, such as a replay server.
import Foundation
import Zeptos

let environment = ProcessInfo.processInfo.environment

// The agent runs on Anthropic, and each voice on GPT-Live with its own key.
let live = gptLive(
  .init(
    apiKey: environment["OPENAI_API_KEY"].map { .value($0) },
    baseUrl: environment["OPENAI_BASE_URL"]))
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
  .init(voice: "marin"))

// Trades the app's SDP offer for GPT-Live's answer, with the voice provider's key.
let offer = "v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\n"
_ = try await speaker.connect(sdp: offer)

// A host sends each event on the data channel, and passes each message it gets to `receive`.
await speaker.on(.send) { _ in }
await speaker.on(.delegated) { delegation in
  print("delegated: \(delegation.prompt ?? "")")
}

// GPT-Live's events for one spoken request, as the data channel delivers them.
await speaker.receive(#"{"type":"session.started"}"#)
await speaker.receive(
  #"{"type":"session.input_transcript.delta","delta":"ping","start_ms":0}"#)
await speaker.receive(
  #"{"type":"session.delegation.created","offset_ms":900,"delegation":{"id":"item_1"}}"#)

// Returns once the agent's answer is spoken under the delegation.
let outcome = try await speaker.wait(id: "item_1")
print("spoken under item_1: \(outcome.answered ?? outcome.failed ?? "")")

// Returns once GPT-Live closes the session.
async let closed = speaker.close()
await speaker.receive(#"{"type":"session.closed","reason":"close_requested"}"#)
print("ended: \(await closed.reason)")

await client.dispose()
