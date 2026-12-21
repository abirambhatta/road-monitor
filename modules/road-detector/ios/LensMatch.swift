import CoreGraphics
import Foundation

/// Finds where a box from the 0.5x (ultra wide) picture lies in the LiDAR depth map ("RM LiDAR Wide" app).
///
/// The LiDAR depth map belongs to the 1x camera, which sees about the middle half of the 0.5x picture. Both cameras
/// are treated as pinhole cameras (iOS corrects the 0.5x lens distortion by default), and Apple's factory calibration
/// gives how one lens sits relative to the other: X_wide = R · X_depth + t. No Apple camera types here, so the maths
/// can be tested off the phone (ml/tools/pothole_depth_test/lens_match_check.py).
struct LensMatch {
  /// Camera matrix of the 0.5x picture, in its own pixels, and the picture size.
  var fx: Double
  var fy: Double
  var cx: Double
  var cy: Double
  var width: Double
  var height: Double
  /// Columns of R, and t in metres.
  var r0 = SIMD3<Double>(1, 0, 0)
  var r1 = SIMD3<Double>(0, 1, 0)
  var r2 = SIMD3<Double>(0, 0, 1)
  var t = SIMD3<Double>(0, 0, 0)

  /// The box (0-1, top-left origin, 0.5x picture) in the depth map (0-1). It can lie partly or fully outside 0...1:
  /// the LiDAR does not see that part. Nil when a corner points away from the depth camera.
  func toDepth(_ rect: CGRect, in f: DepthFrame) -> CGRect? {
    let corners = [(rect.minX, rect.minY), (rect.maxX, rect.minY), (rect.minX, rect.maxY), (rect.maxX, rect.maxY)]
    var us: [Double] = [], vs: [Double] = []
    for (x, y) in corners {
      guard let p = depthPixel(Double(x), Double(y), in: f) else { return nil }
      us.append(p.0 / Double(f.width))
      vs.append(p.1 / Double(f.height))
    }
    let x0 = us.min()!, x1 = us.max()!, y0 = vs.min()!, y1 = vs.max()!
    return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }

  /// The part of the 0.5x picture the LiDAR sees, for things `z` metres away (0-1).
  func area(of f: DepthFrame, at z: Double = 2) -> CGRect? {
    var us: [Double] = [], vs: [Double] = []
    for (u, v) in [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0), (1.0, 1.0)] {
      let d = SIMD3((u * Double(f.width) - f.cx) / f.fx * z, (v * Double(f.height) - f.cy) / f.fy * z, z)
      let p = r0 * d.x + r1 * d.y + r2 * d.z + t
      guard p.z > 0.05 else { return nil }
      us.append((fx * p.x / p.z + cx) / width)
      vs.append((fy * p.y / p.z + cy) / height)
    }
    let x0 = us.min()!, x1 = us.max()!, y0 = vs.min()!, y1 = vs.max()!
    return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
  }

  /// One picture point (0-1) in depth pixels. The lenses are about 2 cm apart, so the answer depends a little on how
  /// far the point is; that distance is read from the depth map itself, starting from 2 m.
  private func depthPixel(_ x: Double, _ y: Double, in f: DepthFrame) -> (Double, Double)? {
    let ray = SIMD3((x * width - cx) / fx, (y * height - cy) / fy, 1)
    var z = 2.0, at: (Double, Double)?
    for _ in 0..<4 {
      let q = ray * z - t
      let p = SIMD3((r0 * q).sum(), (r1 * q).sum(), (r2 * q).sum())   // R is a rotation, so its inverse is Rᵀ
      guard p.z > 0.05 else { return nil }
      let u = f.fx * p.x / p.z + f.cx, v = f.fy * p.y / p.z + f.cy
      at = (u, v)
      guard let seen = LensMatch.distance(u, v, in: f) else { break }
      z *= seen / p.z
    }
    return at
  }

  /// Median distance of the readings within 2 pixels; nil outside the map or without a reading.
  private static func distance(_ u: Double, _ v: Double, in f: DepthFrame) -> Double? {
    guard u > -1, v > -1, u < Double(f.width) + 1, v < Double(f.height) + 1 else { return nil }
    let iu = Int(u), iv = Int(v)
    var near: [Double] = []
    for y in max(0, iv - 2)...max(0, min(f.height - 1, iv + 2)) where y < f.height {
      for x in max(0, iu - 2)...max(0, min(f.width - 1, iu + 2)) where x < f.width {
        let d = Double(f.values[y * f.width + x])
        if d.isFinite, d >= PotholeDepth.minRangeM, d <= PotholeDepth.maxRangeM { near.append(d) }
      }
    }
    return near.count >= 3 ? DepthTrack.median(near) : nil
  }
}
