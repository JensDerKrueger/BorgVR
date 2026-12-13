import AppKit
import SwiftUI

struct MacKeyboardShortcut {
  let key: KeyEquivalent
  let modifiers: EventModifiers
  let displayName: String

  init(_ key: Character, modifiers: EventModifiers = [], displayName: String) {
    self.key = KeyEquivalent(key)
    self.modifiers = modifiers
    self.displayName = displayName
  }

  static let openDataset = MacKeyboardShortcut("o", modifiers: .command, displayName: "⌘O")
  static let importExport = MacKeyboardShortcut("o", modifiers: [.command, .shift], displayName: "⇧⌘O")
  static let saveDatasetState = MacKeyboardShortcut("s", modifiers: .command, displayName: "⌘S")
  static let restoreDatasetState = MacKeyboardShortcut("r", modifiers: .command, displayName: "⌘R")
  static let datasetInfo = MacKeyboardShortcut("i", modifiers: .command, displayName: "⌘I")
  static let closeDataset = MacKeyboardShortcut("w", modifiers: [.command, .shift], displayName: "⇧⌘W")
  static let startRecording = MacKeyboardShortcut("r", modifiers: [.command, .option], displayName: "⌥⌘R")
  static let stopRecording = MacKeyboardShortcut("s", modifiers: [.command, .option], displayName: "⌥⌘S")
  static let runScript = MacKeyboardShortcut("r", modifiers: [.command, .shift], displayName: "⇧⌘R")
  static let stopScript = MacKeyboardShortcut(".", modifiers: .command, displayName: "⌘.")
  static let startSharePlay = MacKeyboardShortcut("p", modifiers: [.command, .shift], displayName: "⇧⌘P")
  static let synchronizeView = MacKeyboardShortcut("v", modifiers: [.command, .option], displayName: "⌥⌘V")
  static let copyWebGPULink = MacKeyboardShortcut("c", modifiers: [.command, .option], displayName: "⌥⌘C")

  static func help(_ title: String, shortcut: MacKeyboardShortcut) -> String {
    "\(String(localized: String.LocalizationValue(title))) (\(shortcut.displayName))"
  }
}

enum MacCommand: Equatable {
  case render(MacRenderShortcut)
  case closeDataset
  case saveDatasetState
  case restoreDatasetState
  case startRecording
  case stopRecording
}

struct MacCommandRequest: Equatable {
  let id = UUID()
  let command: MacCommand
}

enum MacRenderShortcut: String, CaseIterable {
  case model = "1"
  case clipping = "2"
  case transferInteraction = "3"
  case drawing = "4"
  case placement = "5"
  case measurement = "6"
  case volumeEditing = "7"
  case erase = "k"
  case restore = "u"
  case smallerBrush = "["
  case largerBrush = "]"
  case transferFunctionRendering = "shift+1"
  case lightingRendering = "shift+2"
  case isoRendering = "shift+3"
  case transfer2DRendering = "shift+4"
  case lighting2DRendering = "shift+5"
  case screenshot = "s"
  case extractIsosurface = "x"
  case reset = "r"
  case bricks = "b"
  case synchronizeView = "v"
  case editor = "e"
  case lighting = "l"
  case objects = "o"
  case measurements = "m"
  case brush = "t"
  case performance = "p"
  case log = "g"
  case datasetInfo = "i"
  case docking = "d"
  case toggleControls = "tab"
  case translateLeft = "left"
  case translateRight = "right"
  case translateUp = "up"
  case translateDown = "down"

  var displayName: String {
    switch self {
      case .transferFunctionRendering: "⇧1"
      case .lightingRendering: "⇧2"
      case .isoRendering: "⇧3"
      case .transfer2DRendering: "⇧4"
      case .lighting2DRendering: "⇧5"
      case .toggleControls: "Tab"
      case .translateLeft: "\u{2190}"
      case .translateRight: "\u{2192}"
      case .translateUp: "\u{2191}"
      case .translateDown: "\u{2193}"
      default: rawValue.uppercased()
    }
  }

  var modifiers: EventModifiers {
    switch self {
      case .transferFunctionRendering, .lightingRendering, .isoRendering, .transfer2DRendering, .lighting2DRendering: .shift
      default: []
    }
  }

  var keyEquivalent: KeyEquivalent {
    switch self {
      case .transferFunctionRendering: "1"
      case .lightingRendering: "2"
      case .isoRendering: "3"
      case .transfer2DRendering: "4"
      case .lighting2DRendering: "5"
      case .toggleControls: .tab
      case .translateLeft: .leftArrow
      case .translateRight: .rightArrow
      case .translateUp: .upArrow
      case .translateDown: .downArrow
      default: KeyEquivalent(Character(rawValue))
    }
  }

  static func help(_ title: String, shortcut: MacRenderShortcut) -> String {
    "\(String(localized: String.LocalizationValue(title))) (\(shortcut.displayName))"
  }

  init?(event: NSEvent) {
    let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    let disallowedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
    guard modifiers.intersection(disallowedModifiers).isEmpty else { return nil }

    switch event.keyCode {
      case 123...126:
        guard !modifiers.contains(.shift) else { return nil }
        switch event.keyCode {
          case 123: self = .translateLeft
          case 124: self = .translateRight
          case 125: self = .translateDown
          default: self = .translateUp
        }
        return
      default: break
    }

    if event.keyCode == 48 {
      self = .toggleControls
      return
    }
    if modifiers.contains(.shift) {
      // Ignoring modifiers still preserves Shift, e.g. "!" on Shift+1.
      switch event.characters(byApplyingModifiers: []) {
        case "1": self = .transferFunctionRendering; return
        case "2": self = .lightingRendering; return
        case "3": self = .isoRendering; return
        case "4": self = .transfer2DRendering; return
        case "5": self = .lighting2DRendering; return
        default: break
      }
    }
    guard let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
    self.init(rawValue: key)
  }
}

extension View {
  func macKeyboardShortcut(_ shortcut: MacKeyboardShortcut) -> some View {
    keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
  }

  func macRenderShortcut(_ shortcut: MacRenderShortcut) -> some View {
    keyboardShortcut(shortcut.keyEquivalent, modifiers: shortcut.modifiers)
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
