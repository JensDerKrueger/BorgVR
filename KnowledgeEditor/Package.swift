// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "KnowledgeEditor",
  defaultLocalization: "en",
  platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
  products: [.library(name: "KnowledgeEditor", targets: ["KnowledgeEditor"])],
  targets: [
    .target(name: "KnowledgeEditor", resources: [.process("Resources")]),
    .testTarget(name: "KnowledgeEditorTests", dependencies: ["KnowledgeEditor"]),
  ]
)
