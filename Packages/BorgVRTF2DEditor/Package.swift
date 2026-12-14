// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "BorgVRTF2DEditor",
  platforms: [.macOS(.v14), .iOS(.v17), .visionOS(.v1)],
  products: [
    .library(name: "BorgVRTF2DEditor", targets: ["BorgVRTF2D", "BorgVRTF2DEditor"])
  ],
  dependencies: [.package(path: "../BorgVRTF1DEditor")],
  targets: [
    .target(name: "BorgVRTF2DRaster"),
    .target(name: "BorgVRTF2D", dependencies: ["BorgVRTF2DRaster"]),
    .target(name: "BorgVRTF2DEditor", dependencies: ["BorgVRTF2D", "BorgVRTF1DEditor"]),
    .testTarget(name: "BorgVRTF2DTests", dependencies: ["BorgVRTF2D", "BorgVRTF2DEditor"])
  ]
)

/*
 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
 Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy of
 this software and associated documentation files (the "Software"), to deal in
 the Software without restriction, including without limitation the rights to
 use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
 the Software, and to permit persons to whom the Software is furnished to do so,
 subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
 FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
 COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
 IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
 WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
 */
