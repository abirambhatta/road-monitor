import CoreGraphics
import Foundation

/// Pothole size on the road from one camera frame (test build): pinhole camera, flat road, the camera height and the
/// phone's gravity. Same maths as the A4 check (src/domain/a4.ts): a pixel's ray d meets the road at t·d with
/// t = h / (g·d), where g is gravity in camera axes (x right, y down, z forward in the sensor's own frame).
/// The box is the model's box, so the size includes its margin. Not validated against tape yet.
struct SizerCalibration {
  /// Camera height used (m): the one saved for the vehicle (tape, LiDAR, or the A4 fit if it was chosen).
  var heightM: Double
  /// Tilt correction that belongs to an A4-fitted height (degrees, + = further down), else 0.
  var tiltOffsetDeg: Double
  /// Tilt and lean read at calibration (degrees), for the "mount moved" warning.
  var calTiltDownDeg: Double?
  var calLeanDeg: Double?
  /// Where the height came from: "tape", "LiDAR", "A4 check" or "not recorded".
  var source: String

  /// From the app's JSON prop; nil when the vehicle is not calibrated.
  static func from(json: String?) -> SizerCalibration? {
    guard let json, let data = json.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let h = o["heightCm"] as? Double, h > 0 else { return nil }
    return SizerCalibration(heightM: h / 100, tiltOffsetDeg: o["tiltOffsetDeg"] as? Double ?? 0,
                            calTiltDownDeg: o["calTiltDownDeg"] as? Double, calLeanDeg: o["calLeanDeg"] as? Double,
                            source: o["source"] as? String ?? "not recorded")
  }
}

struct PotholeSize {
  /// Along the road (near edge to far edge of the box) and across it, cm.
  let lengthCm: Double
  let widthCm: Double
  /// Mean of the two: the "average diameter" the size category uses.
  let meanCm: Double
  /// Ellipse inside the box: π/4 · length · width (cm²).
  let areaCm2: Double
  /// Road distance from the point under the camera to the box centre (m).
  let distanceM: Double
  /// small 10-20 cm, medium 20-45 cm, large 45-75 cm average diameter (FAA, n.d.; as in the proposal).
  let category: String
  /// Empty when the size is usable; otherwise why not (box cut off by the frame edge, too far away).
  let issue: String

  var short: String {
    switch category {
    case "small": return "S"
    case "medium": return "M"
    case "large": return "L"
    case "over 75 cm": return "XL"
    default: return "<10"
    }
  }

  var record: [String: Any] {
    func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    var d: [String: Any] = [
      "length_cm": r1(lengthCm), "width_cm": r1(widthCm), "mean_cm": r1(meanCm),
      "area_cm2": areaCm2.rounded(), "distance_m": (distanceM * 100).rounded() / 100, "category": category,
    ]
    if !issue.isEmpty { d["issue"] = issue }
    return d
  }
}

enum PotholeSizer {
  static func category(meanCm m: Double) -> String {
    if m < 10 { return "under 10 cm" }
    if m < 20 { return "small" }
    if m < 45 { return "medium" }
    if m <= 75 { return "large" }
    return "over 75 cm"
  }

  /// Gravity (device axes, g) in camera axes, unit length, turned `offsetDeg` further down. iPhone back camera in its
  /// sensor frame: camera x = -device y, camera y = -device x, camera z = -device z (as in a4.ts).
  static func gravityInCamera(_ g: SIMD3<Double>, offsetDeg: Double) -> SIMD3<Double> {
    var c = SIMD3<Double>(-g.y, -g.x, -g.z)
    let n = (c * c).sum().squareRoot()
    guard n > 1e-9 else { return SIMD3(0, 1, 0) }
    c /= n
    let a = offsetDeg * .pi / 180
    return SIMD3(c.x, c.y * cos(a) - c.z * sin(a), c.z * cos(a) + c.y * sin(a))
  }

  /// Size of a box (normalised 0-1, sensor frame, top-left origin). Nil when part of it is at or above the horizon.
  static func measure(rect: CGRect, frame: CGSize, fovDeg: Double, gravity: SIMD3<Double>,
                      cal: SizerCalibration) -> PotholeSize? {
    let w = Double(frame.width), h = Double(frame.height)
    guard w > 0, h > 0, fovDeg > 1 else { return nil }
    let f = w / 2 / tan(fovDeg * .pi / 360)
    let g = gravityInCamera(gravity, offsetDeg: cal.tiltOffsetDeg)
    func road(_ nx: Double, _ ny: Double) -> SIMD3<Double>? {
      let d = SIMD3<Double>((nx * w - w / 2) / f, (ny * h - h / 2) / f, 1)
      let down = (g * d).sum()
      guard down > 1e-6 else { return nil }
      return d * (cal.heightM / down)
    }
    let x0 = Double(rect.minX), x1 = Double(rect.maxX), y0 = Double(rect.minY), y1 = Double(rect.maxY)
    let xm = (x0 + x1) / 2, ym = (y0 + y1) / 2
    guard let top = road(xm, y0), let bottom = road(xm, y1), let left = road(x0, ym), let right = road(x1, ym),
          let centre = road(xm, ym) else { return nil }
    func dist(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { ((a - b) * (a - b)).sum().squareRoot() }
    let along = dist(top, bottom) * 100, across = dist(left, right) * 100
    // Horizontal distance to the centre: remove the part along gravity (the camera height).
    let up = (centre * g).sum()
    let flat = max(0, (centre * centre).sum() - up * up).squareRoot()
    let mean = (along + across) / 2
    var issue = ""
    let edge = 0.01
    if x0 < edge || x1 > 1 - edge || y0 < edge || y1 > 1 - edge { issue = "cut off by the frame edge" }
    else if flat > 12 { issue = "too far (over 12 m)" }
    return PotholeSize(lengthCm: along, widthCm: across, meanCm: mean, areaCm2: Double.pi / 4 * along * across,
                       distanceM: flat, category: category(meanCm: mean), issue: issue)
  }
}

/// Watches the phone's tilt while the camera runs: the gravity at any moment of the last seconds for sizing, the live
/// tilt and lean, and a sign when the mount has clearly been moved. Forwards every sample to the ride being
/// recorded, so only one motion manager runs. Samples arrive on RideMotion's queue.
final class MountWatch {
  /// Normal riding changes the angle all the time and sizes follow it, so only a change this large, held this long,
  /// counts as a moved mount. On the four rides of 23 December the tilt (2 s average) was never more than 7.7° from
  /// the calibration, and the lean averaged over 10 s never more than 12°.
  static let movedTiltDeg = 10.0
  static let movedLeanDeg = 15.0
  static let movedSeconds = 10.0
  private let motion = RideMotion()
  private let lock = NSLock()
  private var g = SIMD3<Double>(0, 0, 0)       // fast average (about 0.3 s): sizing
  private var gSlow = SIMD3<Double>(0, 0, 0)   // slow average (about 2 s): the mount-moved check
  private var samples = 0
  /// The last 6 s of raw gravity: strong stabilisation hands over pictures more than a second late.
  private var recent: [(t: Double, g: SIMD3<Double>)] = []
  private var farSince: Double?                // since when the angle has been far from the calibration
  private var running = false
  private weak var recorder: RideRecorder?

  func start() {
    lock.lock(); defer { lock.unlock() }
    guard !running else { return }
    running = true
    samples = 0
    recent.removeAll()
    farSince = nil
    motion.start(hz: 30) { [weak self] s in self?.add(s) }
  }

  func stop() {
    lock.lock(); defer { lock.unlock() }
    guard running else { return }
    running = false
    motion.stop()
  }

  func setRecorder(_ rec: RideRecorder?) {
    lock.lock(); recorder = rec; lock.unlock()
  }

  private func add(_ s: RideMotion.Sample) {
    let v = SIMD3(s.gx, s.gy, s.gz)
    lock.lock()
    if samples == 0 { g = v; gSlow = v }
    g += (v - g) * 0.1
    gSlow += (v - gSlow) * (1.0 / 60)
    samples += 1
    recent.append((t: s.time, g: v))
    if recent.count > 240, let last = recent.last {
      recent.removeAll { last.t - $0.t > 6 }
    }
    let rec = recorder
    lock.unlock()
    rec?.logMotion(s)
  }

  /// Gravity at the moment a picture was taken (`t`: host clock, seconds): the average of the readings within 0.15 s.
  /// The newest smoothed value when there are none that old.
  func gravity(at t: Double) -> SIMD3<Double>? {
    lock.lock(); defer { lock.unlock() }
    guard samples >= 5 else { return nil }
    var sum = SIMD3<Double>(0, 0, 0)
    var n = 0.0
    for s in recent.reversed() {
      if s.t < t - 0.15 { break }
      if s.t <= t + 0.15 { sum += s.g; n += 1 }
    }
    return n > 0 ? sum / n : g
  }

  /// Live tilt and lean, their change since the calibration, and `moved` when that change is large and stays.
  /// Called a few times a second while the camera runs.
  func check(_ cal: SizerCalibration?) -> [String: Any] {
    lock.lock(); defer { lock.unlock() }
    guard samples >= 60, let now = recent.last?.t else { return ["ready": false] }
    let a = RideMotion.angles(gx: gSlow.x, gy: gSlow.y, gz: gSlow.z)
    func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    var out: [String: Any] = [
      "ready": true, "tiltNowDeg": r1(a.tiltDown), "leanNowDeg": r1(a.lean), "holding": a.holding,
    ]
    var far = false
    if let t = cal?.calTiltDownDeg {
      out["tiltDiffDeg"] = r1(a.tiltDown - t)
      far = far || abs(a.tiltDown - t) > MountWatch.movedTiltDeg
    }
    if let l = cal?.calLeanDeg {
      out["leanDiffDeg"] = r1(a.lean - l)
      far = far || abs(a.lean - l) > MountWatch.movedLeanDeg
    }
    if far { farSince = farSince ?? now } else { farSince = nil }
    out["moved"] = farSince.map { now - $0 >= MountWatch.movedSeconds } ?? false
    return out
  }
}
