import Foundation
import simd

/// LiDAR depth test: builds a top-down map of how far the road surface lies below the fitted road plane, from many
/// depth frames taken while the phone moves slowly, and finds the holes (potholes) in that map.
///
/// World coordinates come from ARKit world tracking (gravity aligned: y is up, metres), so frames taken from
/// different places add into the same map. Each frame:
///   1. depth pixels (high confidence, in range, not too flat to the road) → world points;
///   2. the road plane y = a·x + b·z + c is fitted to those points by least squares, refitted twice without the
///      points that lie more than 1 cm below or 4 cm above it (holes and bumps);
///   3. each point's depth below that plane is added to its map cell (2 cm × 2 cm, by world x and z).
/// Depth is stored relative to each frame's own plane, so a slow drift of the plane height does not add up.
///
/// A hole is a connected group of cells whose mean depth is at least `edgeDepthM`, containing at least
/// `minDeepCells` cells at `holeDepthM` or deeper. Not thread-safe: use from one queue.
final class LidarMeasure {
  struct Settings {
    var cellM: Float = 0.02
    var minRangeM: Float = 0.25
    var maxRangeM: Float = 3.0
    /// Rays flatter than this (angle to the vertical) are skipped: LiDAR is poor at grazing angles.
    var maxIncidenceDeg: Float = 65
    /// ARConfidenceLevel raw value: 0 low, 1 medium, 2 high.
    var minConfidence: UInt8 = 2
    var holeDepthM: Float = 0.015
    var edgeDepthM: Float = 0.008
    var minSamples: Int32 = 3
    var minDeepCells = 3
    var minHoleAreaM2: Float = 0.01
    /// Larger "holes" are taken as a bad plane fit (slope, kerb), not a pothole.
    var maxHoleAreaM2: Float = 4
    /// Use every n-th depth pixel in each direction.
    var pixelStep = 2
  }

  struct Cell {
    var n: Int32 = 0
    var sum: Float = 0
    var sumSq: Float = 0
    var mean: Float { n > 0 ? sum / Float(n) : 0 }
    var sd: Float { n > 1 ? sqrt(max(0, sumSq / Float(n) - mean * mean)) : 0 }
  }

  struct Hole {
    let cells: Int
    let areaM2: Float
    let lengthM: Float
    let widthM: Float
    /// 95th percentile of the cell depths (the deepest cells are the noisiest, so not the single maximum).
    let maxDepthM: Float
    let meanDepthM: Float
    let volumeM3: Float
    /// Mean spread (standard deviation) of the samples in its cells: a noise indicator.
    let noiseM: Float
    /// Mean number of samples per cell.
    let samplesPerCell: Float
    let centerX: Float
    let centerZ: Float
  }

  var settings = Settings()
  private(set) var cells: [Int64: Cell] = [:]
  /// Last fitted road plane in world coordinates: y = a·x + b·z + c.
  private(set) var plane: SIMD3<Float>?
  private(set) var framesUsed = 0
  private(set) var framesRejected = 0
  private(set) var lastPoints = 0
  let maxCells = 400_000

  func reset() {
    cells.removeAll(keepingCapacity: true)
    plane = nil
    framesUsed = 0
    framesRejected = 0
    lastPoints = 0
  }

  static func key(_ ix: Int32, _ iz: Int32) -> Int64 {
    (Int64(ix) << 32) | Int64(UInt32(bitPattern: iz))
  }

  static func unkey(_ k: Int64) -> (Int32, Int32) {
    (Int32(truncatingIfNeeded: k >> 32), Int32(bitPattern: UInt32(truncatingIfNeeded: k)))
  }

  func planeY(x: Float, z: Float) -> Float? {
    guard let p = plane else { return nil }
    return p.x * x + p.y * z + p.z
  }

  /// Adds one depth frame (Float32 metres, with an optional UInt8 confidence map of the same size).
  /// Intrinsics must already be scaled to the depth map's resolution. Returns false when no plane was fitted.
  @discardableResult
  func add(depth: UnsafeRawPointer, depthRowBytes: Int, confidence: UnsafeRawPointer?, confidenceRowBytes: Int,
           width: Int, height: Int, fx: Float, fy: Float, cx: Float, cy: Float, camera: simd_float4x4) -> Bool {
    let s = settings
    let cam = SIMD3<Float>(camera.columns.3.x, camera.columns.3.y, camera.columns.3.z)
    let cosMax = cos(s.maxIncidenceDeg * .pi / 180)
    var pts: [SIMD3<Float>] = []
    pts.reserveCapacity((width / s.pixelStep + 1) * (height / s.pixelStep + 1))
    var v = 0
    while v < height {
      let drow = depth.advanced(by: v * depthRowBytes).assumingMemoryBound(to: Float32.self)
      let crow = confidence?.advanced(by: v * confidenceRowBytes).assumingMemoryBound(to: UInt8.self)
      var u = 0
      while u < width {
        let d = drow[u]
        if d.isFinite, d >= s.minRangeM, d <= s.maxRangeM, crow.map({ $0[u] >= s.minConfidence }) ?? true {
          // ARKit camera space: x right, y up, z backwards; the depth image has y downwards.
          let local = SIMD4<Float>((Float(u) - cx) / fx * d, -(Float(v) - cy) / fy * d, -d, 1)
          let w = camera * local
          let p = SIMD3<Float>(w.x, w.y, w.z)
          let ray = p - cam
          let len = simd_length(ray)
          if ray.y < 0, len > 1e-4, -ray.y / len >= cosMax { pts.append(p) }
        }
        u += s.pixelStep
      }
      v += s.pixelStep
    }
    lastPoints = pts.count
    guard pts.count >= 300 else { framesRejected += 1; return false }

    // Plane relative to the camera position keeps the sums well conditioned.
    func fit(_ keep: (SIMD3<Float>) -> Bool) -> SIMD3<Double>? {
      var sxx = 0.0, sxz = 0.0, szz = 0.0, sx = 0.0, sz = 0.0, n = 0.0, sxy = 0.0, szy = 0.0, sy = 0.0
      for p in pts where keep(p) {
        let x = Double(p.x - cam.x), z = Double(p.z - cam.z), y = Double(p.y - cam.y)
        sxx += x * x; sxz += x * z; szz += z * z; sx += x; sz += z; n += 1
        sxy += x * y; szy += z * y; sy += y
      }
      guard n >= 200 else { return nil }
      let m = simd_double3x3(rows: [SIMD3(sxx, sxz, sx), SIMD3(sxz, szz, sz), SIMD3(sx, sz, n)])
      guard abs(simd_determinant(m)) > 1e-12 else { return nil }
      return simd_inverse(m) * SIMD3(sxy, szy, sy)
    }
    func residual(_ p: SIMD3<Float>, _ pl: SIMD3<Double>) -> Float {
      Float(Double(p.y - cam.y) - (pl.x * Double(p.x - cam.x) + pl.y * Double(p.z - cam.z) + pl.z))
    }
    guard var pl = fit({ _ in true }) else { framesRejected += 1; return false }
    for _ in 0..<2 {
      let current = pl
      if let next = fit({ let r = residual($0, current); return r > -0.01 && r < 0.04 }) { pl = next }
    }
    // A road is close to level; a steep "plane" means the fit caught a wall or kerb.
    guard (pl.x * pl.x + pl.y * pl.y).squareRoot() < 0.3 else { framesRejected += 1; return false }
    plane = SIMD3<Float>(Float(pl.x), Float(pl.y),
                         Float(pl.z) + cam.y - Float(pl.x) * cam.x - Float(pl.y) * cam.z)

    let inv = 1 / s.cellM
    for p in pts {
      let below = -residual(p, pl)
      guard below > -0.05, below < 0.4 else { continue }
      let k = Self.key(Int32((p.x * inv).rounded(.down)), Int32((p.z * inv).rounded(.down)))
      if var c = cells[k] {
        c.n += 1; c.sum += below; c.sumSq += below * below
        cells[k] = c
      } else if cells.count < maxCells {
        cells[k] = Cell(n: 1, sum: below, sumSq: below * below)
      }
    }
    framesUsed += 1
    return true
  }

  func findHoles() -> [Hole] {
    let s = settings
    var edge = Set<Int64>()
    for (k, c) in cells where c.n >= s.minSamples && c.mean >= s.edgeDepthM { edge.insert(k) }
    var seen = Set<Int64>()
    var out: [Hole] = []
    let cellArea = s.cellM * s.cellM
    for start in edge where !seen.contains(start) {
      var stack = [start]
      seen.insert(start)
      var comp: [Int64] = []
      while let k = stack.popLast() {
        comp.append(k)
        let (ix, iz) = Self.unkey(k)
        for nk in [Self.key(ix + 1, iz), Self.key(ix - 1, iz), Self.key(ix, iz + 1), Self.key(ix, iz - 1)]
        where edge.contains(nk) && !seen.contains(nk) {
          seen.insert(nk)
          stack.append(nk)
        }
      }
      let area = Float(comp.count) * cellArea
      guard area >= s.minHoleAreaM2, area <= s.maxHoleAreaM2 else { continue }
      let members = comp.compactMap { k in cells[k].map { (k, $0) } }
      let depths = members.map { $0.1.mean }.sorted()
      guard depths.filter({ $0 >= s.holeDepthM }).count >= s.minDeepCells else { continue }

      var mx: Float = 0, mz: Float = 0
      for (k, _) in members {
        let (ix, iz) = Self.unkey(k)
        mx += (Float(ix) + 0.5) * s.cellM
        mz += (Float(iz) + 0.5) * s.cellM
      }
      let count = Float(members.count)
      mx /= count; mz /= count
      // Length and width along the main axes of the cell positions.
      var cxx: Float = 0, czz: Float = 0, cxz: Float = 0
      for (k, _) in members {
        let (ix, iz) = Self.unkey(k)
        let dx = (Float(ix) + 0.5) * s.cellM - mx, dz = (Float(iz) + 0.5) * s.cellM - mz
        cxx += dx * dx; czz += dz * dz; cxz += dx * dz
      }
      let theta = 0.5 * atan2(2 * cxz, cxx - czz)
      let ux = cos(theta), uz = sin(theta)
      var minU = Float.greatestFiniteMagnitude, maxU = -Float.greatestFiniteMagnitude
      var minV = Float.greatestFiniteMagnitude, maxV = -Float.greatestFiniteMagnitude
      for (k, _) in members {
        let (ix, iz) = Self.unkey(k)
        let dx = (Float(ix) + 0.5) * s.cellM - mx, dz = (Float(iz) + 0.5) * s.cellM - mz
        let a = dx * ux + dz * uz, b = -dx * uz + dz * ux
        minU = min(minU, a); maxU = max(maxU, a); minV = min(minV, b); maxV = max(maxV, b)
      }
      let e1 = maxU - minU + s.cellM, e2 = maxV - minV + s.cellM
      let p95 = depths[min(depths.count - 1, Int(Float(depths.count - 1) * 0.95))]
      out.append(Hole(
        cells: members.count,
        areaM2: area,
        lengthM: max(e1, e2),
        widthM: min(e1, e2),
        maxDepthM: p95,
        meanDepthM: depths.reduce(0, +) / count,
        volumeM3: depths.reduce(Float(0)) { $0 + max(0, $1) } * cellArea,
        noiseM: members.reduce(Float(0)) { $0 + $1.1.sd } / count,
        samplesPerCell: Float(members.reduce(0) { $0 + Int($1.1.n) }) / count,
        centerX: mx,
        centerZ: mz))
    }
    return out.sorted { $0.areaM2 > $1.areaM2 }
  }
}
