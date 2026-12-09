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

    /// Saved rides, newest first (for the ride map).
    AsyncFunction("listRides") { () -> [[String: Any]] in
      RideStore.list()
    }

    /// Deletes a saved ride folder (video, logs, photos).
    AsyncFunction("deleteRide") { (folder: String) in
      try RideStore.delete(folder)
    }

    /// The app's saved settings (vehicles and calibration) as JSON text, or nil before the first save.
    AsyncFunction("loadSettings") { () -> String? in
      RideStore.loadSettings()
    }

    AsyncFunction("saveSettings") { (json: String) in
      try RideStore.saveSettings(json)
    }

    /// Averages the motion sensors for `seconds` (phone in its mount, vehicle still): camera tilt down and lean.
    AsyncFunction("readTilt") { (seconds: Double, promise: Promise) in
      RideMotion.readTilt(seconds: max(0.5, min(seconds, 10))) { promise.resolve($0) }
    }

    /// One saved ride: pothole records (with photo paths) and the GPS track.
    AsyncFunction("readRide") { (folder: String) -> [String: Any] in
      try RideStore.read(folder)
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
      Prop("frameRate") { (view: RoadDetectorView, value: Int?) in
        view.setFrameRate(value)
      }

      Prop("rideInfo") { (view: RoadDetectorView, value: String?) in
        view.setRideInfo(value)
      }

      AsyncFunction("startRecording") { (view: RoadDetectorView) -> String in
        try view.startRecording()
      }.runOnQueue(.main)

      AsyncFunction("stopRecording") { (view: RoadDetectorView, promise: Promise) in
        view.stopRecording(promise)
      }.runOnQueue(.main)
    }
  }
}
