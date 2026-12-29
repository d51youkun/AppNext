// swiftc -O ShortcutLookup.swift -o lookup
// Run separately with and without --direct. Output: direct, first µs, median µs, p95 µs.
import Foundation

let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
try fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }
let data = try PropertyListSerialization.data(
  fromPropertyList: ["isLocked": false, "LCDataUUID": "A"], format: .binary, options: 0)
try data.write(to: root.appendingPathComponent("LCAppInfo.plist"))
for i in 0..<2000 { try Data().write(to: root.appendingPathComponent("f\(i).txt")) }
let bundle = Bundle(url: root)!
let fast = CommandLine.arguments.contains("--direct")
do {
  var times = [Double]()
  for _ in 0..<501 {
    let start = DispatchTime.now().uptimeNanoseconds
    let url: URL?
    if fast {
      let direct = bundle.bundleURL.appendingPathComponent("LCAppInfo.plist")
      url =
        fm.fileExists(atPath: direct.path)
        ? direct : bundle.url(forResource: "LCAppInfo", withExtension: "plist")
    } else {
      url = bundle.url(forResource: "LCAppInfo", withExtension: "plist")
    }
    let bytes = try Data(contentsOf: url!)
    let info =
      try PropertyListSerialization.propertyList(from: bytes, format: nil) as! [String: Any]
    precondition(info["LCDataUUID"] as? String == "A")
    times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1000)
  }
  print(fast, times.first!, times.sorted()[250], times.sorted()[475])
}
