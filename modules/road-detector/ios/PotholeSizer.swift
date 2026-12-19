import CoreGraphics
import Foundation

/// Pothole size on the road from one camera frame (test build): pinhole camera, flat road, the camera height and the
/// phone's gravity. Same maths as the A4 check (src/domain/a4.ts): a pixel's ray d meets the road at t·d with
/// t = h / (g·d), where g is gravity in camera axes (x right, y down, z forward in the sensor's own frame).
/// The box is the model's box, so the size includes its margin. Not validated against tape yet.
struct SizerCalibration {
  /// Camera height used (m): the A4-fitted height when the A4 check is newer than the tilt reading, else the tape.
  var heightM: Double
  /// Tilt correction from the A4 fit (degrees, + = further down), else 0.
  var tiltOffsetDeg: Double
  /// Tilt and lean read at calibration (degrees), for the "mount moved" warning.
  var calTiltDownDeg: Double?
  var calLeanDeg: Double?
  /// "A4 check" or "tape only".
  var source: String

  /// From the app's JSON prop; nil when the vehicle is not calibrated.
  static func from(json: String?) -> SizerCalibration? {
    guard let json, let data = json.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let h = o["heightCm"] as? Double, h > 0 else { return nil }
    return SizerCalibration(heightM: h / 100, tiltOffsetDeg: o["tiltOffsetDeg"] as? Double ?? 0,
                            calTiltDownDeg: o["calTiltDownDeg"] as? Double, calLeanDeg: o["calLeanDeg"] as? Double,
                            source: o["source"] as? String ?? "tape only")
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

/// Watches the phone's tilt while the camera runs: a smoothed gravity for sizing, the live tilt and lean, and a
/// warning when they move away from the calibration (mount knocked or turned). Forwards every sample to the ride
/// being recorded, so only one motion manager runs. Samples arrive on RideMotion's queue.
final class MountWatch {
  private let motion = RideMotion()
  private let lock = NSLock()
  private var g = SIMD3<Double>(0, 0, 0)       // fast average (about 0.3 s): sizing
  private var gSlow = SIMD3<Double>(0, 0, 0)   // slow average (about 2 s): the mount-moved check
  private var samples = 0
  private var running = false
  private weak var recorder: RideRecorder?

  func start() {
    lock.lock(); defer { lock.unlock() }
    guard !running else { return }
    running = true
    samples = 0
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
    let rec = recorder
    lock.unlock()
    rec?.logMotion(s)
  }

  /// Smoothed gravity (device axes, g), or nil before the first readings.
  var gravity: SIMD3<Double>? {
    lock.lock(); defer { lock.unlock() }
    return samples >= 5 ? g : nil
  }

  /// Live tilt, lean and the warning text ("" when fine). Thresholds: 3° tilt, 4° lean, after 2 s of readings.
  func check(_ cal: SizerCalibration?) -> [String: Any] {
    lock.lock()
    let n = samples, gs = gSlow
    lock.unlock()
    guard n >= 60 else { return ["ready": false] }
    let a = RideMotion.angles(gx: gs.x, gy: gs.y, gz: gs.z)
    var out: [String: Any] = [
      "ready": true,
      "tiltNowDeg": (a.tiltDown * 10).rounded() / 10,
      "leanNowDeg": (a.lean * 10).rounded() / 10,
      "holding": a.holding,
    ]
    var warn: [String] = []
    if a.holding == "portrait" { warn.append("Phone is in portrait: put it back in landscape") }
    if let cal, let t = cal.calTiltDownDeg {
      let d = a.tiltDown - t
      out["tiltDiffDeg"] = (d * 10).rounded() / 10
      if abs(d) > 3 {
        warn.append(String(format: "Tilt changed: %.1f° now, %.1f° when calibrated. Sizes are off; recalibrate",
                           a.tiltDown, t))
      }
    }
    if let cal, let l = cal.calLeanDeg {
      let d = a.lean - l
      out["leanDiffDeg"] = (d * 10).rounded() / 10
      if abs(d) > 4 { warn.append(String(format: "Mount turned sideways by %.1f°: recalibrate", d)) }
    }
    out["warning"] = warn.joined(separator: ". ")
    return out
  }
}
