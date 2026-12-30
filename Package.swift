// swift-tools-version:6.0
import PackageDescription

// zeptos for Swift, resolved by version from a release tag. Each tagged commit names that
// release's zipped xcframework, which the release workflow writes into the two lines below.
// Between releases they name no release, so depend on a version, not on `main`. A checkout
// builds against its own `zig build swift` through `bindings/swift/Package.swift`.
let xcframework = "https://github.com/wevm/zeptos/releases/download/v0.5.16/Zeptos-v0.5.16.xcframework.zip"
let checksum = "260a2da90bfda3e5b3df37fc0587895bb5646e8d22ef031700c95f474eec8833"

let package = Package(
  name: "Zeptos",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "Zeptos", targets: ["Zeptos"])],
  // Keep this pin equal to the one in `bindings/swift/Package.swift`.
  dependencies: [.package(url: "https://github.com/wevm/zembed", exact: "0.44.2")],
  targets: [
    .binaryTarget(name: "CZeptos", url: xcframework, checksum: checksum),
    .target(
      name: "Zeptos",
      dependencies: ["CZeptos", .product(name: "Zembed", package: "zembed")],
      path: "bindings/swift/Sources/Zeptos"),
  ]
)
