import Foundation

/// Recover a confirmed replacement that FileDocument export reported as a duplicate.
enum CoordinatedFileExportRecovery {
  static func finish(_ result: Result<URL, Error>, data: () throws -> Data) throws {
    guard case .failure(let error) = result else { return }
    guard containsDuplicate(error), let destination = destinationURL(error) else { throw error }
    let contents = try data()
    let accessed = destination.startAccessingSecurityScopedResource()
    defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
    var coordinationError: NSError?
    var writeError: Error?
    NSFileCoordinator().coordinate(
      writingItemAt: destination, options: .forReplacing, error: &coordinationError
    ) { url in
      do { try contents.write(to: url, options: .atomic) } catch { writeError = error }
    }
    if let coordinationError { throw coordinationError }
    if let writeError { throw writeError }
  }

  private static func underlying(_ error: NSError) -> [Error] {
    var errors = error.userInfo[NSMultipleUnderlyingErrorsKey] as? [Error] ?? []
    if let error = error.userInfo[NSUnderlyingErrorKey] as? Error { errors.append(error) }
    return errors
  }
  private static func containsDuplicate(_ error: Error, depth: Int = 0) -> Bool {
    guard depth < 16 else { return false }
    let error = error as NSError
    return (error.domain == NSOSStatusErrorDomain && error.code == -48)
      || underlying(error).contains { containsDuplicate($0, depth: depth + 1) }
  }
  private static func destinationURL(_ value: Error, depth: Int = 0) -> URL? {
    guard depth < 16 else { return nil }
    let error = value as NSError
    for key in ["NSFileNewItemLocationKey", "NSDestinationURL", "NSDestinationFilePath"] {
      if let url = error.userInfo[key] as? URL, url.isFileURL { return url }
      if let path = error.userInfo[key] as? String, path.hasPrefix("/") {
        return URL(fileURLWithPath: path)
      }
    }
    return underlying(error).lazy.compactMap { destinationURL($0, depth: depth + 1) }.first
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
