import AVFoundation
import Foundation
import UIKit

/// Records one ride into its own folder:
///   clean.mov         the camera video as it came in (no boxes), for training later
///   detections.jsonl  one line per checked frame: time (s from start) + the model's boxes
///   motion.jsonl      30 lines per second: t, gravity (gx gy gz, in g), camera tilt down and lean (degrees),
///                     user acceleration (ax ay az, in g, gravity removed; bumps show here)
///   gps.jsonl         one line per GPS fix: unix time, t (s from start), lat, lon, accuracy, speed, course
///                     (direction of travel) and compass heading (true and magnetic), each with its accuracy
///   potholes.jsonl    one line per pothole: its tracked id, times, best box, GPS at that moment, photo name
///                     and (test build) "size": camera size of the box at that moment, when calibrated
///                     and (LiDAR app) "lidar": depth, size and volume measured by the LiDAR
///   potholes/<id>_depth.f32 (LiDAR app) the depth map behind that measurement
///   potholes/<id>.jpg the best photo of each pothole (sharp, not cut off; see keepPhoto)
///   depth.jsonl       (written after the ride by VideoDepth) depth of each pothole from the video
///   ride.json         lens, model, frame rate, start time, first-frame time, frame size, orientation
/// Video frames are appended on the capture queue; detection lines arrive from the
/// inference queue and are written on a private queue.
final class RideRecorder {
  let folder: URL
  let videoURL: URL
  let logURL: URL
  let gpsURL: URL
  let potholesURL: URL
  let motionURL: URL
  let photosFolder: URL
  private let metaURL: URL
  private var meta: [String: Any] = [:]
  let upsideDown: Bool

  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let logQueue = DispatchQueue(label: "road-detector.log")
  private let lock = NSLock()
  private var log: FileHandle?
  private var gps: FileHandle?
  private var potholeLog: FileHandle?
  private var motionLog: FileHandle?
  /// Cracks and manhole covers: the same kind of record as a pothole, kept in their own file (others.jsonl) so that
  /// everything that reads potholes.jsonl still finds potholes only.
  private var othersLog: FileHandle?
  /// GPS fixes so far (guarded by `lock`), used to place each pothole at the time it was seen.
  private var fixes: [RideLocation.Fix] = []
  /// Wall-clock time (s since 1970) of the first recorded frame: links GPS fixes to video time.
  private var firstFrameUnix: Double?
  private var startPTS: CMTime = .invalid
  private var finishing = false
  private(set) var framesWritten = 0
  private(set) var linesWritten = 0

  init(width: Int, height: Int, upsideDown: Bool, bitRate: Int, meta: [String: Any]) throws {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    folder = docs.appendingPathComponent("Rides").appendingPathComponent(fmt.string(from: Date()))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    videoURL = folder.appendingPathComponent("clean.mov")
    logURL = folder.appendingPathComponent("detections.jsonl")
    gpsURL = folder.appendingPathComponent("gps.jsonl")
    potholesURL = folder.appendingPathComponent("potholes.jsonl")
    motionURL = folder.appendingPathComponent("motion.jsonl")
    photosFolder = folder.appendingPathComponent("potholes")
    try FileManager.default.createDirectory(at: photosFolder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("others"), withIntermediateDirectories: true)
    metaURL = folder.appendingPathComponent("ride.json")
    self.upsideDown = upsideDown

    writer = try AVAssetWriter(outputURL: videoURL, fileType: .mov)
    // Write the movie in 10 s fragments so a ride still plays (up to the last fragment)
    // if the app is killed or the phone shuts down from heat before Stop.
    writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
    input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: width,
      AVVideoHeightKey: height,
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: bitRate,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
      ],
    ])
    input.expectsMediaDataInRealTime = true
    // Frames are stored as the sensor delivers them; playback turns them upright.
    input.transform = upsideDown ? CGAffineTransform(rotationAngle: .pi) : .identity
    guard writer.canAdd(input) else { throw NSError(domain: "RoadDetector", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video input"]) }
    writer.add(input)

    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    log = try FileHandle(forWritingTo: logURL)
    FileManager.default.createFile(atPath: gpsURL.path, contents: nil)
    gps = try FileHandle(forWritingTo: gpsURL)
    FileManager.default.createFile(atPath: potholesURL.path, contents: nil)
    potholeLog = try FileHandle(forWritingTo: potholesURL)
    FileManager.default.createFile(atPath: motionURL.path, contents: nil)
    motionLog = try FileHandle(forWritingTo: motionURL)
    let othersURL = folder.appendingPathComponent("others.jsonl")
    FileManager.default.createFile(atPath: othersURL.path, contents: nil)
    othersLog = try FileHandle(forWritingTo: othersURL)

    var info = meta
    info["started"] = ISO8601DateFormatter().string(from: Date())
    info["width"] = width
    info["height"] = height
    info["upside_down"] = upsideDown
    info["box_coordinates"] = "normalised 0-1 in the stored video frame (before the playback rotation), x right, y down"
    self.meta = info
    try writeMeta()
  }

  private func writeMeta() throws {
    let data = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: metaURL)
  }

  /// Capture queue.
  func append(_ sampleBuffer: CMSampleBuffer) {
    lock.lock(); defer { lock.unlock() }
    if finishing { return }
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    if writer.status == .unknown {
      guard writer.startWriting() else { return }
      writer.startSession(atSourceTime: pts)
      startPTS = pts
      // Wall-clock time the frame was captured (not delivered): frame timestamps use the host clock,
      // and stabilisation delays delivery, so subtract that delay.
      firstFrameUnix = Date().timeIntervalSince1970 - max(0, CACurrentMediaTime() - CMTimeGetSeconds(pts))
    }
    guard writer.status == .writing, input.isReadyForMoreMediaData else { return }
    if input.append(sampleBuffer) { framesWritten += 1 }
  }

  /// Seconds since the first recorded frame, or nil before recording started.
  func seconds(at pts: CMTime) -> Double? {
    lock.lock(); defer { lock.unlock() }
    guard startPTS.isValid else { return nil }
    return CMTimeGetSeconds(CMTimeSubtract(pts, startPTS))
  }

  /// Inference queue. `tracks[i]` is the tracked object id given to `dets[i]` (same order), if known.
  func logDetections(_ dets: [Detection], tracks: [Int] = [], at pts: CMTime) {
    guard let t = seconds(at: pts), t >= 0 else { return }
    let boxes: [[String: Any]] = dets.enumerated().map { i, d in
      var b = d.json()
      if i < tracks.count { b["track"] = tracks[i] }
      return b
    }
    let line: [String: Any] = ["t": (t * 1000).rounded() / 1000, "boxes": boxes]
    logQueue.async { [weak self] in
      guard let self, let handle = self.log,
            var data = try? JSONSerialization.data(withJSONObject: line) else { return }
      data.append(0x0A)
      handle.write(data)
      self.linesWritten += 1
    }
  }

  /// Main thread (from `RideLocation`). Fixes that arrive before the first video frame have no `t` yet.
  func logLocation(_ f: RideLocation.Fix) {
    lock.lock()
    let first = firstFrameUnix
    fixes.append(f)
    lock.unlock()
    var line: [String: Any] = ["unix_ms": (f.unix * 1000).rounded(), "lat": f.lat, "lon": f.lon]
    if let first { line["t"] = ((f.unix - first) * 1000).rounded() / 1000 }
    if let v = f.accuracy { line["accuracy_m"] = v }
    if let v = f.speed { line["speed_mps"] = v }
    if let v = f.speedAccuracy { line["speed_accuracy_mps"] = v }
    if let v = f.course { line["course_deg"] = v }
    if let v = f.courseAccuracy { line["course_accuracy_deg"] = v }
    if let v = f.altitude { line["altitude_m"] = v }
    if let v = f.trueHeading { line["true_heading_deg"] = v }
    if let v = f.magneticHeading { line["magnetic_heading_deg"] = v }
    if let v = f.headingAccuracy { line["heading_accuracy_deg"] = v }
    logQueue.async { [weak self] in
      guard let self, let handle = self.gps,
            var data = try? JSONSerialization.data(withJSONObject: line) else { return }
      data.append(0x0A)
      handle.write(data)
    }
  }

  /// Where the phone was `t` seconds into the video: straight-line interpolation between the GPS fixes
  /// either side, or the nearest fix if it is at most 2 s away. This is the phone's position; the pothole
  /// itself is a few metres ahead (the camera offset is added later, once the mount is calibrated).
  func position(at t: Double) -> [String: Any] {
    lock.lock()
    let first = firstFrameUnix
    let all = fixes
    lock.unlock()
    guard let first, !all.isEmpty else { return ["gps_method": "none"] }
    let u = first + t
    var before: RideLocation.Fix?
    var after: RideLocation.Fix?
    for f in all {
      if f.unix <= u, before == nil || f.unix > before!.unix { before = f }
      if f.unix >= u, after == nil || f.unix < after!.unix { after = f }
    }
    var out: [String: Any] = [:]
    let near: RideLocation.Fix
    if let a = before, let b = after, b.unix - a.unix <= 5 {
      let k = b.unix > a.unix ? (u - a.unix) / (b.unix - a.unix) : 0
      out["lat"] = a.lat + k * (b.lat - a.lat)
      out["lon"] = a.lon + k * (b.lon - a.lon)
      out["gps_method"] = "interpolated"
      out["gps_gap_s"] = ((b.unix - a.unix) * 100).rounded() / 100
      near = k < 0.5 ? a : b
    } else {
      let candidates = [before, after].compactMap { $0 }
      guard let n = candidates.min(by: { abs($0.unix - u) < abs($1.unix - u) }), abs(n.unix - u) <= 2 else {
        return ["gps_method": "none"]
      }
      out["lat"] = n.lat
      out["lon"] = n.lon
      out["gps_method"] = "nearest"
      out["gps_gap_s"] = (abs(n.unix - u) * 100).rounded() / 100
      near = n
    }
    if let v = near.accuracy { out["gps_accuracy_m"] = v }
    if let v = near.speed { out["speed_mps"] = v }
    if let v = near.course { out["course_deg"] = v }
    if let v = near.courseAccuracy { out["course_accuracy_deg"] = v }
    out["position_of"] = "phone"
    return out
  }

  /// Inference queue. One finished pothole: its record goes to potholes.jsonl and its photo (if any) to
  /// potholes/<id>.jpg; a crack or manhole cover goes to others.jsonl and others/<id>.jpg. JPEG encoding
  /// happens on the log queue, off the inference queue.
  /// The stabiliser's times are frame timestamps (seconds on the camera clock); here they become seconds
  /// from the start of the video, like `t` in detections.jsonl.
  /// `size`: camera size at the closest clear view (test build; nil when the vehicle is not calibrated).
  func logPothole(_ p: LabelStabiliser.Finished, photo: CGImage?, photoT: Double? = nil, size: [String: Any]? = nil, depth: DepthTrack? = nil) {
    lock.lock()
    let s0 = startPTS.isValid ? CMTimeGetSeconds(startPTS) : nil
    lock.unlock()
    guard let s0 else { return }
    func rel(_ x: Double) -> Double { ((x - s0) * 1000).rounded() / 1000 }
    let tBest = p.bestT - s0
    var line: [String: Any] = [
      "id": p.id,
      "class": Detector.className(p.label),
      "t_first": rel(p.firstT),
      "t_last": rel(p.lastT),
      "t_best": rel(p.bestT),
      "frames_seen": p.hits,
      "conf_best": (Double(p.bestConf) * 1000).rounded() / 1000,
      "view_clear": p.viewClear,
      "box": [
        "x1": Double(p.bestRect.minX), "y1": Double(p.bestRect.minY),
        "x2": Double(p.bestRect.maxX), "y2": Double(p.bestRect.maxY),
      ],
    ]
    for (k, v) in position(at: tBest) { line[k] = v }
    if let size { line["size"] = size }
    // LiDAR app: the readings, and the closest depth map so the measurement can be repeated on the laptop.
    let mapName = "potholes/\(p.id)_depth.f32"
    var mapData: Data?
    if let depth {
      var d = depth.record
      if let m = depth.map {
        mapData = m.values.withUnsafeBytes { Data($0) }
        let r = depth.mapRect
        d["map"] = ["file": mapName, "width": m.width, "height": m.height, "fx": m.fx, "fy": m.fy, "cx": m.cx,
                    "cy": m.cy, "t": rel(m.time), "unit": "metres, float32, row by row",
                    "box": [Double(r.minX), Double(r.minY), Double(r.maxX), Double(r.maxY)]] as [String: Any]
      }
      line["lidar"] = d
    }
    let mapURL = folder.appendingPathComponent(mapName)
    let isPothole = p.label == 0
    let name = "\(isPothole ? "potholes" : "others")/\(p.id).jpg"
    if photo != nil {
      line["photo"] = name
      if let photoT { line["t_photo"] = rel(photoT) }
    }
    let url = folder.appendingPathComponent(name)
    logQueue.async { [weak self] in
      guard let self, let handle = isPothole ? self.potholeLog : self.othersLog else { return }
      if let photo, let jpg = UIImage(cgImage: photo).jpegData(compressionQuality: 0.8) {
        try? jpg.write(to: url)
      }
      if let mapData { try? mapData.write(to: mapURL) }
      guard var data = try? JSONSerialization.data(withJSONObject: line) else { return }
      data.append(0x0A)
      handle.write(data)
    }
  }

  /// One motion sample (any queue). Written only once the video has started, with t on the video's clock.
  func logMotion(_ m: RideMotion.Sample) {
    lock.lock()
    let start = startPTS
    lock.unlock()
    guard start.isValid else { return }
    let t = m.time - CMTimeGetSeconds(start)
    guard t >= 0 else { return }
    let a = RideMotion.angles(gx: m.gx, gy: m.gy, gz: m.gz)
    func r(_ v: Double, _ k: Double = 10000) -> Double { (v * k).rounded() / k }
    let line: [String: Any] = [
      "t": r(t, 1000),
      "gx": r(m.gx), "gy": r(m.gy), "gz": r(m.gz),
      "tilt_down_deg": r(a.tiltDown, 100), "lean_deg": r(a.lean, 100),
      "ax": r(m.ax), "ay": r(m.ay), "az": r(m.az),
    ]
    logQueue.async { [weak self] in
      guard let handle = self?.motionLog, var data = try? JSONSerialization.data(withJSONObject: line) else { return }
      data.append(0x0A)
      handle.write(data)
    }
  }

  func finish(_ done: @escaping (Error?) -> Void) {
    lock.lock()
    finishing = true
    let status = writer.status
    let first = firstFrameUnix
    lock.unlock()
    logQueue.sync {
      try? log?.close()
      log = nil
      try? gps?.close()
      gps = nil
      try? potholeLog?.close()
      potholeLog = nil
      try? motionLog?.close()
      motionLog = nil
      try? othersLog?.close()
      othersLog = nil
      meta["stopped"] = ISO8601DateFormatter().string(from: Date())
      if let first {
        meta["first_frame_unix"] = first
        meta["duration_s"] = (max(0, Date().timeIntervalSince1970 - first) * 10).rounded() / 10
      }
      try? writeMeta()
    }
    guard status == .writing else {
      done(writer.error ?? NSError(domain: "RoadDetector", code: 2, userInfo: [NSLocalizedDescriptionKey: "No video frames were recorded"]))
      return
    }
    input.markAsFinished()
    writer.finishWriting { [weak self] in
      done(self?.writer.status == .completed ? nil : self?.writer.error)
    }
  }
}
