import CoreGraphics
import CoreImage
import Vision

/// Finds candidate A4 sheets in the A4-check photo, so the user does not have to tap the corners.
///
/// Two methods, both kept as candidates (the app picks the one with the shape of an A4 sheet on the road):
/// 1. "bright": white paper on darker road. The photo is made grey and smaller (at most 960 px wide); at several
///    brightness levels each solid bright patch that does not touch the photo edge is traced, and the four-sided
///    shape with the largest area inside its outline gives the corners. Each patch is then traced again at full
///    size, at the brightness halfway between the paper and the road around it, and a straight line is fitted to
///    each side so the corners sit on the paper's corners (blur rounds them off). In tests on rendered road scenes
///    (Python copy, ml/tools/a4_sheet_finder_test.py) the corners were within 0.2–1.2 px.
/// 2. "vision": Apple Vision's rectangle detector.
/// Corners are fractions of the photo (0-1, origin top left). Not validated on the phone yet.
enum SheetFinder {
  static func find(_ image: CIImage, context: CIContext) -> [[String: Any]] {
    let img = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    var out: [[String: Any]] = []
    if let g = gray(img, context: context) { out += bright(g) }
    out += vision(img)
    return out
  }

  // MARK: - Apple Vision

  private static func vision(_ img: CIImage) -> [[String: Any]] {
    let req = VNDetectRectanglesRequest()
    req.minimumAspectRatio = 0.1
    req.maximumAspectRatio = 1.0
    req.minimumSize = 0.02
    req.quadratureTolerance = 45
    req.minimumConfidence = 0.3
    req.maximumObservations = 8
    do { try VNImageRequestHandler(ciImage: img, options: [:]).perform([req]) } catch { return [] }
    return (req.results ?? []).map { r in
      // Vision's origin is bottom left.
      let pts = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft].map { ["x": Double($0.x), "y": Double(1 - $0.y)] }
      return ["corners": pts, "source": "vision", "confidence": Double(r.confidence)]
    }
  }

  // MARK: - Bright patches

  private struct Gray {
    let w: Int
    let h: Int
    var px: [UInt8]
    func at(_ x: Int, _ y: Int) -> UInt8 { px[y * w + x] }
  }

  private struct Rect { let x0: Int, y0: Int, x1: Int, y1: Int }  // x1, y1 exclusive

  /// A solid patch of bright pixels: its pixels (index y·w + x of its picture) and bounding box.
  private struct Patch {
    var area = 0
    var sum = 0
    var touchesEdge = false
    var pixels: [Int] = []
    var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
  }

  /// Where a patch ends on each row and column (pixel indices; -1 where the patch has no pixel).
  private struct Outline {
    let minX: Int, minY: Int
    var rowMin: [Int], rowMax: [Int], colMin: [Int], colMax: [Int]
    init(_ p: Patch, width w: Int) {
      minX = p.minX; minY = p.minY
      let rows = p.maxY - p.minY + 1, cols = p.maxX - p.minX + 1
      rowMin = [Int](repeating: Int.max, count: rows); rowMax = [Int](repeating: -1, count: rows)
      colMin = [Int](repeating: Int.max, count: cols); colMax = [Int](repeating: -1, count: cols)
      for i in p.pixels {
        let x = i % w, y = i / w, r = y - p.minY, c = x - p.minX
        if x < rowMin[r] { rowMin[r] = x }
        if x > rowMax[r] { rowMax[r] = x }
        if y < colMin[c] { colMin[c] = y }
        if y > colMax[c] { colMax[c] = y }
      }
    }
  }

  /// The photo in grey, top row first.
  private static func gray(_ img: CIImage, context: CIContext) -> Gray? {
    guard let cg = context.createCGImage(img, from: img.extent) else { return nil }
    let w = cg.width, h = cg.height
    var px = [UInt8](repeating: 0, count: w * h)
    let ok = px.withUnsafeMutableBytes { buf -> Bool in
      guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    return ok ? Gray(w: w, h: h, px: px) : nil
  }

  private static func shrink(_ g: Gray, by f: Int) -> Gray {
    if f <= 1 { return g }
    let w = g.w / f, h = g.h / f
    var px = [UInt8](repeating: 0, count: w * h)
    for y in 0..<h {
      for x in 0..<w {
        var s = 0
        for dy in 0..<f { for dx in 0..<f { s += Int(g.px[(y * f + dy) * g.w + x * f + dx]) } }
        px[y * w + x] = UInt8(s / (f * f))
      }
    }
    return Gray(w: w, h: h, px: px)
  }

  /// Patches of pixels ≥ t inside `r` (all of them, or only the one holding `seed`), 4-connected.
  private static func patches(_ g: Gray, t: UInt8, in r: Rect, seed: (x: Int, y: Int)? = nil) -> [Patch] {
    let rw = r.x1 - r.x0, rh = r.y1 - r.y0
    guard rw > 0, rh > 0 else { return [] }
    var seen = [Bool](repeating: false, count: rw * rh)
    var stack: [Int] = []
    func push(_ x: Int, _ y: Int) {
      let j = (y - r.y0) * rw + (x - r.x0)
      if !seen[j] && g.at(x, y) >= t { seen[j] = true; stack.append(j) }
    }
    func fill(_ sx: Int, _ sy: Int) -> Patch {
      var p = Patch()
      push(sx, sy)
      while let i = stack.popLast() {
        let x = i % rw + r.x0, y = i / rw + r.y0
        p.area += 1
        p.sum += Int(g.at(x, y))
        p.pixels.append(y * g.w + x)
        p.minX = min(p.minX, x); p.maxX = max(p.maxX, x); p.minY = min(p.minY, y); p.maxY = max(p.maxY, y)
        if x == r.x0 || y == r.y0 || x == r.x1 - 1 || y == r.y1 - 1 { p.touchesEdge = true }
        if x > r.x0 { push(x - 1, y) }
        if x < r.x1 - 1 { push(x + 1, y) }
        if y > r.y0 { push(x, y - 1) }
        if y < r.y1 - 1 { push(x, y + 1) }
      }
      return p
    }
    if let s = seed {
      guard s.x >= r.x0, s.x < r.x1, s.y >= r.y0, s.y < r.y1, g.at(s.x, s.y) >= t else { return [] }
      return [fill(s.x, s.y)]
    }
    var out: [Patch] = []
    for y in r.y0..<r.y1 {
      for x in r.x0..<r.x1 where !seen[(y - r.y0) * rw + (x - r.x0)] && g.at(x, y) >= t {
        out.append(fill(x, y))
      }
    }
    return out
  }

  private static func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
    Double((a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x))
  }

  private static func area(_ p: [CGPoint]) -> Double {
    var s = 0.0
    for i in 0..<p.count { let a = p[i], b = p[(i + 1) % p.count]; s += Double(a.x * b.y - b.x * a.y) }
    return abs(s) / 2
  }

  /// Convex outline of a patch, from the pixel squares at each row's ends.
  private static func hull(_ o: Outline) -> [CGPoint] {
    var pts: [CGPoint] = []
    for r in 0..<o.rowMin.count where o.rowMax[r] >= 0 {
      let y = CGFloat(o.minY + r), a = CGFloat(o.rowMin[r]), b = CGFloat(o.rowMax[r] + 1)
      pts += [CGPoint(x: a, y: y), CGPoint(x: a, y: y + 1), CGPoint(x: b, y: y), CGPoint(x: b, y: y + 1)]
    }
    pts.sort { $0.x < $1.x || ($0.x == $1.x && $0.y < $1.y) }
    if pts.count < 3 { return pts }
    var lower: [CGPoint] = [], upper: [CGPoint] = []
    for q in pts {
      while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], q) <= 0 { lower.removeLast() }
      lower.append(q)
    }
    for q in pts.reversed() {
      while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], q) <= 0 { upper.removeLast() }
      upper.append(q)
    }
    return Array(lower.dropLast() + upper.dropLast())
  }

  /// The largest four-sided shape with its corners on the outline's corners.
  private static func quad(_ h: [CGPoint]) -> [CGPoint]? {
    let n = h.count
    if n < 4 { return nil }
    let tri = { (a: CGPoint, b: CGPoint, c: CGPoint) in abs(cross(a, b, c)) / 2 }
    var best = -1.0, res: [CGPoint] = []
    for i in 0..<n {
      for k in (i + 2)..<(i + n - 1) where k < i + n {
        let a = h[i], c = h[k % n]
        var bj = -1.0, bp = a
        for j in (i + 1)..<k { let v = tri(a, h[j % n], c); if v > bj { bj = v; bp = h[j % n] } }
        var bl = -1.0, bq = a
        for l in (k + 1)..<(i + n) { let v = tri(a, h[l % n], c); if v > bl { bl = v; bq = h[l % n] } }
        if bj + bl > best { best = bj + bl; res = [a, bp, c, bq] }
      }
    }
    return res.count == 4 ? res : nil
  }

  /// Corners of a patch if it is solid and four-sided enough to be a sheet.
  private static func sheetCorners(_ p: Patch, _ o: Outline) -> [CGPoint]? {
    let h = hull(o)
    guard let q = quad(h) else { return nil }
    let qa = area(q)
    guard qa > 0 else { return nil }
    let fill = Double(p.area) / qa, extra = area(h) / qa
    guard fill > 0.8, fill < 1.25, extra < 1.12 else { return nil }
    for i in 0..<4 { let a = q[i], b = q[(i + 1) % 4]; if hypot(a.x - b.x, a.y - b.y) < 5 { return nil } }
    return q
  }

  /// Moves the corners onto the patch's straight edges: a line is fitted to the edge pixels of each side (away from
  /// the corners, which blur rounds off), and the corners are where the lines meet. Keeps `q` if a fit fails.
  private static func refine(_ o: Outline, _ q: [CGPoint]) -> [CGPoint] {
    var pts: [(Double, Double)] = []
    for r in 0..<o.rowMin.count where o.rowMax[r] >= 0 {
      let y = Double(o.minY + r) + 0.5
      pts.append((Double(o.rowMin[r]), y)); pts.append((Double(o.rowMax[r] + 1), y))
    }
    for c in 0..<o.colMin.count where o.colMax[c] >= 0 {
      let x = Double(o.minX + c) + 0.5
      pts.append((x, Double(o.colMin[c]))); pts.append((x, Double(o.colMax[c] + 1)))
    }
    var lines: [(Double, Double, Double, Double)] = []  // point and direction
    for i in 0..<4 {
      let a = q[i], b = q[(i + 1) % 4]
      let ax = Double(a.x), ay = Double(a.y), dx = Double(b.x - a.x), dy = Double(b.y - a.y)
      let len = hypot(dx, dy)
      guard len > 0 else { return q }
      let ux = dx / len, uy = dy / len
      let sel = pts.filter { pt in
        let off = abs((pt.0 - ax) * uy - (pt.1 - ay) * ux), along = (pt.0 - ax) * ux + (pt.1 - ay) * uy
        return off < 3 && along > 0.15 * len && along < 0.85 * len
      }
      guard sel.count >= 5 else { return q }
      let n = Double(sel.count)
      let mx = sel.reduce(0) { $0 + $1.0 } / n, my = sel.reduce(0) { $0 + $1.1 } / n
      var sxx = 0.0, syy = 0.0, sxy = 0.0
      for (x, y) in sel { sxx += (x - mx) * (x - mx); syy += (y - my) * (y - my); sxy += (x - mx) * (y - my) }
      let th = 0.5 * atan2(2 * sxy, sxx - syy)
      lines.append((mx, my, cos(th), sin(th)))
    }
    var out: [CGPoint] = []
    for i in 0..<4 {
      let (x1, y1, a1, b1) = lines[(i + 3) % 4], (x2, y2, a2, b2) = lines[i]
      let den = a1 * b2 - b1 * a2
      guard abs(den) > 1e-6 else { return q }
      let t = ((x2 - x1) * b2 - (y2 - y1) * a2) / den
      let c = CGPoint(x: x1 + t * a1, y: y1 + t * b1)
      guard hypot(c.x - q[i].x, c.y - q[i].y) <= 10 else { return q }
      out.append(c)
    }
    return out
  }

  private static func bright(_ full: Gray) -> [[String: Any]] {
    let f = max(1, Int((Double(full.w) / 960).rounded(.up)))
    let g = shrink(full, by: f)
    // Brightness levels: from the picture's own brightness spread.
    var hist = [Int](repeating: 0, count: 256)
    for v in g.px { hist[Int(v)] += 1 }
    func pct(_ q: Double) -> UInt8 {
      let target = Int(Double(g.px.count) * q)
      var c = 0
      for v in 0..<256 { c += hist[v]; if c >= target { return UInt8(v) } }
      return 255
    }
    let levels = Set([0.8, 0.9, 0.95, 0.98, 0.995].map { max(pct($0), 60) }).sorted()
    let whole = Rect(x0: 0, y0: 0, x1: g.w, y1: g.h)
    var found: [[CGPoint]] = []
    var out: [[String: Any]] = []
    let maxArea = Int(0.2 * Double(g.w * g.h))
    for t in levels {
      let ps = patches(g, t: t, in: whole).filter { !$0.touchesEdge && $0.area >= 60 && $0.area <= maxArea }
        .sorted { $0.area > $1.area }.prefix(12)
      for p in ps {
        guard let q = sheetCorners(p, Outline(p, width: g.w)) else { continue }
        // Road brightness around the patch, then the level halfway between paper and road.
        let xs = q.map { Int($0.x) }, ys = q.map { Int($0.y) }
        let ring = Rect(x0: max(0, xs.min()! - 4), y0: max(0, ys.min()! - 4),
                        x1: min(g.w, xs.max()! + 5), y1: min(g.h, ys.max()! + 5))
        var os = 0, on = 0
        for y in ring.y0..<ring.y1 {
          for x in ring.x0..<ring.x1 where g.at(x, y) < t { os += Int(g.at(x, y)); on += 1 }
        }
        let inside = Double(p.sum) / Double(p.area), outside = on > 0 ? Double(os) / Double(on) : 0
        guard inside - outside >= 25 else { continue }
        // Full-size trace at the halfway level, seeded at the patch's own pixel.
        let mid = UInt8((inside + outside) / 2)
        let pad = 3 * f + 4
        let box = Rect(x0: max(0, xs.min()! * f - pad), y0: max(0, ys.min()! * f - pad),
                       x1: min(full.w, xs.max()! * f + pad), y1: min(full.h, ys.max()! * f + pad))
        var corners = q.map { CGPoint(x: $0.x * CGFloat(f), y: $0.y * CGFloat(f)) }
        var source = "bright-coarse"
        // Seed: the patch's pixel nearest its middle, at full size.
        let cx = q.reduce(0) { $0 + $1.x } / 4, cy = q.reduce(0) { $0 + $1.y } / 4
        var si = p.pixels[0], sd = CGFloat.greatestFiniteMagnitude
        for i in p.pixels {
          let d = hypot(CGFloat(i % g.w) + 0.5 - cx, CGFloat(i / g.w) + 0.5 - cy)
          if d < sd { sd = d; si = i }
        }
        let seed = (x: (si % g.w) * f + f / 2, y: (si / g.w) * f + f / 2)
        if let fp = patches(full, t: mid, in: box, seed: seed).first, !fp.touchesEdge {
          let fo = Outline(fp, width: full.w)
          if let fq = sheetCorners(fp, fo) {
            corners = refine(fo, fq)
            source = "bright"
          }
        }
        // Same sheet found at another level: keep the first.
        let tol = CGFloat(full.w) * 0.01
        let same = { (o: [CGPoint]) in
          corners.allSatisfy { c in o.contains { hypot($0.x - c.x, $0.y - c.y) < tol } }
        }
        if found.contains(where: same) { continue }
        found.append(corners)
        out.append([
          "corners": corners.map { ["x": Double($0.x) / Double(full.w), "y": Double($0.y) / Double(full.h)] },
          "source": source,
          "confidence": min(1, (inside - outside) / 100),
        ])
        if out.count >= 20 { return out }
      }
    }
    return out
  }
}
