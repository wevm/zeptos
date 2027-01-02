import Foundation
import Testing

@testable import Zeptos

/// The real tree, store, inbox and engine against the host conversation script.
@Suite struct ChildHistory {
  @ZeptosActor private final class Reads {
    var scopes: Set<String> = []
    var refuse: String?

    func store() -> Store {
      let memory = Store.memory()
      return Store.from(append: memory.append, appendFenced: memory.appendFenced,
        read: { scope, from, limit in
          self.scopes.insert(scope)
          if scope == self.refuse { throw BaseError("The child read failed.") }
          return try await memory.read(scope, from, limit)
        }, treeSnapshot: memory.treeSnapshot)
    }
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func conversationWaitsForExplicitForwardingAfterRestart() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/hello-nine.json", mode: "script", record: nil)
    defer { mock.close() }
    let reads = Reads()
    let store = reads.store()
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let options = Session.CreateOptions(id: "root", maxDepth: 2, orchestration: "direct")
    let session = try await client.session.create(options)
    do {
      _ = try await session.child.create(
        requestId: "chat", mode: .foreground, hand: "missing")
      Issue.record("The conversation accepted an unknown hand.")
    } catch is Session.InvalidOptionError {}
    let chat = try await session.child.create(
      requestId: "chat", mode: .foreground, model: "custom-claude")
    try await session.settle()
    #expect(chat.status == "completed")
    #expect(chat.prompt.isEmpty)
    #expect(chat.mode == .foreground)
    let rows = try await store.read("tree/root", 0, 1)
    let row = try JSON.parse(#require(rows.first))
    #expect(row["revision"]?.number == 0)
    #expect(row["idle"]?.bool == true)
    #expect(row["virgin"]?.bool == true)
    #expect(row["model"]?.string == "custom-claude")
    let journal = "journal/\(chat.sessionId)"
    #expect(try await store.read(journal, 0, 1).isEmpty)
    await session.dispose()

    let resumed = try await client.session.create(options)
    #expect(resumed.child.list() == [chat])
    let helper = try await resumed.child.create(
      parentId: chat.id, requestId: "help", prompt: "Say hello.", mode: .foreground,
      completion: .host)
    try await resumed.settle()
    let result = try await resumed.child.wait(id: helper.id, requestId: "agent-task")
    let message = try #require(result.result?.ok?.message)
    #expect(message == "Hello from zeptos.")
    #expect(try await resumed.child.history(id: chat.id).events.isEmpty)
    #expect(try await store.read(journal, 0, 1).isEmpty)
    await resumed.dispose()

    reads.scopes = []
    let reopened = try await client.session.create(options)
    try await reopened.settle()
    #expect(!reads.scopes.contains("tree/root"))
    #expect(!reads.scopes.contains(journal))
    #expect(try await reopened.child.history(id: chat.id).events.isEmpty)
    _ = try await reopened.child.send(id: chat.id, prompt: message, requestId: "forward")
    let answer = try await reopened.child.wait(id: chat.id, requestId: "forward")
    #expect(answer.result?.ok?.message == "Hello from zeptos.")
    try await reopened.settle()
    let history = try await reopened.child.history(id: chat.id)
    #expect(history.events.filter { $0.type == "run.started" }.map(\.requestId) == ["forward"])
    #expect(try await store.read(journal, 0, 1).count == 1)
    #expect(try await reopened.history().events.isEmpty)
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func routesOneReplyToTheParentAndPeerAcrossRestart() async throws {
    let mock = try Scenario.Mock(fixture: "anthropic/hello.json", mode: "script", record: nil)
    defer { mock.close() }
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: Store.memory()))
    let options = Session.CreateOptions(id: "reports", maxDepth: 1, orchestration: "direct")
    let session = try await client.session.create(options)
    do {
      _ = try await session.child.create()
      Issue.record("A background child opened without a prompt.")
    } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    do {
      _ = try await session.child.create(mode: .foreground, completion: .parent)
      Issue.record("An empty child accepted parent delivery.")
    } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }

    let peer = try await session.child.create(mode: .foreground)
    let source = try await session.child.create(mode: .foreground)
    let route: Session.ChildCompletion = [.parent, .node(peer.id)]
    let invalid: [Session.ChildCompletion] = [
      [], .node(-1), .node(Int(UInt32.max) + 1), .init(Array(repeating: .host, count: 17)),
    ]
    for completion in invalid {
      do {
        _ = try await session.child.send(id: source.id, prompt: "Skip.", completion: completion)
        Issue.record("The child accepted an invalid completion.")
      } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    }
    do {
      _ = try await session.child.send(
        id: source.id, prompt: "Skip.", steer: true, completion: route)
      Issue.record("A steer changed the completion route.")
    } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    let sent = try await session.child.send(id: source.id, prompt: "Say hello.", completion: route)
    try await session.settle()
    let receipt = try await session.child.wait(id: source.id, requestId: sent.requestId)
    #expect(receipt.result?.ok?.message == "Hello from zeptos.")
    await session.dispose()

    let resumed = try await client.session.create(options)
    let retry = try await resumed.child.send(
      id: source.id, prompt: "Say hello.", requestId: sent.requestId, completion: route)
    #expect(retry == receipt)
    do {
      _ = try await resumed.child.send(
        id: source.id, prompt: "Say hello.", requestId: sent.requestId, completion: .parent)
      Issue.record("A retry changed the completion route.")
    } catch let error as Session.CommandError { #expect(error.code == "conflict") }
    try await resumed.settle()
    let root = try await resumed.history()
    let sibling = try await resumed.child.history(id: peer.id)
    for page in [root, sibling] {
      let inputs = page.events.compactMap { event -> String? in
        if case let .inputAccepted(value) = event.payload { return value.input }
        return nil
      }
      #expect(inputs.count == 1)
      #expect(inputs.first?.contains("Hello from zeptos.") == true)
      #expect(page.events.filter { $0.type == "run.completed" }.count == 1)
    }
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func idleThreadsKeepTheirIdentityWithoutOpenEngines() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/hello-nine.json", mode: "script", record: nil)
    defer { mock.close() }
    let reads = Reads()
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: reads.store()))
    let options = Session.CreateOptions(id: "root", maxAgents: 2, maxDepth: 1,
      orchestration: "direct")
    let session = try await client.session.create(options)
    for id in 1...18 {
      let child = try await session.child.create(
        requestId: "job-\(id)", prompt: "Say hello.")
      #expect(child.id == id)
      try await session.settle()
    }
    let nodes = session.child.list()
    #expect(nodes.count == 18)
    let first = try #require(nodes.first)
    reads.scopes = []
    _ = try await session.child.send(id: 1, prompt: "Again.", requestId: "more")
    let receipt = try await session.child.wait(id: 1, requestId: "more")
    #expect(receipt.result?.ok?.message == "Hello from zeptos.")
    #expect(reads.scopes.contains("journal/\(first.sessionId)"))
    try await session.settle()
    let before = try await session.child.history(id: 1)
    await session.dispose()

    reads.scopes = []
    let reopened = try await client.session.create(options)
    try await reopened.settle()
    #expect(reopened.child.list() == nodes)
    #expect(try reopened.child.list(after: 14, limit: 2).map(\.id) == [15, 16])
    #expect(try reopened.child.list(after: 17).map(\.id) == [18])
    #expect(try reopened.child.list(limit: 500) == nodes)
    for limit in [0, 501] {
      do {
        _ = try reopened.child.list(limit: limit)
        Issue.record("The child list accepted an invalid page size.")
      } catch is Session.InvalidOptionError {}
    }
    for node in nodes {
      for scope in ["journal", "log", "child"] {
        #expect(!reads.scopes.contains("\(scope)/\(node.sessionId)"))
      }
    }
    let preview = try await reopened.child.history(id: 1, limit: 1)
    #expect(preview.next == 1)
    #expect(!reads.scopes.contains("journal/\(first.sessionId)"))
    let wake = try await reopened.child.send(id: 1, prompt: "Wake up.")
    try await reopened.settle()
    let after = try await reopened.child.history(id: 1, after: before.next)
    #expect(after.events.first?.seq == before.next)
    #expect(after.events.filter { $0.type == "run.started" }.map(\.requestId) == [wake.requestId])
    let retry = try await reopened.child.send(id: 1, prompt: "Again.", requestId: "more")
    #expect(retry == receipt)
    reads.refuse = "journal/\(nodes[1].sessionId)"
    do {
      _ = try await reopened.child.send(id: 2, prompt: "Never run.")
      try await reopened.settle()
      Issue.record("The session ignored a failed wake.")
    } catch is Session.ClosedError {}
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func creationKeysBelongToTheParentAndSurviveRestart() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/hello-nine.json", mode: "replay", record: nil)
    defer { mock.close() }
    let store = Store.memory()
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let options = Session.CreateOptions(id: "root", maxDepth: 2, orchestration: "direct")
    let session = try await client.session.create(options)
    let child = try await session.child.create(requestId: "job", prompt: "Say hello.")
    #expect(child.mode == .background)
    #expect(child.prompt == "Say hello.")
    #expect(child.parentId == 0)
    let rows = try await store.read("tree/root", 0, 1)
    let receipt = try #require(rows.first)
    let row = try JSON.parse(receipt)
    #expect(row["create_id"]?.string == "job")
    #expect(row["session"]?.string == child.sessionId)
    let duplicate = try await Session.createChild(
      session, parentId: 0, requestId: "job", prompt: "Say hello.")
    #expect(duplicate.sessionId == child.sessionId)
    try await session.settle()
    let first = try await session.child.history(id: child.id)
    #expect(first.events.filter { $0.type == "run.started" }.count == 1)
    await session.dispose()

    let resumed = try await client.session.create(options)
    let retry = try await resumed.child.create(requestId: "job", prompt: "Say hello.")
    #expect(retry.sessionId == child.sessionId)
    try await resumed.settle()
    #expect(try await resumed.child.history(id: child.id) == first)
    do {
      _ = try await resumed.child.create(requestId: "job", prompt: "Different.")
      Issue.record("A conflicting assignment succeeded.")
    } catch let error as Session.CommandError { #expect(error.code == "conflict") }
    do {
      _ = try await resumed.child.create(requestId: "agent-task", prompt: "Say hello.")
      Issue.record("The tree accepted a reserved creation id.")
    } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    let helper = try await resumed.child.create(
      parentId: child.id, requestId: "job", prompt: "Say hi.")
    #expect(helper.parentId == child.id)
    #expect(helper.depth == 2)
    #expect(resumed.child.list().map(\.id) == [child.id, helper.id])
    do {
      _ = try await resumed.child.create(
        parentId: helper.id, requestId: "job", prompt: "Say hi.")
      Issue.record("An assignment exceeded the tree depth.")
    } catch let error as Session.ChildRefusedError { #expect(error.reason == "too-deep") }
    do {
      _ = try await resumed.child.create(
        parentId: 999, requestId: "job", prompt: "Say hi.")
      Issue.record("An assignment named an unknown parent.")
    } catch let error as Session.UnknownChildError { #expect(error.id == 999) }
    try await resumed.settle()
    try resumed.child.close(id: child.id)
    #expect(resumed.child.list().map(\.status) == ["closed", "closed"])
    let closed = try await resumed.child.create(requestId: "job", prompt: "Say hello.")
    #expect(closed.status == "closed")
    #expect(closed.sessionId == child.sessionId)
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func creationFailurePreventsDispatch() async throws {
    let mock = try Scenario.Mock(fixture: "zeptos/hello-nine.json", mode: "replay", record: nil)
    defer { mock.close() }
    let recording = Scenario.Recording()
    let store = recording.store(.object([("prefix", .string("tree/"))]))
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let session = try await client.session.create(.init(id: "root", maxDepth: 1))
    var events: [Event] = []
    session.on(.child) { events += $0.events }
    do {
      _ = try await session.child.create(requestId: "job", prompt: "Say hello.")
      Issue.record("The host acknowledged a child without a creation receipt.")
    } catch is Session.ClosedError {}
    await session.dispose()
    #expect(recording.refused == 1)
    #expect(events.isEmpty)
    #expect(!recording.scopes.contains { $0.hasPrefix("journal/") })
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aResultThatACancelledTurnHadNotReadStartsAnother() async throws {
    let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }
    let mock = try Scenario.Mock(fixture: "zeptos/agents-labels.json", mode: "script", record: nil)
    defer { mock.close() }
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: work.path))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))]))
    let session = try await client.session.create(.init(
      id: "root", maxDepth: 1, model: "custom-claude", orchestration: "direct"))
    // An agent's result steers into the root's `sleep 5`, which the cancel ends.
    var messages: [String] = []
    let steered = Future<Void>()
    session.on(.events) { events in
      for event in events {
        switch event.payload {
        case .result(steered: true): steered.resolve(())
        case let .assistantMessage(text): messages.append(text.text)
        default: break
        }
      }
    }
    _ = try await session.send(.init(prompt: "ping", requestId: "go"))
    await steered.value
    _ = try await session.cancel(requestId: "go")
    try await session.settle()
    #expect(messages == ["Done."])
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aChildAnswersARequestWhoseLastMessageTheLogLost() async throws {
    let mock = try Scenario.Mock(
      fixture: "zeptos/agents-host-message.json", mode: "script", record: nil)
    defer { mock.close() }
    let memory = Store.memory()
    @ZeptosActor final class Log { var refuse = "" }
    let log = Log()
    let store = Store.from(append: { scope, expected, rows in
      if scope == log.refuse, rows.contains(where: { $0.contains("Said bye.") }) {
        // The journal gets every chance to go on before the row is lost.
        for _ in 0..<1000 { await Task.yield() }
        throw BaseError("The log is away.")
      }
      try await memory.append(scope, expected, rows)
    }, read: memory.read)
    func open(_ mock: Scenario.Mock) throws -> Client {
      try Client.create(.init(
        plugins: [try workspace(.init(root: "."))],
        providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    }
    let client = try open(mock)
    let options = Session.CreateOptions(id: "root", maxDepth: 1, model: "custom-claude",
      orchestration: "direct")
    let session = try await client.session.create(options)
    _ = try await session.send(.init(prompt: "ping", requestId: "go"))
    try await session.settle()
    let child = try #require(session.child.list().first)
    // The store refuses the row, and the session closes before the journal ends the turn.
    log.refuse = "log/\(child.sessionId)"
    _ = try await session.child.send(id: 1, prompt: "Now say bye.", requestId: "lost")
    do {
      _ = try await session.child.wait(id: 1, requestId: "lost")
      Issue.record("The session went on without its log.")
    } catch is Session.ClosedError {}
    await client.dispose()
    log.refuse = ""

    // Neither the log nor the journal has the answer, so the run asks the model again.
    let again = try Scenario.Mock(
      fixture: "zeptos/agents-host-message.json", mode: "script", record: nil)
    defer { again.close() }
    let next = try open(again)
    let resumed = try await next.session.create(options)
    let request = try await resumed.child.wait(id: 1, requestId: "lost")
    // A fresh script answers the prompt with its first exchange for this agent.
    #expect(request.result?.ok?.message == "Submitted.")
    try await resumed.settle()
    let events = try await resumed.child.history(id: 1).events
    #expect(events.filter { $0.requestId == "lost" }.suffix(2).map(\.type)
      == ["assistant.message", "run.completed"])
    await next.dispose()
    #expect(mock.refused.isEmpty && again.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func aRestartLogsTheEndOfAChildsTurnThatTheLogLost() async throws {
    let mock = try Scenario.Mock(
      fixture: "zeptos/agents-host-message.json", mode: "script", record: nil)
    defer { mock.close() }
    let memory = Store.memory()
    @ZeptosActor final class Log { var refuse = "" }
    let log = Log()
    let store = Store.from(append: { scope, expected, rows in
      if scope == log.refuse, rows.contains(where: { $0.contains(#""type":"run.completed""#) }) {
        throw BaseError("The log is away.")
      }
      try await memory.append(scope, expected, rows)
    }, read: memory.read)
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: "."))],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let options = Session.CreateOptions(id: "root", maxDepth: 1, model: "custom-claude",
      orchestration: "direct")
    let session = try await client.session.create(options)
    _ = try await session.send(.init(prompt: "ping", requestId: "go"))
    try await session.settle()
    let child = try #require(session.child.list().first)
    // The store refuses the row, and the session closes with the end in the journal alone.
    log.refuse = "log/\(child.sessionId)"
    _ = try await session.child.send(id: 1, prompt: "Now say bye.", requestId: "lost")
    do {
      _ = try await session.child.wait(id: 1, requestId: "lost")
      Issue.record("The session went on without its log.")
    } catch is Session.ClosedError {}
    await session.dispose()
    log.refuse = ""

    let resumed = try await client.session.create(options)
    let request = try await resumed.child.wait(id: 1, requestId: "lost")
    #expect(request.result?.ok?.message == "Said bye.")
    try await resumed.settle()
    let events = try await resumed.child.history(id: 1).events
    #expect(events.map(\.seq) == Array(0..<events.count))
    #expect(events.filter { $0.type == "run.completed" }.map(\.requestId) == ["agent-task", "lost"])
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @Test(.timeLimit(.minutes(1)))
  @ZeptosActor func childRequestsSurviveRestartWithoutALiveListener() async throws {
    let mock = try Scenario.Mock(
      fixture: "zeptos/agents-host-message.json", mode: "script", record: nil)
    defer { mock.close() }
    let store = Store.memory()
    let client = try Client.create(.init(
      plugins: [try workspace(.init(root: ".")), stream()],
      providers: [anthropic(.init(apiKey: "fixture", baseUrl: mock.url))], store: store))
    let options = Session.CreateOptions(id: "root", maxDepth: 2, model: "custom-claude",
      orchestration: "direct")
    let session = try await client.session.create(options)
    var notices: [Int: Session.HistoryNotice] = [:]
    let started = Future<Void>()
    session.on(.history) { notice in
      notices[notice.id] = notice
      if notice.id == 1 { started.resolve(()) }
    }
    _ = try await session.send(.init(prompt: "ping", requestId: "go"))
    await started.value
    // The fixture delays the assigned turn. Withdrawing a second prompt must leave it alone.
    _ = try await session.child.send(id: 1, prompt: "Skip.", requestId: "skip")
    let skipped = try await session.child.cancel(id: 1, requestId: "skip")
    #expect(skipped?.status == .cancelled)
    _ = try await session.child.send(id: 1, prompt: "Continue.", requestId: "hint", steer: true)
    let hint = try await session.child.wait(id: 1, requestId: "hint")
    #expect(hint.result?.steered == true)
    try await session.settle()
    let assigned = try await session.child.wait(id: 1, requestId: "agent-task")
    #expect(assigned.result?.ok?.message == "Submitted.")
    let child = try #require(session.child.list().first)
    try await checkRetention(session, child)
    #expect(session.tree().nodes.first?.sessionId == "root")
    #expect(notices[1]?.sessionId == child.sessionId)
    let owners = try await store.read("owner/\(child.sessionId)", 0, 2)
    #expect(owners == [#""root""#])
    let root = try await session.history()
    #expect(notices[0]?.through == root.next)
    let page = try await session.child.history(id: 1, limit: 1)
    #expect(page.events.map(\.seq) == [0])
    #expect(page.hasMore && page.next == 1 && !page.partial)
    let rest = try await session.child.history(id: 1, after: page.next)
    #expect(notices[1]?.through == rest.next)
    #expect(rest.events.map(\.seq) == Array(1..<rest.next))
    #expect(!rest.events.contains { $0.type == "assistant.delta" })
    let inputs = rest.events.compactMap { event -> String? in
      if case let .inputAccepted(input) = event.payload { return input.requestId }
      return nil
    }
    #expect(inputs == ["hint"])
    try await checkInvalidInputs(session, child.sessionId)
    await session.dispose()

    // A crash between admission and dispatch leaves no evidence of a turn.
    try await store.append("child/\(child.sessionId)", 3, [
      #"{"request_id":"lost","prompt":"Never repeat.","steer":false}"#
    ])
    let resumed = try await client.session.create(options)
    let lost = try await resumed.child.send(id: 1, prompt: "Never repeat.", requestId: "lost")
    #expect(lost.status == .failed)
    let cancelled = try await resumed.child.get(id: 1, requestId: "skip")
    #expect(cancelled == skipped)
    try await checkInbox(client, resumed, after: rest.next, root: root)
    await client.dispose()
    #expect(mock.refused.isEmpty)
  }

  @ZeptosActor private func checkRetention(_ session: Session, _ child: Tree.Node) async throws {
    let store = session.client.store
    try await session.child.retain(id: child.id)
    #expect(session.child.list().first?.mode == .foreground)
    let saved = try await Session.readAll(store, "tree/root")
    let retained = try JSON.parse(#require(saved.last))
    #expect(retained["session"]?.string == child.sessionId)
    #expect(retained["create_id"]?.string != nil)
    try await Session.retainChild(session, id: child.id)
    #expect(try await Session.readAll(store, "tree/root") == saved)
    do {
      try await session.child.retain(id: 0)
      Issue.record("The root accepted retention as a child.")
    } catch is Session.UnknownChildError {}
  }

  @ZeptosActor private func checkInvalidInputs(_ session: Session, _ child: String) async throws {
    do {
      _ = try await session.client.session.create(.init(id: child))
      Issue.record("A child opened as a root.")
    } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    for limit in [0, 501] {
      do {
        _ = try await session.history(limit: limit)
        Issue.record("The log accepted an invalid page size.")
      } catch let error as Session.InvalidOptionError {
        #expect(error.shortMessage.contains("`limit`"))
      }
    }
    for id in ["", "agent-task", "host-message-1", "bad\n", String(repeating: "é", count: 49)] {
      do {
        _ = try await session.child.send(id: 1, prompt: "Skip.", requestId: id)
        Issue.record("The child accepted an invalid request id.")
      } catch let error as Session.CommandError { #expect(error.code == "invalid-command") }
    }
  }

  @ZeptosActor private func checkInbox(
    _ client: Client, _ session: Session, after: Int, root: Session.History
  ) async throws {
    let answer = try await client.inbox.send(
      .init(agent: 1, prompt: "Now say bye.", requestId: "bye", sessionId: "root"))
    #expect(answer == "sent")
    let request = try await session.child.wait(id: 1, requestId: "bye")
    #expect(request.result?.ok?.message == "Said bye.")
    let page = try await session.child.history(id: 1, after: after)
    #expect(page.events.first?.seq == after)
    #expect(page.events.last?.type == "run.completed")
    #expect(page.events.allSatisfy { $0.requestId == "bye" })
    await session.dispose()
    let resumed = try await client.session.create(.init(id: "root", maxDepth: 2,
      model: "custom-claude", orchestration: "direct"))
    let retry = try await resumed.child.send(id: 1, prompt: "Now say bye.", requestId: "bye")
    #expect(retry == request)
    do {
      _ = try await resumed.child.send(id: 1, prompt: "Different.", requestId: "bye")
      Issue.record("A conflicting retry succeeded.")
    } catch let error as Session.CommandError { #expect(error.code == "conflict") }
    try await resumed.settle()
    #expect(try await resumed.child.history(id: 1, after: after) == page)
    // A helper's completion returns only to the agent that spawned it.
    _ = try await resumed.child.send(id: 1, prompt: "Now spawn a helper.", requestId: "helper")
    try await resumed.settle()
    let helper = try await resumed.child.history(id: 1, after: page.next)
    let messages = helper.events.compactMap { event -> String? in
      if case let .assistantMessage(value) = event.payload { return value.text }
      return nil
    }
    #expect(messages == ["Started a helper.", "Helper said hi."])
    #expect(try await resumed.history() == root)
  }
}
