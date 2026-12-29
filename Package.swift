// swift-tools-version:6.0
import PackageDescription

// zeptos for Swift, resolved by version from a release tag. Each tagged commit names that
// release's zipped xcframework, which the release workflow writes into the two lines below.
// Between releases they name no release, so depend on a version, not on `main`. A checkout
// builds against its own `zig build swift` through `bindings/swift/Package.swift`.
let xcframework = "https://github.com/wevm/zeptos/releases/download/v0.3.3/Zeptos-v0.3.3.xcframework.zip"
let checksum = "80da9cecebd4370c24c0324513fc751fc2e1ce36934c89b510fd548a6e4c00fc"

let package = Package(
  name: "Zeptos",
  platforms: [.macOS(.v14), .iOS(.v17)],
  products: [.library(name: "Zeptos", targets: ["Zeptos"])],
  // Keep this pin equal to the one in `bindings/swift/Package.swift`.
  dependencies: [.package(url: "https://github.com/wevm/zembed", exact: "0.38.3")],
  targets: [
    .binaryTarget(name: "CZeptos", url: xcframework, checksum: checksum),
    .target(
      name: "Zeptos",
      dependencies: ["CZeptos", .product(name: "Zembed", package: "zembed")],
      path: "bindings/swift/Sources/Zeptos"),
  ]
)
