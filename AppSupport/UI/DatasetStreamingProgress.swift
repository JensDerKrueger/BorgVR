import SwiftUI

protocol DatasetStreamingProgressSource: AnyObject {
  var localRatio: Double { get }
  var isCachingLocally: Bool { get }
}

extension BORGVRRemoteData: DatasetStreamingProgressSource {
  var isCachingLocally: Bool { sourceType == .cachingRemote }
}

@MainActor
final class DatasetStreamingProgress: ObservableObject {
  @Published private(set) var fractionCompleted = 1.0
  var isStreaming: Bool { fractionCompleted < 1 }
  var fractionRemaining: Double { 1 - fractionCompleted }

  private weak var source: (any DatasetStreamingProgressSource)?
  private var pollingTask: Task<Void, Never>?

  deinit { pollingTask?.cancel() }

  func track(_ dataset: BORGVRDatasetProtocol?) {
    trackProgress(of: dataset as? DatasetStreamingProgressSource)
  }

  func trackProgress(of source: (any DatasetStreamingProgressSource)?) {
    pollingTask?.cancel()
    pollingTask = nil
    self.source = source
    refresh()
    guard source?.isCachingLocally == true, isStreaming else { return }

    // Read only the cached-brick counter, independently of rendering and paging.
    pollingTask = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .milliseconds(500)) }
        catch { return }
        guard let self else { return }
        self.refresh()
        if !self.isStreaming { return }
      }
    }
  }

  func refresh() {
    let fraction = Self.normalizedFraction(source?.localRatio ?? 1)
    if fraction != fractionCompleted { fractionCompleted = fraction }
  }

  static func normalizedFraction(_ fraction: Double) -> Double {
    fraction.isFinite ? min(1, max(0, fraction)) : 0
  }

  var statusText: String {
    let belowOnePercent = fractionCompleted < 0.01
    let format = belowOnePercent
      ? NSLocalizedString("Streaming... less than %@ available locally", comment: "")
      : NSLocalizedString("Streaming... %@ available locally", comment: "")
    let percent = belowOnePercent ? 0.01 : (fractionCompleted * 100).rounded(.down) / 100
    return String(format: format, percent.formatted(.percent.precision(.fractionLength(0))))
  }
}

struct DatasetStreamingStatusView: View {
  @ObservedObject var progress: DatasetStreamingProgress

  var body: some View {
    if progress.isStreaming {
      Text(verbatim: progress.statusText)
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
  }
}

struct DatasetStreamingProgressLine: View {
  @ObservedObject var progress: DatasetStreamingProgress

  var body: some View {
    if progress.isStreaming {
      FractionProgressLine(fraction: progress.fractionRemaining)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(progress.statusText)
        .help(progress.statusText)
    }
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
