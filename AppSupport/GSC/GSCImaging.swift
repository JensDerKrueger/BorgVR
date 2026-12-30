import Foundation

// Images stay in the host's native representation. GSC variables only hold
// handles, so copying a reference never reads back or encodes a GPU texture.
@MainActor
final class GSCImaging<Frame> {
  private var frames: [String: Frame] = [:]
  private var serial = 0

  func clear() { frames.removeAll() }
  func frame(_ handle: String) -> Frame? { frames[handle] }

  func register(in interpreter: CommandInterpreter,
                smoothstep: @escaping @MainActor (Int, GSCRamp, String) async throws -> Void,
                capture: @escaping @MainActor (Int, Frame?) async throws -> Frame,
                captureWithBackground: (@MainActor (Int) async throws -> Frame)? = nil,
                difference: @escaping @MainActor (Frame, Frame) async throws -> Double,
                progress: @escaping @MainActor (Int, Int) -> Void) {
    for signature: [ArgType] in [[.int, .double, .double], [.int, .double, .double, .string]] {
      interpreter.registerCommand("smoothstep", signature) { [weak interpreter] args in
        guard let interpreter, case .int(let channel) = args[0], case .double(let low) = args[1],
              case .double(let width) = args[2], let ramp = GSCRamp(.smoothstep, low: low, high: low + width)
        else { return .invalidArguments }
        var palette = "grayscale"
        if args.count == 4, case .string(let name) = args[3] { palette = name }
        guard ["grayscale", "rainbow"].contains(palette) else { return .invalidArguments }
        return interpreter.suspend {
          try await smoothstep(channel, ramp, palette)
          return ""
        }
      }
    }
    // Match the alpha flag before the legacy string handle. Agent assets only get transparent captures.
    var signatures: [[ArgType]] = [[.int]]
    if captureWithBackground != nil { signatures += [[.int, .bool], [.int, .bool, .string]] }
    signatures.append([.int, .string])
    for signature in signatures {
      interpreter.registerValueCommand("capture", signature) { [weak self, weak interpreter] args in
        guard let self, let interpreter, case .int(let width) = args[0], (1...1024).contains(width)
        else { return .status(.invalidArguments) }
        let alpha: Bool = if args.count > 1, case .bool(let value) = args[1] { value } else { true }
        var reference: Frame?
        if case .string(let id) = args.last {
          guard let previous = self.frames[id] else { return .status(.invalidArguments) }
          reference = previous
        }
        self.frames = self.frames.filter { interpreter.references($0.key) }
        guard self.frames.count < 32 else { return .status(.callbackError) }
        return .status(interpreter.suspend {
          let frame: Frame
          if !alpha, let captureWithBackground {
            frame = try await captureWithBackground(width)
          } else {
            frame = try await capture(width, reference)
          }
          try Task.checkCancellation()
          self.serial += 1
          let handle = "frame:\(self.serial)"
          self.frames[handle] = frame
          return handle
        })
      }
    }
    interpreter.registerValueCommand("difference", [.string, .string]) { [weak self, weak interpreter] args in
      guard let interpreter, case .string(let a) = args[0], case .string(let b) = args[1],
            let before = self?.frames[a], let after = self?.frames[b] else { return .status(.invalidArguments) }
      return .status(interpreter.suspend { String(try await difference(before, after)) })
    }
    interpreter.registerCommand("progress", [.int, .int]) { args in
      guard case .int(let index) = args[0], case .int(let total) = args[1], total > 0, (0...total).contains(index)
      else { return .invalidArguments }
      progress(index, total)
      return .success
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
