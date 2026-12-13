import Foundation

private enum TestFailure: Error, CustomStringConvertible {
  case failed(String)

  var description: String {
    switch self {
      case .failed(let message): return message
    }
  }
}

private enum ScreenshotFailure: Error {
  case cancelled
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  guard condition() else { throw TestFailure.failed(message) }
}

@MainActor
private func request(id: UUID = UUID()) -> ScreenScreenshotRequest {
  ScreenScreenshotRequest(
    id: id,
    url: FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString),
    accessURL: nil,
    maxWidth: nil,
    completion: { _ in }
  )
}

@MainActor
private func testCancelledReadbackCannotCompleteAReplacementRequest() throws {
  let queue = ScreenScreenshotRequestQueue()
  let first = request()
  try expect(queue.enqueue(first), "The first screenshot request was rejected")
  try expect(queue.takePending(pagingComplete: true)?.id == first.id, "The first request did not enter flight")
  try expect(queue.cancel(id: first.id)?.id == first.id, "The in-flight request was not cancelled")

  let replacement = request()
  try expect(queue.enqueue(replacement), "A replacement request was blocked after cancellation")
  try expect(queue.takePending(pagingComplete: true)?.id == replacement.id, "The replacement did not enter flight")
  queue.retry(id: first.id)
  try expect(
    queue.complete(id: first.id) == nil,
    "A late completion reclaimed the cancelled request"
  )
  try expect(
    queue.complete(id: replacement.id)?.id == replacement.id,
    "The replacement request could not complete"
  )
  try expect(!queue.hasOutstandingRequest, "A completed request remained in the queue")
}

@MainActor
private func testPendingCancellationAndCancelAll() throws {
  let queue = ScreenScreenshotRequestQueue()
  let pending = request()
  try expect(queue.enqueue(pending), "A pending request was rejected")
  try expect(queue.cancel(id: pending.id)?.id == pending.id, "The pending request was not cancelled")
  try expect(queue.takePending(pagingComplete: true) == nil, "A cancelled pending request was still rendered")

  let inFlight = request()
  try expect(queue.enqueue(inFlight), "The in-flight test request was rejected")
  _ = queue.takePending(pagingComplete: true)
  let cancelled = queue.cancelAll()
  try expect(cancelled.map(\.id) == [inFlight.id], "Cancel-all did not return the in-flight request")
  try expect(!queue.hasOutstandingRequest, "Cancel-all left a request behind")
}

@MainActor
private func testPagingMustSettleBeforeAcceptingACapture() throws {
  let queue = ScreenScreenshotRequestQueue()
  let pending = request()
  try expect(queue.enqueue(pending), "Could not queue a screenshot during paging")
  try expect(queue.takePending(pagingComplete: false) == nil && queue.hasOutstandingRequest,
             "An unfinished frame should leave the screenshot pending")
  try expect(queue.takePending(pagingComplete: true)?.id == pending.id, "No capture after a clean frame")
  queue.retry(id: pending.id) // This capture frame requested additional bricks.
  try expect(queue.complete(id: pending.id) == nil && queue.takePending(pagingComplete: false) == nil,
             "A capture frame with new requests must not be delivered")
  try expect(queue.takePending(pagingComplete: true)?.id == pending.id && queue.complete(id: pending.id)?.id == pending.id,
             "The same request must complete after paging settles again")
}

@main
@MainActor
private enum ScreenScreenshotRequestQueueTestRunner {
  static func main() throws {
    try testCancelledReadbackCannotCompleteAReplacementRequest()
    try testPendingCancellationAndCancelAll()
    try testPagingMustSettleBeforeAcceptingACapture()
    print("Screen screenshot request queue tests passed")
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
