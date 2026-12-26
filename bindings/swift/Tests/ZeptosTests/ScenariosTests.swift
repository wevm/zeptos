import Foundation
import Testing

@testable import Zeptos

/// The shared scenarios on the Swift binding. The Zig SDK (`zig build scenarios`) and the
/// TypeScript package (`describe('scenarios')`) run the same scenarios against the same goldens,
/// so a binding that drifts fails here or there, and the golden shows which one moved.
@Suite(.serialized) struct Scenarios {
  /// Run the full shared corpus unless `ZEPTOS_SCENARIO` selects a subset by name, or
  /// `ZEPTOS_SCENARIO_SHARD=I/N` every Nth scenario from the Ith.
  static let selected: [String] = {
    let environment = ProcessInfo.processInfo.environment
    let only = environment["ZEPTOS_SCENARIO"]?.split(separator: ",").map(String.init)
    let names = Scenario.names.filter { only?.contains($0) ?? true }
    guard let shard = environment["ZEPTOS_SCENARIO_SHARD"] else { return names }
    let parts = shard.split(separator: "/").compactMap { Int($0) }
    precondition(parts.count == 2 && parts[1] > 0 && (0..<parts[1]).contains(parts[0]))
    return stride(from: parts[0], to: names.count, by: parts[1]).map { names[$0] }
  }()

  @Test(.timeLimit(.minutes(1)), arguments: selected)
  func runsAsItsGoldenRecords(_ name: String) async throws {
    let scenario = Scenario.named(name)
    let actual = try await Scenario.run(scenario)
    let expected = try Scenario.golden(name)
    // The transcript beside the other bindings', which they write on a failure.
    let same = actual == expected
    if !same { Scenario.write(name, actual) }
    #expect(
      same,
      """
      differs from its golden (-), written to /tmp/zeptos-scenarios/swift/\(name).json (+):
      \(same ? "" : Scenario.difference(actual, from: expected))
      """)
  }
}
