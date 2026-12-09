import Foundation

/// Reads the rides saved by `RideRecorder` (Documents/Rides/<date>/) for the ride map.
enum RideStore {
  static var root: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Rides")
  }

  /// Newest first. For each ride: folder name and path, start time, frame rate, pothole and GPS fix counts.
  static func list() -> [[String: Any]] {
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: root.path) else { return [] }
    return names.sorted(by: >).compactMap { name -> [String: Any]? in
      let dir = root.appendingPathComponent(name)
      var isDir: ObjCBool = false
      guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
      var info: [String: Any] = [
        "name": name,
        "folder": dir.path,
        "potholes": lineCount(dir.appendingPathComponent("potholes.jsonl")),
        "gpsFixes": lineCount(dir.appendingPathComponent("gps.jsonl")),
        // Rides recorded before 9 Dec 2026 have no potholes.jsonl.
        "hasPotholeRecords": fm.fileExists(atPath: dir.appendingPathComponent("potholes.jsonl").path),
      ]
      if let meta = object(dir.appendingPathComponent("ride.json")) {
        if let v = meta["started"] { info["started"] = v }
        if let v = meta["frame_rate"] { info["frameRate"] = v }
      }
      return info
    }
  }

  /// One ride: its pothole records (with the full path of each photo) and its GPS track.
  static func read(_ folder: String) throws -> [String: Any] {
    let dir = URL(fileURLWithPath: folder).standardizedFileURL
    guard dir.path.hasPrefix(root.standardizedFileURL.path + "/") else {
      throw NSError(domain: "RoadDetector", code: 10, userInfo: [NSLocalizedDescriptionKey: "Not a ride folder"])
    }
    let fm = FileManager.default
    let potholes: [[String: Any]] = lines(dir.appendingPathComponent("potholes.jsonl")).map { p in
      var p = p
      if let photo = p["photo"] as? String {
        let path = dir.appendingPathComponent(photo).path
        if fm.fileExists(atPath: path) { p["photoPath"] = path }
      }
      return p
    }
    let track: [[String: Any]] = lines(dir.appendingPathComponent("gps.jsonl")).compactMap { g in
      guard let lat = g["lat"] as? Double, let lon = g["lon"] as? Double else { return nil }
      var point: [String: Any] = ["lat": lat, "lon": lon]
      if let t = g["t"] as? Double { point["t"] = t }
      if let a = g["accuracy_m"] as? Double { point["accuracy"] = a }
      return point
    }
    var out: [String: Any] = ["name": dir.lastPathComponent, "folder": dir.path, "potholes": potholes, "track": track]
    if let meta = object(dir.appendingPathComponent("ride.json")) { out["meta"] = meta }
    return out
  }

  private static func object(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
  }

  private static func lines(_ url: URL) -> [[String: Any]] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    return text.split(separator: "\n").compactMap { line in
      (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }
  }

  private static func lineCount(_ url: URL) -> Int {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
    return text.split(separator: "\n").count
  }
}
