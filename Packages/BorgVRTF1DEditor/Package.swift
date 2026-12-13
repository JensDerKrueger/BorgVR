// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "BorgVRTF1DEditor",
  platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
  products: [.library(name: "BorgVRTF1DEditor", targets: ["BorgVRTF1DEditor"])],
  targets: [
    .target(name: "BorgVRTF1DEditor"),
    .testTarget(name: "BorgVRTF1DEditorTests", dependencies: ["BorgVRTF1DEditor"])
  ]
)
