import Foundation
import Combine
import Speech
import AVFoundation

@MainActor
final class VoiceAgentSpeech: ObservableObject {
  private enum InputState { case idle, starting, recording, awaitingRelease, finalizing }
  @Published private var inputState = InputState.idle
  var isMicrophoneActive: Bool { inputState != .idle }
  var isRecording: Bool { inputState == .recording }
  @Published private(set) var transcript = ""
  var onRecordingStopped: (() -> Void)?
  var onFinal: ((String) -> Void)?
  var onFailure: ((Error) -> Void)?
  private let engine = AVAudioEngine()
  private let synthesizer = AVSpeechSynthesizer()
  private var progressTask: Task<Void, Never>?
  private var lastProgressStart: ContinuousClock.Instant?
  var hasProgressSpeech: Bool { progressTask != nil }
  #if !os(macOS)
  private let audioSession = VoiceAgentAudioSession()
  #endif
  private var request: SFSpeechAudioBufferRecognitionRequest?
  private var recognition: SFSpeechRecognitionTask?
  private var recognizer: SFSpeechRecognizer?
  private var silence: Task<Void, Never>?
  private var finalDeadline: Task<Void, Never>?
  private var recordingDeadline: Task<Void, Never>?
  private var interruption: NSObjectProtocol?
  private var generation = UUID()
  private var hasTap = false
  private var delivered = false

  init() {
    #if !os(macOS)
    interruption = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
      object: nil, queue: .main) { [weak self] _ in
      Task { @MainActor in self?.cancel() }
    }
    #endif
  }

  deinit {
    progressTask?.cancel()
    if let interruption { NotificationCenter.default.removeObserver(interruption) }
    silence?.cancel()
    finalDeadline?.cancel()
    recordingDeadline?.cancel()
    recognition?.cancel()
    engine.stop()
  }

  func start(onDeviceOnly: Bool, pushToTalk: Bool = false) async throws {
    cancel()
    let id = generation
    transcript = ""
    inputState = .starting
    defer {
      if id == generation && inputState == .starting { inputState = .idle }
    }
    let authorization = await withCheckedContinuation { continuation in
      SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
    }
    guard id == generation, !Task.isCancelled else { throw CancellationError() }
    guard authorization == .authorized else { throw VoiceAgentError.permissions }
    #if os(macOS)
    let microphone = await AVCaptureDevice.requestAccess(for: .audio)
    #else
    let microphone = await AVAudioApplication.requestRecordPermission()
    #endif
    guard id == generation, !Task.isCancelled else { throw CancellationError() }
    guard microphone else { throw VoiceAgentError.permissions }
    let language = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en").language.languageCode
    let locales = SFSpeechRecognizer.supportedLocales().filter { $0.language.languageCode == language }
    let locale = locales.first { $0.region == Locale.current.region } ?? locales.sorted { $0.identifier < $1.identifier }.first
    guard let locale, let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
          !onDeviceOnly || recognizer.supportsOnDeviceRecognition else { throw VoiceAgentError.speechUnavailable }
    #if !os(macOS)
    try await audioSession.prepare(.recording)
    guard id == generation else { throw CancellationError() }
    #endif
    let input = engine.inputNode
    let format = input.outputFormat(forBus: 0)
    guard format.sampleRate > 0, format.channelCount > 0 else {
      cancel()
      throw VoiceAgentError.speechUnavailable
    }
    self.recognizer = recognizer
    let request = SFSpeechAudioBufferRecognitionRequest()
    request.shouldReportPartialResults = true
    request.requiresOnDeviceRecognition = onDeviceOnly
    self.request = request
    delivered = false
    input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
    hasTap = true
    do {
      engine.prepare()
      try engine.start()
    } catch {
      cancel()
      throw VoiceAgentError.speechUnavailable
    }
    inputState = .recording
    recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
      let text = result?.bestTranscription.formattedString
      let final = result?.isFinal == true
      let failed = error != nil
      Task { @MainActor [weak self] in
        guard let self, self.generation == id, !self.delivered else { return }
        // Some local recognizers return an empty final result after endAudio().
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.transcript = text }
        if self.inputState == .awaitingRelease { return }
        if final {
          if pushToTalk && self.isRecording {
            // Some recognizers end an utterance before the user releases the key.
            self.stopInput()
            self.inputState = .awaitingRelease
          } else {
            self.deliver()
          }
          return
        }
        if failed {
          if !self.isRecording && !self.transcript.isEmpty { self.deliver(); return }
          self.cancel()
          self.onFailure?(VoiceAgentError.speechUnavailable)
          return
        }
        guard !pushToTalk, self.isRecording else { return }
        self.silence?.cancel()
        self.silence = Task { @MainActor [weak self] in
          do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
          self?.finish()
        }
      }
    }
    recordingDeadline = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(45)) } catch { return }
      guard let self, self.generation == id else { return }
      if pushToTalk {
        self.stopInput()
        self.inputState = .awaitingRelease
      } else {
        self.finish()
      }
    }
  }

  func finish() {
    if inputState == .starting { cancel(); return }
    if inputState == .awaitingRelease { deliver(); return }
    guard isRecording else { return }
    stopInput()
    inputState = .finalizing
    request?.endAudio()
    finalDeadline = Task { @MainActor [weak self] in
      do { try await Task.sleep(for: .seconds(3)) } catch { return }
      self?.deliver()
    }
  }

  func cancel() {
    cancelInput()
    stopSpeaking()
  }

  func cancelInput() {
    generation = UUID()
    delivered = true
    stopInput()
    finalDeadline?.cancel()
    request?.endAudio()
    recognition?.cancel()
    recognition = nil
    recognizer = nil
    request = nil
  }

  static func utterance(_ text: String, language: String, rateMultiplier: Double) -> AVSpeechUtterance {
    let utterance = AVSpeechUtterance(string: VoiceAgentMarkdown(String(text.prefix(8192))).plainText)
    utterance.voice = AVSpeechSynthesisVoice(language: language)
    utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate,
      AVSpeechUtteranceDefaultSpeechRate * Float(VoiceAgentSpeechRate.normalized(rateMultiplier))))
    return utterance
  }

  func speakProgress(_ text: String, language: String, rateMultiplier: Double, minimumInterval: Duration) {
    guard !isMicrophoneActive, !text.isEmpty, !Task.isCancelled, !synthesizer.isSpeaking else { return }
    // Drop intermediate updates rather than queueing stale narration behind the current step.
    if let lastProgressStart, lastProgressStart.duration(to: .now) < minimumInterval { return }
    // Audio setup must not delay dispatching the tool or outlive the current request.
    progressTask?.cancel()
    progressTask = Task { @MainActor [weak self] in
      await self?.speak(text, language: language, rateMultiplier: rateMultiplier, isProgress: true)
    }
  }

  func speak(_ text: String, language: String, rateMultiplier: Double = VoiceAgentSpeechRate.defaultMultiplier,
             isProgress: Bool = false) async {
    guard !isMicrophoneActive, !text.isEmpty, !Task.isCancelled else { return }
    #if !os(macOS)
    do { try await audioSession.prepare(.playback) }
    catch { return }
    #endif
    let utterance = Self.utterance(text, language: language, rateMultiplier: rateMultiplier)
    if isProgress { lastProgressStart = .now }
    synthesizer.speak(utterance)
  }

  func stopSpeaking() {
    progressTask?.cancel()
    progressTask = nil
    synthesizer.stopSpeaking(at: .immediate)
    #if !os(macOS)
    audioSession.end(.playback)
    #endif
  }

  private func deliver() {
    guard !delivered else { return }
    let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    cancel()
    if !text.isEmpty { onFinal?(text) }
  }

  private func stopInput() {
    let wasRecording = isRecording
    silence?.cancel()
    recordingDeadline?.cancel()
    engine.stop()
    if hasTap { engine.inputNode.removeTap(onBus: 0); hasTap = false }
    inputState = .idle
    #if !os(macOS)
    audioSession.end(.recording)
    #endif
    if wasRecording { onRecordingStopped?() }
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
