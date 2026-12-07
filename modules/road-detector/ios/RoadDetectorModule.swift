import AVFoundation
import ExpoModulesCore

public final class RoadDetectorModule: Module {
  public func definition() -> ModuleDefinition {
    Name("RoadDetector")

    /// Back lenses this phone has, as AVCaptureDevice type names.
    Function("availableLenses") { () -> [String] in
      let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
      return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        .devices.map { $0.deviceType.rawValue }
    }

    /// Whether this build contains a model, and why not if it doesn't.
    Function("modelInfo") { () -> [String: Any] in
      let d = RoadDetectorView.loadDetector()
      var info: [String: Any] = ["loaded": d.isLoaded, "name": d.modelName, "classes": Detector.classNames]
      if let e = d.loadError { info["error"] = e }
      return info
    }

    View(RoadDetectorView.self) {
      Events("onStatus", "onExportProgress", "onRecordingFinished")

      Prop("active") { (view: RoadDetectorView, value: Bool?) in
        view.setActive(value ?? true)
      }
      Prop("lens") { (view: RoadDetectorView, value: String?) in
        view.setLens(value)
      }
      Prop("stabilization") { (view: RoadDetectorView, value: String?) in
        view.setStabilization(value)
      }
      Prop("focusLocked") { (view: RoadDetectorView, value: Bool?) in
        view.setFocusLocked(value ?? false)
      }
      Prop("confidence") { (view: RoadDetectorView, value: Double?) in
        view.confidence = Float(value ?? 0.25)
      }
      Prop("upsideDown") { (view: RoadDetectorView, value: Bool?) in
        view.upsideDown = value ?? false
      }
      Prop("showBoxes") { (view: RoadDetectorView, value: Bool?) in
        view.showBoxes = value ?? true
      }

      AsyncFunction("startRecording") { (view: RoadDetectorView) -> String in
        try view.startRecording()
      }.runOnQueue(.main)

      AsyncFunction("logLocation") { (view: RoadDetectorView, lat: Double, lon: Double, accuracy: Double?, speed: Double?, unixMs: Double) in
        view.logLocation(lat: lat, lon: lon, accuracy: accuracy, speed: speed, unixMs: unixMs)
      }.runOnQueue(.main)

      AsyncFunction("stopRecording") { (view: RoadDetectorView, promise: Promise) in
        view.stopRecording(promise)
      }.runOnQueue(.main)
    }
  }
}
