import Foundation
import simd

/// Evaluated only on local, world-space hand poses, never on SharePlay previews.
struct VisionSpeechGesture {
  enum Event: Sendable { case begin, send, cancel }
  typealias Handler = @MainActor @Sendable (Event) -> Void

  private var side: VisionHandPose.Side?
  private var since = 0.0
  private var lastHeld = 0.0
  private var opened: TimeInterval?
  private var recording = false

  mutating func reset() -> Event? {
    defer { self = Self() }
    return recording ? .cancel : nil
  }

  mutating func update(_ hands: [VisionHandPose], at time: TimeInterval) -> Event? {
    if side != nil && (time < lastHeld || time - lastHeld > (recording ? 0.65 : 0.15)) {
      return reset()
    }
    guard let side else {
      if let hand = hands.first(where: { pose($0) == .thumbsUp }) {
        self.side = hand.side
        since = time
        lastHeld = time
      }
      return nil
    }
    let current = hands.first(where: { $0.side == side }).map(pose) ?? .other
    if current == .thumbsUp {
      lastHeld = time
      opened = nil
      if !recording && time - since >= 0.3 {
        recording = true
        return .begin
      }
    } else if !recording {
      return reset()
    } else if current == .open {
      // An explicit release submits early; tracking loss is not a release.
      if let opened {
        if time - opened >= 0.08 {
          self = Self()
          return .send
        }
      } else {
        opened = time
      }
    } else {
      opened = nil
    }
    return nil
  }

  private enum Pose { case thumbsUp, open, other }

  private func pose(_ hand: VisionHandPose) -> Pose {
    let width = distance(hand.index.knuckle, hand.little.knuckle)
    guard (0.025...0.13).contains(width), hand.thumb.isValid else { return .other }
    var bent = 0
    var straight = 0
    for finger in [hand.index, hand.middle, hand.ring, hand.little] {
      guard finger.isValid else { return .other }
      let length = distance(finger.knuckle, finger.proximal) +
        distance(finger.proximal, finger.distal) + distance(finger.distal, finger.tip)
      let extensionRatio = distance(finger.knuckle, finger.tip) / length
      if extensionRatio < (recording ? 0.85 : 0.78) { bent += 1 }
      if extensionRatio > 0.92 && distance(hand.wrist, finger.tip) > distance(hand.wrist, finger.knuckle) {
        straight += 1
      }
    }
    if straight >= 3 { return .open }

    // Require a raised thumb distinct from a tucked thumb or an index pinch.
    let thumb = hand.thumb.tip - hand.thumb.proximal
    guard bent >= 3, straight == 0,
          thumb.y > (recording ? 0.40 : 0.65) * length(thumb),
          hand.thumb.tip.y - hand.index.knuckle.y > width * (recording ? 0.2 : 0.35),
          distance(hand.thumb.tip, hand.index.tip) > 0.6 * width else { return .other }
    return .thumbsUp
  }
}

/*
 MIT License

 Copyright (c) 2026 Computer Graphics and Visualization Group, University of
  Duisburg-Essen

 Permission is hereby granted, free of charge, to any person obtaining a copy
 of this software and associated documentation files (the "Software"), to deal
 in the Software without restriction, including without limitation the rights
 to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 copies of the Software, and to permit persons to whom the Software is
 furnished to do so, subject to the following conditions:

 The above copyright notice and this permission notice shall be included in all
 copies or substantial portions of the Software.

 THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 SOFTWARE.
 */
