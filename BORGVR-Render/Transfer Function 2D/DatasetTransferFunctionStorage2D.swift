import BorgVRTF2D
import Foundation

extension DatasetTransferFunctionStorage {
  static func fileURLs(baseURL: URL, componentCount: Int, twoDimensional: Bool) -> [URL] {
    let urls = fileURLs(baseURL: baseURL, componentCount: componentCount)
    return twoDimensional ? urls.map { $0.deletingPathExtension().appendingPathExtension("tf2d") } : urls
  }

  static func save2D(_ functions: ArraySlice<TransferFunction2D>, to urls: [URL]) throws {
    guard !functions.isEmpty, functions.count == urls.count,
          urls.allSatisfy({ $0.pathExtension == "tf2d" }) else { throw CocoaError(.fileWriteInvalidFileName) }
    for (tf, url) in zip(functions, urls) {
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try tf.encoded().write(to: url, options: .atomic)
    }
  }

  static func load2D(_ functions: inout [TransferFunction2D], from baseURL: URL, componentCount: Int) throws -> Bool {
    let urls = fileURLs(baseURL: baseURL, componentCount: componentCount, twoDimensional: true)
    var result = functions
    var found = false
    for (channel, url) in urls.enumerated() where FileManager.default.fileExists(atPath: url.path) {
      result[channel] = try TransferFunction2D(contentsOf: url)
      found = true
    }
    if found { functions = result }
    return found
  }
}
