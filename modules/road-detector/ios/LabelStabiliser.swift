import CoreGraphics
import Foundation

/// Keeps each object's box and label steady across frames, so boxes do not flicker between
/// pothole / manhole / other, blink on and off, or jump around while riding.
///
/// Port of `ml/tools/label_stabiliser.py` (v2, 2026-12-06), same settings. Measured on a laptop on the
/// 29 Nov ride (IMG_0704): label changes 92 → 0, box blinks 202 → 36, box jitter 0.155 → 0.047.
///
/// 1. Each detection is matched to the object it continues (by overlap with where that object should be now,
///    or by centre distance for small, fast objects); the class is ignored when matching.
/// 2. A new object is tentative; after `confirmHits` matches it is confirmed and only then drawn.
/// 3. On confirmation the label is locked to the confidence-weighted vote winner while it stays in view.
/// 4. A well-established object the model misses for a moment is drawn at its predicted place for up to
///    `coastS` seconds, unless it is leaving the frame; it is forgotten after `maxGapS`.
/// 5. The box glides (alpha-beta filter on the centre, smoothed size); the confidence is smoothed.
///
/// Boxes are in frame fractions (0...1), as `Detector` returns them. Not thread-safe: use from one queue.
final class LabelStabiliser {
  private struct Track {
    let id: Int
    var cx: CGFloat
    var cy: CGFloat
    var w: CGFloat
    var h: CGFloat
    var vx: CGFloat = 0
    var vy: CGFloat = 0
    var last: Double
    var hits: Int = 1
    var confirmed: Bool = false
    var votes: [Int: Float]
    var label: Int = -1
    var conf: Float
    var best: Float

    func predicted(_ t: Double) -> CGRect {
      let dt = CGFloat(t - last)
      let x = cx + vx * dt, y = cy + vy * dt
      return CGRect(x: x - w / 2, y: y - h / 2, width: w, height: h)
    }

    var rect: CGRect { CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h) }
  }

  // Same values as the Python version.
  var linkIoU: CGFloat = 0.1
  var widenBy: CGFloat = 0.15
  var distGate: CGFloat = 1.5
  var confirmHits = 3
  var coastMinHits = 4
  var coastS = 0.25
  var maxGapS = 1.0
  var voteDecay: Float = 0.9
  var boxAlpha: CGFloat = 0.5
  var velBeta: CGFloat = 0.3
  var maxSpeed: CGFloat = 8       // box sizes per second
  var confSmooth: Float = 0.8
  var showFloor: Float = 0.8

  private var tracks: [Track] = []
  private var nextId = 1

  func reset() {
    tracks.removeAll()
    nextId = 1
  }

  /// One checked frame at time `t` (seconds). Returns the steady boxes to draw now.
  func update(_ dets: [Detection], time t: Double) -> [Detection] {
    tracks.removeAll { t - $0.last > maxGapS }

    var pairs: [(score: CGFloat, ti: Int, di: Int)] = []
    for (ti, k) in tracks.enumerated() {
      let p = k.predicted(t)
      for (di, d) in dets.enumerated() {
        let s = score(p, d.rect)
        if s > 0 { pairs.append((score: s, ti: ti, di: di)) }
      }
    }
    pairs.sort { $0.score > $1.score }
    var usedT = Set<Int>()
    var usedD = Set<Int>()
    for p in pairs where !usedT.contains(p.ti) && !usedD.contains(p.di) {
      usedT.insert(p.ti)
      usedD.insert(p.di)
      match(&tracks[p.ti], dets[p.di], t)
    }
    for (di, d) in dets.enumerated() where !usedD.contains(di) {
      var k = Track(id: nextId, cx: d.rect.midX, cy: d.rect.midY, w: d.rect.width, h: d.rect.height,
                    last: t, votes: [d.cls: d.conf], conf: d.conf, best: d.conf)
      nextId += 1
      if confirmHits <= 1 {
        k.confirmed = true
        k.label = d.cls
      }
      tracks.append(k)
    }

    var shown: [Detection] = []
    for k in tracks where k.confirmed {
      if k.last == t {
        shown.append(Detection(cls: k.label, conf: k.conf, rect: k.rect))
      } else if t - k.last <= coastS && k.hits >= coastMinHits {
        let b = k.predicted(t)
        if inside(b) { shown.append(Detection(cls: k.label, conf: k.conf, rect: b)) }
      }
    }
    return shown
  }

  private func match(_ k: inout Track, _ d: Detection, _ t: Double) {
    let dt = CGFloat(max(t - k.last, 0.001))
    let p = k.predicted(t)
    let rx = d.rect.midX - p.midX, ry = d.rect.midY - p.midY
    let rw = d.rect.width - p.width, rh = d.rect.height - p.height
    let a: CGFloat = k.confirmed ? boxAlpha : 0.85
    k.cx = p.midX + a * rx
    k.cy = p.midY + a * ry
    k.w = max(p.width + a * rw, 0.0001)
    k.h = max(p.height + a * rh, 0.0001)
    let cap = maxSpeed * max(k.w, k.h)
    k.vx = max(-cap, min(cap, k.vx + velBeta * rx / dt))
    k.vy = max(-cap, min(cap, k.vy + velBeta * ry / dt))
    k.last = t
    k.hits += 1

    let decay = voteDecay
    k.votes = k.votes.mapValues { $0 * decay }
    k.votes[d.cls, default: 0] += d.conf
    k.best = max(k.best, d.conf)
    k.conf = max(confSmooth * k.conf + (1 - confSmooth) * d.conf, showFloor * k.best)
    if !k.confirmed && k.hits >= confirmHits {
      k.confirmed = true
      k.label = k.votes.max { $0.value < $1.value }?.key ?? d.cls
    }
  }

  /// > 0 means the detection `b` may continue the object predicted at `p`. Overlap first; small, fast objects
  /// that jump more than their own size between frames fall back to centre distance.
  private func score(_ p: CGRect, _ b: CGRect) -> CGFloat {
    let v = iou(p.insetBy(dx: -widenBy * p.width, dy: -widenBy * p.height), b)
    if v >= linkIoU { return 1 + v }
    let size = max(p.width, p.height, b.width, b.height, 0.000001)
    let dist = hypot(p.midX - b.midX, p.midY - b.midY) / size
    let areaP = p.width * p.height, areaB = b.width * b.height
    let ratio = max(areaP, areaB) / max(min(areaP, areaB), 1e-9)
    if dist <= distGate && ratio <= 4 { return 1 - dist / distGate }
    return 0
  }

  /// True if at least 70 % of the box is inside the frame.
  private func inside(_ b: CGRect) -> Bool {
    let i = b.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    if i.isNull || i.isEmpty { return false }
    return (i.width * i.height) / max(b.width * b.height, 1e-9) >= 0.7
  }

  private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    if i.isNull || i.isEmpty { return 0 }
    let inter = i.width * i.height
    let u = a.width * a.height + b.width * b.height - inter
    return u > 0 ? inter / u : 0
  }
}
