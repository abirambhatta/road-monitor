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
///
/// Changes on 2026-12-09 after frames of a real ride showed boxes trailing above approaching potholes, two boxes
/// on one pothole, boxes left on empty road, and "manhole" boxes on the scooter's own front panel (these differ
/// from the Python version, which was not changed):
/// - a box matched in this frame is drawn where the model saw it (the raw box); smoothing is only used to
///   predict where an object will be next (for matching and for short gaps);
/// - matching also accepts a box that contains the predicted centre (area ratio up to 8), so a pothole that
///   grows fast near the camera keeps one track;
/// - a predicted (coasting) box is drawn for at most `coastS` = 0.15 s, not when it is about to leave past the
///   vehicle's edge, and not when it overlaps a box seen in this frame;
/// - thin boxes stuck to the vehicle's edge of the frame (`vehicleStrip`, `vehicleMaxHeight`) are ignored:
///   that is the vehicle's own body (bonnet / fairing).
/// - once a confirmed object's box reaches `exitAt` towards the vehicle's edge while moving that way, it is no
///   longer drawn (72% of the remaining blinks were half-visible objects passing under the vehicle; replay:
///   blinks 58 → 23, duplicates 4 → 1, boxes with no model box under them 138 → 117, at conf ≥ 0.10);
/// Checked by replaying laptop-model detections of every frame of ride video CXSO7485 (3,968 frames) through the
/// old and new rules (`ml/tools/box_check/`): two boxes on one object 28 → 4, drawn boxes with no model box under
/// them 472 → 200, distance from the model's box (90th percentile) 0.42 → 0 box heights; cost: visible blinks
/// 39 → 58. Settings were not tuned further on this one video.
///
/// Pothole records (added 2026-12-09, not in the Python version; they do not change the boxes drawn):
/// for each confirmed object that is not a patch, the closest clear view is kept (the largest raw box that does
/// not touch the frame edge). When the object is forgotten, or on `flushPotholes()`, it is handed out once as
/// a `Finished` record. `lastTrackIds` gives the object id of each detection in the last update, and
/// `lastNewBest` the object ids whose closest view improved in that frame (so the caller can measure
/// its size there). The photo is chosen separately from `lastPotholeViews` (since 2026-12-22): the closest view is
/// often blurred or cut off, which is bad for a photo but still the best place to measure from.
final class LabelStabiliser {
  /// One pothole, handed out once when it leaves view (or when the ride stops).
  struct Finished {
    let id: Int
    let label: Int
    let firstT: Double
    let lastT: Double
    let hits: Int
    let bestT: Double
    let bestRect: CGRect
    let bestConf: Float
    /// False when every view of it touched the frame edge (box and photo are cut off).
    let viewClear: Bool
  }

  private struct Track {
    let id: Int
    var cx: CGFloat
    var cy: CGFloat
    var w: CGFloat
    var h: CGFloat
    var vx: CGFloat = 0
    var vy: CGFloat = 0
    var last: Double
    var raw: CGRect = .zero       // the model's box in the last matched frame
    var exited = false            // reached the vehicle's edge while moving that way: no longer drawn
    var hits: Int = 1
    var confirmed: Bool = false
    var votes: [Int: Float]
    var label: Int = -1
    var conf: Float
    var best: Float
    var firstT: Double = 0
    var viewT: Double = -1        // time of the closest clear view so far (-1 = none yet)
    var viewRect: CGRect = .zero
    var viewConf: Float = 0
    var viewClear = false
    var photoArea: CGFloat = 0    // box area when the last photo was asked for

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
  var coastS = 0.15
  var maxGapS = 1.0
  var voteDecay: Float = 0.9
  var boxAlpha: CGFloat = 0.7
  var velBeta: CGFloat = 0.3
  var maxSpeed: CGFloat = 8       // box sizes per second
  var confSmooth: Float = 0.8
  var showFloor: Float = 0.8

  /// Where the vehicle's own body is in the frame: the bottom edge, or the top when the phone is mounted the
  /// other way up (frames are stored as the sensor delivers them). Set by the caller before `update`.
  var vehicleAtTop = false
  /// A box within this fraction of the vehicle's edge and at most `vehicleMaxHeight` tall is the vehicle itself.
  var vehicleStrip: CGFloat = 0.03
  var vehicleMaxHeight: CGFloat = 0.16
  /// Area ratio allowed between the predicted box and a detection when matching by distance (the containment
  /// rule allows twice this).
  var maxGrowth: CGFloat = 4
  /// A coasting box whose vehicle-side edge is past this point (frame fraction) is passing under the vehicle.
  var leaveAt: CGFloat = 0.95
  /// A confirmed object whose box reaches this far towards the vehicle's edge while moving that way is passing
  /// under the vehicle: it is no longer drawn, even if the model sees it again (it flickers on half-visible
  /// objects). Its pothole record is unaffected.
  var exitAt: CGFloat = 0.97

  /// Class id of a pothole.
  var potholeClass = 0
  /// Classes that get a record: all but patches (3), which are only tracked so they are not mistaken for potholes.
  var recordClasses: Set<Int> = [0, 1, 2, 4]
  /// Sure enough to count: matched in this many frames and this confident in its closest view. The same limits as
  /// isUnsure in src/domain/priority.ts and RideStore.unsure. On the rides of 23 December (101 records sorted by
  /// eye, not ground truth) this keeps 19 of 29 real potholes and 12 of 41 wrong ones; the rest go to "to check".
  static let sureHits = 8
  static let sureConf: Float = 0.4
  /// A view whose box comes this close (frame fraction) to an edge is cut off; a clear view always wins over it.
  var edgeMargin: CGFloat = 0.01
  /// A new photo is asked for only when the kept view is this much larger than the last photo (or newly clear).
  var photoGrowth: CGFloat = 1.15

  private var tracks: [Track] = []
  private var nextId = 1
  private(set) var lastTrackIds: [Int] = []
  private(set) var lastNewBest: [(id: Int, cls: Int, rect: CGRect, conf: Float)] = []
  /// Every confirmed pothole the model saw in the last update, for choosing its photo.
  private(set) var lastPotholeViews: [(id: Int, rect: CGRect, conf: Float)] = []
  /// Potholes the app is sure about this ride (each counted once); the same number History shows afterwards.
  var potholeCount: Int {
    surePotholes + tracks.filter { $0.confirmed && $0.label == potholeClass && isSure($0) }.count
  }
  private var surePotholes = 0   // those that already left view
  private var finished: [Finished] = []

  private func isSure(_ k: Track) -> Bool {
    k.hits >= Self.sureHits && k.viewT >= 0 && k.viewConf >= Self.sureConf
  }

  func reset() {
    tracks.removeAll()
    nextId = 1
    lastTrackIds = []
    lastNewBest = []
    lastPotholeViews = []
    surePotholes = 0
    finished = []
  }

  /// Objects that left view since the last call.
  func takeFinished() -> [Finished] {
    let f = finished
    finished = []
    return f
  }

  /// End of the ride: every object still being tracked, plus any not yet taken.
  func flushPotholes() -> [Finished] {
    for k in tracks { finish(k) }
    tracks.removeAll()
    return takeFinished()
  }

  private func finish(_ k: Track) {
    guard k.confirmed, recordClasses.contains(k.label), k.viewT >= 0 else { return }
    if k.label == potholeClass && isSure(k) { surePotholes += 1 }
    finished.append(Finished(id: k.id, label: k.label, firstT: k.firstT, lastT: k.last, hits: k.hits,
                             bestT: k.viewT, bestRect: k.viewRect, bestConf: k.viewConf, viewClear: k.viewClear))
  }

  /// One checked frame at time `t` (seconds). Returns the steady boxes to draw now.
  func update(_ input: [Detection], time t: Double) -> [Detection] {
    for k in tracks where t - k.last > maxGapS { finish(k) }
    tracks.removeAll { t - $0.last > maxGapS }
    var ids = Array(repeating: 0, count: input.count)
    lastNewBest = []
    lastPotholeViews = []
    // Ignore the vehicle's own body; `index` maps back to the caller's list for `lastTrackIds`.
    let index = input.indices.filter { !isVehicle(input[$0].rect) }
    let dets = index.map { input[$0] }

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
      ids[index[p.di]] = tracks[p.ti].id
      keepView(&tracks[p.ti], dets[p.di], t)
    }
    for (di, d) in dets.enumerated() where !usedD.contains(di) {
      var k = Track(id: nextId, cx: d.rect.midX, cy: d.rect.midY, w: d.rect.width, h: d.rect.height,
                    last: t, votes: [d.cls: d.conf], conf: d.conf, best: d.conf)
      k.firstT = t
      k.raw = d.rect
      ids[index[di]] = nextId
      nextId += 1
      if confirmHits <= 1 {
        k.confirmed = true
        k.label = d.cls
      }
      if k.confirmed { keepView(&k, d, t) }
      tracks.append(k)
    }
    lastTrackIds = ids

    for i in tracks.indices where tracks[i].confirmed && tracks[i].last == t && !tracks[i].exited {
      let k = tracks[i]
      if vehicleAtTop ? (k.raw.minY <= 1 - exitAt && k.vy < 0) : (k.raw.maxY >= exitAt && k.vy > 0) {
        tracks[i].exited = true
      }
    }

    var shown: [Detection] = []
    var coasting: [Detection] = []
    for k in tracks where k.confirmed && !k.exited {
      if k.last == t {
        shown.append(Detection(cls: k.label, conf: k.conf, rect: k.raw, sure: isSure(k)))
      } else if t - k.last <= coastS && k.hits >= coastMinHits {
        let b = k.predicted(t)
        if inside(b) && !leaving(b, vy: k.vy) { coasting.append(Detection(cls: k.label, conf: k.conf, rect: b, sure: isSure(k))) }
      }
    }
    // A predicted box on top of a box seen now is the same object drawn twice.
    for c in coasting where !shown.contains(where: { iou($0.rect, c.rect) > 0.2 || $0.rect.contains(CGPoint(x: c.rect.midX, y: c.rect.midY)) }) {
      shown.append(c)
    }
    return shown
  }

  /// A thin box stuck to the vehicle's edge of the frame: the vehicle's own bonnet or fairing.
  private func isVehicle(_ r: CGRect) -> Bool {
    let atEdge = vehicleAtTop ? r.minY <= vehicleStrip : r.maxY >= 1 - vehicleStrip
    return atEdge && r.height <= vehicleMaxHeight
  }

  /// Moving towards the vehicle's edge and nearly there: it is passing under the vehicle, so stop drawing it.
  private func leaving(_ b: CGRect, vy: CGFloat) -> Bool {
    vehicleAtTop ? (vy < 0 && b.minY < 1 - leaveAt) : (vy > 0 && b.maxY > leaveAt)
  }

  /// Keeps the closest view of a confirmed object: the largest raw box, and a box clear of the frame edge
  /// always beats one that touches it (a cut-off box is kept only until a clear one arrives).
  private func keepView(_ k: inout Track, _ d: Detection, _ t: Double) {
    guard k.confirmed, recordClasses.contains(k.label) else { return }
    let r = d.rect
    if k.label == potholeClass { lastPotholeViews.append((id: k.id, rect: r, conf: d.conf)) }
    let area = r.width * r.height
    let clear = r.minX > edgeMargin && r.minY > edgeMargin && r.maxX < 1 - edgeMargin && r.maxY < 1 - edgeMargin
    let better = k.viewT < 0 || (clear && !k.viewClear) ||
      (clear == k.viewClear && area > k.viewRect.width * k.viewRect.height)
    guard better else { return }
    let newlyClear = clear && !k.viewClear
    k.viewT = t
    k.viewRect = r
    k.viewConf = d.conf
    k.viewClear = clear
    if newlyClear || k.photoArea == 0 || area >= k.photoArea * photoGrowth {
      k.photoArea = area
      lastNewBest.append((id: k.id, cls: k.label, rect: r, conf: d.conf))
    }
  }

  private func match(_ k: inout Track, _ d: Detection, _ t: Double) {
    let dt = CGFloat(max(t - k.last, 0.001))
    let p = k.predicted(t)
    let rx = d.rect.midX - p.midX, ry = d.rect.midY - p.midY
    let rw = d.rect.width - p.width, rh = d.rect.height - p.height
    let a: CGFloat = k.confirmed ? boxAlpha : 0.85
    k.raw = d.rect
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
    if dist <= distGate && ratio <= maxGrowth { return 1 - dist / distGate }
    // A box that has grown fast around where the object should be (approaching the camera).
    if ratio <= maxGrowth * 2 && (b.contains(CGPoint(x: p.midX, y: p.midY)) || p.contains(CGPoint(x: b.midX, y: b.midY))) {
      return 0.05
    }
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
