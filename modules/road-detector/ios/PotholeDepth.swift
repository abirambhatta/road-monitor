import CoreGraphics
import Foundation

/// LiDAR depth of a pothole inside the model's box (test build). No Apple camera types here, so the maths can be
/// compiled and tested off the phone (ml/tools/pothole_depth_test).
///
/// One depth map covers the same view as the camera frame. Steps:
/// 1. the depth pixels in a band around the box give the road surface (a plane, found robustly);
/// 2. every depth pixel inside the box is compared with that plane; pixels clearly below it form the dip;
/// 3. the largest connected dip gives depth, outline size, area and volume.
/// It needs no mount calibration: the road plane is measured in the same frame. Not validated against tape yet.
struct DepthFrame {
  /// Metres along the camera's viewing axis, row by row, as the sensor delivers them. NaN or 0 = no reading.
  let values: [Float]
  let width: Int
  let height: Int
  /// Camera matrix in depth pixels.
  let fx: Double
  let fy: Double
  let cx: Double
  let cy: Double
  /// Capture time (s), same clock as the camera frames.
  let time: Double
}

struct DepthReading {
  /// 95th percentile and mean depth of the dip below the road plane (cm).
  var maxCm = 0.0
  var meanCm = 0.0
  /// The dip's extent along the viewing direction and across it, on the road (cm).
  var lengthCm = 0.0
  var widthCm = 0.0
  /// Area of the dip's own outline (not the box) and its volume.
  var areaCm2 = 0.0
  var volumeL = 0.0
  /// The whole box on the measured road plane (cm), to compare with the dip and with the camera size.
  var boxLengthCm = 0.0
  var boxWidthCm = 0.0
  /// Scatter of the road points around the plane (cm, 1 s.d.): how noisy this frame's depth is.
  var noiseCm = 0.0
  /// Along the road from below the camera to the box centre (m).
  var distanceM = 0.0
  /// Camera height above the measured road plane (cm): should agree with the tape height.
  var cameraHeightCm = 0.0
  /// Share of the box with a depth, after filling single missing pixels (0-1); number of points used for the road.
  var coverage = 0.0
  var roadPoints = 0
  var dipPoints = 0
  /// Empty when a dip was measured; otherwise why not.
  var issue = ""

  var usable: Bool { issue.isEmpty }
}

enum PotholeDepth {
  static let minRangeM = 0.25
  static let maxRangeM = 5.5
  /// A pixel belongs to the dip when it is this far below the road, or twice the noise if that is more.
  static let minDipM = 0.010
  static let ransacToleranceM = 0.02

  /// `rect`: the model's box, 0-1, top-left origin, in the same view as the depth map.
  static func measure(rect: CGRect, in f: DepthFrame) -> DepthReading {
    var out = DepthReading()
    guard f.width > 8, f.height > 8, f.values.count >= f.width * f.height, f.fx > 1, f.fy > 1 else {
      out.issue = "no depth map"
      return out
    }
    let w = Double(f.width), h = Double(f.height)
    let x0 = clamp(Int((Double(rect.minX) * w).rounded()), 0, f.width - 1)
    let x1 = clamp(Int((Double(rect.maxX) * w).rounded()), 0, f.width - 1)
    let y0 = clamp(Int((Double(rect.minY) * h).rounded()), 0, f.height - 1)
    let y1 = clamp(Int((Double(rect.maxY) * h).rounded()), 0, f.height - 1)
    guard x1 - x0 >= 3, y1 - y0 >= 3 else {
      out.issue = "too small in the depth map"
      return out
    }

    // 1. Road points: a band around the box, skipping a thin margin next to it (the broken rim).
    let bw = x1 - x0, bh = y1 - y0
    let gapX = max(1, bw / 12), gapY = max(1, bh / 12)
    let padX = max(8, bw / 2), padY = max(6, bh / 2)
    let rx0 = max(0, x0 - gapX - padX), rx1 = min(f.width - 1, x1 + gapX + padX)
    let ry0 = max(0, y0 - gapY - padY), ry1 = min(f.height - 1, y1 + gapY + padY)
    let step = max(1, Int((Double((rx1 - rx0) * (ry1 - ry0)) / 3000).squareRoot().rounded(.up)))
    var road: [SIMD3<Double>] = []
    for v in stride(from: ry0, through: ry1, by: step) {
      for u in stride(from: rx0, through: rx1, by: step) {
        if u >= x0 - gapX, u <= x1 + gapX, v >= y0 - gapY, v <= y1 + gapY { continue }
        if let p = point(f, u, v) { road.append(p) }
      }
    }
    out.roadPoints = road.count
    guard road.count >= 60 else {
      out.issue = "no LiDAR reading (too far or wet)"
      return out
    }
    guard let plane = fitPlane(road) else {
      out.issue = "road surface not flat enough"
      return out
    }
    let n = plane.n, c = plane.c, noise = plane.noise
    out.noiseCm = noise * 100
    out.cameraHeightCm = c * 100

    // Where the viewing ray of a depth pixel meets the road plane.
    func ray(_ u: Double, _ v: Double) -> SIMD3<Double> { SIMD3((u - f.cx) / f.fx, (v - f.cy) / f.fy, 1) }
    func onPlane(_ u: Double, _ v: Double) -> SIMD3<Double>? {
      let d = ray(u, v), down = (n * d).sum()
      return down > 0.02 ? d * (c / down) : nil
    }
    // Directions on the road: along the view, and across it.
    var along = SIMD3<Double>(0, 0, 1) - n * n.z
    let len = norm(along)
    along = len > 0.05 ? along / len : unit(SIMD3<Double>(0, 1, 0) - n * n.y)
    let across = cross(n, along)

    let ux0 = Double(rect.minX) * w, ux1 = Double(rect.maxX) * w
    let vy0 = Double(rect.minY) * h, vy1 = Double(rect.maxY) * h
    let um = (ux0 + ux1) / 2, vm = (vy0 + vy1) / 2
    if let t = onPlane(um, vy0), let b = onPlane(um, vy1), let l = onPlane(ux0, vm), let r = onPlane(ux1, vm),
       let m = onPlane(um, vm) {
      out.boxLengthCm = norm(t - b) * 100
      out.boxWidthCm = norm(l - r) * 100
      out.distanceM = max(0, (m * m).sum() - c * c).squareRoot()
    }

    // 2. Depth below the plane for every pixel in the box.
    let threshold = max(minDipM, 2 * noise)
    let cols = bw + 1, rows = bh + 1
    var below = [Double](repeating: .nan, count: cols * rows)
    for v in y0...y1 {
      for u in x0...x1 {
        if let p = point(f, u, v) { below[(v - y0) * cols + (u - x0)] = (n * p).sum() - c }
      }
    }
    // Single missing pixels get the mean of their neighbours (else the area comes out too small). A large missing
    // patch stays missing: that is water or black tar, and the depth there is unknown.
    let measured = below
    var known = 0
    for k in below.indices {
      if measured[k].isFinite { known += 1; continue }
      let x = k % cols, y = k / cols
      var sum = 0.0, count = 0
      for yy in max(0, y - 1)...min(rows - 1, y + 1) {
        for xx in max(0, x - 1)...min(cols - 1, x + 1) where measured[yy * cols + xx].isFinite {
          sum += measured[yy * cols + xx]
          count += 1
        }
      }
      if count >= 3 { below[k] = sum / Double(count); known += 1 }
    }
    out.coverage = Double(known) / Double(cols * rows)
    guard out.coverage >= 0.8 else {
      out.issue = "LiDAR points missing in the box (far, wet or dark)"
      return out
    }
    // More than 60 cm below the road is not a pothole reading (edge of a drain, a wall, a false return).
    let dip = below.map { $0 > threshold && $0 < 0.6 }

    // 3. The largest connected dip.
    let part = largestPart(dip, cols: cols, rows: rows)
    out.dipPoints = part.count
    guard part.count >= 8 else {
      out.issue = "no dip deeper than \(String(format: "%.1f", threshold * 100)) cm"
      return out
    }
    var area = 0.0, volume = 0.0, depths: [Double] = []
    var a0 = Double.infinity, a1 = -Double.infinity, b0 = Double.infinity, b1 = -Double.infinity
    for k in part {
      let u = Double(k % cols + x0) + 0.5, v = Double(k / cols + y0) + 0.5
      guard let p = onPlane(u, v) else { continue }
      // Road area one depth pixel covers: z² / (fx·fy) on a surface facing the camera, divided by n·ray when tilted.
      let s = p.z * p.z / (f.fx * f.fy) / (n * ray(u, v)).sum()
      area += s
      volume += s * below[k]
      depths.append(below[k])
      let a = (p * along).sum(), b = (p * across).sum()
      a0 = min(a0, a); a1 = max(a1, a); b0 = min(b0, b); b1 = max(b1, b)
    }
    guard area > 0, !depths.isEmpty else {
      out.issue = "no dip measured"
      return out
    }
    depths.sort()
    out.maxCm = depths[min(depths.count - 1, Int(Double(depths.count - 1) * 0.95))] * 100
    out.meanCm = volume / area * 100
    out.areaCm2 = area * 10_000
    out.volumeL = volume * 1000
    out.lengthCm = (a1 - a0) * 100
    out.widthCm = (b1 - b0) * 100
    return out
  }

  // MARK: - Road plane

  struct Plane {
    /// Unit normal pointing away from the camera (down into the road); a road point p has n·p = c.
    var n: SIMD3<Double>
    var c: Double
    var noise: Double
  }

  /// RANSAC with a fixed random seed (same input, same answer), then least squares on the inliers.
  static func fitPlane(_ pts: [SIMD3<Double>]) -> Plane? {
    var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    func next(_ n: Int) -> Int {
      seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
      return Int(seed % UInt64(n))
    }
    var best: (n: SIMD3<Double>, c: Double)?
    var bestCount = 0
    for _ in 0..<80 {
      let a = pts[next(pts.count)], b = pts[next(pts.count)], d = pts[next(pts.count)]
      let raw = cross(b - a, d - a)
      let l = norm(raw)
      guard l > 1e-4 else { continue }
      let n = raw / l
      let c = (n * a).sum()
      var count = 0
      for p in pts where abs((n * p).sum() - c) < ransacToleranceM { count += 1 }
      if count > bestCount { bestCount = count; best = (n, c) }
    }
    guard var plane = best, Double(bestCount) >= 0.5 * Double(pts.count) else { return nil }
    for _ in 0..<3 {
      let inl = pts.filter { abs(($0 * plane.n).sum() - plane.c) < ransacToleranceM }
      guard inl.count >= 30, let refined = leastSquares(inl, near: plane.n) else { break }
      plane = refined
    }
    if plane.c < 0 { plane = (-plane.n, -plane.c) }
    // Spread of all road points, from the median, so a few kerb or dip points do not inflate it.
    let res = pts.map { abs(($0 * plane.n).sum() - plane.c) }.sorted()
    return Plane(n: plane.n, c: plane.c, noise: 1.4826 * res[res.count / 2])
  }

  /// Plane through points, solved for the axis the normal leans on most (avoids a divide by a small number).
  private static func leastSquares(_ p: [SIMD3<Double>], near n0: SIMD3<Double>) -> (n: SIMD3<Double>, c: Double)? {
    let mean = p.reduce(SIMD3<Double>(0, 0, 0), +) / Double(p.count)
    let m = SIMD3(abs(n0.x), abs(n0.y), abs(n0.z))
    let k = m.x >= m.y && m.x >= m.z ? 0 : (m.y >= m.z ? 1 : 2)
    let i = (k + 1) % 3, j = (k + 2) % 3
    var sii = 0.0, sjj = 0.0, sij = 0.0, sik = 0.0, sjk = 0.0
    for q in p {
      let d = q - mean
      sii += d[i] * d[i]; sjj += d[j] * d[j]; sij += d[i] * d[j]
      sik += d[i] * d[k]; sjk += d[j] * d[k]
    }
    let det = sii * sjj - sij * sij
    guard abs(det) > 1e-12 else { return nil }
    var n = SIMD3<Double>(0, 0, 0)
    n[i] = -(sik * sjj - sjk * sij) / det
    n[j] = -(sjk * sii - sik * sij) / det
    n[k] = 1
    n = unit(n)
    return (n, (n * mean).sum())
  }

  // MARK: - Helpers

  private static func point(_ f: DepthFrame, _ u: Int, _ v: Int) -> SIMD3<Double>? {
    let z = Double(f.values[v * f.width + u])
    guard z.isFinite, z >= minRangeM, z <= maxRangeM else { return nil }
    return SIMD3((Double(u) + 0.5 - f.cx) / f.fx * z, (Double(v) + 0.5 - f.cy) / f.fy * z, z)
  }

  private static func largestPart(_ on: [Bool], cols: Int, rows: Int) -> [Int] {
    var seen = [Bool](repeating: false, count: on.count)
    var best: [Int] = []
    for start in on.indices where on[start] && !seen[start] {
      var stack = [start], part: [Int] = []
      seen[start] = true
      while let k = stack.popLast() {
        part.append(k)
        let x = k % cols, y = k / cols
        if x > 0, on[k - 1], !seen[k - 1] { seen[k - 1] = true; stack.append(k - 1) }
        if x < cols - 1, on[k + 1], !seen[k + 1] { seen[k + 1] = true; stack.append(k + 1) }
        if y > 0, on[k - cols], !seen[k - cols] { seen[k - cols] = true; stack.append(k - cols) }
        if y < rows - 1, on[k + cols], !seen[k + cols] { seen[k + cols] = true; stack.append(k + cols) }
      }
      if part.count > best.count { best = part }
    }
    return best
  }

  private static func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }
  private static func norm(_ a: SIMD3<Double>) -> Double { (a * a).sum().squareRoot() }
  private static func unit(_ a: SIMD3<Double>) -> SIMD3<Double> { a / max(1e-12, norm(a)) }
  private static func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
    SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
  }
}

/// The LiDAR readings of one tracked pothole over the frames it was in view. Each frame is measured on its own, so
/// the spread between frames shows whether the depth holds while the phone moves.
struct DepthTrack {
  private(set) var tried = 0
  private(set) var readings: [DepthReading] = []
  private var issues: [String: Int] = [:]
  private(set) var lastSeen = 0.0
  /// The depth map of the closest reading so far (a usable one always wins), kept for checking on the laptop.
  private(set) var map: DepthFrame?
  private(set) var mapRect = CGRect.zero
  private var mapUsable = false
  private var mapDistance = Double.infinity

  /// `cut`: the box touches the frame edge, so the pothole is not fully in view and is not used.
  mutating func add(_ r: DepthReading, frame: DepthFrame, rect: CGRect, cut: Bool, at t: Double) {
    lastSeen = t
    tried += 1
    var r = r
    if cut, r.issue.isEmpty { r.issue = "cut off by the frame edge" }
    if r.usable { readings.append(r) } else { issues[r.issue, default: 0] += 1 }
    let d = r.distanceM > 0 ? r.distanceM : 99
    if map == nil || (r.usable && !mapUsable) || (r.usable == mapUsable && d < mapDistance) {
      map = frame
      mapRect = rect
      mapUsable = r.usable
      mapDistance = d
    }
  }

  mutating func missed(_ why: String, at t: Double) {
    lastSeen = t
    tried += 1
    issues[why, default: 0] += 1
  }

  /// The record line: medians over the closest usable frames (at most 9; far frames are the noisiest).
  var record: [String: Any] {
    var d: [String: Any] = ["frames_tried": tried, "frames_used": 0, "frames_usable": readings.count]
    if let top = issues.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }) {
      d["main_issue"] = top.key
      d["issues"] = issues
    }
    let near = Array(readings.sorted { $0.distanceM < $1.distanceM }.prefix(9))
    guard !near.isEmpty else { return d }
    func med(_ k: KeyPath<DepthReading, Double>) -> Double { DepthTrack.median(near.map { $0[keyPath: k] }) }
    func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    d["frames_used"] = near.count
    d["max_depth_cm"] = r1(med(\.maxCm))
    d["mean_depth_cm"] = r1(med(\.meanCm))
    d["length_cm"] = r1(med(\.lengthCm))
    d["width_cm"] = r1(med(\.widthCm))
    d["area_cm2"] = med(\.areaCm2).rounded()
    d["volume_l"] = (med(\.volumeL) * 100).rounded() / 100
    d["box_length_cm"] = r1(med(\.boxLengthCm))
    d["box_width_cm"] = r1(med(\.boxWidthCm))
    d["noise_cm"] = r1(med(\.noiseCm))
    d["distance_m"] = (med(\.distanceM) * 100).rounded() / 100
    d["camera_height_cm"] = r1(med(\.cameraHeightCm))
    let depths = near.map(\.maxCm)
    d["depth_low_cm"] = r1(depths.min() ?? 0)
    d["depth_high_cm"] = r1(depths.max() ?? 0)
    return d
  }

  static func median(_ v: [Double]) -> Double {
    let s = v.sorted()
    guard !s.isEmpty else { return 0 }
    return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
  }
}
