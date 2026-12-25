// swift-tools-version:6.0
import PackageDescription

// zeptos for Swift, resolved by version from a release tag. Each tagged commit names that
// release's zipped xcframework, which the release workflow writes into the two lines below.
// Between releases they name no release, so depend on a version, not on `main`. A checkout
// builds against its own `zig build swift` through `bindings/swift/Package.swift`.
let xcframework = "https://github.com/wevm/zeptos/releases/download/v0.0.43/Zeptos-v0.0.43.xcframework.zip"
let checksum = "2ec02ba266ca7ca181b08209a88f968e8cb57a24695cf8bc3c2badf45096a302"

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
