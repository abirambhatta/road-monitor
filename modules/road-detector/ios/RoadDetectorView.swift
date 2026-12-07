import AVFoundation
import ExpoModulesCore
import UIKit

/// Camera preview + live detection + ride recording, as one native view.
///
/// Threads: the capture session is configured on `sessionQueue`; frames arrive on
/// `captureQueue` (recording happens there); the model runs on `inferenceQueue`, one frame at
/// a time (a new frame is skipped while the model is busy, as in Apple's live-capture sample);
/// boxes are drawn on the main thread.
final class RoadDetectorView: ExpoView, AVCaptureVideoDataOutputSampleBufferDelegate {
  let onStatus = EventDispatcher()
  let onExportProgress = EventDispatcher()
  let onRecordingFinished = EventDispatcher()

  private let session = AVCaptureSession()
  private let sessionQueue = DispatchQueue(label: "road-detector.session")
  private let captureQueue = DispatchQueue(label: "road-detector.capture")
  // One model request is shared by all views, so all views share one inference queue.
  private static let sharedInferenceQueue = DispatchQueue(label: "road-detector.inference")
  private var inferenceQueue: DispatchQueue { RoadDetectorView.sharedInferenceQueue }
  private let videoOutput = AVCaptureVideoDataOutput()
  private var videoInput: AVCaptureDeviceInput?
  private let previewLayer: AVCaptureVideoPreviewLayer
  private let overlay = CALayer()

  private static var sharedDetector: Detector?
  private static let detectorLock = NSLock()
  private let counter = PotholeCounter()
  private let stabiliser = LabelStabiliser()   // steady boxes and labels; lives on inferenceQueue

  // Shared between threads, guarded by `lock`.
  private let lock = NSLock()
  private var busy = false
  private var recorder: RideRecorder?
  private var upsideDownValue = false
  private var recordingUpsideDown = false
  private var skipToggle = false

  // Props
  private var active = true
  private var lensType = "AVCaptureDeviceTypeBuiltInWideAngleCamera"
  private var strongStabilization = true   // strongest mode the camera format offers; false = standard
  private var stabilizationName = "off"     // the mode that is really active, for the status and ride.json
  private var focusLocked = false
  var confidence: Float {
    get { lock.lock(); defer { lock.unlock() }; return confidenceValue }
    set { lock.lock(); confidenceValue = newValue; lock.unlock() }
  }
  private var confidenceValue: Float = 0.25
  var showBoxes = true
  var upsideDown: Bool {
    get { lock.lock(); defer { lock.unlock() }; return upsideDownValue }
    set { lock.lock(); upsideDownValue = newValue; lock.unlock() }
  }

  // Stats
  private var configured = false
  private var running = false
  private var frameSize = CGSize(width: 1920, height: 1080)
  private var inferCount = 0
  private var inferMsSum = 0.0
  private var statsStart = CACurrentMediaTime()
  private var lastStatus = 0.0
  private var fps = 0.0
  private var inferMs = 0.0
  private var potholeCount = 0      // main thread copy of counter.count

  required init(appContext: AppContext? = nil) {
    previewLayer = AVCaptureVideoPreviewLayer(session: session)
    super.init(appContext: appContext)
    backgroundColor = .black
    previewLayer.videoGravity = .resizeAspectFill
    layer.addSublayer(previewLayer)
    overlay.masksToBounds = true
    layer.addSublayer(overlay)
    NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged),
                                           name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    // Load the model off the main thread (the first load can take a second or more).
    DispatchQueue.global(qos: .userInitiated).async { _ = RoadDetectorView.loadDetector() }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    let s = session
    sessionQueue.async { if s.isRunning { s.stopRunning() } }
  }

  /// The model is loaded once per app run (first use), from whichever thread asks first.
  static func loadDetector() -> Detector {
    detectorLock.lock(); defer { detectorLock.unlock() }
    if let d = sharedDetector { return d }
    let d = Detector()
    sharedDetector = d
    return d
  }

  /// The model if it has finished loading; nil while it is still loading. Never blocks.
  static func peekDetector() -> Detector? {
    guard detectorLock.try() else { return nil }
    defer { detectorLock.unlock() }
    return sharedDetector
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    previewLayer.frame = bounds
    overlay.frame = bounds
    CATransaction.commit()
    applyPreviewRotation()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      // Leaving the screen while recording: close the ride properly so the video plays.
      lock.lock(); let rec = recorder; recorder = nil; lock.unlock()
      rec?.finish { _ in }
    }
    updateRunning()
  }

  // MARK: - Props

  func setActive(_ value: Bool) {
    active = value
    updateRunning()
  }

  /// "strong" (default) = the strongest stabilisation the camera format offers; "standard" = the light one.
  func setStabilization(_ value: String?) {
    let strong = (value ?? "strong") != "standard"
    guard strong != strongStabilization else { return }
    strongStabilization = strong
    if configured { sessionQueue.async { self.applyStabilization() } }
  }

  func setLens(_ type: String?) {
    let t = type ?? "AVCaptureDeviceTypeBuiltInWideAngleCamera"
    guard t != lensType || !configured else { return }
    lensType = t
    if configured { sessionQueue.async { self.switchInput() } }
  }

  func setFocusLocked(_ value: Bool) {
    focusLocked = value
    sessionQueue.async { self.applyFocus() }
  }

  // MARK: - Session

  private func updateRunning() {
    let shouldRun = active && window != nil
    sessionQueue.async {
      if shouldRun {
        if !self.configured { self.configure() }
        if !self.session.isRunning { self.session.startRunning() }
      } else if self.session.isRunning {
        self.session.stopRunning()
      }
      self.running = self.session.isRunning
      DispatchQueue.main.async { self.emitStatus(force: true) }
    }
  }

  private func device(for type: String) -> AVCaptureDevice? {
    let t = AVCaptureDevice.DeviceType(rawValue: type)
    return AVCaptureDevice.default(t, for: .video, position: .back)
      ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
  }

  /// sessionQueue
  private func configure() {
    session.beginConfiguration()
    session.sessionPreset = .hd1920x1080
    if let dev = device(for: lensType), let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
      session.addInput(input)
      videoInput = input
    }
    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
    videoOutput.alwaysDiscardsLateVideoFrames = true
    videoOutput.setSampleBufferDelegate(self, queue: captureQueue)
    if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
    session.commitConfiguration()
    applyStabilization()   // after commit: the camera format chosen by the preset is active only then
    applyFrameRate()
    applyFocus()
    configured = true
    DispatchQueue.main.async { self.applyPreviewRotation() }
  }

  /// sessionQueue
  private func switchInput() {
    guard let dev = device(for: lensType) else { return }
    session.beginConfiguration()
    if let old = videoInput { session.removeInput(old) }
    if let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
      session.addInput(input)
      videoInput = input
    } else if let old = videoInput, session.canAddInput(old) {
      session.addInput(old)
    }
    session.commitConfiguration()
    applyStabilization()
    applyFrameRate()
    applyFocus()
    DispatchQueue.main.async { self.applyPreviewRotation() }
  }

  /// Stabilisation steadies the picture on a vibrating mount. "Strong" asks for the strongest mode the
  /// active camera format supports (iOS 18 enhanced extended cinematic, then extended cinematic, then
  /// cinematic), otherwise standard. Stronger modes crop the picture more and delay it slightly.
  /// The same mode is applied to the preview, so the on-screen picture has the same crop as the frames
  /// the boxes come from. sessionQueue.
  private func applyStabilization() {
    var mode = AVCaptureVideoStabilizationMode.standard
    if strongStabilization, let format = videoInput?.device.activeFormat {
      var wanted: [AVCaptureVideoStabilizationMode] = []
      if #available(iOS 18.0, *) { wanted.append(.cinematicExtendedEnhanced) }
      wanted.append(.cinematicExtended)
      wanted.append(.cinematic)
      if let best = wanted.first(where: { format.isVideoStabilizationModeSupported($0) }) { mode = best }
    }
    if let conn = videoOutput.connection(with: .video), conn.isVideoStabilizationSupported {
      conn.preferredVideoStabilizationMode = mode
    }
    DispatchQueue.main.async {
      if let conn = self.previewLayer.connection, conn.isVideoStabilizationSupported {
        conn.preferredVideoStabilizationMode = mode
      }
      // The camera may fall back to another mode without an error, so report the one really in use.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        let active = self.videoOutput.connection(with: .video)?.activeVideoStabilizationMode ?? .off
        self.stabilizationName = RoadDetectorView.name(of: active)
        self.emitStatus(force: true)
      }
    }
  }

  private static func name(of mode: AVCaptureVideoStabilizationMode) -> String {
    switch mode {
    case .off: return "off"
    case .standard: return "standard"
    case .cinematic: return "cinematic"
    case .cinematicExtended: return "cinematicExtended"
    case .auto: return "auto"
    default:
      if #available(iOS 18.0, *), mode == .cinematicExtendedEnhanced { return "cinematicExtendedEnhanced" }
      if #available(iOS 17.0, *), mode == .previewOptimized { return "previewOptimized" }
      return "other"
    }
  }

  /// 30 fps is enough for the model and keeps the recording small.
  private func applyFrameRate() {
    guard let dev = videoInput?.device, (try? dev.lockForConfiguration()) != nil else { return }
    let want = CMTime(value: 1, timescale: 30)
    if dev.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameDuration <= want && $0.maxFrameDuration >= want }) {
      dev.activeVideoMinFrameDuration = want
      dev.activeVideoMaxFrameDuration = want
    }
    dev.unlockForConfiguration()
  }

  /// Road distance barely changes while riding, so a locked focus stops autofocus "hunting".
  private func applyFocus() {
    guard let dev = videoInput?.device, (try? dev.lockForConfiguration()) != nil else { return }
    if focusLocked, dev.isFocusModeSupported(.locked) {
      dev.focusMode = .locked
    } else if dev.isFocusModeSupported(.continuousAutoFocus) {
      dev.focusMode = .continuousAutoFocus
    }
    dev.unlockForConfiguration()
  }

  /// The app UI is portrait; the preview is drawn portrait so the picture matches the real world
  /// however the phone is held (like the Camera app).
  private func applyPreviewRotation() {
    guard let conn = previewLayer.connection else { return }
    if #available(iOS 17.0, *) {
      if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
    } else if conn.isVideoOrientationSupported {
      conn.videoOrientation = .portrait
    }
  }

  @objc private func thermalChanged() {
    DispatchQueue.main.async { self.emitStatus(force: true) }
  }

  // MARK: - Frames

  func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    if let fd = CMSampleBufferGetFormatDescription(sampleBuffer) {
      let dims = CMVideoFormatDescriptionGetDimensions(fd)
      frameSize = CGSize(width: Int(dims.width), height: Int(dims.height))
    }
    lock.lock()
    let rec = recorder
    // When the phone is hot, check every other frame (about 15 per second instead of 30).
    let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    skipToggle.toggle()
    let skip = busy || (hot && skipToggle)
    if !skip { busy = true }
    let flip = rec != nil ? recordingUpsideDown : upsideDownValue
    let conf = confidenceValue
    lock.unlock()

    rec?.append(sampleBuffer)
    if skip { return }
    guard let model = RoadDetectorView.peekDetector(), model.isLoaded,
          let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
      lock.lock(); busy = false; lock.unlock()
      return
    }
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    inferenceQueue.async {
      let t0 = CACurrentMediaTime()
      let dets = model.detect(pb, upsideDown: flip, minConfidence: conf)
      let ms = (CACurrentMediaTime() - t0) * 1000
      rec?.logDetections(dets, at: pts)
      self.counter.update(dets, time: CMTimeGetSeconds(pts))   // counter lives on inferenceQueue
      let steady = self.stabiliser.update(dets, time: CMTimeGetSeconds(pts))
      let count = self.counter.count
      self.lock.lock(); self.busy = false; self.lock.unlock()
      DispatchQueue.main.async {
        self.inferCount += 1
        self.inferMsSum += ms
        self.potholeCount = count
        self.draw(steady)
        self.emitStatus(force: false)
      }
    }
  }

  // MARK: - Drawing (main thread)

  private func draw(_ dets: [Detection]) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    overlay.sublayers?.forEach { $0.removeFromSuperlayer() }
    if showBoxes {
      for d in dets {
        // Buffer coordinates are the capture device's own coordinates, which the preview
        // layer converts for its rotation and aspect fill.
        let r = previewLayer.layerRectConverted(fromMetadataOutputRect: d.rect)
        let color = BoxedVideoExporter.colors[max(0, min(BoxedVideoExporter.colors.count - 1, d.cls))]
        let box = CAShapeLayer()
        box.frame = r
        box.path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: r.size), cornerRadius: 4).cgPath
        box.strokeColor = color
        box.fillColor = UIColor.clear.cgColor
        box.lineWidth = 2.5
        overlay.addSublayer(box)

        let label = "\(d.name.replacingOccurrences(of: "_", with: " ")) \(Int((d.conf * 100).rounded()))%"
        let text = CATextLayer()
        text.string = label
        text.fontSize = 12
        text.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        text.foregroundColor = UIColor.black.cgColor
        text.backgroundColor = color
        text.cornerRadius = 3
        text.alignmentMode = .center
        text.contentsScale = UIScreen.main.scale
        let w = CGFloat(label.count) * 7.2 + 8
        text.frame = CGRect(x: r.minX, y: max(0, r.minY - 17), width: w, height: 16)
        overlay.addSublayer(text)
      }
    }
    CATransaction.commit()
  }

  private func emitStatus(force: Bool) {
    let now = CACurrentMediaTime()
    let elapsed = now - statsStart
    if elapsed >= 1 {
      fps = Double(inferCount) / elapsed
      inferMs = inferCount > 0 ? inferMsSum / Double(inferCount) : 0
      inferCount = 0
      inferMsSum = 0
      statsStart = now
    }
    if !force && now - lastStatus < 0.5 { return }
    lastStatus = now
    lock.lock()
    let recording = recorder != nil
    lock.unlock()
    let thermal: String
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: thermal = "nominal"
    case .fair: thermal = "fair"
    case .serious: thermal = "serious"
    case .critical: thermal = "critical"
    @unknown default: thermal = "unknown"
    }
    let d = RoadDetectorView.peekDetector()
    var payload: [String: Any] = [
      "modelLoaded": d?.isLoaded ?? false,
      "modelName": d?.modelName ?? "loading",
      "running": running,
      "fps": (fps * 10).rounded() / 10,
      "inferenceMs": (inferMs * 10).rounded() / 10,
      "thermal": thermal,
      "potholes": potholeCount,
      "recording": recording,
      "stabilization": stabilizationName,
    ]
    if let err = d?.loadError { payload["modelError"] = err }
    onStatus(payload)
  }

  // MARK: - Recording

  /// Main thread. Returns the ride folder path.
  func startRecording() throws -> String {
    lock.lock()
    if recorder != nil {
      let f = recorder!.folder.path
      lock.unlock()
      return f
    }
    let flip = upsideDownValue
    lock.unlock()
    let size = frameSize
    let rec = try RideRecorder(width: Int(size.width), height: Int(size.height), upsideDown: flip, meta: [
      "lens": lensType,
      "model": RoadDetectorView.peekDetector()?.modelName ?? "loading",
      "confidence": Double(confidence),
      "model_input": "letterbox 640x640, grey 114",
      "focus_locked": focusLocked,
      "stabilization": stabilizationName,
      "app": "Road Monitor",
    ])
    inferenceQueue.sync { counter.reset(); stabiliser.reset() }
    potholeCount = 0
    lock.lock()
    recordingUpsideDown = flip
    recorder = rec
    lock.unlock()
    emitStatus(force: true)
    return rec.folder.path
  }

  /// Main thread. Adds a GPS fix to the ride being recorded (ignored when not recording).
  func logLocation(lat: Double, lon: Double, accuracy: Double?, speed: Double?, unixMs: Double) {
    lock.lock()
    let rec = recorder
    lock.unlock()
    rec?.logLocation(lat: lat, lon: lon, accuracy: accuracy, speed: speed, unixMs: unixMs)
  }

  /// Finishes the clean video at once (resolves the promise), then makes the boxed copy and
  /// saves it to Photos in the background, reporting through events.
  func stopRecording(_ promise: Promise) {
    lock.lock()
    let rec = recorder
    recorder = nil
    lock.unlock()
    guard let rec else {
      promise.resolve(["stopped": false])
      return
    }
    let potholes = potholeCount
    rec.finish { error in
      DispatchQueue.main.async {
        self.emitStatus(force: true)
        if let error {
          promise.reject("ERR_RECORDING", error.localizedDescription)
          return
        }
        promise.resolve([
          "stopped": true,
          "folder": rec.folder.path,
          "cleanVideo": rec.videoURL.path,
          "detections": rec.logURL.path,
          "frames": rec.framesWritten,
          "potholes": potholes,
        ])
        BoxedVideoExporter.export(ride: rec, progress: { p in
          DispatchQueue.main.async { self.onExportProgress(["progress": p]) }
        }, done: { url, error in
          guard let url else {
            DispatchQueue.main.async {
              self.onRecordingFinished(["folder": rec.folder.path, "error": error?.localizedDescription ?? "Export failed"])
            }
            return
          }
          BoxedVideoExporter.saveToPhotos(url) { saved, why in
            DispatchQueue.main.async {
              var info: [String: Any] = [
                "folder": rec.folder.path, "cleanVideo": rec.videoURL.path, "boxedVideo": url.path,
                "savedToPhotos": saved, "potholes": potholes,
              ]
              if let why { info["photosError"] = why }
              self.onRecordingFinished(info)
            }
          }
        })
      }
    }
  }
}
