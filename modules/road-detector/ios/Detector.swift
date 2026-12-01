import CoreImage
import CoreML
import Foundation
import Vision

/// One box from the model. `rect` is normalised (0–1) in the camera buffer's own coordinates:
/// x to the right, y down, origin at the top-left of the buffer as the sensor delivers it.
struct Detection {
  let cls: Int
  let conf: Float
  let rect: CGRect

  var name: String { Detector.className(cls) }

  func json() -> [String: Any] {
    [
      "cls": cls, "name": name, "conf": Double(conf),
      "x1": Double(rect.minX), "y1": Double(rect.minY), "x2": Double(rect.maxX), "y2": Double(rect.maxY),
    ]
  }
}

/// Loads the bundled YOLO26n Core ML model and runs it on camera frames.
///
/// The model is the Ultralytics end-to-end export: input `image` (640 × 640, scaling built in),
/// output [1, 300, 6] = x1, y1, x2, y2 (input pixels), confidence, class id. It needs no NMS.
///
/// Each frame is letterboxed (scaled to fit, centred, grey 114 padding) like Ultralytics does in
/// training. Squeezing 16:9 to a square instead (Vision scaleFill, app v0.4) cut what the model
/// found on a held-out Kathmandu road test from 47 to 14 of 49 manholes and from 52 to 14 of 79
/// cracks; a 640 × 640 letterbox gave 43 and 61.
final class Detector {
  static let classNames = ["pothole", "alligator_crack", "crack", "patch", "manhole"]
  static func className(_ i: Int) -> String { i >= 0 && i < classNames.count ? classNames[i] : "class \(i)" }

  private(set) var loadError: String?
  private(set) var modelName = "none"
  private var request: VNCoreMLRequest?
  private var inputW: Float = 640
  private var inputH: Float = 640
  private let ciContext = CIContext(options: [.cacheIntermediates: false])
  private let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
  private var pool: CVPixelBufferPool?

  /// Where the camera frame sits inside the model's input square (model pixels).
  private struct Placement { let x: Float; let y: Float; let w: Float; let h: Float }

  var isLoaded: Bool { request != nil }

  init() {
    guard let url = Detector.findModelURL() else {
      loadError = "No model in this build"
      return
    }
    do {
      var compiled = url
      if url.pathExtension != "mlmodelc" {
        compiled = try MLModel.compileModel(at: url)
      }
      let config = MLModelConfiguration()
      config.computeUnits = .all
      let ml = try MLModel(contentsOf: compiled, configuration: config)
      if let img = ml.modelDescription.inputDescriptionsByName.values.first?.imageConstraint {
        inputW = Float(img.pixelsWide)
        inputH = Float(img.pixelsHigh)
      }
      let vn = try VNCoreMLModel(for: ml)
      let req = VNCoreMLRequest(model: vn)
      // Frames are letterboxed to exactly the input size first (see letterbox), so Vision
      // has nothing left to scale.
      req.imageCropAndScaleOption = .scaleFill
      request = req
      modelName = url.deletingPathExtension().lastPathComponent
    } catch {
      loadError = "Model failed to load: \(error.localizedDescription)"
    }
  }

  static func findModelURL() -> URL? {
    var bundles: [Bundle] = [Bundle.main, Bundle(for: Detector.self)]
    bundles += Bundle.allBundles
    bundles += Bundle.allFrameworks
    for bundle in bundles {
      for ext in ["mlmodelc", "mlpackage"] {
        if let url = bundle.url(forResource: "RoadDetector", withExtension: ext) {
          return url
        }
      }
    }
    return nil
  }

  /// Runs the model. `upsideDown` = the phone is held so the camera image is rotated 180°.
  /// Returned boxes are in buffer coordinates either way.
  func detect(_ pixelBuffer: CVPixelBuffer, upsideDown: Bool, minConfidence: Float) -> [Detection] {
    guard let request, let boxed = letterbox(pixelBuffer, upsideDown: upsideDown) else { return [] }
    let handler = VNImageRequestHandler(cvPixelBuffer: boxed.buffer, orientation: .up, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return []
    }
    guard let obs = request.results?.first as? VNCoreMLFeatureValueObservation,
          let arr = obs.featureValue.multiArrayValue else { return [] }
    return parse(arr, place: boxed.place, upsideDown: upsideDown, minConfidence: minConfidence)
  }

  /// Renders the frame (turned 180° when `upsideDown`) into a model-sized BGRA buffer:
  /// scaled to fit, centred, grey 114 around it. Returns the buffer and where the frame sits.
  private func letterbox(_ pb: CVPixelBuffer, upsideDown: Bool) -> (buffer: CVPixelBuffer, place: Placement)? {
    let side = CGSize(width: CGFloat(inputW), height: CGFloat(inputH))
    if pool == nil {
      let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(side.width),
        kCVPixelBufferHeightKey as String: Int(side.height),
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
      ]
      CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
    }
    guard let pool else { return nil }
    var out: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out)
    guard let out else { return nil }

    var img = CIImage(cvPixelBuffer: pb)
    if upsideDown { img = img.oriented(.down) }
    img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    let w = img.extent.width, h = img.extent.height
    guard w > 0, h > 0 else { return nil }
    let k = min(side.width / w, side.height / h)
    let nw = w * k, nh = h * k
    // Centred, so the padding is the same on both sides and CI's bottom-left origin doesn't matter.
    let px = ((side.width - nw) / 2).rounded(.down), py = ((side.height - nh) / 2).rounded(.down)
    img = img.transformed(by: CGAffineTransform(scaleX: k, y: k).concatenating(CGAffineTransform(translationX: px, y: py)))
    let grey = CIImage(color: CIColor(red: 114 / 255, green: 114 / 255, blue: 114 / 255))
      .cropped(to: CGRect(origin: .zero, size: side))
    ciContext.render(img.composited(over: grey), to: out, bounds: CGRect(origin: .zero, size: side), colorSpace: rgb)
    return (buffer: out, place: Placement(x: Float(px), y: Float(py), w: Float(nw), h: Float(nh)))
  }

  private func parse(_ arr: MLMultiArray, place: Placement, upsideDown: Bool, minConfidence: Float) -> [Detection] {
    let shape = arr.shape.map { $0.intValue }
    let strides = arr.strides.map { $0.intValue }
    guard shape.count >= 2, shape[shape.count - 1] >= 6 else { return [] }
    let rows = shape[shape.count - 2]
    let rowStride = strides[strides.count - 2]
    let colStride = strides[strides.count - 1]

    func value(_ r: Int, _ c: Int) -> Float {
      let idx = r * rowStride + c * colStride
      switch arr.dataType {
      case .float32: return arr.dataPointer.assumingMemoryBound(to: Float.self)[idx]
      case .double: return Float(arr.dataPointer.assumingMemoryBound(to: Double.self)[idx])
      case .float16: return Float(arr.dataPointer.assumingMemoryBound(to: Float16.self)[idx])
      default: return arr[idx].floatValue
      }
    }

    var out: [Detection] = []
    for r in 0..<rows {
      let conf = value(r, 4)
      if conf < minConfidence { continue }
      // Model pixels -> fraction of the (possibly turned) frame: remove the padding, then scale.
      var x1 = CGFloat((value(r, 0) - place.x) / place.w), y1 = CGFloat((value(r, 1) - place.y) / place.h)
      var x2 = CGFloat((value(r, 2) - place.x) / place.w), y2 = CGFloat((value(r, 3) - place.y) / place.h)
      if upsideDown {
        // The model saw the frame turned 180°; turn the coordinates back to the buffer's.
        (x1, x2) = (1 - x2, 1 - x1)
        (y1, y2) = (1 - y2, 1 - y1)
      }
      x1 = max(0, min(1, x1)); x2 = max(0, min(1, x2))
      y1 = max(0, min(1, y1)); y2 = max(0, min(1, y2))
      guard x2 > x1, y2 > y1 else { continue }
      out.append(Detection(cls: Int(value(r, 5).rounded()), conf: conf,
                           rect: CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)))
    }
    return out
  }
}

/// Counts potholes the way the laptop tools do: a detection joins an open "sighting" when it
/// overlaps that sighting's last box (widened for forward motion) and was seen < 1 s ago.
/// A sighting counts once it has been seen in `minHits` checked frames (drops one-frame flickers).
final class PotholeCounter {
  private struct Track { var rect: CGRect; var last: Double; var hits: Int; var counted: Bool }
  private var tracks: [Track] = []
  private(set) var count = 0
  var minHits = 3

  func reset() { tracks.removeAll(); count = 0 }

  func update(_ dets: [Detection], time: Double) {
    tracks.removeAll { time - $0.last > 1.0 }
    var used = Set<Int>()
    for d in dets where d.cls == 0 {
      var best = -1
      var bestIoU: CGFloat = 0.05
      for (i, t) in tracks.enumerated() where !used.contains(i) {
        let g = t.rect.insetBy(dx: -0.5 * t.rect.width, dy: -0.5 * t.rect.height)
        let v = iou(g, d.rect)
        if v >= bestIoU { best = i; bestIoU = v }
      }
      if best < 0 {
        tracks.append(Track(rect: d.rect, last: time, hits: 1, counted: false))
        best = tracks.count - 1
      } else {
        tracks[best].rect = d.rect
        tracks[best].last = time
        tracks[best].hits += 1
      }
      used.insert(best)
      if !tracks[best].counted && tracks[best].hits >= minHits {
        tracks[best].counted = true
        count += 1
      }
    }
  }

  private func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    if i.isNull || i.isEmpty { return 0 }
    let inter = i.width * i.height
    let u = a.width * a.height + b.width * b.height - inter
    return u > 0 ? inter / u : 0
  }
}
