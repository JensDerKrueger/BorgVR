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
