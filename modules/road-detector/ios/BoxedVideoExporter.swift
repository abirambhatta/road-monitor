import AVFoundation
import CoreText
import Foundation
import Photos

/// After a ride: makes a copy of clean.mov with the model's boxes drawn in (boxed.mp4),
/// using detections.jsonl. Done after recording instead of live, so the ride itself only
/// pays for one hardware-encoded video stream (less heat and battery on long rides).
enum BoxedVideoExporter {
  private struct Frame { let t: Double; let boxes: [(cls: Int, conf: Double, rect: CGRect, sure: Bool)] }

  static let colors: [CGColor] = [
    CGColor(red: 0.95, green: 0.27, blue: 0.23, alpha: 1),  // pothole: red
    CGColor(red: 0.98, green: 0.60, blue: 0.10, alpha: 1),  // alligator crack: orange
    CGColor(red: 0.98, green: 0.85, blue: 0.20, alpha: 1),  // crack: yellow
    CGColor(red: 0.30, green: 0.75, blue: 0.95, alpha: 1),  // patch: blue
    CGColor(red: 0.75, green: 0.55, blue: 0.95, alpha: 1),  // manhole: purple
  ]

  static func export(ride: RideRecorder, progress: @escaping (Double) -> Void, done: @escaping (URL?, Error?) -> Void) {
    export(folder: ride.folder, upsideDown: ride.upsideDown, progress: progress, done: done)
  }

  /// Folders whose boxed video is being made right now (one run per folder). Guarded by `runningLock`.
  private static var running = Set<String>()
  private static let runningLock = NSLock()

  /// Makes `boxed.mp4` for a ride folder (clean.mov + detections.jsonl). It is written as `boxed.partial.mp4`
  /// and renamed only when complete, so a failed or interrupted run never leaves a broken boxed.mp4 behind;
  /// clean.mov and the logs are only read. iOS stops video encoding when the app leaves the screen
  /// ("Operation Interrupted"), so callers retry when the app is back.
  static func export(folder: URL, upsideDown: Bool, progress: @escaping (Double) -> Void,
                     done: @escaping (URL?, Error?) -> Void) {
    runningLock.lock()
    let busy = running.contains(folder.path)
    if !busy { running.insert(folder.path) }
    runningLock.unlock()
    if busy {
      done(nil, NSError(domain: "RoadDetector", code: 15,
                        userInfo: [NSLocalizedDescriptionKey: "The boxed video for this ride is already being made"]))
      return
    }
    DispatchQueue.global(qos: .utility).async {
      let fm = FileManager.default
      let out = folder.appendingPathComponent("boxed.mp4")
      let partial = folder.appendingPathComponent("boxed.partial.mp4")
      defer { runningLock.lock(); running.remove(folder.path); runningLock.unlock() }
      do {
        try render(clean: folder.appendingPathComponent("clean.mov"), log: folder.appendingPathComponent("detections.jsonl"),
                   output: partial, upsideDown: upsideDown, progress: progress)
        try? fm.removeItem(at: out)
        try fm.moveItem(at: partial, to: out)
        done(out, nil)
      } catch {
        try? fm.removeItem(at: partial)
        done(nil, error)
      }
    }
  }

  /// True for the error iOS gives when video encoding is stopped because the app left the screen.
  static func wasInterrupted(_ error: Error?) -> Bool {
    guard let e = error as NSError? else { return false }
    if e.domain == AVFoundationErrorDomain && e.code == AVError.Code.operationInterrupted.rawValue { return true }
    return wasInterrupted(e.userInfo[NSUnderlyingErrorKey] as? Error)
  }

  private static func loadLog(_ url: URL) -> [Frame] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    var frames: [Frame] = []
    for line in text.split(separator: "\n") {
      guard let data = line.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let t = obj["t"] as? Double,
            let boxes = obj["boxes"] as? [[String: Any]] else { continue }
      let parsed = boxes.compactMap { b -> (Int, Double, CGRect)? in
        guard let c = b["cls"] as? Int, let p = b["conf"] as? Double,
              let x1 = b["x1"] as? Double, let y1 = b["y1"] as? Double,
              let x2 = b["x2"] as? Double, let y2 = b["y2"] as? Double else { return nil }
        return (c, p, CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1))
      }
      frames.append(Frame(t: t, boxes: parsed.map { (cls: $0.0, conf: $0.1, rect: $0.2, sure: true) }))
    }
    return frames.sorted { $0.t < $1.t }
  }

  /// Same steady boxes and labels as the live view (LabelStabiliser), so the saved video does not flicker.
  /// detections.jsonl itself keeps the raw model output.
  private static func steady(_ raw: [Frame], upsideDown: Bool) -> [Frame] {
    let stab = LabelStabiliser()
    stab.vehicleAtTop = upsideDown
    return raw.map { (f: Frame) -> Frame in
      let dets = f.boxes.map { Detection(cls: $0.cls, conf: Float($0.conf), rect: $0.rect) }
      let shown = stab.update(dets, time: f.t)
      return Frame(t: f.t, boxes: shown.filter { $0.name != "patch" }.map { (cls: $0.cls, conf: Double($0.conf), rect: $0.rect, sure: $0.sure) })
    }
  }

  private static func render(clean: URL, log: URL, output: URL, upsideDown: Bool, progress: (Double) -> Void) throws {
    try? FileManager.default.removeItem(at: output)
    let asset = AVURLAsset(url: clean)
    guard let track = asset.tracks(withMediaType: .video).first else {
      throw NSError(domain: "RoadDetector", code: 10, userInfo: [NSLocalizedDescriptionKey: "Recorded video has no video track"])
    }
    let duration = max(CMTimeGetSeconds(asset.duration), 0.001)
    let size = track.naturalSize
    let frames = steady(loadLog(log), upsideDown: upsideDown)

    let reader = try AVAssetReader(asset: asset)
    let readerOut = AVAssetReaderTrackOutput(track: track, outputSettings: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    readerOut.alwaysCopiesSampleData = true   // we draw into the frames, so they must be our own copies
    reader.add(readerOut)

    let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: Int(size.width),
      AVVideoHeightKey: Int(size.height),
      AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000],
    ])
    input.transform = track.preferredTransform
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)

    guard reader.startReading() else { throw reader.error ?? NSError(domain: "RoadDetector", code: 11) }
    guard writer.startWriting() else { throw writer.error ?? NSError(domain: "RoadDetector", code: 12) }
    writer.startSession(atSourceTime: .zero)

    var k = 0                       // index of the latest log line at or before the frame time
    var lastReport = -1.0
    var firstPTS: CMTime?           // log times count from the first recorded frame
    var stoppedEarly = false
    while let sample = readerOut.copyNextSampleBuffer() {
      guard let pb = CMSampleBufferGetImageBuffer(sample) else { continue }
      let raw = CMSampleBufferGetPresentationTimeStamp(sample)
      if firstPTS == nil { firstPTS = raw }
      let pts = CMTimeSubtract(raw, firstPTS!)
      let t = CMTimeGetSeconds(pts)
      while k + 1 < frames.count && frames[k + 1].t <= t { k += 1 }
      // Show the boxes from the last checked frame, if it is recent (≤ 0.12 s old; longer leaves boxes
      // behind on the road after the object has moved on).
      if !frames.isEmpty, frames[k].t <= t, t - frames[k].t <= 0.12 {
        draw(frames[k].boxes, on: pb, upsideDown: upsideDown)
      }
      while !input.isReadyForMoreMediaData { usleep(2000) }
      if !adaptor.append(pb, withPresentationTime: pts) { stoppedEarly = true; break }
      let p = t / duration
      if p - lastReport >= 0.02 { lastReport = p; progress(min(p, 1)) }
    }
    if stoppedEarly { reader.cancelReading() }
    input.markAsFinished()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    if reader.status == .failed { throw reader.error ?? NSError(domain: "RoadDetector", code: 13) }
    if writer.status != .completed { throw writer.error ?? NSError(domain: "RoadDetector", code: 14) }
    progress(1)
  }

  private static func draw(_ boxes: [(cls: Int, conf: Double, rect: CGRect, sure: Bool)], on pb: CVPixelBuffer, upsideDown: Bool) {
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    guard let base = CVPixelBufferGetBaseAddress(pb),
          let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                              bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { return }
    // CoreGraphics puts the origin bottom-left; boxes are top-left based.
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    let line = max(3, CGFloat(w) / 400)
    let fontSize = max(18, CGFloat(w) / 55)
    for b in boxes {
      let color = colors[max(0, min(colors.count - 1, b.cls))]
      let r = CGRect(x: b.rect.minX * CGFloat(w), y: b.rect.minY * CGFloat(h),
                     width: b.rect.width * CGFloat(w), height: b.rect.height * CGFloat(h))
      ctx.setStrokeColor(color)
      ctx.setLineWidth(b.sure ? line : line / 3)
      ctx.stroke(r)
      guard b.sure else { continue }   // not sure yet: a thin box without a label, as on the live screen
      label("\(Detector.className(b.cls)) \(String(format: "%.2f", b.conf))", at: r, color: color,
            fontSize: fontSize, ctx: ctx, upsideDown: upsideDown)
    }
  }

  private static func label(_ text: String, at r: CGRect, color: CGColor, fontSize: CGFloat, ctx: CGContext, upsideDown: Bool) {
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
    let attrs: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1),
    ]
    let ctLine = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs) as CFAttributedString)
    let bounds = CTLineGetBoundsWithOptions(ctLine, [])
    let pad: CGFloat = 4
    let bw = bounds.width + 2 * pad, bh = fontSize + 2 * pad
    ctx.saveGState()
    // Label tag above the box (top-left based coordinates here). When the stored video is
    // played rotated 180°, draw the tag under the opposite corner, turned, so it reads upright.
    let tag: CGRect
    if upsideDown {
      tag = CGRect(x: r.maxX - bw, y: r.maxY, width: bw, height: bh)
      ctx.translateBy(x: tag.midX, y: tag.midY)
      ctx.rotate(by: .pi)
      ctx.translateBy(x: -tag.midX, y: -tag.midY)
    } else {
      tag = CGRect(x: r.minX, y: max(0, r.minY - bh), width: bw, height: bh)
    }
    ctx.setFillColor(color)
    ctx.fill(tag)
    // Text is drawn in a flipped-back space so glyphs aren't mirrored.
    ctx.translateBy(x: tag.minX + pad, y: tag.maxY - pad - fontSize * 0.2)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(ctLine, ctx)
    ctx.restoreGState()
  }

  /// Saves a video to the Photos library (asks for "add only" access the first time).
  static func saveToPhotos(_ url: URL, done: @escaping (Bool, String?) -> Void) {
    PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
      guard status == .authorized || status == .limited else {
        done(false, "No permission to add to Photos")
        return
      }
      PHPhotoLibrary.shared().performChanges({
        PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: nil)
      }) { ok, error in
        done(ok, error?.localizedDescription)
      }
    }
  }
}
