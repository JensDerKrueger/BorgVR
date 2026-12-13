import SwiftUI

struct ScriptLogView: View {
  @EnvironmentObject private var scriptRunner: BorgVRScriptRunner

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 10) {
        Image(systemName: scriptRunner.isRunning ? "play.circle.fill" : "checkmark.circle")
          .foregroundStyle(scriptRunner.isRunning ? .blue : .secondary)
        VStack(alignment: .leading, spacing: 2) {
          Text(scriptRunner.scriptURL?.lastPathComponent ?? String(localized: "Script Log"))
            .font(.headline)
            .lineLimit(1)
          Text(scriptRunner.statusText)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button {
          scriptRunner.clearScriptExecutionLog()
        } label: {
          Label("Clear Script Log", systemImage: "trash")
        }
        .labelStyle(.iconOnly)
        .help("Clear Script Log")

        Button {
          scriptRunner.stopScript()
        } label: {
          Label("Stop Script", systemImage: "stop.fill")
        }
        .labelStyle(.iconOnly)
        .help(MacKeyboardShortcut.help("Stop Script", shortcut: .stopScript))
        .disabled(!scriptRunner.isRunning)
      }
      .padding(12)

      Divider()

      ScrollViewReader { proxy in
        ScrollView {
          Text(
            scriptRunner.scriptLogText.isEmpty
              ? String(localized: "No script output yet.")
              : scriptRunner.scriptLogText
          )
          .font(.system(.body, design: .monospaced))
          .foregroundStyle(scriptRunner.scriptLogText.isEmpty ? .secondary : .primary)
          .textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .topLeading)
          .padding(12)

          Color.clear
            .frame(height: 1)
            .id("script-log-bottom")
        }
        .onChange(of: scriptRunner.scriptLogText) { _, _ in
          proxy.scrollTo("script-log-bottom", anchor: .bottom)
        }
      }

      if let progress = scriptRunner.scriptProgressValue {
        Divider()
        HStack(spacing: 12) {
          Text(scriptRunner.scriptProgressText)
            .lineLimit(1)
          ProgressView(value: progress)
            .frame(maxWidth: .infinity)
          Text(progress, format: .percent.precision(.fractionLength(0)))
            .monospacedDigit()
            .frame(width: 44, alignment: .trailing)
        }
        .font(.caption)
        .padding(12)
      }
    }
    .frame(minWidth: 620, minHeight: 360)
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
