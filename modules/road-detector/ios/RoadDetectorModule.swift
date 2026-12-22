import AVFoundation
import ExpoModulesCore

public final class RoadDetectorModule: Module {
  public func definition() -> ModuleDefinition {
    Name("RoadDetector")

    /// Progress of "Make boxed video" from History: { folder, progress 0-1 }.
    /// Progress of "Measure depths" from History: the same two values.
    Events("onBoxedVideoProgress", "onDepthProgress")

    /// Back lenses this phone has, as AVCaptureDevice type names.
    Function("availableLenses") { () -> [String] in
      let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
      return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back)
        .devices.map { $0.deviceType.rawValue }
    }

    /// True in the "RM LiDAR" app, where the camera is the LiDAR depth camera.
    Function("lidarApp") { () -> Bool in RoadDetectorView.lidarApp }
    /// True in the "RM LiDAR Wide" app, where the 0.5x camera and the LiDAR run together.
    Function("lidarWideApp") { () -> Bool in RoadDetectorView.wideApp }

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

    /// Saves an export (CSV or GeoJSON) in the ride's folder and returns the path.
    AsyncFunction("writeExport") { (folder: String, name: String, text: String) -> String in
      try RideStore.writeExport(folder, name: name, text: text)
    }

    AsyncFunction("saveSettings") { (json: String) in
      try RideStore.saveSettings(json)
    }

    /// Averages the motion sensors for `seconds` (phone in its mount, vehicle still): camera tilt down and lean.
    AsyncFunction("readTilt") { (seconds: Double, promise: Promise) in
      RideMotion.readTilt(seconds: max(0.5, min(seconds, 10))) { promise.resolve($0) }
    }

    /// Makes (again) the copy of a ride's video with the boxes drawn in, and adds it to Photos.
    /// Keep the app on screen meanwhile: iOS stops video encoding in the background.
    AsyncFunction("makeBoxedVideo") { (folder: String, promise: Promise) in
      let (dir, flip) = try RideStore.upsideDown(folder)
      BoxedVideoExporter.export(folder: dir, upsideDown: flip, progress: { [weak self] p in
        self?.sendEvent("onBoxedVideoProgress", ["folder": dir.path, "progress": p])
      }, done: { url, error in
        guard let url else {
          let interrupted = BoxedVideoExporter.wasInterrupted(error)
          promise.reject(interrupted ? "ERR_INTERRUPTED" : "ERR_BOXED_VIDEO",
                         interrupted ? "Stopped because the app left the screen. Keep it open and try again."
                                     : (error?.localizedDescription ?? "Could not make the boxed video"))
          return
        }
        BoxedVideoExporter.saveToPhotos(url) { saved, why in
          var info: [String: Any] = ["boxedVideo": url.path, "savedToPhotos": saved]
          if let why { info["photosError"] = why }
          promise.resolve(info)
        }
      })
    }

    /// Measures (again) the depth of every pothole of a ride from its video. Resolves with { measured, potholes }.
    AsyncFunction("measureDepths") { (folder: String, promise: Promise) in
      let dir = try RideStore.checked(folder)
      VideoDepth.run(folder: dir, progress: { [weak self] p in
        self?.sendEvent("onDepthProgress", ["folder": dir.path, "progress": p])
      }, done: { measured, potholes, error in
        if let error {
          promise.reject("ERR_DEPTH", error.localizedDescription)
        } else {
          promise.resolve(["measured": measured, "potholes": potholes])
        }
      })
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
      Prop("sizing") { (view: RoadDetectorView, value: String?) in
        view.setSizing(value)
      }

      AsyncFunction("startRecording") { (view: RoadDetectorView) -> String in
        try view.startRecording()
      }.runOnQueue(.main)

      AsyncFunction("stopRecording") { (view: RoadDetectorView, promise: Promise) in
        view.stopRecording(promise)
      }.runOnQueue(.main)

      /// A4 check: 1 s of gravity, then one camera frame saved as a photo.
      AsyncFunction("takeSnapshot") { (view: RoadDetectorView, promise: Promise) in
        view.takeSnapshot(promise)
      }.runOnQueue(.main)
    }
  }
}
