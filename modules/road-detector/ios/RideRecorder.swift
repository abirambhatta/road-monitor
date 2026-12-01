import AVFoundation
import Foundation

/// Records one ride into its own folder:
///   clean.mov         the camera video as it came in (no boxes), for training later
///   detections.jsonl  one line per checked frame: time (s from start) + the model's boxes
///   ride.json         lens, model, start time, frame size, orientation
/// Video frames are appended on the capture queue; detection lines arrive from the
/// inference queue and are written on a private queue.
final class RideRecorder {
  let folder: URL
  let videoURL: URL
  let logURL: URL
  let upsideDown: Bool

  private let writer: AVAssetWriter
  private let input: AVAssetWriterInput
  private let logQueue = DispatchQueue(label: "road-detector.log")
  private let lock = NSLock()
  private var log: FileHandle?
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

    var info = meta
    info["started"] = ISO8601DateFormatter().string(from: Date())
    info["width"] = width
    info["height"] = height
    info["upside_down"] = upsideDown
    info["box_coordinates"] = "normalised 0-1 in the stored video frame (before the playback rotation), x right, y down"
    let data = try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys])
    try data.write(to: folder.appendingPathComponent("ride.json"))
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

  func finish(_ done: @escaping (Error?) -> Void) {
    lock.lock()
    finishing = true
    let status = writer.status
    lock.unlock()
    logQueue.sync {
      try? log?.close()
      log = nil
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
