// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "BorgVRRenderTiming",
  platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
  products: [.library(name: "BorgVRRenderTiming", targets: ["BorgVRRenderTiming"])],
  targets: [.target(name: "BorgVRRenderTiming")]
)
