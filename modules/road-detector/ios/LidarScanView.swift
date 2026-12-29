import ARKit
import ExpoModulesCore
import SceneKit
import UIKit

/// LiDAR depth test screen: ARKit world tracking with scene depth, fed into `LidarMeasure` about 10 times a second
/// while the phone moves slowly over the road. The measured road surface is drawn over the camera picture as points
/// (grey = level road, yellow to red = deeper below the road plane). Holes found in the map are reported to JS.
///
/// Threads: ARKit calls the delegate on `workQueue`; all `LidarMeasure` use is on that queue. SceneKit nodes and
/// the AR session are touched on the main thread.
final class LidarScanView: ExpoView, ARSessionDelegate {
  let onStatus = EventDispatcher()

  static var supported: Bool {
    ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
  }

  private let sceneView = ARSCNView(frame: .zero)
  private let cloudNode = SCNNode()
  private let workQueue = DispatchQueue(label: "lidar-scan.work")

  // Main thread.
  private var active = true
  private var running = false
  private var smoothed = false

  // workQueue.
  private let measure = LidarMeasure()
  private var useSmoothed = false
  private var lastProcessed: TimeInterval = 0
  private var lastAnalysis: TimeInterval = 0
  private var lastCamPos: SIMD3<Float>?
  private var lastCamTime: TimeInterval = 0
  private var speed: Float = 0
  private var processedTimes: [TimeInterval] = []
  private var tracking = "starting"
  private var holes: [LidarMeasure.Hole] = []
  private var lastCam = SIMD3<Float>(0, 0, 0)
  private var errorText: String?

  // Camera height (parked): one height per depth picture while `heightOn`. workQueue.
  private var heightOnly = false
  private var heightOn = false
  private var heights: [RMRoadPlane] = []
  private var heightGravity: GravityMean?
  // Main thread.
  private var heightBusy = false

  required init(appContext: AppContext? = nil) {
    super.init(appContext: appContext)
    clipsToBounds = true
    backgroundColor = .black
    sceneView.automaticallyUpdatesLighting = false
    sceneView.scene.rootNode.addChildNode(cloudNode)
    sceneView.session.delegate = self
    sceneView.session.delegateQueue = workQueue
    addSubview(sceneView)
  }

  deinit {
    sceneView.session.pause()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    sceneView.frame = bounds
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    updateRunning()
  }

  // MARK: props (main thread)

  func setActive(_ on: Bool) {
    active = on
    updateRunning()
  }

  func setSmoothed(_ on: Bool) {
    guard on != smoothed else { return }
    smoothed = on
    workQueue.async { self.useSmoothed = on }
    if running {
      running = false
      updateRunning()
    }
  }

  func setHoleDepth(cm: Float) {
    workQueue.async { self.measure.settings.holeDepthM = max(0.005, min(cm / 100, 0.1)) }
  }

  func setMaxRange(m: Float) {
    workQueue.async { self.measure.settings.maxRangeM = max(0.5, min(m, 5)) }
  }

  /// Only the camera height is wanted: no road map and no points drawn.
  func setHeightOnly(_ on: Bool) {
    workQueue.async { self.heightOnly = on }
  }

  private func updateRunning() {
    let want = active && window != nil
    if want && !running {
      guard Self.supported else {
        workQueue.async {
          self.errorText = "This phone has no LiDAR (ARKit scene depth is not supported)."
          self.sendStatus()
        }
        return
      }
      let config = ARWorldTrackingConfiguration()
      config.worldAlignment = .gravity
      config.frameSemantics = smoothed ? [.smoothedSceneDepth] : [.sceneDepth]
      sceneView.session.run(config, options: [.resetTracking])
      running = true
      reset()
    } else if !want && running {
      sceneView.session.pause()
      running = false
    }
  }

  // MARK: functions from JS

  func reset() {
    workQueue.async {
      self.measure.reset()
      self.holes = []
      self.lastCamPos = nil
      self.speed = 0
      DispatchQueue.main.async { self.cloudNode.geometry = nil }
      self.sendStatus()
    }
  }

  /// Saves the map and the holes found as JSON in Documents/LidarTests/<date>/scan.json. Resolves with the path.
  func save(note: String?, promise: Promise) {
    workQueue.async {
      do {
        let path = try self.writeScan(note: note)
        promise.resolve(path)
      } catch {
        promise.reject("ERR_LIDAR_SAVE", error.localizedDescription)
      }
    }
  }

  // MARK: camera height

  /// Height of the camera above the road, with the phone in its mount and the vehicle still: the middle value of the
  /// depth pictures of `seconds`, plus the tilt and lean at that time (motion sensors). Resolves with ok = false and
  /// a reason when it is not usable. Not checked against a tape yet. Main thread.
  func cameraHeight(seconds: Double, promise: Promise) {
    guard running, !heightBusy else {
      promise.reject("ERR_LIDAR_HEIGHT", heightBusy ? "Already measuring" : "The LiDAR is not running")
      return
    }
    heightBusy = true
    let gravity = GravityMean()
    let motion = RideMotion()
    motion.start(hz: 50) { gravity.add($0) }
    workQueue.async {
      self.heights = []
      self.heightGravity = gravity
      self.heightOn = true
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      motion.stop()
      self.heightBusy = false
      self.workQueue.async {
        self.heightOn = false
        self.heightGravity = nil
        promise.resolve(Self.heightResult(self.heights, gravity: gravity))
      }
    }
  }

  private static func heightResult(_ all: [RMRoadPlane], gravity: GravityMean) -> [String: Any] {
    func no(_ why: String) -> [String: Any] { ["ok": false, "error": why] }
    guard let g = gravity.mean else { return no("No motion sensor readings") }
    let a = RideMotion.angles(gx: g.x, gy: g.y, gz: g.z)
    if a.holding == "portrait" { return no("The phone is upright. Mount it sideways, as when riding.") }
    if gravity.spreadDeg > 2 { return no("The phone moved while measuring. Keep the vehicle still and try again.") }
    let good = all.filter { $0.issue == Int32(RM_PLANE_OK.rawValue) }
    guard good.count >= 10, good.count * 2 >= all.count else {
      return no("The LiDAR did not find the road. Point the phone at clear, dry road, out of strong sun if possible.")
    }
    func at(_ q: Double, _ v: [Double]) -> Double {
      let s = v.sorted()
      return s[min(s.count - 1, Int(Double(s.count - 1) * q + 0.5))]
    }
    let h = good.map { $0.height_m * 100 }
    let mid = at(0.5, h), low = at(0.1, h), high = at(0.9, h), slope = at(0.5, good.map { $0.slope_deg })
    if high - low > 3 { return no("The readings do not agree (\(Int(low.rounded()))-\(Int(high.rounded())) cm). Try again.") }
    if slope > 5 { return no("The road looks sloped. Park on flat, level road and try again.") }
    func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    return [
      "ok": true, "heightCm": r1(mid), "lowCm": r1(low), "highCm": r1(high), "slopeDeg": r1(slope),
      "nearM": r1(at(0.5, good.map { $0.near_m })), "farM": r1(at(0.5, good.map { $0.far_m })),
      "pictures": good.count, "tiltDownDeg": r1(a.tiltDown), "leanDeg": r1(a.lean), "holding": a.holding,
    ]
  }

  /// One depth picture. workQueue.
  private func addHeight(_ data: ARDepthData, camera: ARCamera) {
    guard let g = heightGravity?.mean else { return }
    let map = data.depthMap
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    let conf = data.confidenceMap
    if let conf { CVPixelBufferLockBaseAddress(conf, .readOnly) }
    defer { if let conf { CVPixelBufferUnlockBaseAddress(conf, .readOnly) } }
    guard let base = CVPixelBufferGetBaseAddress(map) else { return }
    let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
    var confBase: UnsafePointer<UInt8>?
    var confRow = 0
    if let conf, CVPixelBufferGetWidth(conf) == w, CVPixelBufferGetHeight(conf) == h,
       let cb = CVPixelBufferGetBaseAddress(conf) {
      confBase = UnsafePointer(cb.assumingMemoryBound(to: UInt8.self))
      confRow = CVPixelBufferGetBytesPerRow(conf)
    }
    let res = camera.imageResolution, k = camera.intrinsics
    let sx = Double(w) / Double(res.width), sy = Double(h) / Double(res.height)
    let c = PotholeSizer.gravityInCamera(g, offsetDeg: 0)
    let down = [c.x, c.y, c.z]
    var out = RMRoadPlane()
    _ = rm_camera_height(UnsafePointer(base.assumingMemoryBound(to: Float.self)), Int32(w), Int32(h),
                         Int32(CVPixelBufferGetBytesPerRow(map) / MemoryLayout<Float>.stride), confBase, Int32(confRow),
                         Double(k[0][0]) * sx, Double(k[1][1]) * sy, Double(k[2][0]) * sx, Double(k[2][1]) * sy,
                         down, &out)
    heights.append(out)
  }

  // MARK: ARSessionDelegate (workQueue)

  func session(_ session: ARSession, didUpdate frame: ARFrame) {
    let t = frame.timestamp
    guard t - lastProcessed >= 0.1 else { return }
    lastProcessed = t
    let camera = frame.camera
    if heightOnly {
      // A parked phone never reaches "normal" tracking (that needs movement); one depth picture alone is enough here.
      if heightOn, let depth = frame.sceneDepth { addHeight(depth, camera: camera) }
      return
    }
    switch camera.trackingState {
    case .normal: tracking = "normal"
    case .notAvailable: tracking = "not available"
    case .limited(let reason):
      switch reason {
      case .excessiveMotion: tracking = "limited: moving too fast"
      case .insufficientFeatures: tracking = "limited: not enough detail"
      case .initializing: tracking = "limited: starting"
      case .relocalizing: tracking = "limited: relocalising"
      @unknown default: tracking = "limited"
      }
    }
    let pos = SIMD3<Float>(camera.transform.columns.3.x, camera.transform.columns.3.y, camera.transform.columns.3.z)
    if let lp = lastCamPos, t > lastCamTime {
      let v = simd_length(pos - lp) / Float(t - lastCamTime)
      speed = speed * 0.7 + v * 0.3
    }
    lastCamPos = pos
    lastCamTime = t
    lastCam = pos

    // Only measure while tracking is good: with limited tracking the frames would not line up in the map.
    if case .normal = camera.trackingState,
       let depthData = useSmoothed ? frame.smoothedSceneDepth : frame.sceneDepth {
      addDepth(depthData, camera: camera)
      processedTimes.append(t)
      processedTimes.removeAll { t - $0 > 2 }
    }

    if t - lastAnalysis >= 0.5 {
      lastAnalysis = t
      holes = measure.findHoles()
      updateCloud()
      sendStatus()
    }
  }

  func session(_ session: ARSession, didFailWithError error: Error) {
    errorText = error.localizedDescription
    sendStatus()
  }

  private func addDepth(_ data: ARDepthData, camera: ARCamera) {
    let depthMap = data.depthMap
    CVPixelBufferLockBaseAddress(depthMap, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
    let conf = data.confidenceMap
    if let conf { CVPixelBufferLockBaseAddress(conf, .readOnly) }
    defer { if let conf { CVPixelBufferUnlockBaseAddress(conf, .readOnly) } }
    guard let base = CVPixelBufferGetBaseAddress(depthMap) else { return }
    let w = CVPixelBufferGetWidth(depthMap), h = CVPixelBufferGetHeight(depthMap)
    let res = camera.imageResolution
    let sx = Float(w) / Float(res.width), sy = Float(h) / Float(res.height)
    let k = camera.intrinsics
    var confBase: UnsafeRawPointer?
    var confRow = 0
    if let conf, CVPixelBufferGetWidth(conf) == w, CVPixelBufferGetHeight(conf) == h,
       let cb = CVPixelBufferGetBaseAddress(conf) {
      confBase = UnsafeRawPointer(cb)
      confRow = CVPixelBufferGetBytesPerRow(conf)
    }
    measure.add(depth: UnsafeRawPointer(base), depthRowBytes: CVPixelBufferGetBytesPerRow(depthMap),
                confidence: confBase, confidenceRowBytes: confRow, width: w, height: h,
                fx: k[0][0] * sx, fy: k[1][1] * sy, cx: k[2][0] * sx, cy: k[2][1] * sy,
                camera: camera.transform)
  }

  // MARK: drawing (built on workQueue, shown on main)

  private func updateCloud() {
    let s = measure.settings
    var verts: [SCNVector3] = []
    var colors: [SIMD4<Float>] = []
    let limit = 40_000
    verts.reserveCapacity(min(measure.cells.count, limit))
    colors.reserveCapacity(min(measure.cells.count, limit))
    var flatSkip = 0
    for (key, c) in measure.cells where c.n >= s.minSamples {
      let (ix, iz) = LidarMeasure.unkey(key)
      let x = (Float(ix) + 0.5) * s.cellM, z = (Float(iz) + 0.5) * s.cellM
      // Only the area around the phone: far cells cost drawing time and are behind the rider anyway.
      let dx = x - lastCam.x, dz = z - lastCam.z
      guard dx * dx + dz * dz < 25, let py = measure.planeY(x: x, z: z) else { continue }
      let d = c.mean
      if d < s.edgeDepthM {
        flatSkip += 1
        if verts.count > limit / 2 && flatSkip % 3 != 0 { continue }
        colors.append(SIMD4<Float>(0.85, 0.85, 0.85, 0.35))
      } else {
        // yellow at the edge depth → red at 8 cm and deeper
        let f = max(0, min(1, (d - s.edgeDepthM) / (0.08 - s.edgeDepthM)))
        colors.append(SIMD4<Float>(1, 0.85 * (1 - f), 0.1, 0.95))
      }
      verts.append(SCNVector3(x, py - d, z))
      if verts.count >= limit { break }
    }
    guard !verts.isEmpty else {
      DispatchQueue.main.async { self.cloudNode.geometry = nil }
      return
    }
    let vsrc = SCNGeometrySource(vertices: verts)
    let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
    let csrc = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: colors.count,
                                 usesFloatComponents: true, componentsPerVector: 4,
                                 bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                 dataStride: MemoryLayout<SIMD4<Float>>.stride)
    let indices = (0..<Int32(verts.count)).map { $0 }
    let element = SCNGeometryElement(indices: indices, primitiveType: .point)
    element.pointSize = 0.02
    element.minimumPointScreenSpaceRadius = 2
    element.maximumPointScreenSpaceRadius = 10
    let geometry = SCNGeometry(sources: [vsrc, csrc], elements: [element])
    let material = SCNMaterial()
    material.lightingModel = .constant
    material.diffuse.contents = UIColor.white
    material.readsFromDepthBuffer = false
    geometry.materials = [material]
    DispatchQueue.main.async { self.cloudNode.geometry = geometry }
  }

  // MARK: status and saving (workQueue)

  private func holeInfo(_ h: LidarMeasure.Hole) -> [String: Any] {
    let dx = h.centerX - lastCam.x, dz = h.centerZ - lastCam.z
    return [
      "lengthCm": round1(h.lengthM * 100),
      "widthCm": round1(h.widthM * 100),
      "areaCm2": Int((h.areaM2 * 10_000).rounded()),
      "maxDepthCm": round1(h.maxDepthM * 100),
      "meanDepthCm": round1(h.meanDepthM * 100),
      "volumeL": round1(h.volumeM3 * 1000),
      "noiseCm": round1(h.noiseM * 100),
      "samplesPerCell": round1(h.samplesPerCell),
      "cells": h.cells,
      "distanceM": round1((dx * dx + dz * dz).squareRoot()),
    ]
  }

  private func round1(_ v: Float) -> Double {
    (Double(v) * 10).rounded() / 10
  }

  private func sendStatus() {
    var payload: [String: Any] = [
      "supported": Self.supported,
      "tracking": tracking,
      "speedMs": round1(speed),
      "fps": Double(processedTimes.count) / 2,
      "points": measure.lastPoints,
      "cells": measure.cells.count,
      "framesUsed": measure.framesUsed,
      "framesRejected": measure.framesRejected,
      "planeOk": measure.plane != nil,
      "holes": holes.prefix(5).map { holeInfo($0) },
    ]
    if let errorText { payload["error"] = errorText }
    DispatchQueue.main.async { self.onStatus(payload) }
  }

  private func writeScan(note: String?) throws -> String {
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("LidarTests").appendingPathComponent(fmt.string(from: Date()))
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let s = measure.settings
    // Cells as rows: ix, iz (cell index; × cellM = world metres), samples, mean depth (mm), spread (mm).
    var rows: [[Any]] = []
    rows.reserveCapacity(measure.cells.count)
    for (key, c) in measure.cells where c.n >= s.minSamples {
      let (ix, iz) = LidarMeasure.unkey(key)
      rows.append([Int(ix), Int(iz), Int(c.n), Int((c.mean * 1000).rounded()), Int((c.sd * 1000).rounded())])
    }
    var scan: [String: Any] = [
      "saved": ISO8601DateFormatter().string(from: Date()),
      "note": note ?? "",
      "settings": [
        "cellM": s.cellM, "minRangeM": s.minRangeM, "maxRangeM": s.maxRangeM,
        "maxIncidenceDeg": s.maxIncidenceDeg, "minConfidence": Int(s.minConfidence),
        "holeDepthM": s.holeDepthM, "edgeDepthM": s.edgeDepthM, "minSamples": Int(s.minSamples),
        "smoothedDepth": useSmoothed,
      ],
      "framesUsed": measure.framesUsed,
      "framesRejected": measure.framesRejected,
      "holes": measure.findHoles().map { holeInfo($0) },
      "cellColumns": ["ix", "iz", "samples", "meanDepthMm", "spreadMm"],
      "cells": rows,
    ]
    if let p = measure.plane { scan["plane"] = ["a": p.x, "b": p.y, "c": p.z] }
    let data = try JSONSerialization.data(withJSONObject: scan, options: [])
    let url = dir.appendingPathComponent("scan.json")
    try data.write(to: url)
    return url.path
  }
}

/// Average gravity (device axes) and how much the tilt moved, while a measurement runs.
private final class GravityMean {
  private let lock = NSLock()
  private var sum = SIMD3<Double>(0, 0, 0)
  private var count = 0.0
  private var low = Double.infinity
  private var high = -Double.infinity

  func add(_ s: RideMotion.Sample) {
    let tilt = RideMotion.angles(gx: s.gx, gy: s.gy, gz: s.gz).tiltDown
    lock.lock(); defer { lock.unlock() }
    sum += SIMD3(s.gx, s.gy, s.gz)
    count += 1
    low = min(low, tilt)
    high = max(high, tilt)
  }

  var mean: SIMD3<Double>? {
    lock.lock(); defer { lock.unlock() }
    return count > 0 ? sum / count : nil
  }

  var spreadDeg: Double {
    lock.lock(); defer { lock.unlock() }
    return count > 0 ? high - low : 0
  }
}
