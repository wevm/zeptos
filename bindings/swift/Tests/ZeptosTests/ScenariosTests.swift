import Foundation
import Testing

@testable import Zeptos

/// The shared scenarios on the Swift binding. The Zig SDK (`zig build scenarios`) and the
/// TypeScript package (`describe('scenarios')`) run the same scenarios against the same goldens,
/// so a binding that drifts fails here or there, and the golden shows which one moved.
@Suite(.serialized) struct Scenarios {
  /// Run the full shared corpus unless `ZEPTOS_SCENARIO` selects a subset.
  static let selected: [String] = {
    let only = ProcessInfo.processInfo.environment["ZEPTOS_SCENARIO"]?.split(separator: ",").map(String.init)
    return Scenario.names.filter { only?.contains($0) ?? true }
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
