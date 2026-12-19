import AppKit

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("Input icons: \(message)\n".utf8))
  exit(1)
}

// The cursor service and menu bar scale the same template differently. Compare
// the glyphs on a 16 × 16 grid after removing padding, background and tint.
func silhouette(_ url: URL) -> Set<Int> {
  guard let data = NSImage(contentsOf: url)?.tiffRepresentation,
        let image = NSBitmapImageRep(data: data) else { fail("cannot open \(url.lastPathComponent)") }
  let template = url.pathExtension == "pdf"
  var ink = Set<Int>()
  let width = image.pixelsWide
  for y in 0..<image.pixelsHigh {
    for x in 0..<width {
      guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.5 else { continue }
      if template || min(c.redComponent, c.greenComponent, c.blueComponent) > 0.8 {
        ink.insert(y * width + x)
      }
    }
  }
  // On a light editor the white area outside the blue cursor badge is
  // connected to the image border. Never count it as part of the glyph.
  if !template && ink.contains(0) && ink.contains(width - 1) &&
      ink.contains(width * (image.pixelsHigh - 1)) && ink.contains(width * image.pixelsHigh - 1) {
    var edge = [0, width - 1, width * (image.pixelsHigh - 1), width * image.pixelsHigh - 1]
    while let i = edge.popLast() {
      guard ink.remove(i) != nil else { continue }
      if i % width > 0 { edge.append(i - 1) }
      if i % width + 1 < width { edge.append(i + 1) }
      edge.append(i - width)
      edge.append(i + width)
    }
  }
  guard let first = ink.min(), let last = ink.max() else { fail("empty glyph in \(url.lastPathComponent)") }
  let columns = ink.map { $0 % width }
  let left = columns.min()!, top = first / width
  let w = columns.max()! - left + 1, h = last / width - top + 1
  return Set((0..<256).filter { index in
    let x = left + (2 * (index % 16) + 1) * w / 32
    let y = top + (2 * (index / 16) + 1) * h / 32
    return ink.contains(y * width + x)
  })
}

let contents = URL(fileURLWithPath: CommandLine.arguments[1])
let style = CommandLine.arguments[2]
guard ["momonga", "zhong"].contains(style) else { fail("unknown style \(style)") }
let expected = "rime-\(style).pdf"
let resources = contents.appendingPathComponent("Resources")
let info = try Data(contentsOf: contents.appendingPathComponent("Info.plist"))
let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
let component = plist?["ComponentInputModeDict"] as? [String: Any]
let parent = "app.momonga.inputmethod.Momonga"
let suffixes = ["Hans", "Hant"]
let ids = suffixes.map { "\(parent).\($0)" }
guard plist?["CFBundleIdentifier"] as? String == parent,
      plist?["TISInputSourceID"] as? String == parent,
      let modes = component?["tsInputModeListKey"] as? [String: [String: Any]],
      Set(modes.keys) == Set(ids),
      component?["tsVisibleInputModeOrderedArrayKey"] as? [String] == ids else {
  fail("incorrect input source IDs or visible mode order")
}
for (suffix, id) in zip(suffixes, ids) {
  let scripts = suffix == "Hans" ? ["Hans", "Hant"] : ["Hant", "Hans"]
  guard let mode = modes[id],
        mode["TISInputSourceID"] as? String == id,
        mode["TISIntendedLanguage"] as? String == "zh-\(scripts[0])",
        mode["tsInputModeCharacterRepertoireKey"] as? [String] == scripts,
        mode["tsInputModeDefaultStateKey"] as? Bool == (suffix == "Hans"),
        mode["tsInputModePrimaryInScriptKey"] as? Bool == true,
        mode["tsInputModeIsVisibleKey"] as? Bool == true else {
    fail("incorrect identity, language or default state for \(suffix)")
  }
  for key in ["tsInputModeMenuIconFileKey", "tsInputModeAlternateMenuIconFileKey", "tsInputModePaletteIconFileKey"] {
    guard mode[key] as? String == expected else { fail("\(suffix) \(key) must select \(expected)") }
  }
}
for locale in ["zh-Hans", "zh-Hant", "en"] {
  let url = resources.appendingPathComponent("\(locale).lproj/InfoPlist.strings")
  let names = try NSString(contentsOf: url, encoding: String.Encoding.utf8.rawValue).propertyListFromStringsFileFormat()
  let labels = ids.compactMap { names?[$0] as? String }
  let localizedIDs = names?.keys.compactMap { $0 as? String }.filter { $0.hasPrefix(parent + ".") } ?? []
  guard Set(localizedIDs) == Set(ids), Set(labels).count == ids.count, !labels.contains("") else {
    fail("missing or ambiguous mode labels for \(locale)")
  }
}
let fallback = try Data(contentsOf: resources.appendingPathComponent("rime.pdf"))
guard try fallback == Data(contentsOf: resources.appendingPathComponent(expected)) else {
  fail("rime.pdf does not match \(expected)")
}

let head = silhouette(resources.appendingPathComponent("rime-momonga.pdf"))
let zhong = silhouette(resources.appendingPathComponent("rime-zhong.pdf"))
func identify(_ url: URL) -> String {
  let sample = silhouette(url)
  let a = head.symmetricDifference(sample).count, b = zhong.symmetricDifference(sample).count
  // Allow up to 20% edge differences from rasterization. Reject unknown glyphs.
  guard min(a, b) <= 51, a != b else { fail("unrecognized glyph in \(url.lastPathComponent)") }
  return a < b ? "momonga" : "zhong"
}

func matches(_ style: String, menu: String, cursor: String) -> Bool {
  menu == style && cursor == style
}

// White glyphs only, extracted from the same input field before and after a
// cursor service refresh. The menu image was identical across both captures.
let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
let menu = identify(fixtures.appendingPathComponent("menu-momonga.png"))
let stale = identify(fixtures.appendingPathComponent("cursor-zhong.png"))
let refreshed = identify(fixtures.appendingPathComponent("cursor-momonga.png"))
// After changing to 中, both surfaces can agree on the *old* icon even
// when a fresh input-source query reports the new PDF.
let unchanged = identify(fixtures.appendingPathComponent("cursor-light-stale.png"))
// Both glyphs changed after reboot. Restoring the original signed IME then
// produced the same pair of screenshots, despite the registry reverting.
let rebootMenu = identify(fixtures.appendingPathComponent("menu-zhong-reboot.png"))
let rebootCursor = identify(fixtures.appendingPathComponent("cursor-zhong-reboot.png"))
guard stale == "zhong",
      matches("momonga", menu: menu, cursor: unchanged),
      !matches("zhong", menu: menu, cursor: unchanged),
      !matches("momonga", menu: menu, cursor: stale),
      !matches("momonga", menu: rebootMenu, cursor: refreshed),
      !matches("zhong", menu: rebootMenu, cursor: refreshed),
      !matches("zhong", menu: menu, cursor: rebootCursor),
      matches("zhong", menu: rebootMenu, cursor: rebootCursor),
      !matches("momonga", menu: rebootMenu, cursor: rebootCursor),
      matches("momonga", menu: menu, cursor: refreshed) else { fail("cached cursor regression") }
print("Input icons: Hans only by default, two script modes, six matching icon declarations and fallback verified, stale and refreshed screenshots distinguished")

if let directory = ProcessInfo.processInfo.environment["MOMONGA_ICON_SNAPSHOTS"] {
  let folder = URL(fileURLWithPath: directory)
  let selected = ProcessInfo.processInfo.environment["MOMONGA_SNAPSHOT_ICON"] ?? style
  let actualMenu = identify(folder.appendingPathComponent("menu.png"))
  let cursor = identify(folder.appendingPathComponent("cursor.png"))
  guard matches(selected, menu: actualMenu, cursor: cursor) else {
    fail("expected \(selected), menu=\(actualMenu), cursor=\(cursor)")
  }
  print("Input icons: supplied menu and cursor screenshots match \(selected)")
}
