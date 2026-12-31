// swift-tools-version:6.0
import PackageDescription

// zeptos for Swift: the engine as a static library (`zig build swift`), hosted from Swift as the
// TypeScript package hosts `zeptos.wasm`, with Code Mode cells on Zembed's Swift package.
let package = Package(
  name: "Zeptos",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "Zeptos", targets: ["Zeptos"])],
  // Code Mode cells run in a Zembed sandbox, as the TypeScript package runs them on `zembed`.
  dependencies: [.package(url: "https://github.com/wevm/zembed", exact: "0.44.2")],
  targets: [
    .binaryTarget(name: "CZeptos", path: "../../zig-out/swift/Zeptos.xcframework"),
    .target(
      name: "Zeptos", dependencies: ["CZeptos", .product(name: "Zembed", package: "zembed")]),
    // A Postgres client for the examples and tests, which no product exports.
    .target(name: "PostgresWire", dependencies: ["Zeptos"]),
    .executableTarget(name: "Agents", dependencies: ["Zeptos"], path: "Examples/Agents"),
    .executableTarget(name: "Attachments", dependencies: ["Zeptos"], path: "Examples/Attachments"),
    .executableTarget(name: "Background", dependencies: ["Zeptos"], path: "Examples/Background"),
    .executableTarget(name: "Basic", dependencies: ["Zeptos"], path: "Examples/Basic"),
    .executableTarget(
      name: "CodeModeCells", dependencies: ["Zeptos"], path: "Examples/CodeModeCells"),
    .executableTarget(name: "Compact", dependencies: ["Zeptos"], path: "Examples/Compact"),
    .executableTarget(name: "Cost", dependencies: ["Zeptos"], path: "Examples/Cost"),
    .executableTarget(name: "Drives", dependencies: ["Zeptos"], path: "Examples/Drives"),
    .executableTarget(name: "Effort", dependencies: ["Zeptos"], path: "Examples/Effort"),
    .executableTarget(name: "GeminiVoice", dependencies: ["Zeptos"], path: "Examples/GeminiVoice"),
    .executableTarget(name: "HandListen", dependencies: ["Zeptos"], path: "Examples/HandListen"),
    .executableTarget(name: "Hands", dependencies: ["Zeptos"], path: "Examples/Hands"),
    .executableTarget(name: "HandServe", dependencies: ["Zeptos"], path: "Examples/HandServe"),
    .executableTarget(name: "HandStdio", dependencies: ["Zeptos"], path: "Examples/HandStdio"),
    .executableTarget(name: "HandSwitch", dependencies: ["Zeptos"], path: "Examples/HandSwitch"),
    .executableTarget(name: "RunOnHand", dependencies: ["Zeptos"], path: "Examples/RunOnHand"),
    .executableTarget(name: "HostTools", dependencies: ["Zeptos"], path: "Examples/HostTools"),
    .executableTarget(name: "InboxSend", dependencies: ["Zeptos"], path: "Examples/InboxSend"),
    .executableTarget(name: "LiveVoice", dependencies: ["Zeptos"], path: "Examples/LiveVoice"),
    .executableTarget(name: "LocalModel", dependencies: ["Zeptos"], path: "Examples/LocalModel"),
    .executableTarget(name: "McpServers", dependencies: ["Zeptos"], path: "Examples/McpServers"),
    .executableTarget(name: "Messages", dependencies: ["Zeptos"], path: "Examples/Messages"),
    .executableTarget(
      name: "LeadProviders", dependencies: ["Zeptos"], path: "Examples/LeadProviders"),
    .executableTarget(name: "MixedAgents", dependencies: ["Zeptos"], path: "Examples/MixedAgents"),
    .executableTarget(name: "ModelSwitch", dependencies: ["Zeptos"], path: "Examples/ModelSwitch"),
    .executableTarget(name: "NotesPlugin", dependencies: ["Zeptos"], path: "Examples/NotesPlugin"),
    .executableTarget(name: "Parallel", dependencies: ["Zeptos"], path: "Examples/Parallel"),
    .executableTarget(name: "Ping", dependencies: ["Zeptos"], path: "Examples/Ping"),
    .executableTarget(name: "Plan", dependencies: ["Zeptos"], path: "Examples/Plan"),
    .executableTarget(
      name: "PostgresStore", dependencies: ["PostgresWire", "Zeptos"],
      path: "Examples/PostgresStore"),
    .executableTarget(name: "Providers", dependencies: ["Zeptos"], path: "Examples/Providers"),
    .executableTarget(name: "Queue", dependencies: ["Zeptos"], path: "Examples/Queue"),
    .executableTarget(name: "Relatives", dependencies: ["Zeptos"], path: "Examples/Relatives"),
    .executableTarget(name: "Rules", dependencies: ["Zeptos"], path: "Examples/Rules"),
    .executableTarget(name: "Resume", dependencies: ["Zeptos"], path: "Examples/Resume"),
    .executableTarget(name: "Retries", dependencies: ["Zeptos"], path: "Examples/Retries"),
    .executableTarget(
      name: "SessionTrajectory", dependencies: ["Zeptos"], path: "Examples/SessionTrajectory"),
    .executableTarget(name: "Shared", dependencies: ["Zeptos"], path: "Examples/Shared"),
    .executableTarget(name: "SQLiteStore", dependencies: ["Zeptos"], path: "Examples/SQLiteStore"),
    .executableTarget(name: "Streaming", dependencies: ["Zeptos"], path: "Examples/Streaming"),
    .executableTarget(
      name: "StructuredOutput", dependencies: ["Zeptos"], path: "Examples/StructuredOutput"),
    .executableTarget(name: "ToolHooks", dependencies: ["Zeptos"], path: "Examples/ToolHooks"),
    .executableTarget(name: "Vendors", dependencies: ["Zeptos"], path: "Examples/Vendors"),
    .executableTarget(
      name: "YieldSession", dependencies: ["Zeptos"], path: "Examples/YieldSession"),
    // A process that holds an inbox lease until it is killed, for the tests, which no product
    // exports.
    .executableTarget(name: "InboxOwner", dependencies: ["Zeptos"], path: "Tests/InboxOwner"),
    // A login refresh while other work holds the package's actor, for the login tests.
    .executableTarget(name: "LoginRefresh", dependencies: ["Zeptos"], path: "Tests/LoginRefresh"),
    // One session request, and one writer, on a SQLite file, for the store tests.
    .executableTarget(
      name: "SqliteSession", dependencies: ["Zeptos"], path: "Tests/SqliteSession"),
    .executableTarget(name: "SqliteWriter", dependencies: ["Zeptos"], path: "Tests/SqliteWriter"),
    .testTarget(
      name: "ZeptosTests",
      dependencies: [
        "Zeptos", "Hands", "InboxOwner", "LoginRefresh", "McpServers", "Ping", "Plan",
        "PostgresWire", "SessionTrajectory", "SqliteSession", "SqliteWriter",
        // The scenarios build sandbox images with Zembed's `Images.build`.
        .product(name: "Zembed", package: "zembed"),
      ]),
  ]
)
