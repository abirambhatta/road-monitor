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
final class Detector {
  static let classNames = ["pothole", "alligator_crack", "crack", "patch", "manhole"]
  static func className(_ i: Int) -> String { i >= 0 && i < classNames.count ? classNames[i] : "class \(i)" }

  private(set) var loadError: String?
  private(set) var modelName = "none"
  private var request: VNCoreMLRequest?
  private var inputW: Float = 640
  private var inputH: Float = 640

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
      // The whole frame is squeezed to 640 × 640, so model coordinates map straight back
      // to the full frame (box x / 640 = fraction of the frame width).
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
    guard let request else { return [] }
    let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: upsideDown ? .down : .up, options: [:])
    do {
      try handler.perform([request])
    } catch {
      return []
    }
    guard let obs = request.results?.first as? VNCoreMLFeatureValueObservation,
          let arr = obs.featureValue.multiArrayValue else { return [] }
    return parse(arr, upsideDown: upsideDown, minConfidence: minConfidence)
  }

  private func parse(_ arr: MLMultiArray, upsideDown: Bool, minConfidence: Float) -> [Detection] {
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
      var x1 = CGFloat(value(r, 0) / inputW), y1 = CGFloat(value(r, 1) / inputH)
      var x2 = CGFloat(value(r, 2) / inputW), y2 = CGFloat(value(r, 3) / inputH)
      if upsideDown {
        // Vision gives coordinates in the upright (rotated) image; turn them back.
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
