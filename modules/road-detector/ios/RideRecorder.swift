import AVFoundation
import Foundation

/// Records one ride into its own folder:
///   clean.mov         the camera video as it came in (no boxes), for training later
///   detections.jsonl  one line per checked frame: time (s from start) + the model's boxes
///   gps.jsonl         one line per GPS fix from the app: unix time, t (s from start), lat, lon, accuracy, speed
///   ride.json         lens, model, start time, first-frame time, frame size, orientation
/// Video frames are appended on the capture queue; detection lines arrive from the
/// inference queue and are written on a private queue.
final class RideRecorder {
  let folder: URL
  let videoURL: URL
  let logURL: URL
  let gpsURL: URL
  private let metaURL: URL
  private var meta: [String: Any] = [:]
  let upsideDown: Bool

  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let logQueue = DispatchQueue(label: "road-detector.log")
  private let lock = NSLock()
  private var log: FileHandle?
  private var gps: FileHandle?
  /// Wall-clock time (s since 1970) of the first recorded frame: links GPS fixes to video time.
  private var firstFrameUnix: Double?
  private var startPTS: CMTime = .invalid
  private var finishing = false
  private(set) var framesWritten = 0
  private(set) var linesWritten = 0

  init(width: Int, height: Int, upsideDown: Bool, meta: [String: Any]) throws {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let fmt = DateFormatter()
    fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    folder = docs.appendingPathComponent("Rides").appendingPathComponent(fmt.string(from: Date()))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    videoURL = folder.appendingPathComponent("clean.mov")
    logURL = folder.appendingPathComponent("detections.jsonl")
    gpsURL = folder.appendingPathComponent("gps.jsonl")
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
        AVVideoAverageBitRateKey: 12_000_000,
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
      firstFrameUnix = Date().timeIntervalSince1970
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

  /// Inference queue.
  func logDetections(_ dets: [Detection], at pts: CMTime) {
    guard let t = seconds(at: pts), t >= 0 else { return }
    let line: [String: Any] = ["t": (t * 1000).rounded() / 1000, "boxes": dets.map { $0.json() }]
    logQueue.async { [weak self] in
      guard let self, let handle = self.log,
            var data = try? JSONSerialization.data(withJSONObject: line) else { return }
      data.append(0x0A)
      handle.write(data)
      self.linesWritten += 1
    }
  }

  /// Main thread (from the app's location watcher). `unixMs` is the fix's own timestamp.
  func logLocation(lat: Double, lon: Double, accuracy: Double?, speed: Double?, unixMs: Double) {
    lock.lock()
    let first = firstFrameUnix
    lock.unlock()
    var line: [String: Any] = ["unix_ms": unixMs, "lat": lat, "lon": lon]
    if let first { line["t"] = ((unixMs / 1000 - first) * 1000).rounded() / 1000 }
    if let accuracy { line["accuracy_m"] = accuracy }
    if let speed, speed >= 0 { line["speed_mps"] = speed }
    logQueue.async { [weak self] in
      guard let self, let handle = self.gps,
            var data = try? JSONSerialization.data(withJSONObject: line) else { return }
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
      if let first {
        meta["first_frame_unix"] = first
        try? writeMeta()
      }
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
