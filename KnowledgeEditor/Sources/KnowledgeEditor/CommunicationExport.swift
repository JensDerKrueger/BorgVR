import SwiftUI
import UniformTypeIdentifiers

extension KnowledgeCommunication.Run {
  func transcript(includingImagePaths: Bool = false) -> String {
    func elapsed(_ duration: Duration) -> String {
      let parts = duration.components
      let value = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
      return String(format: "%.6f s", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    var lines = ["BorgVR | \(id.uuidString)", "User: \(prompt)", "Model calls: \(calls)"]
    if calls > 0 {
      lines.append("Reported tokens (\(measuredCalls)/\(calls) calls): input=\(inputTokens) output=\(outputTokens) total=\(inputTokens + outputTokens)")
    }
    if let duration {
      lines += ["Total: \(elapsed(duration)) | Model: \(elapsed(modelTime)) | Other: \(elapsed(max(.zero, duration - modelTime)))"]
    }
    if omitted > 0 { lines.append("WARNING: \(omitted) older entries no longer available.") }
    for (index, entry) in entries.enumerated() {
      let time = entry.time.ISO8601Format(.init(includingFractionalSeconds: true))
      lines += ["", "=== \(omitted + index + 1) | \(time) | +\(elapsed(started.duration(to: entry.started))) | \(entry.title) ==="]
      if let duration = entry.duration { lines.append("Duration: \(elapsed(duration))") }
      if let model = entry.model {
        lines.append("Model: \(model) | Sent: \(entry.sent) B | Received: \(entry.received) B")
        if let t = entry.tokens {
          lines.append("Tokens: input=\(t.input.map(String.init) ?? "unknown") output=\(t.output.map(String.init) ?? "unknown") estimated_input=\(t.estimate) context=\(t.limit)\(t.fallback ? " (fallback)" : "") reserved_output=\(t.reserved)")
        }
      }
      if !entry.instructions.isEmpty { lines += ["System:", entry.instructions] }
      if !entry.request.isEmpty { lines += ["Request:", entry.request] }
      for (position, image) in entry.images.enumerated() {
        let path = includingImagePaths ? " -> " + imagePath(index, position) : ""
        lines.append("Image \(position + 1): \(image.id)\(path)")
      }
      if entry.failed { lines.append("Status: failed") }
      if !entry.response.isEmpty { lines += [entry.model == nil ? "Result:" : "Response:", entry.response] }
    }
    return lines.joined(separator: "\n") + "\n"
  }

  // Never use a model-supplied image identifier as a file name.
  private func imagePath(_ index: Int, _ position: Int) -> String {
    String(format: "images/%03d-%02d.png", omitted + index + 1, position + 1)
  }

  func archive() throws -> Data {
    try Self.archive([self])
  }

  static func archive(_ runs: [Self]) throws -> Data {
    guard !runs.isEmpty else { throw CocoaError(.fileNoSuchFile) }
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: "BorgVR-" + UUID().uuidString, directoryHint: .isDirectory)
    try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? files.removeItem(at: folder) }
    for (index, run) in runs.enumerated() {
      let destination = runs.count == 1 ? folder : folder.appending(path: String(format: "%03d", index + 1))
      if runs.count > 1 { try files.createDirectory(at: destination, withIntermediateDirectories: false) }
      try run.write(to: destination)
    }

    // Foundation supplies a temporary ZIP for a coordinated directory upload.
    var error: NSError?
    var result: Result<Data, Error>?
    NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &error) { url in
      result = Result { try Data(contentsOf: url) }
    }
    if let error { throw error }
    guard let result else { throw CocoaError(.fileReadUnknown) }
    return try result.get()
  }

  private func write(to folder: URL) throws {
    let files = FileManager.default
    try transcript(includingImagePaths: true).write(to: folder.appending(path: "communication.txt"), atomically: true, encoding: .utf8)
    if entries.contains(where: { !$0.images.isEmpty }) {
      try files.createDirectory(at: folder.appending(path: "images"), withIntermediateDirectories: false)
      for (index, entry) in entries.enumerated() {
        for (position, image) in entry.images.enumerated() {
          try image.png.write(to: folder.appending(path: imagePath(index, position)))
        }
      }
    }

  }
}

struct CommunicationArchive: Transferable {
  let run: KnowledgeCommunication.Run

  static var transferRepresentation: some TransferRepresentation {
    DataRepresentation(exportedContentType: .zip) { try $0.run.archive() }
  }
}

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
