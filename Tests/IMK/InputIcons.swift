import AppKit

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data("Input icons: \(message)\n".utf8))
  exit(1)
}

func bitmap(_ width: Int, _ height: Int) -> NSBitmapImageRep {
  NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                   bytesPerRow: 0, bitsPerPixel: 0)!
}

// The cursor service and menu bar scale the same template differently. Compare
// the glyphs on a 16 × 16 grid after removing padding, background and tint.
// Both 2.0 icons are badges with one outline, so `knockout` compares what is cut
// out of the badge instead: the pixels the border can't reach without crossing it.
func silhouette(_ image: NSBitmapImageRep, template: Bool, knockout: Bool = false, name: String) -> Set<Int> {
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
  if knockout {
    let count = width * image.pixelsHigh
    var outside = Set<Int>()
    var edge = Array(0..<width) + Array(count - width..<count) + stride(from: 0, to: count, by: width).flatMap { [$0, $0 + width - 1] }
    while let i = edge.popLast() {
      guard i >= 0, i < count, !ink.contains(i), outside.insert(i).inserted else { continue }
      if i % width > 0 { edge.append(i - 1) }
      if i % width + 1 < width { edge.append(i + 1) }
      edge.append(i - width)
      edge.append(i + width)
    }
    ink = Set(0..<count).subtracting(outside).subtracting(ink)
  }
  guard let first = ink.min(), let last = ink.max() else { fail("empty glyph in \(name)") }
  let columns = ink.map { $0 % width }
  let left = columns.min()!, top = first / width
  let w = columns.max()! - left + 1, h = last / width - top + 1
  return Set((0..<256).filter { index in
    let x = left + (2 * (index % 16) + 1) * w / 32
    let y = top + (2 * (index / 16) + 1) * h / 32
    return ink.contains(y * width + x)
  })
}

func silhouette(_ url: URL, knockout: Bool = false) -> Set<Int> {
  guard let data = NSImage(contentsOf: url)?.tiffRepresentation,
        let image = NSBitmapImageRep(data: data) else { fail("cannot open \(url.lastPathComponent)") }
  return silhouette(image, template: url.pathExtension == "pdf", knockout: knockout, name: url.lastPathComponent)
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

// Both icons are badges like Apple's input sources: macOS tints them as templates, dark in a light
// menu bar and light in a dark one. They share the canvas and outline, so switching moves nothing.
guard plist?["TISIconIsTemplate"] as? Bool == true else { fail("Info.plist must declare TISIconIsTemplate") }

/// The badge drawn 8×: its size in points and its outline, the pixels not reachable from the border
/// through clear ones. A template must be black on clear only.
func badge(_ name: String) -> (size: NSSize, outline: Set<Int>, width: Int, height: Int) {
  guard let image = NSImage(contentsOf: resources.appendingPathComponent(name)) else { fail("cannot open \(name)") }
  let w = Int(image.size.width * 8), h = Int(image.size.height * 8)
  let rep = bitmap(w, h)
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
  NSGraphicsContext.restoreGraphicsState()
  var clear = Set<Int>(), pixel = [Int](repeating: 0, count: 4)
  for y in 0..<h {
    for x in 0..<w {
      rep.getPixel(&pixel, atX: x, y: y)
      guard pixel[0...2].allSatisfy({ $0 <= 8 }) else { fail("\(name) must be pure black to work as a template") }
      if pixel[3] < 128 { clear.insert(y * w + x) }
    }
  }
  var outside = Set<Int>()
  var queue = (0..<w).flatMap { [$0, (h - 1) * w + $0] } + (0..<h).flatMap { [$0 * w, $0 * w + w - 1] }
  while let i = queue.popLast() {
    guard clear.contains(i), outside.insert(i).inserted else { continue }
    if i % w > 0 { queue.append(i - 1) }
    if i % w + 1 < w { queue.append(i + 1) }
    if i >= w { queue.append(i - w) }
    if i + w < w * h { queue.append(i + w) }
  }
  return (image.size, Set(0..<(w * h)).subtracting(outside), w, h)
}
let squirrelBadge = badge("rime-momonga.pdf"), zhongBadge = badge("rime-zhong.pdf")
guard squirrelBadge.size == NSSize(width: 22, height: 16), zhongBadge.size == squirrelBadge.size else {
  fail("both badges must be 22 × 16 pt, found \(squirrelBadge.size) and \(zhongBadge.size)")
}
// Filling the canvas pins the outer size; a corner radius 0.25 pt off differs by over 100 pixels.
let outline = squirrelBadge.outline, w8 = squirrelBadge.width, h8 = squirrelBadge.height
guard [w8 / 2, (h8 - 1) * w8 + w8 / 2, h8 / 2 * w8, h8 / 2 * w8 + w8 - 1].allSatisfy(outline.contains),
      outline.symmetricDifference(zhongBadge.outline).count <= 24 else {
  fail("the two badges must share their outer size and corner radius")
}

let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
/// A badge the way macOS shows it: white on a dark menu bar, or white in the blue cursor bubble on
/// a light page.
func screenshot(_ name: String, scale: CGFloat, cursor: Bool) -> NSBitmapImageRep {
  let image = NSImage(contentsOf: resources.appendingPathComponent(name))!
  let size = NSSize(width: 40, height: 30)
  let rep = bitmap(Int(size.width * scale), Int(size.height * scale))
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let ctx = NSGraphicsContext.current!.cgContext
  ctx.scaleBy(x: scale, y: scale)
  ctx.setFillColor(cursor ? .white : CGColor(gray: 0.13, alpha: 1))
  ctx.fill(CGRect(origin: .zero, size: size))
  if cursor {
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0.48, blue: 1, alpha: 1))
    ctx.addPath(CGPath(roundedRect: CGRect(x: 6, y: 4, width: 28, height: 22), cornerWidth: 7, cornerHeight: 7, transform: nil))
    ctx.fillPath()
  }
  let icon = CGRect(x: 9, y: 7, width: 22, height: 16)
  ctx.beginTransparencyLayer(auxiliaryInfo: nil)
  image.draw(in: icon)
  ctx.setBlendMode(.sourceIn)
  ctx.setFillColor(.white)
  ctx.fill(icon)
  ctx.endTransparencyLayer()
  NSGraphicsContext.restoreGraphicsState()
  return rep
}

struct Pair { let momonga: Set<Int>, zhong: Set<Int>, knockout: Bool }
// The screenshots below were taken with the 1.x head, which was not a badge.
let legacy = Pair(momonga: silhouette(fixtures.appendingPathComponent("rime-momonga-1.x.pdf")),
                  zhong: silhouette(resources.appendingPathComponent("rime-zhong.pdf")), knockout: false)
// The 2.0 icons are both badges: compare what is knocked out of them, as a Retina menu bar shows it.
func knockedOut(_ name: String) -> Set<Int> {
  silhouette(screenshot(name, scale: 2, cursor: false), template: false, knockout: true, name: name)
}
let current = Pair(momonga: knockedOut("rime-momonga.pdf"), zhong: knockedOut("rime-zhong.pdf"), knockout: true)
func identify(_ sample: Set<Int>, among pair: Pair, name: String) -> String {
  let a = pair.momonga.symmetricDifference(sample).count, b = pair.zhong.symmetricDifference(sample).count
  // Allow up to 20% edge differences from rasterization. Reject unknown glyphs.
  guard min(a, b) <= 51, a != b else { fail("unrecognized glyph in \(name)") }
  return a < b ? "momonga" : "zhong"
}
func identify(_ url: URL, among pair: Pair = legacy) -> String {
  identify(silhouette(url, knockout: pair.knockout), among: pair, name: url.lastPathComponent)
}

func matches(_ style: String, menu: String, cursor: String) -> Bool {
  menu == style && cursor == style
}

// White glyphs only, extracted from the same input field before and after a
// cursor service refresh. The menu image was identical across both captures.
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

// The 2.0 pair must sit far apart, and pictures at other scales and in the cursor bubble must
// still read as their own icon.
guard current.momonga.symmetricDifference(current.zhong).count > 2 * 51 else {
  fail("the two badges are too alike to tell apart in screenshots")
}
for (name, glyph) in [("rime-momonga.pdf", "momonga"), ("rime-zhong.pdf", "zhong")] {
  for (scale, cursor) in [(1.0, false), (3.0, false), (1.0, true), (2.0, true)] {
    let sample = silhouette(screenshot(name, scale: scale, cursor: cursor), template: false, knockout: true, name: name)
    guard identify(sample, among: current, name: name) == glyph else {
      fail("a \(Int(scale))x \(cursor ? "cursor" : "menu bar") picture of \(name) reads as the other icon")
    }
  }
}
print("Input icons: Hans only by default, two script modes, six matching icon declarations and fallback verified, template badges share their outline, stale and refreshed screenshots distinguished")

if let directory = ProcessInfo.processInfo.environment["MOMONGA_ICON_SNAPSHOTS"] {
  let folder = URL(fileURLWithPath: directory)
  let selected = ProcessInfo.processInfo.environment["MOMONGA_SNAPSHOT_ICON"] ?? style
  let actualMenu = identify(folder.appendingPathComponent("menu.png"), among: current)
  let cursor = identify(folder.appendingPathComponent("cursor.png"), among: current)
  guard matches(selected, menu: actualMenu, cursor: cursor) else {
    fail("expected \(selected), menu=\(actualMenu), cursor=\(cursor)")
  }
  print("Input icons: supplied menu and cursor screenshots match \(selected)")
}
