/// Live deltas over a channel, as `internal/Live.ts`: the brain publishes a reply's text while the
/// model writes it, and following devices show it before the message reaches the log. A channel may
/// lose, repeat, or reorder messages, so each delta carries its place in the text, and a follower
/// shows only the piece that follows what it has. After a gap it waits for the whole message.
///
/// A message is the same in every language: each `event` is in the engine's wire format, and `at`
/// counts UTF-16 code units (`bindings/zig/sdk/live.zig`).
enum Live {
  /// A delta's request, its place among the texts of that request, and its text.
  private struct Delta {
    let request: String
    let call: Int
    let tool: (id: String, name: String)?
    let text: String

    init?(_ event: Event) {
      request = event.requestId
      switch event.payload {
      case .assistantDelta(let delta):
        call = delta.modelCallIndex
        text = delta.text
        tool = nil
      case .toolInputDelta(let id, let index, let text, let name):
        call = index
        self.text = text
        tool = (id, name)
      default: return nil
      }
    }

    /// The text the delta belongs to.
    var key: Key { Key(request: request, call: call, tool: tool?.id ?? "") }

    /// The event in the engine's wire format, with `text` in place of its own.
    func wire(_ text: String) -> JSON {
      let payload: JSON =
        tool.map {
          .object([
            ("call_id", .string($0.id)), ("model_call_index", .number(Double(call))),
            ("text", .string(text)), ("tool", .string($0.name)),
          ])
        }
        ?? .object([
          ("item_id", .null), ("model_call_index", .number(Double(call))), ("phase", .null),
          ("text", .string(text)),
        ])
      return .object([
        ("protocol_version", 1), ("request_id", .string(request)), ("seq", 0),
        ("type", .string(tool == nil ? "assistant.delta" : "tool.input.delta")),
        ("payload", payload),
      ])
    }
  }

  private struct Key: Hashable {
    let request: String
    let call: Int
    let tool: String
  }

  /// Publishes deltas, joining those that arrive while a message is on its way.
  @ZeptosActor final class Publisher {
    private let channel: Channel
    private let from: String
    private let topic: String
    private var lengths: [Key: Int] = [:]
    private var waiting: [JSON] = []
    private var busy = false

    init(channel: Channel, from: String, topic: String) {
      self.channel = channel
      self.from = from
      self.topic = topic
    }

    /// Forgets a request that ended.
    func finish(_ requestId: String) {
      lengths = lengths.filter { $0.key.request != requestId }
    }

    func publish(_ events: [Event]) {
      for delta in events.compactMap(Delta.init) {
        let at = lengths[delta.key] ?? 0
        lengths[delta.key] = at + delta.text.utf16.count
        waiting.append(.object([("at", .number(Double(at))), ("event", delta.wire(delta.text))]))
      }
      if busy || waiting.isEmpty { return }
      busy = true
      Task { @ZeptosActor in await self.flush() }
    }

    private func flush() async {
      while !waiting.isEmpty {
        let message = JSON.object([("from", .string(from)), ("deltas", .array(waiting))])
        waiting = []
        // A lost delta is a gap, which the follower skips.
        try? await channel.publish(topic, message.text)
      }
      busy = false
    }
  }

  /// The topic of a session's deltas.
  static func topic(_ sessionId: String) -> String { "sessions/\(sessionId)/live" }

  /// Publishes the deltas of a session and of its agents, each on the topic of its own session.
  @ZeptosActor static func pipe(_ session: Session, to channel: Channel, from: String) {
    let id = session.id
    let publishers = Publishers(channel: channel, from: from)
    session.on(.live) { publishers.of(id).publish($0) }
    session.on(.request) { publishers.of(id).finish($0.requestId) }
    session.on(.child) { child in
      let publisher = publishers.of(child.sessionId)
      publisher.publish(child.events)
      for event in child.events {
        switch event.payload {
        case .runCompleted, .runFailed: publisher.finish(event.requestId)
        default: break
        }
      }
    }
  }

  @ZeptosActor private final class Publishers {
    private let channel: Channel
    private let from: String
    private var known: [String: Publisher] = [:]

    init(channel: Channel, from: String) {
      self.channel = channel
      self.from = from
    }

    func of(_ sessionId: String) -> Publisher {
      if let publisher = known[sessionId] { return publisher }
      let publisher = Publisher(channel: channel, from: from, topic: Live.topic(sessionId))
      known[sessionId] = publisher
      return publisher
    }
  }

  @ZeptosActor private final class Lengths { var known: [Key: Int] = [:] }

  /// Calls `heard` with the deltas that continue their texts, until the returned closure runs.
  /// `over` says whether the log already holds the whole message of a request's model call.
  @ZeptosActor static func subscribe(
    _ channel: Channel, from: String, topic: String,
    over: @escaping @ZeptosActor (String, Int) -> Bool,
    heard: @escaping @ZeptosActor ([Event]) -> Void
  ) -> (@ZeptosActor () -> Void) {
    let lengths = Lengths()
    return channel.subscribe(topic) { data in
      guard let message = try? JSON.parse(data), message["from"]?.string != from else { return }
      var fresh: [Event] = []
      for item in message["deltas"]?.array ?? [] {
        guard let at = item["at"]?.int, let wire = item["event"],
          let delta = Delta(Event.fromWire(wire))
        else { continue }
        if over(delta.request, delta.call) {
          lengths.known[delta.key] = nil
          continue
        }
        let length = lengths.known[delta.key] ?? 0
        let units = Array(delta.text.utf16)
        // Another brain may write the text again from its start, which reads as a repeat.
        if at < 0 || at > length || at + units.count <= length { continue }
        lengths.known[delta.key] = at + units.count
        let rest = String(decoding: units[(length - at)...], as: UTF16.self)
        fresh.append(Event.fromWire(delta.wire(rest)))
      }
      if !fresh.isEmpty { heard(fresh) }
    }
  }
}
