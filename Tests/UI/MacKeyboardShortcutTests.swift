import AppKit
import SwiftUI

private struct ShortcutTestFailure: Error { let message: String }

@main
private enum MacKeyboardShortcutTests {
  static func main() throws {
    func check(_ condition: Bool, _ message: String) throws {
      if !condition { throw ShortcutTestFailure(message: message) }
    }
    func shortcut(_ characters: String, code: UInt16,
                  flags: NSEvent.ModifierFlags = []) -> MacRenderShortcut? {
      let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
        timestamp: 0, windowNumber: 0, context: nil, characters: characters,
        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
      return MacRenderShortcut(event: event)
    }
    let all = MacRenderShortcut.allCases
    let equivalents = all.map { "\($0.keyEquivalent.character):\($0.modifiers.rawValue)" }
    try check(Set(equivalents).count == all.count, "Render shortcuts must not conflict")

    // Hardware codes and shifted characters differ from the unmodified menu key.
    let numberCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]
    let special: [Character: UInt16] = [
      KeyEquivalent.tab.character: 48, KeyEquivalent.leftArrow.character: 123,
      KeyEquivalent.rightArrow.character: 124, KeyEquivalent.downArrow.character: 125,
      KeyEquivalent.upArrow.character: 126
    ]
    for action in all {
      let key = action.keyEquivalent
      let index = Array("1234567890").firstIndex(of: key.character)
      let code = special[key.character] ?? index.map { numberCodes[$0] } ?? 0
      let shifted = action.modifiers.contains(.shift)
      let flags: NSEvent.ModifierFlags = shifted ? .shift : []
      var inputs = [String(key.character)]
      if shifted, let index {
        inputs = [Array("!@#$%^&*()"), Array("!\"\u{a7}$%&/()=")].map { String($0[index]) }
      }
      for input in inputs {
        try check(shortcut(input, code: code, flags: flags) == action,
                  "Menu and key handling disagree for \(action)")
        for modifier: NSEvent.ModifierFlags in [.command, .control, .option] {
          try check(shortcut(input, code: code, flags: flags.union(modifier)) == nil,
                    "Modified system shortcut triggered \(action)")
        }
      }
    }
    print("Mac keyboard shortcut tests passed")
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
