import Foundation

/// Temporary: measures how long the actor and the task pool make a new task wait.
enum Diag {
  static let began = ContinuousClock.now
  static let lock = NSLock()
  static func log(_ text: String) {
    let ms = began.duration(to: .now) / .milliseconds(1)
    let line = "DIAG \(Int(ms)) \(text)\n"
    lock.lock()
    FileHandle.standardError.write(Data(line.utf8))
    lock.unlock()
  }
  final class Beat: @unchecked Sendable {
    let lock = NSLock()
    var pending: Double?
    var worst = 0.0
    func now() -> Double { began.duration(to: .now) / .milliseconds(1) }
    func begin() -> Bool {
      lock.lock(); defer { lock.unlock() }
      if pending != nil { return false }
      pending = now()
      return true
    }
    func end(_ name: String) {
      lock.lock()
      let waited = now() - (pending ?? now())
      pending = nil
      lock.unlock()
      if waited > 250 { log("\(name) waited \(Int(waited)) ms") }
    }
    var age: Double {
      lock.lock(); defer { lock.unlock() }
      return pending.map { now() - $0 } ?? 0
    }
  }
  static func start() {
    log("start pid \(getpid()) cores \(ProcessInfo.processInfo.activeProcessorCount)")
    let actor = Beat(), pool = Beat()
    let thread = Thread {
      var samples = 0
      var last = -10_000.0
      while true {
        usleep(50_000)
        if actor.begin() { Task.detached { @ZeptosActor in actor.end("actor") } }
        if pool.begin() { Task.detached { pool.end("pool") } }
        if actor.age > 400, samples < 14, actor.now() - last > 1_200 {
          last = actor.now()
          samples += 1
          log("sample \(samples) actor pending \(Int(actor.age)) pool pending \(Int(pool.age))")
          let process = Process()
          process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
          process.arguments = [
            "\(getpid())", "1", "-mayDie", "-file",
            "/tmp/diag-out/sample-\(getpid())-\(samples).txt",
          ]
          process.standardOutput = FileHandle.nullDevice
          process.standardError = FileHandle.nullDevice
          try? process.run()
        }
      }
    }
    thread.qualityOfService = .userInteractive
    thread.start()
  }
}
