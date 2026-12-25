/// Channels: messages between the devices of a session that no store keeps, such as a reply's
/// deltas while the model writes them, or an app's presence, as `Channel` in TypeScript. A channel
/// may lose, repeat, or delay a message, so everything that must survive goes through the store.
public struct Channel: Sendable {
  /// Sends data to a topic's subscribers. A failure loses the message. Zeptos uses the topics
  /// `sessions/<id>/live`.
  public let publish: @ZeptosActor @Sendable (_ topic: String, _ data: String) async throws -> Void
  /// Calls the listener with each message of a topic until the returned closure runs.
  public let subscribe:
    @ZeptosActor @Sendable (_ topic: String, _ listener: @escaping @ZeptosActor (String) -> Void) ->
      (@ZeptosActor () -> Void)

  /// A channel from a custom implementation, such as one over a hosted pub/sub.
  public static func from(
    publish: @escaping @ZeptosActor @Sendable (String, String) async throws -> Void,
    subscribe: @escaping @ZeptosActor @Sendable (
      String, @escaping @ZeptosActor (String) -> Void
    ) -> (@ZeptosActor () -> Void)
  ) -> Channel {
    Channel(publish: publish, subscribe: subscribe)
  }

  /// A channel within this process.
  @ZeptosActor public static func memory() -> Channel {
    let topics = Topics()
    return from(
      publish: { topic, data in
        for entry in topics.listeners[topic] ?? [] { entry.call(data) }
      },
      subscribe: { topic, listener in
        topics.next += 1
        let id = topics.next
        topics.listeners[topic, default: []].append((id, listener))
        return {
          topics.listeners[topic]?.removeAll { $0.id == id }
          if topics.listeners[topic]?.isEmpty == true { topics.listeners[topic] = nil }
        }
      })
  }

  @ZeptosActor private final class Topics {
    var listeners: [String: [(id: Int, call: @ZeptosActor (String) -> Void)]] = [:]
    var next = 0
  }
}

/// A channel through the server that `Store.remote` reaches, with the same options, as `relay()`
/// in `zeptos/channels`. A subscription connects again after a cut and misses what the server sent
/// meanwhile. It ends once the server refuses it.
public func relay(_ options: Store.RemoteOptions) -> Channel {
  let call = RemoteCaller(options)

  /// The route of a topic. One of a session, `sessions/<id>/<name>`, sits under the session's.
  @Sendable func path(_ topic: String) -> String {
    let parts = topic.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "sessions", !parts[1].isEmpty, !parts[2].isEmpty else {
      return "/v1/channel/\(encodeComponent(topic))"
    }
    let session = encodeComponent(String(parts[1]))
    return "/v1/sessions/\(session)/channel/\(encodeComponent(String(parts[2])))"
  }

  return Channel.from(
    publish: { topic, data in
      let answer = try await call.ask("POST", path(topic), body: data)
      if answer.status != 204 { throw Store.RemoteError(code: answer.code) }
    },
    subscribe: { topic, listener in
      let ended = AbortController()
      let signal = ended.signal
      Task { @ZeptosActor in
        var attempt = 0
        while !signal.aborted {
          do {
            try await call.stream(path(topic), signal: signal) { data in
              attempt = 0
              if let data, let text = try JSON.parse(data).string { listener(text) }
            }
          } catch let error as Store.RemoteError where error.final {
            return
          } catch {
            // The next attempt reports whether the server is back.
          }
          await Rows.pause(Rows.backoff(attempt), signal)
          attempt += 1
        }
      }
      return { ended.abort() }
    })
}
