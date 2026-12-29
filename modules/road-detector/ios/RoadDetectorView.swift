import AVFoundation
import CoreImage
import ExpoModulesCore
import ImageIO
import simd
import UIKit

/// Camera preview + live detection + ride recording, as one native view.
///
/// Threads: the capture session is configured on `sessionQueue`; frames arrive on
/// `captureQueue` (recording happens there); the model runs on `inferenceQueue`, one frame at
/// a time (a new frame is skipped while the model is busy, as in Apple's live-capture sample);
/// boxes are drawn on the main thread.
///
/// What is on screen: each frame the model has checked is shown together with its boxes, in one main-thread
/// step (`frameLayer`), like the laptop detector page. The camera's own live preview (`previewLayer`) comes
/// through a separate pipeline with its own delay (strong stabilisation delays it differently from the frames the
/// model gets), so boxes drawn over it sat on a slightly different moment of the picture and seemed to move.
/// The live preview is only shown until the first checked frame arrives, or if the frame layer fails.
///
/// LiDAR app ("RM LiDAR", Info.plist key RMLidarDepth): the same session uses the LiDAR depth camera, which gives
/// the normal picture plus a depth map of the same view, so the model and the depth run together (no ARKit).
///
/// Wide LiDAR app ("RM LiDAR Wide", also RMLidarWide): two cameras run at once in an AVCaptureMultiCamSession. The
/// model and the video use the 0.5x camera; the LiDAR camera gives only depth, and `LensMatch` finds each box in the
/// depth map. If the phone cannot run the pair, the app works like RM LiDAR (1x) and shows the reason.
final class RoadDetectorView: ExpoView, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDepthDataOutputDelegate {
  let onStatus = EventDispatcher()
  let onExportProgress = EventDispatcher()
  let onRecordingFinished = EventDispatcher()

  /// Replaced once at most: when the two-camera session of the wide app cannot run. sessionQueue after init.
  private var session: AVCaptureSession
  private let sessionQueue = DispatchQueue(label: "road-detector.session")
  private let captureQueue = DispatchQueue(label: "road-detector.capture")
  // One model request is shared by all views, so all views share one inference queue.
  private static let sharedInferenceQueue = DispatchQueue(label: "road-detector.inference")
  private var inferenceQueue: DispatchQueue { RoadDetectorView.sharedInferenceQueue }
  private let videoOutput = AVCaptureVideoDataOutput()
  private var videoInput: AVCaptureDeviceInput?
  private let previewLayer: AVCaptureVideoPreviewLayer
  /// Shows the frames the model checked, turned portrait like the preview. Main thread.
  private let frameLayer = AVSampleBufferDisplayLayer()
  private var showingFrames = false   // main thread: frameLayer is in use (boxes are mapped onto it)
  private var shownSize = CGSize(width: 1920, height: 1080)   // main thread: size of the frame on screen
  /// How late the picture on screen is: time now minus the frame's capture time, smoothed (ms). Main thread.
  private var lagMs = 0.0
  private let overlay = CALayer()

  private static var sharedDetector: Detector?
  private static let detectorLock = NSLock()
  private let stabiliser = LabelStabiliser()   // steady boxes, labels and pothole records; lives on inferenceQueue
  /// Best photo of each pothole so far, by object id. inferenceQueue.
  private var potholePhotos: [Int: PotholePhoto] = [:]
  private static let photoContext = CIContext(options: [.cacheIntermediates: false])
  /// GPS for the ride being recorded. Main thread.
  private var location: RideLocation?
  /// Tilt watch while the camera runs: smoothed gravity for pothole sizes, the mount-moved warning, and the ride's
  /// motion.jsonl while recording (one motion manager for all three).
  private let mountWatch = MountWatch()
  /// Pothole size of each tracked pothole at its closest clear view, by object id. inferenceQueue.
  private var potholeSizes: [Int: [String: Any]] = [:]
  /// Vehicle and calibration in use, as JSON from the app; saved in ride.json as "setup". Main thread.
  private var rideInfoJSON: String?

  // LiDAR depth (RM LiDAR app only)
  /// Set at build time (app.config.ts, APP_VARIANT=lidar).
  static let lidarApp = Bundle.main.object(forInfoDictionaryKey: "RMLidarDepth") as? Bool ?? false
  private static let lidarType = AVCaptureDevice.DeviceType.builtInLiDARDepthCamera.rawValue
  private let depthOutput = AVCaptureDepthDataOutput()
  private let depthQueue = DispatchQueue(label: "road-detector.depth")
  /// LiDAR readings of each tracked pothole, by object id. inferenceQueue.
  private var depthTracks: [Int: DepthTrack] = [:]
  /// Set at build time (APP_VARIANT=lidarwide): the 0.5x camera and the LiDAR together.
  static let wideApp = lidarApp && (Bundle.main.object(forInfoDictionaryKey: "RMLidarWide") as? Bool ?? false)
  // Guarded by `lock`:
  private var wideOnValue = false         // the picture comes from the 0.5x camera, the depth from the LiDAR camera
  private var wideError: String?
  private var lensMatch: LensMatch?       // where a 0.5x box lies in the depth map; nil until the first frame
  private var lensPose: LensMatch?        // R and t between the lenses (camera matrix not filled in yet)
  private var lensPoseSource = ""
  private var wideIntrinsics = ""         // where the 0.5x camera matrix came from
  private var depthFovDeg = 0.0           // field of view of the LiDAR camera's format in the wide app
  private var lidarArea: CGRect?          // the part of the picture the LiDAR sees (0-1), drawn as a dashed frame
  private var lidarOnValue = false        // the depth camera is the session's input
  private var lidarError: String?
  private var lidarFormat = ""
  private var depthFrames: [DepthFrame] = []   // the last few depth maps, oldest first
  private var depthCount = 0                   // depth maps since the last status
  private var depthFps = 0.0
  private var depthCentreM = 0.0               // middle of the view, for the status line
  private var depthValid = 0.0                 // share of pixels with a reading
  private var depthIntrinsics = ""             // where the camera matrix came from

  // Shared between threads, guarded by `lock`.
  private let lock = NSLock()
  private var busy = false
  /// The newest frame that arrived while the model was busy; it is checked as soon as the model is free
  /// (dropping it instead caps the model at half the camera rate whenever a check takes over one frame time).
  private var pending: Job?
  private var recorder: RideRecorder?
  private var upsideDownValue = false
  private var recordingUpsideDown = false
  private var skipToggle = false
  /// Set by takeSnapshot: called with the next camera frame (captureQueue). Guarded by `lock`.
  private var snapshotWaiter: ((CMSampleBuffer, Bool) -> Void)?
  /// Calibration for pothole sizes (nil = not calibrated) and the field of view of the camera format in use.
  private var sizingValue: SizerCalibration?
  private var fovDegValue = 0.0

  // Props
  private var active = true
  private var lensType = "AVCaptureDeviceTypeBuiltInWideAngleCamera"
  private var strongStabilization = false  // true = strongest mode the camera format offers (delays frames by seconds)
  private var stabilizationName = "off"     // the mode that is really active, for the status and ride.json
  private var focusLocked = false
  private var frameRateProp = 30        // main thread: the rate asked for (30 or 60)
  private var appliedFrameRate = 30     // main thread: the rate last sent to the camera
  private var wantedFps = 30            // sessionQueue copy
  private var cameraFps = 0.0           // the rate really in use, for the status and ride.json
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
  private var potholeCount = 0      // main thread copy of stabiliser.potholeCount

  required init(appContext: AppContext? = nil) {
    if RoadDetectorView.wideApp, AVCaptureMultiCamSession.isMultiCamSupported {
      session = AVCaptureMultiCamSession()
      previewLayer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
    } else {
      session = AVCaptureSession()
      previewLayer = AVCaptureVideoPreviewLayer(session: session)
    }
    super.init(appContext: appContext)
    backgroundColor = .black
    previewLayer.videoGravity = .resizeAspectFill
    layer.addSublayer(previewLayer)
    frameLayer.videoGravity = .resizeAspectFill
    layer.addSublayer(frameLayer)
    overlay.masksToBounds = true
    layer.addSublayer(overlay)
    NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged),
                                           name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    if RoadDetectorView.wideApp {
      NotificationCenter.default.addObserver(self, selector: #selector(sessionFailed(_:)),
                                             name: AVCaptureSession.runtimeErrorNotification, object: nil)
    }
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
    layer.masksToBounds = true
    // Frames arrive landscape (the sensor's way round); the layer is landscape-sized and turned a quarter
    // clockwise, as the preview's 90° rotation does.
    frameLayer.setAffineTransform(.identity)
    frameLayer.bounds = CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
    frameLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
    frameLayer.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 2))
    overlay.frame = bounds
    CATransaction.commit()
    applyPreviewRotation()
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      // Leaving the screen while recording: close the ride properly so the video plays.
      lock.lock(); let rec = recorder; recorder = nil; lock.unlock()
      location?.stop()
      location = nil
      mountWatch.setRecorder(nil)
      if let rec {
        flushPotholes(into: rec)
        rec.finish { _ in }
      }
    }
    updateRunning()
  }

  // MARK: - Props

  func setActive(_ value: Bool) {
    active = value
    updateRunning()
  }

  /// "standard" (default) = the light, low-delay one; "strong" = the strongest the camera format offers (delays frames by seconds).
  func setStabilization(_ value: String?) {
    let strong = value == "strong"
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

  func setRideInfo(_ json: String?) {
    rideInfoJSON = json
  }

  /// Calibration for pothole sizes (JSON from the app), or nil when the vehicle is not calibrated.
  func setSizing(_ json: String?) {
    let cal = SizerCalibration.from(json: json)
    lock.lock(); sizingValue = cal; lock.unlock()
  }

  private var sizing: SizerCalibration? {
    lock.lock(); defer { lock.unlock() }; return sizingValue
  }

  /// sessionQueue: the horizontal field of view of the active camera format (for pothole sizes).
  private func refreshFov() {
    let f = RoadDetectorView.fieldOfView(of: videoInput?.device)
    lock.lock(); fovDegValue = f; lock.unlock()
  }

  /// Horizontal field of view of the picture as delivered. iOS straightens the 0.5x picture by default, which makes
  /// its view narrower than `videoFieldOfView` says; the 1x camera has no such correction (both values are equal).
  private static func fieldOfView(of dev: AVCaptureDevice?) -> Double {
    guard let dev else { return 0 }
    let f = dev.activeFormat
    return Double(dev.isGeometricDistortionCorrectionSupported && dev.isGeometricDistortionCorrectionEnabled
      ? f.geometricDistortionCorrectedVideoFieldOfView : f.videoFieldOfView)
  }

  /// Size of a pothole box with the vehicle's camera height and the tilt at the moment the picture was taken (`at`,
  /// host clock): strong stabilisation hands pictures over more than a second late, and the tilt has changed by then.
  /// Nil when not calibrated or no tilt yet.
  private func size(of rect: CGRect, at: Double) -> PotholeSize? {
    lock.lock(); let cal = sizingValue, fov = fovDegValue, fs = frameSize; lock.unlock()
    guard let cal, let g = mountWatch.gravity(at: at) else { return nil }
    return PotholeSizer.measure(rect: rect, frame: fs, fovDeg: fov, gravity: g, cal: cal)
  }

  /// When a picture was taken, on the clock the motion sensors use (seconds).
  private func hostSeconds(_ pts: CMTime) -> Double {
    let host = CMClockGetHostTimeClock()
    let t = CMTimeGetSeconds(CMSyncConvertTime(pts, from: session.synchronizationClock ?? host, to: host))
    return t.isFinite ? t : CACurrentMediaTime()
  }

  /// 30 (default) or 60 frames per second. A change during a recording waits until Stop.
  func setFrameRate(_ value: Int?) {
    frameRateProp = (value ?? 30) >= 60 ? 60 : 30
    applyFrameRateProp()
  }

  /// Main thread.
  private func applyFrameRateProp() {
    lock.lock(); let recording = recorder != nil; lock.unlock()
    let f = frameRateProp
    guard !recording, f != appliedFrameRate else { return }
    appliedFrameRate = f
    sessionQueue.async {
      self.wantedFps = f
      if self.configured {
        self.applyFrameRate()
        self.applyStabilization()
      }
    }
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
        self.mountWatch.start()
      } else {
        if self.session.isRunning { self.session.stopRunning() }
        self.mountWatch.stop()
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
    if RoadDetectorView.wideApp {
      if session is AVCaptureMultiCamSession {
        guard let why = configureWide() else {
          finishConfigure()
          return
        }
        leaveMultiCam(why)
      } else {
        lock.lock(); wideError = "This phone cannot run two cameras at once"; lock.unlock()
      }
    }
    session.beginConfiguration()
    let lidar = RoadDetectorView.lidarApp && addLidarInput()
    if !lidar {
      session.sessionPreset = .hd1920x1080
      if let dev = device(for: lensType), let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
        session.addInput(input)
        videoInput = input
      }
    }
    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
    videoOutput.alwaysDiscardsLateVideoFrames = true
    videoOutput.setSampleBufferDelegate(self, queue: captureQueue)
    if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
    if lidar { addDepthOutput() }
    session.commitConfiguration()
    finishConfigure()
  }

  /// sessionQueue
  private func finishConfigure() {
    applyFrameRate()       // after commit: the camera format chosen by the preset is active only then
    applyStabilization()   // after the frame rate, which may switch the camera format
    applyFocus()
    configured = true
    DispatchQueue.main.async { self.applyPreviewRotation() }
  }

  /// The 0.5x camera for the picture and the LiDAR camera for depth only, side by side. Returns the reason when this
  /// phone cannot do it, nil when it works. Connections are made by hand, as a two-camera session needs. sessionQueue.
  private func configureWide() -> String? {
    guard let multi = session as? AVCaptureMultiCamSession else { return "No two-camera session" }
    guard let wide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) else {
      return "No 0.5x camera"
    }
    guard let lidar = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
      return "No LiDAR camera"
    }
    let sets = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInUltraWideCamera, .builtInLiDARDepthCamera],
                                                mediaType: .video, position: .back).supportedMultiCamDeviceSets
    let pair: Set<String> = [wide.uniqueID, lidar.uniqueID]
    guard sets.contains(where: { pair.isSubset(of: Set($0.map(\.uniqueID))) }) else {
      return "iOS does not allow 0.5x and LiDAR together on this phone"
    }

    let want = CMTime(value: 1, timescale: 30)
    func size(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
    func usable(_ f: AVCaptureDevice.Format) -> Bool {
      f.isMultiCamSupported
        && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        && f.videoSupportedFrameRateRanges.contains { $0.minFrameDuration <= want && $0.maxFrameDuration >= want }
    }
    let wideFormats = wide.formats.filter { usable($0) && size($0).width == 1920 && size($0).height == 1080 }
    guard let wideFormat = wideFormats.first(where: { !$0.isVideoBinned }) ?? wideFormats.first else {
      return "No 1080p two-camera format on the 0.5x camera"
    }
    // The LiDAR camera's own picture is not used: take the tallest view (4:3 before 16:9), then the smallest picture.
    let lidarFormats = lidar.formats.filter { usable($0) && !$0.supportedDepthDataFormats.isEmpty && size($0).width >= 640 }
    func rank(_ f: AVCaptureDevice.Format) -> (Double, Int32) {
      (Double(size(f).width) / Double(max(1, size(f).height)), size(f).width)
    }
    guard let lidarFormat = lidarFormats.min(by: { rank($0) < rank($1) }) else {
      return "No two-camera format with depth on the LiDAR camera"
    }
    let depths = lidarFormat.supportedDepthDataFormats
    let sixteen = depths.filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat16 }
    guard let depth = (sixteen.isEmpty ? depths : sixteen).max(by: { size($0).width < size($1).width }) else {
      return "No depth format"
    }
    // Formats first: a two-camera session only accepts an input whose format allows it.
    for (dev, format) in [(wide, wideFormat), (lidar, lidarFormat)] {
      guard (try? dev.lockForConfiguration()) != nil else { return "A camera is locked by another app" }
      dev.activeFormat = format
      if dev === lidar { dev.activeDepthDataFormat = depth }
      dev.activeVideoMinFrameDuration = want
      dev.activeVideoMaxFrameDuration = want
      dev.unlockForConfiguration()
    }

    multi.beginConfiguration()
    let failure = connectWide(multi, wide: wide, lidar: lidar)
    multi.commitConfiguration()
    if let failure { return failure }
    // Above 1.0 iOS refuses to start the session.
    guard multi.hardwareCost <= 1 else { return String(format: "Too heavy for this phone (cost %.2f)", multi.hardwareCost) }

    let pose = RoadDetectorView.lensPose(wide: wide)
    let v = size(wideFormat), l = size(lidarFormat), d = size(depth)
    lock.lock()
    wideOnValue = true
    wideError = nil
    lidarOnValue = true
    lidarError = nil
    lensPose = pose.match
    lensPoseSource = pose.source
    depthFovDeg = Double(lidarFormat.videoFieldOfView)
    self.lidarFormat = "0.5x \(v.width)x\(v.height) + LiDAR \(l.width)x\(l.height), depth \(d.width)x\(d.height), "
      + String(format: "cost %.2f", multi.hardwareCost)
    lock.unlock()
    return nil
  }

  /// Inside begin/commit of the two-camera session. Returns what could not be connected.
  private func connectWide(_ multi: AVCaptureMultiCamSession, wide: AVCaptureDevice, lidar: AVCaptureDevice) -> String? {
    guard let wideInput = try? AVCaptureDeviceInput(device: wide), multi.canAddInput(wideInput) else {
      return "The 0.5x camera could not be added"
    }
    multi.addInputWithNoConnections(wideInput)
    guard let lidarInput = try? AVCaptureDeviceInput(device: lidar), multi.canAddInput(lidarInput) else {
      return "The LiDAR camera could not be added next to the 0.5x camera"
    }
    multi.addInputWithNoConnections(lidarInput)
    guard let picturePort = wideInput.ports.first(where: { $0.mediaType == .video }),
          let depthPort = lidarInput.ports.first(where: { $0.mediaType == .depthData }) else {
      return "A camera gives no picture or no depth"
    }

    videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
    videoOutput.alwaysDiscardsLateVideoFrames = true
    videoOutput.setSampleBufferDelegate(self, queue: captureQueue)
    guard multi.canAddOutput(videoOutput) else { return "Video output refused" }
    multi.addOutputWithNoConnections(videoOutput)
    let picture = AVCaptureConnection(inputPorts: [picturePort], output: videoOutput)
    guard multi.canAddConnection(picture) else { return "0.5x picture refused" }
    multi.addConnection(picture)
    // The camera matrix of each 0.5x frame, for matching boxes to the depth map.
    if picture.isCameraIntrinsicMatrixDeliverySupported { picture.isCameraIntrinsicMatrixDeliveryEnabled = true }

    // Unfiltered, as in addDepthOutput: filtering would smooth over the pothole.
    guard multi.canAddOutput(depthOutput) else { return "Depth output refused" }
    multi.addOutputWithNoConnections(depthOutput)
    depthOutput.isFilteringEnabled = false
    depthOutput.alwaysDiscardsLateDepthData = true
    depthOutput.setDelegate(self, callbackQueue: depthQueue)
    let depth = AVCaptureConnection(inputPorts: [depthPort], output: depthOutput)
    guard multi.canAddConnection(depth) else { return "LiDAR depth refused" }
    multi.addConnection(depth)

    // Only seen until the first checked frame arrives, so the app also works without it.
    let preview = AVCaptureConnection(inputPort: picturePort, videoPreviewLayer: previewLayer)
    if multi.canAddConnection(preview) { multi.addConnection(preview) }
    videoInput = wideInput
    return nil
  }

  /// Empties the two-camera session and goes on with a normal one, so the app still works at 1x. sessionQueue.
  private func leaveMultiCam(_ why: String) {
    let old = session
    old.beginConfiguration()
    old.connections.forEach { old.removeConnection($0) }
    old.outputs.forEach { old.removeOutput($0) }
    old.inputs.forEach { old.removeInput($0) }
    old.commitConfiguration()
    videoInput = nil
    let fresh = AVCaptureSession()
    session = fresh
    lock.lock(); wideOnValue = false; wideError = why; lock.unlock()
    DispatchQueue.main.async {
      self.previewLayer.session = fresh
      self.applyPreviewRotation()
    }
  }

  /// How the 0.5x lens sits relative to the 1x lens (the one the depth map belongs to), from the factory calibration:
  /// X_wide = R · X_1x + t. Without it the lenses are taken as parallel and at the same spot (about 2 cm wrong).
  private static func lensPose(wide: AVCaptureDevice) -> (match: LensMatch, source: String) {
    var m = LensMatch(fx: 0, fy: 0, cx: 0, cy: 0, width: 0, height: 0)
    guard let main = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
          let data = AVCaptureDevice.extrinsicMatrix(from: main, to: wide),
          data.count >= MemoryLayout<matrix_float4x3>.size else { return (m, "not given, lenses taken as parallel") }
    let e = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float4x3.self) }
    func col(_ c: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(c.x), Double(c.y), Double(c.z)) }
    let r0 = col(e.columns.0), r1 = col(e.columns.1), r2 = col(e.columns.2), t = col(e.columns.3) / 1000
    let shift = (t * t).sum().squareRoot()
    // Two lenses on one phone back point the same way and are a few centimetres apart at most.
    guard r0.x > 0.95, r1.y > 0.95, r2.z > 0.95, shift < 0.06 else {
      return (m, String(format: "not believable (%.0f mm apart), lenses taken as parallel", shift * 1000))
    }
    m.r0 = r0; m.r1 = r1; m.r2 = r2; m.t = t
    return (m, String(format: "factory calibration, %.1f mm apart", shift * 1000))
  }

  @objc private func sessionFailed(_ note: Notification) {
    let why = (note.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown"
    sessionQueue.async {
      guard (note.object as? AVCaptureSession) === self.session else { return }
      self.lock.lock(); self.lidarError = "Camera stopped: \(why)"; self.lock.unlock()
      DispatchQueue.main.async { self.emitStatus(force: true) }
    }
  }

  private var wideOn: Bool {
    lock.lock(); defer { lock.unlock() }; return wideOnValue
  }

  private var lidarOn: Bool {
    lock.lock(); defer { lock.unlock() }; return lidarOnValue
  }

  private var lensInUse: String {
    if wideOn { return AVCaptureDevice.DeviceType.builtInUltraWideCamera.rawValue }
    return lidarOn ? RoadDetectorView.lidarType : lensType
  }

  private func lidarFailed(_ why: String) {
    lock.lock(); lidarOnValue = false; lidarError = why; lock.unlock()
  }

  /// Makes the LiDAR depth camera the input, in a 30 fps format that also gives depth. False (with the reason in
  /// the status) when this phone cannot; the normal camera is used then. sessionQueue, inside begin/commit.
  private func addLidarInput() -> Bool {
    guard let dev = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
      lidarFailed("This phone has no LiDAR camera"); return false
    }
    let want = CMTime(value: 1, timescale: 30)
    func size(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
    let usable = dev.formats.filter { f in
      CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        && size(f).width == 1920 && !f.isVideoBinned && !f.supportedDepthDataFormats.isEmpty
        && f.videoSupportedFrameRateRanges.contains { $0.minFrameDuration <= want && $0.maxFrameDuration >= want }
    }
    // 1920x1080 like the normal camera if it comes with depth, otherwise the 4:3 one.
    guard let format = usable.last(where: { size($0).height == 1080 }) ?? usable.last else {
      lidarFailed("No 1920 px camera format with depth"); return false
    }
    let depthFormats = format.supportedDepthDataFormats
    let sixteen = depthFormats.filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == kCVPixelFormatType_DepthFloat16 }
    guard let depth = (sixteen.isEmpty ? depthFormats : sixteen).max(by: { size($0).width < size($1).width }) else {
      lidarFailed("No depth format"); return false
    }
    guard let input = try? AVCaptureDeviceInput(device: dev) else {
      lidarFailed("The LiDAR camera could not be opened"); return false
    }
    // The format is chosen by hand here, so the session must not apply a preset over it.
    session.sessionPreset = .inputPriority
    guard session.canAddInput(input) else { lidarFailed("The LiDAR camera could not be added"); return false }
    session.addInput(input)
    guard (try? dev.lockForConfiguration()) != nil else {
      session.removeInput(input)
      lidarFailed("The LiDAR camera is locked"); return false
    }
    dev.activeFormat = format
    dev.activeDepthDataFormat = depth
    dev.unlockForConfiguration()
    videoInput = input
    let v = size(format), d = size(depth)
    lock.lock()
    lidarOnValue = true
    lidarError = nil
    lidarFormat = "\(v.width)x\(v.height) + depth \(d.width)x\(d.height)"
    lock.unlock()
    return true
  }

  /// sessionQueue, inside begin/commit. Filtering is off: it would fill holes and smooth over the pothole.
  private func addDepthOutput() {
    guard session.canAddOutput(depthOutput) else {
      lock.lock(); lidarError = "Depth output refused"; lock.unlock()
      return
    }
    session.addOutput(depthOutput)
    depthOutput.isFilteringEnabled = false
    depthOutput.alwaysDiscardsLateDepthData = true
    depthOutput.setDelegate(self, callbackQueue: depthQueue)
    depthOutput.connection(with: .depthData)?.isEnabled = true
  }

  /// sessionQueue
  private func switchInput() {
    if lidarOn { return }   // one fixed camera in LiDAR mode
    guard let dev = device(for: lensType) else { return }
    session.beginConfiguration()
    if let old = videoInput { session.removeInput(old) }
    if let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) {
      session.addInput(input)
      videoInput = input
    } else if let old = videoInput, session.canAddInput(old) {
      session.addInput(old)
    }
    // A 60 fps format chosen by hand switches the session off its preset; go back to 1080p for the new lens.
    if session.sessionPreset != .hd1920x1080, session.canSetSessionPreset(.hd1920x1080) {
      session.sessionPreset = .hd1920x1080
    }
    session.commitConfiguration()
    applyFrameRate()
    applyStabilization()
    applyFocus()
    DispatchQueue.main.async { self.applyPreviewRotation() }
  }

  /// Stabilisation steadies the picture on a vibrating mount. "Strong" asks for the strongest mode the
  /// active camera format supports (iOS 18 enhanced extended cinematic, then extended cinematic, then
  /// cinematic), otherwise standard. Stronger modes crop the picture more and delay the frames by seconds (2-3 s seen on the phone in v0.11; up to 3 s per VisionCamera docs), so standard is the default.
  /// The same mode is applied to the preview, so the on-screen picture has the same crop as the frames
  /// the boxes come from. sessionQueue.
  private func applyStabilization() {
    // Off with LiDAR: stabilisation moves and crops the picture, so it might no longer line up with the depth map.
    let lidar = lidarOn
    var mode: AVCaptureVideoStabilizationMode = lidar ? .off : .standard
    if !lidar, strongStabilization, let format = videoInput?.device.activeFormat {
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

  /// 30 fps (default) keeps the recording small; 60 fps gives shorter exposures, so less motion blur at
  /// riding speed. If the current camera format cannot run at the wanted rate, a 1920x1080 format that can
  /// is chosen, preferring the same pixel format and the strongest stabilisation. sessionQueue.
  private func applyFrameRate() {
    guard let dev = videoInput?.device, (try? dev.lockForConfiguration()) != nil else { return }
    let want = CMTime(value: 1, timescale: lidarOn ? 30 : CMTimeScale(wantedFps))
    // Compare frame durations exactly: setting a duration outside the range raises an exception.
    func can(_ f: AVCaptureDevice.Format) -> Bool {
      f.videoSupportedFrameRateRanges.contains { $0.minFrameDuration <= want && $0.maxFrameDuration >= want }
    }
    if !lidarOn, !can(dev.activeFormat) {
      let sub = CMFormatDescriptionGetMediaSubType(dev.activeFormat.formatDescription)
      func rank(_ f: AVCaptureDevice.Format) -> Int {
        var r = CMFormatDescriptionGetMediaSubType(f.formatDescription) == sub ? 10 : 0
        if f.isVideoStabilizationModeSupported(.cinematicExtended) { r += 2 }
        if f.isVideoStabilizationModeSupported(.cinematic) { r += 1 }
        return r
      }
      let options = dev.formats.filter { f in
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        return d.width == 1920 && d.height == 1080 && can(f)
      }
      if let best = options.max(by: { rank($0) < rank($1) }) { dev.activeFormat = best }
    }
    if can(dev.activeFormat) {
      dev.activeVideoMinFrameDuration = want
      dev.activeVideoMaxFrameDuration = want
    }
    // Longest shutter time 1/120 s. Without a limit the camera may use the whole frame time in shade (1/30 s, about
    // 9 cm of road at 10 km/h), which smears the road. In poor light the picture gets noisier or darker instead.
    // Set after the format, because changing the format resets it.
    let shutter = CMTime(value: 1, timescale: 120)
    if shutter >= dev.activeFormat.minExposureDuration, shutter <= dev.activeFormat.maxExposureDuration {
      dev.activeMaxExposureDuration = shutter
    }
    let secs = CMTimeGetSeconds(dev.activeVideoMinFrameDuration)
    dev.unlockForConfiguration()
    refreshFov()
    let actual = secs > 0 ? (1 / secs).rounded() : 0
    DispatchQueue.main.async {
      self.cameraFps = actual
      self.emitStatus(force: true)
    }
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
      let fs = CGSize(width: Int(dims.width), height: Int(dims.height))
      lock.lock(); frameSize = fs; lock.unlock()
      if wideOn { updateLensMatch(sampleBuffer, size: fs) }
    }
    let pb = CMSampleBufferGetImageBuffer(sampleBuffer)
    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
    lock.lock()
    if let w = snapshotWaiter {
      snapshotWaiter = nil
      let flip = upsideDownValue
      DispatchQueue.global(qos: .userInitiated).async { w(sampleBuffer, flip) }
    }
    let rec = recorder
    // When the phone is hot, check every other frame (half the camera rate).
    let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
    skipToggle.toggle()
    var start: Job?
    if let pb, !(hot && skipToggle) {
      let job = Job(sb: sampleBuffer, pb: pb, pts: pts, flip: rec != nil ? recordingUpsideDown : upsideDownValue,
                    conf: confidenceValue, rec: rec)
      if busy { pending = job } else { busy = true; start = job }
    }
    lock.unlock()

    rec?.append(sampleBuffer)
    if let start { run(start) }
  }

  /// captureQueue, wide app. The 0.5x camera matrix: from the frame itself, otherwise from the field of view.
  private func updateLensMatch(_ sb: CMSampleBuffer, size: CGSize) {
    lock.lock(); let pose = lensPose, fov = fovDegValue; lock.unlock()
    guard var m = pose else { return }
    m.width = Double(size.width)
    m.height = Double(size.height)
    var source = "field of view"
    if let data = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                  attachmentModeOut: nil) as? Data, data.count >= MemoryLayout<matrix_float3x3>.size {
      let k = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
      m.fx = Double(k.columns.0.x)
      m.fy = Double(k.columns.1.y)
      m.cx = Double(k.columns.2.x)
      m.cy = Double(k.columns.2.y)
      source = "frame"
    }
    if m.fx <= 1 || m.fy <= 1 {
      guard fov > 1 else { return }
      m.fx = m.width / 2 / tan(fov * .pi / 360)
      m.fy = m.fx
      m.cx = m.width / 2
      m.cy = m.height / 2
      source = "field of view"
    }
    lock.lock(); lensMatch = m; wideIntrinsics = source; lock.unlock()
  }

  /// depthQueue. Copies the depth map (about 0.06 million values) so AVFoundation can reuse its buffer.
  func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData, timestamp: CMTime,
                       connection: AVCaptureConnection) {
    let data = depthData.depthDataType == kCVPixelFormatType_DepthFloat32
      ? depthData : depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
    let map = data.depthDataMap
    CVPixelBufferLockBaseAddress(map, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(map) else { return }
    let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map), stride = CVPixelBufferGetBytesPerRow(map)
    guard w > 0, h > 0 else { return }
    var values = [Float]()
    values.reserveCapacity(w * h)
    for y in 0..<h {
      let row = base.advanced(by: y * stride).assumingMemoryBound(to: Float.self)
      values.append(contentsOf: UnsafeBufferPointer(start: row, count: w))
    }
    // Camera matrix in depth pixels: from the depth data itself, otherwise from the format's field of view.
    lock.lock(); let fov = wideOnValue ? depthFovDeg : fovDegValue, match = lensMatch; lock.unlock()
    var fx = 0.0, fy = 0.0, cx = Double(w) / 2, cy = Double(h) / 2
    var source = "field of view"
    if let c = data.cameraCalibrationData {
      let r = c.intrinsicMatrixReferenceDimensions, k = c.intrinsicMatrix
      if r.width > 0, r.height > 0, abs(Double(r.width / r.height) - Double(w) / Double(h)) < 0.03 {
        let sx = Double(w) / Double(r.width), sy = Double(h) / Double(r.height)
        fx = Double(k.columns.0.x) * sx
        fy = Double(k.columns.1.y) * sy
        cx = Double(k.columns.2.x) * sx
        cy = Double(k.columns.2.y) * sy
        source = "calibration"
      }
    }
    if fx <= 1 || fy <= 1 {
      guard fov > 1 else { return }
      fx = Double(w) / 2 / tan(fov * .pi / 360)
      fy = fx
    }
    let frame = DepthFrame(values: values, width: w, height: h, fx: fx, fy: fy, cx: cx, cy: cy,
                           time: CMTimeGetSeconds(timestamp))
    let centre = Double(values[(h / 2) * w + w / 2])
    var valid = 0
    for v in values where v.isFinite && v > 0 { valid += 1 }
    let seen = match?.area(of: frame)
    lock.lock()
    lidarArea = seen
    depthFrames.append(frame)
    if depthFrames.count > 12 { depthFrames.removeFirst(depthFrames.count - 12) }
    depthCount += 1
    depthCentreM = centre.isFinite ? centre : 0
    depthValid = Double(valid) / Double(w * h)
    depthIntrinsics = source
    lock.unlock()
  }

  /// The depth map closest in time to a camera frame, at most about one frame (40 ms) away.
  private func depthFrame(at t: Double) -> DepthFrame? {
    lock.lock(); defer { lock.unlock() }
    guard let best = depthFrames.min(by: { abs($0.time - t) < abs($1.time - t) }), abs(best.time - t) <= 0.04 else { return nil }
    return best
  }

  /// Measures every pothole the model found in this frame on the LiDAR map of the same moment, and returns the text
  /// for each steady box (same order as `steady`, "" = none). inferenceQueue, right after `stabiliser.update`.
  private func measureDepth(_ dets: [Detection], steady: [Detection], at t: Double) -> [String] {
    guard lidarOn else { return [] }
    let frame = depthFrame(at: t), ids = stabiliser.lastTrackIds
    lock.lock(); let wide = wideOnValue, match = lensMatch; lock.unlock()
    var seen: [(rect: CGRect, text: String)] = []
    for (i, d) in dets.enumerated() where d.name == "pothole" && i < ids.count && ids[i] > 0 {
      guard let frame else {
        depthTracks[ids[i], default: DepthTrack()].missed("no depth map for this frame", at: t)
        seen.append((d.rect, " · no depth map"))
        continue
      }
      let e = 0.01
      func atEdge(_ b: CGRect) -> Bool { b.minX < e || b.minY < e || b.maxX > 1 - e || b.maxY > 1 - e }
      var r = d.rect
      let cut = atEdge(r)
      if wide {
        // The box is in the 0.5x picture; the LiDAR sees only its middle part.
        guard let inDepth = match?.toDepth(r, in: frame), !atEdge(inDepth) else {
          depthTracks[ids[i], default: DepthTrack()].missed("outside the LiDAR view", at: t)
          seen.append((d.rect, " · outside LiDAR"))
          continue
        }
        r = inDepth
      }
      let m = PotholeDepth.measure(rect: r, in: frame)
      depthTracks[ids[i], default: DepthTrack()].add(m, frame: frame, rect: r, cut: cut, at: t)
      seen.append((d.rect, m.usable ? String(format: " · %.0f cm deep · %.1f m", m.maxCm, m.distanceM)
                               : m.issue.hasPrefix("no dip") ? " · no dip" : " · depth ?"))
    }
    depthTracks = depthTracks.filter { t - $0.value.lastSeen < 10 }
    func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
      let i = a.intersection(b)
      guard !i.isNull else { return 0 }
      let area = i.width * i.height
      return area / max(1e-9, a.width * a.height + b.width * b.height - area)
    }
    return steady.map { s in
      guard s.name == "pothole", let best = seen.max(by: { overlap($0.rect, s.rect) < overlap($1.rect, s.rect) }),
            overlap(best.rect, s.rect) > 0.3 else { return "" }
      return best.text
    }
  }

  private struct Job {
    let sb: CMSampleBuffer   // kept so the checked frame itself can be shown with its boxes
    let pb: CVPixelBuffer
    let pts: CMTime
    let flip: Bool
    let conf: Float
    let rec: RideRecorder?
  }

  /// Checks one frame on inferenceQueue, then the frame that arrived meanwhile, if any. `busy` is set by the caller.
  private func run(_ job: Job) {
    guard let model = RoadDetectorView.peekDetector(), model.isLoaded else {
      lock.lock(); busy = false; pending = nil; lock.unlock()
      let sb = job.sb
      DispatchQueue.main.async { self.show(sb); self.draw([], at: 0) }
      return
    }
    let sb = job.sb, pb = job.pb, pts = job.pts, flip = job.flip, conf = job.conf, rec = job.rec
    let taken = hostSeconds(pts)
    inferenceQueue.async {
      let t0 = CACurrentMediaTime()
      let dets = model.detect(pb, upsideDown: flip, minConfidence: conf)
      let ms = (CACurrentMediaTime() - t0) * 1000
      self.stabiliser.vehicleAtTop = flip
      let steady = self.stabiliser.update(dets, time: CMTimeGetSeconds(pts))
      rec?.logDetections(dets, tracks: self.stabiliser.lastTrackIds, at: pts)
      let depthTexts = self.measureDepth(dets, steady: steady, at: CMTimeGetSeconds(pts))
      if let rec {
        // The best photo of each pothole so far; written when it leaves view.
        for v in self.stabiliser.lastPotholeViews {
          self.keepPhoto(id: v.id, rect: v.rect, conf: v.conf, in: pb, upsideDown: flip, at: CMTimeGetSeconds(pts))
        }
        for v in self.stabiliser.lastNewBest {
          guard v.cls == self.stabiliser.potholeClass else {
            // Cracks and manhole covers: a photo when they get clearly closer, no size (their box is not their size).
            self.keepPhoto(id: v.id, rect: v.rect, conf: v.conf, in: pb, upsideDown: flip, at: CMTimeGetSeconds(pts))
            continue
          }
          // Size at the closest clear view, with the tilt at that moment.
          if let s = self.size(of: v.rect, at: taken) {
            var r = s.record
            r["calibration"] = self.sizing?.source ?? "not recorded"
            self.potholeSizes[v.id] = r
          }
        }
        for p in self.stabiliser.takeFinished() {
          let photo = self.potholePhotos.removeValue(forKey: p.id)
          rec.logPothole(p, photo: photo?.image, photoT: photo?.t,
                         size: self.potholeSizes.removeValue(forKey: p.id), depth: self.depthTracks.removeValue(forKey: p.id))
        }
      } else {
        _ = self.stabiliser.takeFinished()
        self.potholePhotos.removeAll()
        self.potholeSizes.removeAll()
      }
      let count = self.stabiliser.potholeCount
      self.lock.lock()
      let next = self.pending
      self.pending = nil
      if next == nil { self.busy = false }
      self.lock.unlock()
      if let next { self.run(next) }
      DispatchQueue.main.async {
        self.inferCount += 1
        self.inferMsSum += ms
        self.potholeCount = count
        self.show(sb)          // the frame the boxes come from, in the same step as the boxes
        self.draw(steady, depth: depthTexts, at: taken)
        self.emitStatus(force: false)
      }
    }
  }

  // MARK: - Pothole photos and records

  private struct PotholePhoto {
    let image: CGImage
    let t: Double       // frame time, camera clock
    let level: Int      // 2 = clear of the frame edge, 1 = close to it, 0 = cut off by it
    let score: Double
  }

  /// Keeps this view as the pothole's photo when it beats the one so far. A view clear of the frame edge always
  /// wins over one near it; after that sharp, sure and large views win. Tested on the 1 December ride
  /// (ml/tools/photo_choice_test): photos within 4% of the edge 30 -> 6 of 98 compared with the closest view.
  /// inferenceQueue.
  private func keepPhoto(id: Int, rect: CGRect, conf: Float, in pb: CVPixelBuffer, upsideDown: Bool, at t: Double) {
    let gap = min(rect.minX, rect.minY, 1 - rect.maxX, 1 - rect.maxY)
    let level = gap > 0.04 ? 2 : gap > 0.01 ? 1 : 0
    let old = potholePhotos[id]
    if let old, level < old.level { return }
    let score = RoadDetectorView.sharpness(of: rect, in: pb) * Double(conf) * Double(rect.width * rect.height).squareRoot()
    if let old, level == old.level, score <= old.score * 1.05 { return }
    guard let img = RoadDetectorView.photo(of: rect, in: pb, upsideDown: upsideDown) else { return }
    potholePhotos[id] = PotholePhoto(image: img, t: t, level: level, score: score)
  }

  private static func sharpness(of r: CGRect, in pb: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard CVPixelBufferIsPlanar(pb), let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
    let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
    let box = [Double(r.minX) * Double(w), Double(r.minY) * Double(h), Double(r.maxX) * Double(w), Double(r.maxY) * Double(h)]
    return rm_view_sharpness(base.assumingMemoryBound(to: UInt8.self), Int32(w), Int32(h),
                             Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0)), box)
  }

  /// An upright photo around a box (the box plus half its size each side), at most 960 px. inferenceQueue.
  private static func photo(of rect: CGRect, in pb: CVPixelBuffer, upsideDown: Bool) -> CGImage? {
    let w = CGFloat(CVPixelBufferGetWidth(pb)), h = CGFloat(CVPixelBufferGetHeight(pb))
    let r = rect.insetBy(dx: -max(rect.width * 0.5, 0.06), dy: -max(rect.height * 0.5, 0.06))
      .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    guard !r.isNull, r.width > 0, r.height > 0 else { return nil }
    // Boxes are top-left based; Core Image puts the origin at the bottom-left.
    let px = CGRect(x: r.minX * w, y: (1 - r.maxY) * h, width: r.width * w, height: r.height * h).integral
    var img = CIImage(cvPixelBuffer: pb).cropped(to: px)
    if upsideDown { img = img.oriented(.down) }
    let scale = min(1, 960 / max(px.width, px.height))
    img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    return photoContext.createCGImage(img, from: img.extent)
  }

  /// Writes every pothole still being tracked (end of the ride). Must run before `rec.finish`.
  private func flushPotholes(into rec: RideRecorder) {
    inferenceQueue.sync {
      for p in stabiliser.flushPotholes() {
        let photo = potholePhotos.removeValue(forKey: p.id)
        rec.logPothole(p, photo: photo?.image, photoT: photo?.t, size: potholeSizes.removeValue(forKey: p.id),
                       depth: depthTracks.removeValue(forKey: p.id))
      }
      depthTracks.removeAll()
      potholePhotos.removeAll()
      potholeSizes.removeAll()
    }
  }

  // MARK: - Drawing (main thread)

  /// Puts a checked frame on screen at once. Falls back to the live preview if the layer fails.
  private func show(_ sb: CMSampleBuffer) {
    if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                           Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    let host = CMClockGetHostTimeClock()
    let captured = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sb),
                                     from: session.synchronizationClock ?? host, to: host)
    let late = (CMTimeGetSeconds(CMClockGetTime(host)) - CMTimeGetSeconds(captured)) * 1000
    if late.isFinite, late >= 0, late < 10_000 { lagMs = lagMs == 0 ? late : lagMs * 0.9 + late * 0.1 }
    if let fd = CMSampleBufferGetFormatDescription(sb) {
      let d = CMVideoFormatDescriptionGetDimensions(fd)
      shownSize = CGSize(width: Int(d.width), height: Int(d.height))
    }
    let failed: Bool
    if #available(iOS 17.0, *) {
      let r = frameLayer.sampleBufferRenderer
      if r.status == .failed { r.flush() }
      r.enqueue(sb)
      failed = r.status == .failed
    } else {
      if frameLayer.status == .failed { frameLayer.flush() }
      frameLayer.enqueue(sb)
      failed = frameLayer.status == .failed
    }
    let use = !failed
    if use != showingFrames {
      showingFrames = use
      frameLayer.isHidden = !use
      emitStatus(force: true)
    }
  }

  /// Where a box (frame coordinates, 0-1, top-left origin) is on screen.
  private func screenRect(_ r: CGRect) -> CGRect {
    guard showingFrames else { return previewLayer.layerRectConverted(fromMetadataOutputRect: r) }
    // Aspect fill of the landscape frame inside frameLayer's landscape bounds, then frameLayer's own turn.
    let b = frameLayer.bounds
    let s = max(b.width / shownSize.width, b.height / shownSize.height)
    let w = shownSize.width * s, h = shownSize.height * s
    let local = CGRect(x: (b.width - w) / 2 + r.minX * w, y: (b.height - h) / 2 + r.minY * h,
                       width: r.width * w, height: r.height * h)
    return frameLayer.convert(local, to: overlay)
  }

  /// `depth`: LiDAR text for each box (same order), empty without LiDAR. `at`: when the picture was taken.
  private func draw(_ dets: [Detection], depth: [String] = [], at: Double) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    overlay.sublayers?.forEach { $0.removeFromSuperlayer() }
    lock.lock(); let lidarArea = wideOnValue ? self.lidarArea : nil; lock.unlock()
    if let lidarArea {
      let frame = CAShapeLayer()
      frame.path = UIBezierPath(rect: screenRect(lidarArea)).cgPath
      frame.strokeColor = UIColor.white.withAlphaComponent(0.7).cgColor
      frame.fillColor = UIColor.clear.cgColor
      frame.lineWidth = 1.5
      frame.lineDashPattern = [6, 5]
      overlay.addSublayer(frame)
    }
    if showBoxes {
      // Patches are tracked, so they are not mistaken for potholes, but not shown.
      for (i, d) in dets.enumerated() where d.name != "patch" {
        // Boxes are in the frame's own coordinates; mapped onto the frame shown (or the live preview).
        let r = screenRect(d.rect)
        let color = BoxedVideoExporter.colors[max(0, min(BoxedVideoExporter.colors.count - 1, d.cls))]
        let box = CAShapeLayer()
        box.frame = r
        box.path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: r.size), cornerRadius: 4).cgPath
        box.strokeColor = color
        box.fillColor = UIColor.clear.cgColor
        box.lineWidth = d.sure ? 2.5 : 1
        box.opacity = d.sure ? 1 : 0.6
        overlay.addSublayer(box)
        // Not sure yet (few frames or low confidence): a thin box only, so shadows and stains don't fill the screen.
        guard d.sure else { continue }

        var label = "\(d.name.replacingOccurrences(of: "_", with: " ")) \(Int((d.conf * 100).rounded()))%"
        // Test build: LiDAR depth in the LiDAR app, else the camera size (box size on a flat road).
        if i < depth.count, !depth[i].isEmpty {
          label += depth[i]
        } else if d.name == "pothole", let s = size(of: d.rect, at: at) {
          label += s.issue.isEmpty
            ? String(format: " · %@ %.0f cm · %.1f m", s.short, s.meanCm, s.distanceM)
            : " · size ? (\(s.issue.hasPrefix("cut") ? "edge" : "far"))"
        }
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
      lock.lock()
      depthFps = Double(depthCount) / elapsed
      depthCount = 0
      lock.unlock()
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
      "cameraFps": cameraFps,
      "display": showingFrames ? "checked-frames" : "live-preview",
      "lagMs": lagMs.rounded(),
    ]
    if let err = d?.loadError { payload["modelError"] = err }
    let cal = sizing
    var mount = mountWatch.check(cal)
    mount["sizing"] = cal?.source ?? "not calibrated"
    payload["mount"] = mount
    if RoadDetectorView.lidarApp {
      lock.lock()
      var l: [String: Any] = [
        "on": lidarOnValue, "fps": (depthFps * 10).rounded() / 10, "format": lidarFormat,
        "centreM": (depthCentreM * 100).rounded() / 100, "valid": (depthValid * 100).rounded() / 100,
      ]
      if let e = lidarError { l["error"] = e }
      if RoadDetectorView.wideApp {
        l["wide"] = wideOnValue
        if let e = wideError { l["wideError"] = e }
      }
      lock.unlock()
      payload["lidar"] = l
    }
    onStatus(payload)
  }

  // MARK: - A4 sheet check

  /// For the A4 check: averages gravity for 1 s (phone in its mount, vehicle still), then saves the next camera
  /// frame as a JPEG (turned upright if the phone is upside down) in Documents/Calibration. Resolves with the
  /// photo path, frame size, gravity (device axes, g), lens field of view and, if the camera gives it, the
  /// frame's intrinsic matrix, plus the four-sided shapes SheetFinder sees in the photo. Main thread.
  func takeSnapshot(_ promise: Promise) {
    lock.lock(); let recording = recorder != nil; lock.unlock()
    if recording { promise.reject("ERR_SNAPSHOT", "Stop the recording first"); return }
    guard running else { promise.reject("ERR_SNAPSHOT", "The camera is not running"); return }
    // Ask for the camera's intrinsic matrix with the frames, if this setup can give it.
    sessionQueue.async {
      if let c = self.videoOutput.connection(with: .video), c.isCameraIntrinsicMatrixDeliverySupported {
        c.isCameraIntrinsicMatrixDeliveryEnabled = true
      }
    }
    let m = RideMotion()
    var sx = 0.0, sy = 0.0, sz = 0.0, n = 0
    var minTilt = Double.infinity, maxTilt = -Double.infinity
    let mlock = NSLock()
    m.start(hz: 50) { smp in
      let a = RideMotion.angles(gx: smp.gx, gy: smp.gy, gz: smp.gz)
      mlock.lock()
      sx += smp.gx; sy += smp.gy; sz += smp.gz; n += 1
      minTilt = min(minTilt, a.tiltDown); maxTilt = max(maxTilt, a.tiltDown)
      mlock.unlock()
    }
    let (fov, lens, stab) = (sessionQueue.sync { RoadDetectorView.fieldOfView(of: videoInput?.device) },
                             lensInUse, stabilizationName)
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
      m.stop()
      mlock.lock()
      let count = n, g = count > 0 ? [sx / Double(count), sy / Double(count), sz / Double(count)] : [0, 0, 0]
      let spread = count > 0 ? maxTilt - minTilt : 0
      mlock.unlock()
      guard count > 0 else { promise.reject("ERR_SNAPSHOT", "No motion sensor readings"); return }
      let holding = RideMotion.angles(gx: g[0], gy: g[1], gz: g[2]).holding
      self.lock.lock()
      self.snapshotWaiter = { sb, flip in
        self.sessionQueue.async {
          // The wide app needs the matrix with every frame.
          if !self.wideOn, let c = self.videoOutput.connection(with: .video), c.isCameraIntrinsicMatrixDeliveryEnabled {
            c.isCameraIntrinsicMatrixDeliveryEnabled = false
          }
        }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else {
          promise.reject("ERR_SNAPSHOT", "No picture in the camera frame"); return
        }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var img = CIImage(cvPixelBuffer: pb)
        if flip { img = img.oriented(.down) }
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
          .appendingPathComponent("Calibration", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = dir.appendingPathComponent("a4-\(stamp).jpg")
        do {
          try RoadDetectorView.photoContext.writeJPEGRepresentation(
            of: img, to: url, colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92])
        } catch {
          promise.reject("ERR_SNAPSHOT", "Could not save the photo: \(error.localizedDescription)"); return
        }
        var info: [String: Any] = [
          "path": url.path, "width": w, "height": h, "flipped": flip,
          "gravity": g, "samples": count, "spreadDeg": (spread * 10).rounded() / 10, "holding": holding,
          "fovDeg": (fov * 100).rounded() / 100, "lens": lens, "stabilization": stab,
          "takenAt": ISO8601DateFormatter().string(from: Date()),
        ]
        if let data = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                      attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
          let k = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
          info["intrinsics"] = ["fx": Double(k.columns.0.x), "fy": Double(k.columns.1.y),
                                "cx": Double(k.columns.2.x), "cy": Double(k.columns.2.y)]
        }
        // Candidate sheets found in the photo (same orientation as the saved JPEG); the app picks the A4 one.
        info["sheets"] = SheetFinder.find(img, context: RoadDetectorView.photoContext)
        promise.resolve(info)
      }
      self.lock.unlock()
    }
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
    lock.lock(); let size = frameSize; lock.unlock()
    // The real camera rate right now (the async status copy can lag just after the 30/60 switch).
    let (fps, fov): (Double, Double) = sessionQueue.sync {
      guard let dev = videoInput?.device else { return (0, 0) }
      let s = CMTimeGetSeconds(dev.activeVideoMinFrameDuration)
      return (s > 0 ? (1 / s).rounded() : 0, RoadDetectorView.fieldOfView(of: dev))
    }
    var meta: [String: Any] = [
      "frame_rate": fps,
      // Horizontal field of view of the picture (degrees, after lens correction, before any stabilisation crop).
      "field_of_view_deg": (fov * 100).rounded() / 100,
      "lens": lensInUse,
      "model": RoadDetectorView.peekDetector()?.modelName ?? "loading",
      "confidence": Double(confidence),
      "model_input": "letterbox 640x640, grey 114",
      "focus_locked": focusLocked,
      "stabilization": stabilizationName,
      "app": "Road Monitor",
    ]
    if RoadDetectorView.lidarApp {
      lock.lock()
      meta["app"] = "RM LiDAR"
      meta["lidar"] = ["on": lidarOnValue, "format": lidarFormat, "camera_matrix": depthIntrinsics,
                       "filtering": false, "error": lidarError ?? ""] as [String: Any]
      if RoadDetectorView.wideApp {
        meta["app"] = "RM LiDAR Wide"
        var w: [String: Any] = ["on": wideOnValue, "error": wideError ?? "", "lens_pose": lensPoseSource,
                                "camera_matrix": wideIntrinsics]
        if let m = lensMatch {
          w["fx"] = m.fx; w["fy"] = m.fy; w["cx"] = m.cx; w["cy"] = m.cy
          w["r_columns"] = [m.r0, m.r1, m.r2].map { [$0.x, $0.y, $0.z] }
          w["t_m"] = [m.t.x, m.t.y, m.t.z]
        }
        if let a = lidarArea { w["lidar_area"] = [a.minX, a.minY, a.maxX, a.maxY].map { Double($0) } }
        meta["wide"] = w
      }
      lock.unlock()
    }
    if let json = rideInfoJSON, let data = json.data(using: .utf8),
       let setup = try? JSONSerialization.jsonObject(with: data) {
      meta["setup"] = setup
    }
    let rec = try RideRecorder(width: Int(size.width), height: Int(size.height), upsideDown: flip,
                               bitRate: fps >= 50 ? 20_000_000 : 12_000_000, meta: meta)
    inferenceQueue.sync { stabiliser.reset(); potholePhotos.removeAll(); potholeSizes.removeAll(); depthTracks.removeAll() }
    potholeCount = 0
    lock.lock()
    recordingUpsideDown = flip
    recorder = rec
    lock.unlock()
    // GPS for this ride, written to gps.jsonl and used to place each pothole.
    location?.stop()
    let loc = RideLocation(upsideDown: flip) { [weak rec] fix in rec?.logLocation(fix) }
    loc.start()
    location = loc
    // Tilt, lean and bumps for this ride (motion.jsonl), from the tilt watch that already runs with the camera.
    mountWatch.start()
    mountWatch.setRecorder(rec)
    emitStatus(force: true)
    return rec.folder.path
  }

  /// Finishes the clean video at once (resolves the promise), then makes the boxed copy and
  /// saves it to Photos in the background, reporting through events.
  func stopRecording(_ promise: Promise) {
    lock.lock()
    let rec = recorder
    recorder = nil
    lock.unlock()
    location?.stop()
    location = nil
    mountWatch.setRecorder(nil)
    applyFrameRateProp()   // a 30/60 change asked for during the ride
    guard let rec else {
      promise.resolve(["stopped": false])
      return
    }
    flushPotholes(into: rec)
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
        self.makeBoxedVideo(rec, potholes: potholes, attempt: 1)
      }
    }
  }

  /// Makes the boxed copy after a ride. If iOS interrupts it (the app left the screen), it starts again when the
  /// app is back on screen, up to 3 tries; after that the ride keeps its clean video and History offers
  /// "Make boxed video". Main thread.
  private func makeBoxedVideo(_ rec: RideRecorder, potholes: Int, attempt: Int) {
    BoxedVideoExporter.export(ride: rec, progress: { p in
      DispatchQueue.main.async { self.onExportProgress(["progress": p]) }
    }, done: { url, error in
      DispatchQueue.main.async {
        guard let url else {
          if BoxedVideoExporter.wasInterrupted(error) && attempt < 3 {
            self.onExportProgress(["progress": 0, "waiting": true])
            self.whenOnScreen { self.makeBoxedVideo(rec, potholes: potholes, attempt: attempt + 1) }
            return
          }
          self.onRecordingFinished(["folder": rec.folder.path, "potholes": potholes,
                                    "error": error?.localizedDescription ?? "Export failed"])
          self.measureDepths(rec)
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
            self.measureDepths(rec)
          }
        }
      }
    })
  }

  /// Depths from the ride's video, quietly in the background once the boxed copy is out of the way. If it is
  /// interrupted there is no depth.jsonl, and History offers "Measure depths".
  private func measureDepths(_ rec: RideRecorder) {
    VideoDepth.run(folder: rec.folder, progress: { _ in }, done: { _, _, _ in })
  }

  /// Runs `work` now if the app is on screen, otherwise as soon as it is back. Main thread.
  private func whenOnScreen(_ work: @escaping () -> Void) {
    if UIApplication.shared.applicationState == .active { work(); return }
    var token: NSObjectProtocol?
    token = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                   object: nil, queue: .main) { _ in
      if let t = token { NotificationCenter.default.removeObserver(t) }
      token = nil
      // A moment for the app to settle before the encoder starts again.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }
  }
}
