import CoreMotion
import Foundation

/// The phone's motion sensors: gravity (gives the camera's downward tilt and sideways lean) and user
/// acceleration (bumps). Used for the calibration screen and logged during a ride for later measurement.
///
/// Angles, for a phone held in landscape with the back camera facing the road:
/// - tilt down: angle of the camera's view axis below the horizon (0 = level, 90 = straight down);
/// - lean: rotation of the picture around the view axis (0 = horizon level). The sign has not been
///   checked against the picture yet; use the size.
final class RideMotion {
  struct Sample {
    let time: Double   // seconds, same clock as camera frame timestamps (time since boot)
    let gx: Double, gy: Double, gz: Double   // gravity, in g, device axes
    let ax: Double, ay: Double, az: Double   // user acceleration (gravity removed), in g
  }

  private let manager = CMMotionManager()
  private let queue: OperationQueue = {
    let q = OperationQueue()
    q.maxConcurrentOperationCount = 1
    q.name = "RideMotion"
    return q
  }()

  /// Starts delivering samples at `hz` on a background queue.
  func start(hz: Double = 30, onSample: @escaping (Sample) -> Void) {
    guard manager.isDeviceMotionAvailable else { return }
    manager.deviceMotionUpdateInterval = 1 / hz
    manager.startDeviceMotionUpdates(to: queue) { motion, _ in
      guard let m = motion else { return }
      onSample(Sample(time: m.timestamp,
                      gx: m.gravity.x, gy: m.gravity.y, gz: m.gravity.z,
                      ax: m.userAcceleration.x, ay: m.userAcceleration.y, az: m.userAcceleration.z))
    }
  }

  func stop() {
    manager.stopDeviceMotionUpdates()
  }

  /// Tilt down and lean in degrees for a gravity vector, and which way the phone is held.
  static func angles(gx: Double, gy: Double, gz: Double) -> (tiltDown: Double, lean: Double, holding: String) {
    let n = max(1e-9, (gx * gx + gy * gy + gz * gz).squareRoot())
    let x = gx / n, y = gy / n, z = gz / n
    // The back camera looks along -z; gravity's share along it is the sine of the downward tilt.
    let tilt = asin(max(-1, min(1, -z))) * 180 / .pi
    let holding: String
    let lean: Double
    if abs(x) >= abs(y) {
      // Landscape: the picture's "down" is along ±x.
      holding = x < 0 ? "landscape, top to the left" : "landscape, top to the right"
      lean = (x < 0 ? atan2(-y, -x) : atan2(y, x)) * 180 / .pi
    } else {
      holding = "portrait"
      lean = (y < 0 ? atan2(x, -y) : atan2(-x, y)) * 180 / .pi
    }
    return (tilt, lean, holding)
  }

  /// Averages gravity for `seconds` and returns the angles (for the calibration screen).
  static func readTilt(seconds: Double, done: @escaping ([String: Any]) -> Void) {
    let m = RideMotion()
    var sx = 0.0, sy = 0.0, sz = 0.0, count = 0
    var minTilt = Double.infinity, maxTilt = -Double.infinity
    let lock = NSLock()
    m.start(hz: 50) { s in
      let a = RideMotion.angles(gx: s.gx, gy: s.gy, gz: s.gz)
      lock.lock()
      sx += s.gx; sy += s.gy; sz += s.gz; count += 1
      minTilt = min(minTilt, a.tiltDown); maxTilt = max(maxTilt, a.tiltDown)
      lock.unlock()
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      m.stop()
      lock.lock()
      let n = count
      let g = (sx, sy, sz)
      let spread = n > 0 ? maxTilt - minTilt : 0
      lock.unlock()
      guard n > 0 else {
        done(["ok": false, "error": "No motion sensor readings"])
        return
      }
      let a = RideMotion.angles(gx: g.0 / Double(n), gy: g.1 / Double(n), gz: g.2 / Double(n))
      done([
        "ok": true,
        "tiltDownDeg": (a.tiltDown * 10).rounded() / 10,
        "leanDeg": (a.lean * 10).rounded() / 10,
        "holding": a.holding,
        "samples": n,
        // How much the tilt moved while reading: large = the phone was touched or the vehicle moved.
        "spreadDeg": (spread * 10).rounded() / 10,
      ])
    }
  }
}
