import Foundation

/// Retains the original picker URLs and their grants until the import releases them.
final class VolumeImportSourceAccess: @unchecked Sendable {
  let url: URL
  private let accessedURLs: [URL]

  init(url: URL, selectedURLs: [URL]) {
    self.url = url
    accessedURLs = selectedURLs.filter { $0.startAccessingSecurityScopedResource() }
  }

  deinit {
    for url in accessedURLs { url.stopAccessingSecurityScopedResource() }
  }
}

enum BorgVRImportFileAccess {
  static func matchesSupportingFile(_ selected: URL, required: URL) -> Bool {
    guard selected.isFileURL, required.isFileURL else { return false }
    return selected.resolvingSymlinksInPath().standardizedFileURL ==
      required.resolvingSymlinksInPath().standardizedFileURL
  }

  enum Error: Swift.Error, LocalizedError {
    case permissionRequired(URL)

    var errorDescription: String? {
      switch self {
        case .permissionRequired(let url):
          return String(format: Bundle.main.localizedString(forKey: "converter_supporting_file_access_required",
            value: "Read access to the referenced file is required: %@", table: nil), url.lastPathComponent)
      }
    }
  }

  static func withReadAccess<T>(primary: URL, supporting: URL, _ body: (URL) throws -> T) throws -> T {
    let access = supporting.startAccessingSecurityScopedResource()
    defer { if access { supporting.stopAccessingSecurityScopedResource() } }
    do {
      let handle = try FileHandle(forReadingFrom: supporting)
      try handle.close()
    } catch {
      guard isPermissionError(error) else { throw error }
      #if os(macOS)
      let presenter = SupportingFilePresenter(primary: primary, supporting: supporting)
      NSFileCoordinator.addFilePresenter(presenter)
      defer { NSFileCoordinator.removeFilePresenter(presenter) }
      let coordinator = NSFileCoordinator(filePresenter: presenter)
      var coordinationError: NSError?
      var result: Result<T, Swift.Error>?
      coordinator.coordinate(readingItemAt: supporting, options: .withoutChanges, error: &coordinationError) { url in
        result = Result {
          // Check the grant before starting expensive conversion work.
          do { let handle = try FileHandle(forReadingFrom: url); try handle.close() }
          catch {
            if isPermissionError(error) { throw Error.permissionRequired(supporting) }
            throw error
          }
          return try body(url)
        }
      }
      if let result { return try result.get() }
      #endif
      throw Error.permissionRequired(supporting)
    }
    return try body(supporting)
  }

  private static func isPermissionError(_ error: Swift.Error) -> Bool {
    var current = error as NSError
    for _ in 0..<8 {
      if current.domain == NSCocoaErrorDomain && current.code == NSFileReadNoPermissionError { return true }
      if current.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(current.code) { return true }
      guard let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError else { return false }
      current = underlying
    }
    return false
  }
}

#if os(macOS)
private final class SupportingFilePresenter: NSObject, NSFilePresenter {
  let primaryPresentedItemURL: URL?
  let presentedItemURL: URL?
  let presentedItemOperationQueue: OperationQueue = {
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    return queue
  }()

  init(primary: URL, supporting: URL) {
    primaryPresentedItemURL = primary
    presentedItemURL = supporting
    super.init()
  }
}
#endif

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
