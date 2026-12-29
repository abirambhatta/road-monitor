import ExpoModulesCore

/// LiDAR depth test: measures holes in the road from ARKit scene depth while the phone moves slowly.
/// Separate from RoadDetector because ARKit and the detector's camera session cannot run at the same time.
public final class LidarScanModule: Module {
  public func definition() -> ModuleDefinition {
    Name("LidarScan")

    /// True on phones with a LiDAR scanner (ARKit scene depth).
    Function("isSupported") { () -> Bool in
      LidarScanView.supported
    }

    View(LidarScanView.self) {
      Events("onStatus")

      Prop("active") { (view: LidarScanView, value: Bool?) in
        view.setActive(value ?? true)
      }
      Prop("smoothed") { (view: LidarScanView, value: Bool?) in
        view.setSmoothed(value ?? false)
      }
      Prop("holeDepthCm") { (view: LidarScanView, value: Double?) in
        view.setHoleDepth(cm: Float(value ?? 1.5))
      }
      Prop("maxRangeM") { (view: LidarScanView, value: Double?) in
        view.setMaxRange(m: Float(value ?? 3))
      }

      Prop("heightOnly") { (view: LidarScanView, value: Bool?) in
        view.setHeightOnly(value ?? false)
      }

      /// Camera height above the road (parked, phone in its mount).
      AsyncFunction("cameraHeight") { (view: LidarScanView, seconds: Double, promise: Promise) in
        view.cameraHeight(seconds: seconds, promise: promise)
      }.runOnQueue(.main)

      AsyncFunction("reset") { (view: LidarScanView) in
        view.reset()
      }.runOnQueue(.main)

      AsyncFunction("save") { (view: LidarScanView, note: String?, promise: Promise) in
        view.save(note: note, promise: promise)
      }.runOnQueue(.main)
    }
  }
}
