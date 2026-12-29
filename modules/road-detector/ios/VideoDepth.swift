import AVFoundation
import Foundation

/// Depth of each recorded pothole from the ride's own video, after the ride (no LiDAR, works in every app variant).
/// The maths is in RoadParallax.c; this file finds the frames, the tilt and the camera height.
///
/// Reads clean.mov, potholes.jsonl, motion.jsonl and ride.json; writes depth.jsonl (one line per pothole). The
/// recording and the other logs are only read, so it can be repeated. Not validated against a ruler yet, apart from
/// one pothole filmed by hand (ml/tools/video_depth_test).
enum VideoDepth {
  static let fileName = "depth.jsonl"

  private static var running = Set<String>()
  private static let lock = NSLock()

  /// `progress` 0-1. `done`: how many potholes got a depth, out of how many; or the error.
  static func run(folder: URL, progress: @escaping (Double) -> Void, done: @escaping (Int, Int, Error?) -> Void) {
    lock.lock()
    let busy = running.contains(folder.path)
    if !busy { running.insert(folder.path) }
    lock.unlock()
    if busy { done(0, 0, fail("The depths of this ride are already being measured")); return }
    DispatchQueue.global(qos: .utility).async {
      defer { lock.lock(); running.remove(folder.path); lock.unlock() }
      do {
        let (good, all) = try measureRide(folder, progress: progress)
        done(good, all, nil)
      } catch {
        done(0, 0, error)
      }
    }
  }

  private static func fail(_ why: String) -> NSError {
    NSError(domain: "RoadDetector", code: 20, userInfo: [NSLocalizedDescriptionKey: why])
  }

  private static func measureRide(_ folder: URL, progress: (Double) -> Void) throws -> (Int, Int) {
    let potholes = RideStore.lines(folder.appendingPathComponent("potholes.jsonl"))
    let meta = RideStore.object(folder.appendingPathComponent("ride.json")) ?? [:]
    let asset = AVURLAsset(url: folder.appendingPathComponent("clean.mov"))
    guard let track = asset.tracks(withMediaType: .video).first else { throw fail("The ride's video cannot be opened") }
    guard let fov = meta["field_of_view_deg"] as? Double, fov > 1 else {
      throw fail("This ride was recorded before the app saved the lens view, so its depths cannot be measured")
    }
    let motion = RideStore.lines(folder.appendingPathComponent("motion.jsonl"))
    let height = cameraHeightCm(meta)
    var out = Data()
    var good = 0
    for (i, p) in potholes.enumerated() {
      progress(Double(i) / Double(max(1, potholes.count)))
      guard let id = p["id"] as? Int else { continue }
      var line: [String: Any]
      // Free the video frames after every pothole, not at the end of the ride.
      line = try autoreleasepool { try measure(p, asset: asset, track: track, fov: fov, motion: motion) }
      line["id"] = id
      if line["issue"] == nil {
        good += 1
        // The LiDAR measures the camera height itself; use it when the vehicle was not calibrated.
        let fromLidar = (p["lidar"] as? [String: Any])?["camera_height_cm"] as? Double
        if let h = height?.cm ?? fromLidar {
          line["height_cm"] = h
          line["height_from"] = height?.source ?? "LiDAR"
          for k in ["typical", "deep", "low", "high", "beside_left", "beside_right"] {
            if let v = line[k] as? Double { line[k + "_cm"] = (v * h * 10).rounded() / 10 }
          }
        }
      }
      out.append(try JSONSerialization.data(withJSONObject: line))
      out.append(0x0A)
    }
    try out.write(to: folder.appendingPathComponent(fileName), options: .atomic)
    progress(1)
    return (good, potholes.count)
  }

  /// The height saved for the vehicle (tape, LiDAR, or the A4 fit if it was chosen), as in `sizingInfo` in
  /// src/state/setup.ts. A fitted A4 height that was never chosen is only used when there is no other.
  private static func cameraHeightCm(_ meta: [String: Any]) -> (cm: Double, source: String)? {
    guard let setup = meta["setup"] as? [String: Any] else { return nil }
    if let h = setup["cameraHeightCm"] as? Double, h > 0 {
      return (h, setup["heightFrom"] as? String ?? "not recorded")
    }
    if let a4 = setup["a4"] as? [String: Any], let h = a4["fitHeightCm"] as? Double, h > 0 { return (h, "A4 check") }
    return nil
  }

  /// One pothole: about 0.45 s of video before its closest clear view and 0.15 s after. When the vehicle was too
  /// slow for that, once more with twice the time.
  private static func measure(_ p: [String: Any], asset: AVAsset, track: AVAssetTrack, fov: Double,
                              motion: [[String: Any]]) throws -> [String: Any] {
    guard let t = p["t_best"] as? Double, let b = p["box"] as? [String: Any], let x0 = b["x1"] as? Double,
          let y0 = b["y1"] as? Double, let x1 = b["x2"] as? Double, let y1 = b["y2"] as? Double else {
      return ["issue": "no box in the record"]
    }
    let down = gravity(motion, at: t)
    var line: [String: Any] = [:]
    for stretch in [1.0, 2.0] {
      let f = try frames(asset: asset, track: track, from: t - 0.45 * stretch, to: t + 0.15 * stretch,
                         every: 0.05 * stretch, keep: t)
      guard let ref = f.reference, f.pictures.count >= 3 else { return ["issue": "no video at this moment"] }
      let w = Double(f.width), h = Double(f.height)
      let focal = w / 2 / tan(fov * .pi / 360)
      let box = [x0 * w, y0 * h, x1 * w, y1 * h]
      var d = RMDepth()
      let rows: [UnsafePointer<UInt8>?] = f.pictures.map { UnsafePointer<UInt8>($0) }
      // The pictures are freed with `f`, so it must live until the C code is done.
      let code: Int32 = withExtendedLifetime(f) {
        rm_pothole_depth(rows, Int32(rows.count), Int32(ref), Int32(f.width), Int32(f.height), Int32(f.width),
                         focal, focal, w / 2, h / 2, down, box, &d)
      }
      line = record(d, code: code, stretch: stretch)
      // A check on the camera height: the video gives the movement in camera heights, GPS gives it in metres.
      // Rough (GPS speed, lens view), so it is only used to notice a height that is clearly wrong.
      let far = Int(d.baseline_frame)
      if [Int32(RM_OK.rawValue), Int32(RM_UNSTEADY.rawValue), Int32(RM_FEW_HOLE_POINTS.rawValue)].contains(code),
         let v = p["speed_mps"] as? Double, v >= 2, d.baseline >= 0.3, far >= 0, far < f.times.count {
        line["gps_height_cm"] = (v * abs(f.times[far] - f.times[ref]) / d.baseline * 1000).rounded() / 10
      }
      if code != Int32(RM_NOT_ENOUGH_MOTION.rawValue) { break }
    }
    return line
  }

  private static func record(_ d: RMDepth, code: Int32, stretch: Double) -> [String: Any] {
    func r(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }
    var line: [String: Any] = ["frames": Int(d.frames_used), "road_points": Int(d.road_points),
                               "hole_points": Int(d.hole_points), "seconds": 0.6 * stretch]
    let steady = code == Int32(RM_OK.rawValue)
    if steady || code == Int32(RM_UNSTEADY.rawValue) {
      // In camera heights; the "_cm" values are added when the height is known.
      line["typical"] = r(d.depth_median)
      line["deep"] = r(d.depth_p90)
      line["low"] = r(d.depth_low)
      line["high"] = r(d.depth_high)
      line["road_scatter"] = r(d.road_scatter)
      line["baseline"] = r(d.baseline)
      line["normal"] = [r(d.normal.0), r(d.normal.1), r(d.normal.2)]
      if d.beside_left.isFinite { line["beside_left"] = r(d.beside_left) }
      if d.beside_right.isFinite { line["beside_right"] = r(d.beside_right) }
    }
    if !steady { line["issue"] = reason(code) }
    return line
  }

  private static func reason(_ code: Int32) -> String {
    switch code {
    case Int32(RM_FEW_ROAD_POINTS.rawValue): return "too little clear road around it"
    case Int32(RM_NOT_ENOUGH_MOTION.rawValue): return "the camera hardly moved"
    case Int32(RM_ROAD_NOT_FLAT.rawValue): return "the road around it is not flat enough"
    case Int32(RM_FEW_HOLE_POINTS.rawValue): return "the hole is too blurred, dark or smooth"
    case Int32(RM_UNSTEADY.rawValue): return "the frames do not agree"
    default: return "the box is too small"
    }
  }

  /// Gravity in camera axes around time t (0.3 s each side); a normal mount (15° down) for rides without motion.jsonl.
  private static func gravity(_ motion: [[String: Any]], at t: Double) -> [Double] {
    var g = SIMD3<Double>(0, 0, 0)
    for m in motion {
      guard let mt = m["t"] as? Double, abs(mt - t) <= 0.3, let x = m["gx"] as? Double, let y = m["gy"] as? Double,
            let z = m["gz"] as? Double else { continue }
      g += SIMD3(x, y, z)
    }
    guard (g * g).sum() > 1e-6 else { return [0, 0.966, 0.259] }
    let c = PotholeSizer.gravityInCamera(g, offsetDeg: 0)
    return [c.x, c.y, c.z]
  }

  /// Grey pictures in plain memory, because the C code takes an array of pointers. Freed with the object.
  private final class Frames {
    var pictures: [UnsafeMutablePointer<UInt8>] = []
    var times: [Double] = []
    var reference: Int?
    var width = 0
    var height = 0

    deinit { pictures.forEach { $0.deallocate() } }
  }

  /// Grey pictures from the video, about one per `every` seconds, always including the one closest to `keep`.
  /// Times count from the start of the video, as in potholes.jsonl.
  private static func frames(asset: AVAsset, track: AVAssetTrack, from: Double, to: Double, every: Double,
                             keep: Double) throws -> Frames {
    let reader = try AVAssetReader(asset: asset)
    // potholes.jsonl counts from the first frame, which may not be at 0 in the file.
    let zero = max(0, CMTimeGetSeconds(track.timeRange.start))
    let start = max(0, from) + zero, to = to + zero, keep = keep + zero
    reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                   end: CMTime(seconds: max(to, start + 0.1), preferredTimescale: 600))
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw fail("The ride's video cannot be read") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? fail("The ride's video cannot be read") }
    defer { reader.cancelReading() }

    let frame = 1 / Double(max(1, track.nominalFrameRate))
    let f = Frames()
    var last = -Double.infinity
    while let sample = output.copyNextSampleBuffer() {
      guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
      let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
      let isRef = f.reference == nil && t >= keep - frame / 2
      guard isRef || t - last >= every - frame / 2 else { continue }
      if isRef { f.reference = f.pictures.count }
      last = t
      f.times.append(t)
      CVPixelBufferLockBaseAddress(pb, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
      guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { throw fail("A video frame cannot be read") }
      let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
      let row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
      f.width = w
      f.height = h
      let grey = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h)
      for y in 0..<h { memcpy(grey + y * w, base + y * row, w) }
      f.pictures.append(grey)
      if f.pictures.count >= 24 { break }   // the most RoadParallax.c takes
    }
    if reader.status == .failed { throw reader.error ?? fail("The ride's video cannot be read") }
    return f
  }
}
