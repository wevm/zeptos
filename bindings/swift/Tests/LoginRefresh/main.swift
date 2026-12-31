// A process that refreshes a Claude login while other work holds the package's actor, for
// `LoginTests.swift`. A hold in the test's own process would stall the tests that run beside it.
// The first argument names the login's home, and the second the issuer's token URL. It prints the
// refresh's error code, or `none`, and the milliseconds the refresh took.
import Foundation
import Zeptos

@ZeptosActor func refresh(home: String, tokenUrl: String) async -> (code: String, ms: Double) {
  let login = Login.create(.init(home: home, issuer: .claude, tokenUrl: tokenUrl))
  let start = SuspendingClock.now
  // Its turn on the actor comes once the refresh waits for the issuer, before the refresh's timer.
  Task { @ZeptosActor in _ = usleep(5_000_000) }
  let code: String = await {
    do {
      _ = try await login.plan()
      return "none"
    } catch { return (error as? Login.LoginError)?.code ?? "\(error)" }
  }()
  return (code, start.duration(to: .now) / .milliseconds(1))
}

let arguments = CommandLine.arguments
let ended = await refresh(home: arguments[1], tokenUrl: arguments[2])
print(ended.code, Int(ended.ms))
