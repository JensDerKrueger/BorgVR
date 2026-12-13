// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "BorgVRTF2DEditor",
  platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
  products: [
    .library(name: "BorgVRTF2DEditor", targets: ["BorgVRTF2D", "BorgVRTF2DEditor"])
  ],
  targets: [
    .target(name: "BorgVRTF2D"),
    .target(name: "BorgVRTF2DEditor", dependencies: ["BorgVRTF2D"]),
    .testTarget(name: "BorgVRTF2DTests", dependencies: ["BorgVRTF2D"])
  ]
)
