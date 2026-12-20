import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Transient, per-session diagnostics. No transport headers or persistent storage.
@MainActor
public final class KnowledgeCommunication: ObservableObject {
  /// Unmodified JSON data passed to URLRequest.httpBody. Never capture transport headers.
  public struct Exchange: Sendable {
    let request: Data
    let requestSHA256: String
    let endpoint: String
    let response: Data?
    let status: Int?

    public init(request: Data, response: Data?, status: Int?, endpoint: String) {
      self.request = request
      self.requestSHA256 = SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined()
      self.endpoint = endpoint
      self.response = response
      self.status = status
    }

    var trace: String? {
      guard let response, let body = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
            let trace = body["borgvr_trace"] as? [String: Any],
            let data = try? JSONSerialization.data(withJSONObject: trace, options: [.sortedKeys, .prettyPrinted])
      else { return nil }
      return String(decoding: data, as: UTF8.self)
    }
  }

  public struct Tokens: Sendable {
    public let estimate: Int
    public let limit: Int
    public let fallback: Bool
    public let reserved: Int
    public var input: Int?
    public var output: Int?

    public init(estimate: Int, limit: Int, fallback: Bool, reserved: Int) {
      self.estimate = estimate
      self.limit = limit
      self.fallback = fallback
      self.reserved = reserved
    }

    var counts: String {
      "↑ \(input.map(String.init) ?? "≈\(estimate)")  ↓ \(output.map(String.init) ?? "?")"
    }
  }

  struct Entry: Identifiable {
    let id = UUID()
    let started = ContinuousClock.now
    let time = Date()
    let title: String
    var model: String?
    var sent = 0
    var received = 0
    var tokens: Tokens?
    var exchange: Exchange?
    var instructions = ""
    var request = ""
    var images: [(id: String, png: Data)] = []
    var response = ""
    var failed = false
    var duration: Duration?

    var bytes: Int {
      let payload = (exchange?.request.count ?? 0) + (exchange?.response?.count ?? 0)
      return instructions.utf8.count + request.utf8.count + response.utf8.count + payload + images.reduce(0) { $0 + $1.png.count }
    }
  }

  struct Run: Identifiable {
    let id: UUID
    let prompt: String
    let started = ContinuousClock.now
    var duration: Duration?
    var modelTime: Duration = .zero
    var calls = 0
    var measuredCalls = 0
    var inputTokens = 0
    var outputTokens = 0
    var entries: [Entry] = []
    var visibleEntries: ArraySlice<Entry> { entries.suffix(256) }
    var omitted: Int { entries.count - visibleEntries.count }
  }

  @Published private(set) var runs: [Run] = []
  private var retainedBytes = 0

  public init() {}

  public func begin(id: UUID, prompt: String) {
    runs.append(Run(id: id, prompt: prompt))
    while runs.count > 8 { removeOldest() }
  }

  public func clear() {
    runs.removeAll()
    retainedBytes = 0
  }

  public func finish(id: UUID) {
    guard let run = runs.last, run.id == id, run.duration == nil else { return }
    endOperation()
    runs[runs.count - 1].duration = run.started.duration(to: .now)
  }

  public func operation(_ name: String) {
    endOperation()
    append(Entry(title: name))
  }

  public func step(_ name: String, outcome: String, error: Error?) {
    guard let error else {
      if !endOperation(outcome) { note(outcome, detail: name == "-" ? "" : name) }
      return
    }

    // Keep the Swift case name, but never dump associated values or NSError.userInfo.
    let mirror = Mirror(reflecting: error)
    var kind = String(describing: type(of: error))
    if mirror.displayStyle == .enum {
      if let payload = mirror.children.first {
        if let label = payload.label { kind += "." + label }
      } else {
        kind += "." + String(describing: error)
      }
    }
    let nsError = error as NSError
    let result = "\(outcome): \(kind)\n\(nsError.localizedDescription)\n\(nsError.domain) (\(nsError.code))"
    // A nested model request can already have closed the operation's timing entry.
    if !endOperation(result, failed: true) {
      append(Entry(title: name, response: result, failed: true, duration: .zero))
    }
  }

  @discardableResult public func endOperation(_ result: String = "", failed: Bool = false) -> Bool {
    guard let entry = runs.last?.entries.last(where: { $0.model == nil && $0.duration == nil }) else { return false }
    complete(entry.id, response: result, received: 0, failed: failed)
    return true
  }

  public func note(_ title: String, detail: String) {
    append(Entry(title: title, response: detail, duration: .zero))
  }

  public func request(phase: String, model: String, sent: Int, instructions: String, context: String,
                      images: [(id: String, png: Data)], runID: UUID? = nil) -> (String, Int, Bool, Tokens?, Exchange?) -> Void {
    if runID == nil { endOperation() }
    let entry = Entry(title: phase, model: model, sent: sent, instructions: instructions, request: context, images: images)
    let id = entry.id
    if let runID {
      // Deferred work belongs to the originating run, not the current chat.
      guard let index = runs.firstIndex(where: { $0.id == runID }) else { return { _, _, _, _, _ in } }
      retainedBytes += entry.bytes
      runs[index].calls += 1
      runs[index].entries.append(entry)
      trim()
    } else { append(entry) }
    return { [weak self] response, bytes, failed, tokens, exchange in
      self?.complete(id, response: response, received: bytes, failed: failed, runID: runID, tokens: tokens, exchange: exchange)
    }
  }

  private func append(_ entry: Entry) {
    guard let run = runs.last, run.duration == nil else { return }
    retainedBytes += entry.bytes
    if entry.model != nil { runs[runs.count - 1].calls += 1 }
    runs[runs.count - 1].entries.append(entry)
    trim()
  }

  private func complete(_ id: UUID, response: String, received: Int, failed: Bool, runID: UUID? = nil,
                        tokens: Tokens? = nil, exchange: Exchange? = nil) {
    guard let i = runs.lastIndex(where: { runID == nil ? $0.id == runs.last?.id && $0.duration == nil : $0.id == runID }),
          let index = runs[i].entries.lastIndex(where: { $0.id == id }),
          runs[i].entries[index].duration == nil else { return }
    var entry = runs[i].entries[index]
    let duration = entry.started.duration(to: .now)
    entry.duration = duration
    entry.response = response
    entry.received = received
    entry.tokens = tokens
    entry.exchange = exchange
    if let input = tokens?.input, let output = tokens?.output {
      runs[i].inputTokens += input
      runs[i].outputTokens += output
      runs[i].measuredCalls += 1
    }
    entry.failed = failed
    retainedBytes += entry.bytes - runs[i].entries[index].bytes
    runs[i].entries[index] = entry
    if entry.model != nil && runID == nil { runs[i].modelTime += duration }
    trim()
  }

  private func removeOldest() {
    for entry in runs.removeFirst().entries { retainedBytes -= entry.bytes }
  }

  private func trim() {
    let limit = 16 * 1024 * 1024
    // Evict whole older turns, never part of a turn or an outstanding background request.
    while retainedBytes > limit && runs.count > 1 && runs[0].entries.allSatisfy({ $0.duration != nil }) {
      removeOldest()
    }
  }
}

private func seconds(_ duration: Duration) -> String {
  let parts = duration.components
  let value = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
  return value.formatted(.number.precision(.fractionLength(2))) + " s"
}

struct KnowledgeCommunicationPanel: View {
  @ObservedObject var log: KnowledgeCommunication
  let height: CGFloat
  @State private var expanded = false
  @State private var modelOnly = false
  @State private var detail: UUID?
  @State private var copied: UUID?
  @State private var archive: CommunicationArchive?
  @State private var exporting = false
  @State private var exportError: String?

  var body: some View {
    VStack(spacing: 0) {
      HStack {
        Button {
          expanded.toggle()
        } label: {
          HStack {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
            Label(ke("Communication"), systemImage: "arrow.left.arrow.right")
              .fontWeight(.medium)
            Spacer(minLength: 4)
            if let run = log.runs.last {
              summary(run)
            }
          }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        if expanded {
          Button { modelOnly.toggle() } label: {
            Image(systemName: modelOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
          }
          .help(ke("Model calls only"))
          .accessibilityLabel(ke("Model calls only"))
          .accessibilityAddTraits(modelOnly ? .isSelected : [])
        }
        if !log.runs.isEmpty {
          Button { log.clear() } label: { Image(systemName: "trash") }
            .disabled(log.runs.last?.duration == nil)
            .help(ke("Clear communication log"))
            .accessibilityLabel(ke("Clear communication log"))
        }
      }
      .padding(.horizontal, 12).frame(minHeight: 38)
      if expanded {
        Divider()
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
            if log.runs.isEmpty { Text(ke("No requests yet")).foregroundStyle(.secondary).padding() }
            ForEach(log.runs.reversed()) { run in
              Section {
                ForEach(run.visibleEntries.reversed().filter { !modelOnly || $0.model != nil }) { entry in row(entry) }
                if run.omitted > 0 {
                  Text(ke("Older entries omitted")).foregroundStyle(.secondary).padding(8)
                }
              } header: {
                VStack(alignment: .leading, spacing: 2) {
                  HStack {
                    Text(verbatim: run.prompt).lineLimit(1).fontWeight(.medium)
                    Spacer()
                    if run.id != log.runs.last?.id { summary(run) }
                    exportActions(run)
                  }
                  if run.measuredCalls > 0 {
                    Text(verbatim: "Tokens  ↑ \(run.inputTokens)  ↓ \(run.outputTokens)  ·  Σ \(run.inputTokens + run.outputTokens)  (\(run.measuredCalls)/\(run.calls) LLM)")
                      .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                  }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.regularMaterial)
              }
            }
          }
        }.frame(height: height)
      }
    }
    .font(.callout)
    .fileExporter(isPresented: $exporting, item: archive, contentTypes: [.zip],
                  defaultFilename: "BorgVR-\(archive?.run.id.uuidString.prefix(8) ?? "")") { result in
      archive = nil
      if case .failure(let error) = result { exportError = error.localizedDescription }
    } onCancellation: {
      archive = nil
    }
    .alert(ke("Export failed"), isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
      Button(ke("Done")) { exportError = nil }
    } message: { Text(verbatim: exportError ?? "") }
    .task(id: copied) {
      guard copied != nil else { return }
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      copied = nil
    }
    .sheet(isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
      if let detail { CommunicationDetail(log: log, id: detail) }
    }
  }

  private func exportActions(_ run: KnowledgeCommunication.Run) -> some View {
    HStack(spacing: 8) {
      if run.omitted > 0 {
        Image(systemName: "exclamationmark.triangle")
          .foregroundStyle(.orange).help(ke("Older entries omitted"))
          .accessibilityLabel(ke("Older entries omitted"))
      }
      Button {
        let text = run.transcript()
        #if os(macOS)
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
          exportError = ke("Could not copy to clipboard")
          return
        }
        #else
        UIPasteboard.general.string = text
        #endif
        copied = run.id
      } label: {
        Image(systemName: copied == run.id ? "checkmark" : "doc.on.doc").frame(width: 18)
      }
      .help(ke("Copy request log without images"))
      .accessibilityLabel(ke("Copy request log without images"))
      Button {
        archive = CommunicationArchive(run: run)
        exporting = true
      } label: {
        Image(systemName: "archivebox").frame(width: 18)
      }
      .help(ke("Export request log with images as ZIP"))
      .accessibilityLabel(ke("Export request log with images as ZIP"))
    }
    .disabled(run.duration == nil)
    .fixedSize()
  }

  private func summary(_ run: KnowledgeCommunication.Run) -> some View {
    TimelineView(.periodic(from: .now, by: run.duration == nil ? 0.2 : 3600)) { _ in
      let total = run.duration ?? run.started.duration(to: .now)
      let pending = run.entries.last.flatMap { $0.model != nil && $0.duration == nil ? $0.started.duration(to: .now) : nil }
      let model = run.modelTime + (pending ?? .zero)
      ViewThatFits(in: .horizontal) {
        Text(verbatim: "LLM ×\(run.calls)  \(seconds(model))   ·   \(ke("Other time"))  \(seconds(max(.zero, total - model)))   ·   \(ke("Total time"))  \(seconds(total))")
        Text(verbatim: "LLM ×\(run.calls)  ·  \(seconds(total))")
        Text(verbatim: seconds(total))
      }.monospacedDigit().foregroundStyle(.secondary).font(.caption)
    }
  }

  @ViewBuilder private func row(_ entry: KnowledgeCommunication.Entry) -> some View {
    Button { detail = entry.id } label: {
      HStack(spacing: 8) {
        Text(entry.time, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary).font(.caption)
        Image(systemName: entry.failed ? "exclamationmark.triangle" :
          (entry.model != nil ? "arrow.left.arrow.right" : (entry.duration == .zero ? "info.circle" : "wrench")))
          .foregroundStyle(entry.failed ? Color.red : entry.model == nil ? Color.secondary : Color.teal)
          .frame(width: 18)
        Text(verbatim: entry.title).font(.system(.callout, design: .monospaced)).lineLimit(1)
        Text(verbatim: String(entry.response.prefix(180))).foregroundStyle(.secondary).lineLimit(1)
          .frame(maxWidth: .infinity, alignment: .leading).layoutPriority(-1)
        if !entry.images.isEmpty { Label(String(entry.images.count), systemImage: "photo").font(.caption) }
        if let tokens = entry.tokens {
          ViewThatFits(in: .horizontal) {
            Text(verbatim: "Tokens " + tokens.counts)
            Text(verbatim: tokens.counts)
            EmptyView()
          }.font(.caption).foregroundStyle(.secondary)
        }
        if let duration = entry.duration {
          if duration > .zero { Text(verbatim: seconds(duration)) }
        } else {
          TimelineView(.periodic(from: .now, by: 0.2)) { _ in
            Text(verbatim: seconds(entry.started.duration(to: .now))).foregroundStyle(.teal)
          }
        }
        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
      }
      .monospacedDigit().padding(.horizontal, 12).frame(minHeight: 34).contentShape(Rectangle())
    }.buttonStyle(.plain)
    Divider()
  }
}

private struct CommunicationDetail: View {
  @ObservedObject var log: KnowledgeCommunication
  let id: UUID
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ScrollView {
        if let entry = log.runs.lazy.flatMap(\.entries).first(where: { $0.id == id }) {
          VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: entry.title).font(.headline)
            if let model = entry.model {
              Text(verbatim: "\(model)   ↑ \(entry.sent) B   ↓ \(entry.received) B").foregroundStyle(.secondary)
            }
            if let tokens = entry.tokens {
              Text(verbatim: "Tokens  \(tokens.counts)  ·  \(ke("Context budget")) \(tokens.fallback ? "≈" : "")\(tokens.limit)  ·  \(ke("Response reserve")) \(tokens.reserved)")
                .monospacedDigit()
            }
            if let elapsed = entry.duration, elapsed > .zero { Text(verbatim: seconds(elapsed)) }
            if entry.duration == nil {
              TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                Label(seconds(entry.started.duration(to: .now)), systemImage: "clock").monospacedDigit()
              }
            }
            if !entry.response.isEmpty { block(entry.failed ? "Request failed" : "Response", entry.response) }
            if let trace = entry.exchange?.trace {
              DisclosureGroup("Adapter") { content(trace) }
            }
            ForEach(entry.images, id: \.id) { image in
              if let source = CGImageSourceCreateWithData(image.png as CFData, nil),
                 let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                Text(verbatim: image.id)
                Image(decorative: cg, scale: 1).resizable().scaledToFit().frame(maxHeight: 320)
              }
            }
            if !entry.request.isEmpty { block("Request", entry.request) }
            if !entry.instructions.isEmpty {
              DisclosureGroup(ke("System prompt")) { content(entry.instructions) }
            }
          }.padding()
        } else { Text(ke("Older entries omitted")) }
      }
      .navigationTitle(ke("Communication"))
      .toolbar { ToolbarItem(placement: .confirmationAction) { Button(ke("Done")) { dismiss() } } }
    }
    #if !os(iOS)
    .frame(minWidth: 520, idealWidth: 760, minHeight: 420, idealHeight: 640)
    #endif
  }

  private func block(_ title: String, _ text: String) -> some View {
    Group {
      Divider()
      Text(ke(title)).font(.headline)
      content(text)
    }
  }

  private func content(_ text: String) -> some View {
    Text(verbatim: text).font(.system(.callout, design: .monospaced))
      .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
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
