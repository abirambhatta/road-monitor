import CoreLocation
import Foundation

/// GPS for one ride, straight from Core Location so each fix can carry the direction of travel.
///
/// Each fix gives position, accuracy, speed, `course` (direction of travel from GPS, degrees from true
/// north, with `courseAccuracy`) and the latest compass heading. Course is the one to trust on a scooter:
/// the compass can be disturbed by the motor and the frame. Create and use on the main thread.
final class RideLocation: NSObject, CLLocationManagerDelegate {
  struct Fix {
    let unix: Double
    let lat: Double
    let lon: Double
    let accuracy: Double?
    let speed: Double?
    let speedAccuracy: Double?
    let course: Double?
    let courseAccuracy: Double?
    let altitude: Double?
    let trueHeading: Double?
    let magneticHeading: Double?
    let headingAccuracy: Double?
  }

  private let manager = CLLocationManager()
  private let onFix: (Fix) -> Void
  private var heading: CLHeading?
  private var running = false

  /// `upsideDown`: the phone is mounted landscape with its top to the right (otherwise top to the left), so the
  /// compass reports the direction the camera faces.
  init(upsideDown: Bool, onFix: @escaping (Fix) -> Void) {
    self.onFix = onFix
    super.init()
    manager.headingOrientation = upsideDown ? .landscapeRight : .landscapeLeft
    manager.delegate = self
    manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
    manager.distanceFilter = kCLDistanceFilterNone
    manager.activityType = .otherNavigation
    manager.pausesLocationUpdatesAutomatically = false
    manager.headingFilter = 1
  }

  func start() {
    running = true
    startIfAllowed()
  }

  func stop() {
    running = false
    manager.stopUpdatingLocation()
    manager.stopUpdatingHeading()
  }

  /// The app asks for permission from JavaScript (expo-location); updates start once it is granted.
  private func startIfAllowed() {
    guard running else { return }
    switch manager.authorizationStatus {
    case .authorizedWhenInUse, .authorizedAlways:
      manager.startUpdatingLocation()
      if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
    default:
      break
    }
  }

  func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
    startIfAllowed()
  }

  func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
    heading = newHeading
  }

  func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
    for loc in locations {
      // Negative accuracy means the value is invalid (Apple's convention), so it is left out.
      let h = heading
      onFix(Fix(
        unix: loc.timestamp.timeIntervalSince1970,
        lat: loc.coordinate.latitude,
        lon: loc.coordinate.longitude,
        accuracy: loc.horizontalAccuracy >= 0 ? loc.horizontalAccuracy : nil,
        speed: loc.speed >= 0 ? loc.speed : nil,
        speedAccuracy: loc.speedAccuracy >= 0 ? loc.speedAccuracy : nil,
        course: loc.course >= 0 && loc.courseAccuracy >= 0 ? loc.course : nil,
        courseAccuracy: loc.courseAccuracy >= 0 ? loc.courseAccuracy : nil,
        altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil,
        trueHeading: h.flatMap { $0.trueHeading >= 0 ? $0.trueHeading : nil },
        magneticHeading: h.flatMap { $0.magneticHeading >= 0 ? $0.magneticHeading : nil },
        headingAccuracy: h.flatMap { $0.headingAccuracy >= 0 ? $0.headingAccuracy : nil }
      ))
    }
  }

  func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
    // Temporary failures (no fix yet) are normal; Core Location keeps trying.
  }
}
