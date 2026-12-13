import Foundation

struct ScreenScreenshotRequest {
  let id: UUID
  let url: URL
  let accessURL: URL?
  let maxWidth: Int?
  let completion: (Result<URL, Error>) -> Void
}

@MainActor
final class ScreenScreenshotRequestQueue {
  private var pendingRequest: ScreenScreenshotRequest?
  private var inFlightRequests: [UUID: ScreenScreenshotRequest] = [:]

  var hasOutstandingRequest: Bool {
    pendingRequest != nil || !inFlightRequests.isEmpty
  }

  func enqueue(_ request: ScreenScreenshotRequest) -> Bool {
    guard !hasOutstandingRequest else { return false }
    pendingRequest = request
    return true
  }

  func takePending(pagingComplete: Bool) -> ScreenScreenshotRequest? {
    guard pagingComplete, let request = pendingRequest else { return nil }
    pendingRequest = nil
    inFlightRequests[request.id] = request
    return request
  }

  func retry(id: UUID) {
    guard let request = inFlightRequests.removeValue(forKey: id) else { return }
    pendingRequest = request
  }

  func complete(id: UUID) -> ScreenScreenshotRequest? {
    inFlightRequests.removeValue(forKey: id)
  }

  func cancel(id: UUID) -> ScreenScreenshotRequest? {
    if pendingRequest?.id == id {
      defer { pendingRequest = nil }
      return pendingRequest
    }
    return inFlightRequests.removeValue(forKey: id)
  }

  func cancelAll() -> [ScreenScreenshotRequest] {
    var requests = Array(inFlightRequests.values)
    if let pendingRequest {
      requests.append(pendingRequest)
    }
    pendingRequest = nil
    inFlightRequests.removeAll()
    return requests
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
