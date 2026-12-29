import AVFoundation
import Foundation

/// Reads the rides saved by `RideRecorder` (Documents/Rides/<date>/) for the ride map.
enum RideStore {
  static var root: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Rides")
  }

  /// Not sure enough to count: the same limits as isUnsure in src/domain/priority.ts.
  private static func unsure(_ p: [String: Any]) -> Bool {
    (p["frames_seen"] as? Int ?? LabelStabiliser.sureHits) < LabelStabiliser.sureHits
      || (p["conf_best"] as? Double ?? 1) < 0.4
  }

  /// Newest first. For each ride: folder name and path, start time, frame rate, pothole and GPS fix counts.
  static func list() -> [[String: Any]] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
    return names.sorted(by: >).compactMap { name -> [String: Any]? in
      let dir = root.appendingPathComponent(name)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
      let fixes = lines(dir.appendingPathComponent("gps.jsonl"))
      let records = lines(dir.appendingPathComponent("potholes.jsonl"))
      var info: [String: Any] = [
        "name": name,
        "folder": dir.path,
        "potholes": records.count,
        "toCheck": records.filter(unsure).count,
        "gpsFixes": fixes.count,
        "distanceM": (distance(fixes) * 10).rounded() / 10,
        // Rides recorded before 9 Dec 2026 have no potholes.jsonl.
        "hasPotholeRecords": fm.fileExists(atPath: dir.appendingPathComponent("potholes.jsonl").path),
        "hasCleanVideo": fm.fileExists(atPath: dir.appendingPathComponent("clean.mov").path),
        "hasDepths": fm.fileExists(atPath: dir.appendingPathComponent(VideoDepth.fileName).path),
        // Builds before v0.12 wrote boxed.mp4 directly, so an interrupted run can have left a broken file.
        "hasBoxedVideo": playable(dir.appendingPathComponent("boxed.mp4")),
      ]
      if let meta = object(dir.appendingPathComponent("ride.json")) {
        if let v = meta["started"] { info["started"] = v }
        if let v = meta["frame_rate"] { info["frameRate"] = v }
        if let v = meta["duration_s"] { info["durationS"] = v }
        if let setup = meta["setup"] as? [String: Any], let v = setup["vehicleName"] { info["vehicleName"] = v }
      }
      return info
    }
  }

  /// A video file that exists and opens with a video track and a length (a broken, half-written file does not).
  private static func playable(_ url: URL) -> Bool {
    guard FileManager.default.fileExists(atPath: url.path) else { return false }
    let a = AVURLAsset(url: url)
    return !a.tracks(withMediaType: .video).isEmpty && CMTimeGetSeconds(a.duration) > 0.5
  }

  /// Whether a ride was recorded with the phone upside down (ride.json), for remaking its boxed video.
  static func upsideDown(_ folder: String) throws -> (URL, Bool) {
    let dir = try checked(folder)
    let meta = object(dir.appendingPathComponent("ride.json")) ?? [:]
    return (dir, (meta["upside_down"] as? Bool) ?? false)
  }

  /// One ride: its pothole records (with the full path of each photo) and its GPS track.
  static func read(_ folder: String) throws -> [String: Any] {
    let dir = try checked(folder)
    let fm = FileManager.default
    let motion = vertical(dir.appendingPathComponent("motion.jsonl"))
    var depths: [Int: [String: Any]] = [:]
    for d in lines(dir.appendingPathComponent(VideoDepth.fileName)) {
      if let id = d["id"] as? Int { depths[id] = d }
    }
    func withPhoto(_ p: [String: Any]) -> [String: Any] {
      var p = p
      if let photo = p["photo"] as? String {
        let path = dir.appendingPathComponent(photo).path
        if fm.fileExists(atPath: path) { p["photoPath"] = path }
      }
      return p
    }
    let potholes: [[String: Any]] = lines(dir.appendingPathComponent("potholes.jsonl")).map { p in
      var p = p
      // Largest up-down jolt from just before the pothole left the picture to 1.2 s after: if the vehicle went
      // over it, the jolt shows here. Not checked: the rider may have gone round it, or hit something else.
      if let tl = p["t_last"] as? Double, !motion.isEmpty {
        let w = motion.filter { $0.t >= tl - 0.3 && $0.t <= tl + 1.2 }
        if let m = w.map({ abs($0.v) }).max() { p["bump_g"] = (m * 100).rounded() / 100 }
      }
      if let id = p["id"] as? Int, let d = depths[id] { p["depth"] = d }
      return withPhoto(p)
    }
    let track: [[String: Any]] = lines(dir.appendingPathComponent("gps.jsonl")).compactMap { g in
      guard let lat = g["lat"] as? Double, let lon = g["lon"] as? Double else { return nil }
      var point: [String: Any] = ["lat": lat, "lon": lon]
      if let t = g["t"] as? Double { point["t"] = t }
      if let a = g["accuracy_m"] as? Double { point["accuracy"] = a }
      return point
    }
    // Cracks and manhole covers; rides recorded before 29 Dec 2026 have none.
    let others = lines(dir.appendingPathComponent("others.jsonl")).map(withPhoto)
    var out: [String: Any] = ["name": dir.lastPathComponent, "folder": dir.path, "potholes": potholes,
                              "others": others, "track": track]
    if let meta = object(dir.appendingPathComponent("ride.json")) { out["meta"] = meta }
    return out
  }

  static func delete(_ folder: String) throws {
    let dir = try checked(folder)
    try FileManager.default.removeItem(at: dir)
  }

  private static var settingsURL: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("settings.json")
  }

  static func loadSettings() -> String? {
    try? String(contentsOf: settingsURL, encoding: .utf8)
  }

  static func saveSettings(_ json: String) throws {
    try json.write(to: settingsURL, atomically: true, encoding: .utf8)
  }

  /// Vertical acceleration (in g, gravity removed) over time, from motion.jsonl; empty for older rides.
  private static func vertical(_ url: URL) -> [(t: Double, v: Double)] {
    lines(url).compactMap { m in
      guard let t = m["t"] as? Double, let gx = m["gx"] as? Double, let gy = m["gy"] as? Double,
            let gz = m["gz"] as? Double, let ax = m["ax"] as? Double, let ay = m["ay"] as? Double,
            let az = m["az"] as? Double else { return nil }
      let n = max(1e-9, (gx * gx + gy * gy + gz * gz).squareRoot())
      return (t: t, v: (ax * gx + ay * gy + az * gz) / n)
    }
  }

  /// Metres along the GPS track, using only fixes with a reported accuracy of 20 m or better.
  private static func distance(_ fixes: [[String: Any]]) -> Double {
    var total = 0.0
    var last: (Double, Double)?
    for f in fixes {
      guard let lat = f["lat"] as? Double, let lon = f["lon"] as? Double,
            let acc = f["accuracy_m"] as? Double, acc <= 20 else { continue }
      if let prev = last {
        let (la, lo) = prev
        // Haversine, Earth radius 6,371 km.
        let p1 = la * .pi / 180, p2 = lat * .pi / 180
        let dp = p2 - p1, dl = (lon - lo) * .pi / 180
        let a = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
        total += 2 * 6_371_000 * asin(min(1, a.squareRoot()))
      }
      last = (lat, lon)
    }
    return total
  }

  /// A path inside Documents/Rides (and not Rides itself), or an error.
  /// Writes an export file into the ride's folder and returns its path (the app then opens the share sheet).
  static func writeExport(_ folder: String, name: String, text: String) throws -> String {
    let dir = try checked(folder)
    guard name.range(of: "^[A-Za-z0-9_.-]+\\.(csv|geojson)$", options: .regularExpression) != nil else {
      throw NSError(domain: "RoadDetector", code: 30, userInfo: [NSLocalizedDescriptionKey: "Not an export file name"])
    }
    let url = dir.appendingPathComponent(name)
    try Data(text.utf8).write(to: url, options: .atomic)
    return url.path
  }

  static func checked(_ folder: String) throws -> URL {
    let dir = URL(fileURLWithPath: folder).standardizedFileURL
    guard dir.path.hasPrefix(root.standardizedFileURL.path + "/") else {
      throw NSError(domain: "RoadDetector", code: 10, userInfo: [NSLocalizedDescriptionKey: "Not a ride folder"])
    }
    return dir
  }

  static func object(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  static func lines(_ url: URL) -> [[String: Any]] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").compactMap { line in
      (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }
  }
}
