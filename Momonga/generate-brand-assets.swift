import AppKit
import CoreGraphics
import Foundation

// Draws the Momonga brand assets from the mark in brand-mark.svg:
//   - MomongaIME/resources/rime-momonga.pdf, the input source badge
//   - Momonga/Resources/Momonga.icns, the app icon (the IME bundle uses it too)
//
//   swift Momonga/generate-brand-assets.swift          rewrite the committed assets
//   swift Momonga/generate-brand-assets.swift <dir>    write them into <dir> instead, to review
//
// rime-zhong.pdf is not generated. The new badge copies its canvas and corners.

// MARK: - The mark

/// The mark's one even-odd path in the SVG's own coordinates (y down): the head and ears,
/// a four-point star for the left eye, a round right eye and a nose. Reads the path commands
/// brand-mark.svg uses: M L H V C Q A Z, absolute and relative.
func markPath(svg: String) -> CGPath {
  guard let open = svg.range(of: " d=\""), let close = svg[open.upperBound...].firstIndex(of: "\"") else {
    fatalError("brand-mark.svg has no path data")
  }
  let chars = Array(svg[open.upperBound..<close])
  var i = 0
  func skip() { while i < chars.count, chars[i].isWhitespace || chars[i] == "," { i += 1 } }
  func peekNumber() -> Bool {
    skip()
    return i < chars.count && (chars[i].isNumber || "+-.".contains(chars[i]))
  }
  func number() -> CGFloat {
    skip()
    var text = ""
    while i < chars.count {
      let c = chars[i]
      let sign = (c == "-" || c == "+") && (text.isEmpty || text.last == "e")
      guard c.isNumber || sign || (c == "." && !text.contains(".")) || (c == "e" && !text.isEmpty) else { break }
      text.append(c)
      i += 1
    }
    guard let value = Double(text) else { fatalError("bad number in brand-mark.svg near \(i)") }
    return CGFloat(value)
  }

  let path = CGMutablePath()
  var current = CGPoint.zero, start = CGPoint.zero
  var command: Character = "M"
  while true {
    skip()
    if i < chars.count, chars[i].isLetter {
      command = chars[i]
      i += 1
    } else if !peekNumber() {
      break
    }
    let origin = command.isLowercase ? current : .zero
    func point() -> CGPoint {
      let x = number(), y = number()
      return CGPoint(x: origin.x + x, y: origin.y + y)
    }
    switch command.uppercased() {
    case "M":
      current = point()
      start = current
      path.move(to: current)
      command = command.isLowercase ? "l" : "L"
    case "L":
      current = point()
      path.addLine(to: current)
    case "H":
      current.x = origin.x + number()
      path.addLine(to: current)
    case "V":
      current.y = origin.y + number()
      path.addLine(to: current)
    case "C":
      let c1 = point(), c2 = point()
      current = point()
      path.addCurve(to: current, control1: c1, control2: c2)
    case "Q":
      let c = point()
      current = point()
      path.addQuadCurve(to: current, control: c)
    case "A":
      var rx = abs(number()), ry = abs(number())
      let phi = number() * .pi / 180, large = number() != 0, sweep = number() != 0
      let end = point()
      // SVG 1.1 F.6.5: from endpoints to centre.
      let dx = (current.x - end.x) / 2, dy = (current.y - end.y) / 2
      let x1 = cos(phi) * dx + sin(phi) * dy, y1 = -sin(phi) * dx + cos(phi) * dy
      let lambda = x1 * x1 / (rx * rx) + y1 * y1 / (ry * ry)
      if lambda > 1 { rx *= lambda.squareRoot(); ry *= lambda.squareRoot() }
      let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1
      let k = (large == sweep ? -1 : 1) * (max(0, num) / (rx * rx * y1 * y1 + ry * ry * x1 * x1)).squareRoot()
      let cx1 = k * rx * y1 / ry, cy1 = -k * ry * x1 / rx
      let center = CGPoint(x: cos(phi) * cx1 - sin(phi) * cy1 + (current.x + end.x) / 2,
                           y: sin(phi) * cx1 + cos(phi) * cy1 + (current.y + end.y) / 2)
      let a1 = atan2((y1 - cy1) / ry, (x1 - cx1) / rx)
      var delta = atan2((-y1 - cy1) / ry, (-x1 - cx1) / rx) - a1
      if sweep && delta < 0 { delta += 2 * .pi }
      if !sweep && delta > 0 { delta -= 2 * .pi }
      let ellipse = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: phi).scaledBy(x: rx, y: ry)
      path.addRelativeArc(center: .zero, radius: 1, startAngle: a1, delta: delta, transform: ellipse)
      current = end
    case "Z":
      path.closeSubpath()
      current = start
    default:
      fatalError("brand-mark.svg uses an unsupported path command \(command)")
    }
  }
  return path
}

let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let root = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let mark = markPath(svg: try! String(contentsOf: root.appendingPathComponent("Momonga/brand-mark.svg"), encoding: .utf8))
let markBounds = mark.boundingBoxOfPath

/// The mark's subpaths: the head first, then the star, the round eye and the nose.
let markParts: [CGPath] = {
  var parts: [CGMutablePath] = []
  mark.applyWithBlock { element in
    let e = element.pointee
    switch e.type {
    case .moveToPoint:
      parts.append(CGMutablePath())
      parts[parts.count - 1].move(to: e.points[0])
    case .addLineToPoint: parts[parts.count - 1].addLine(to: e.points[0])
    case .addQuadCurveToPoint: parts[parts.count - 1].addQuadCurve(to: e.points[1], control: e.points[0])
    case .addCurveToPoint: parts[parts.count - 1].addCurve(to: e.points[2], control1: e.points[0], control2: e.points[1])
    case .closeSubpath: parts[parts.count - 1].closeSubpath()
    @unknown default: fatalError("unexpected path element")
    }
  }
  guard parts.count == 4, parts.dropFirst().allSatisfy({ markBounds.contains($0.boundingBoxOfPath) }) else {
    fatalError("brand-mark.svg should hold the head, two eyes and a nose")
  }
  return parts
}()

/// The mark fitted into `rect` (y up), centred on its visible bounds. `features` scales the eyes
/// and nose about their own centres: the smallest sizes get slightly bigger ones so the face reads.
func mark(in rect: CGRect, features: CGFloat = 1) -> CGPath {
  let scale = min(rect.width / markBounds.width, rect.height / markBounds.height)
  let fit = CGAffineTransform(translationX: rect.midX, y: rect.midY)
    .scaledBy(x: scale, y: -scale)
    .translatedBy(x: -markBounds.midX, y: -markBounds.midY)
  let path = CGMutablePath()
  path.addPath(markParts[0], transform: fit)
  for part in markParts.dropFirst() {
    let b = part.boundingBoxOfPath
    let grow = CGAffineTransform(translationX: b.midX, y: b.midY).scaledBy(x: features, y: features)
      .translatedBy(x: -b.midX, y: -b.midY)
    path.addPath(part, transform: grow.concatenating(fit))
  }
  return path
}

// MARK: - Input source badge

/// The badge's canvas and corners match rime-zhong.pdf, so switching icons moves nothing in the
/// menu bar. Pure black on clear, like 中: macOS draws it as a template, dark in a light menu bar
/// and light in a dark one. The mouse is knocked out, so its eyes and nose stay badge-coloured.
let badgeCanvas = CGRect(x: 0, y: 0, width: 22, height: 16)
let badgeCorner: CGFloat = 5
/// The mouse inside the badge, sized by eye at 1x and 2x to sit with 中: 14.4 pt wide, its bounds
/// 0.2 pt above centre because the ears are lighter than the cheeks, eyes and nose 15% bigger.
let badgeMarkWidth: CGFloat = 14.4, badgeMarkHeight = badgeMarkWidth * markBounds.height / markBounds.width
let badgeMark = CGRect(x: 11 - badgeMarkWidth / 2, y: 8.2 - badgeMarkHeight / 2, width: badgeMarkWidth, height: badgeMarkHeight)
let badgeFeatures: CGFloat = 1.15

func generateMenuBarPDF(to url: URL) {
  var box = badgeCanvas
  guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { fatalError("Cannot create PDF context") }
  ctx.beginPDFPage(nil)
  ctx.addPath(CGPath(roundedRect: badgeCanvas, cornerWidth: badgeCorner, cornerHeight: badgeCorner, transform: nil))
  ctx.addPath(mark(in: badgeMark, features: badgeFeatures))
  ctx.setFillColor(CGColor(gray: 0, alpha: 1))
  ctx.fillPath(using: .evenOdd)
  ctx.endPDFPage()
  ctx.closePDF()
}

// MARK: - App icon

/// macOS app icon at `px` pixels: a dark slate squircle on the standard 824/1024 grid with the
/// white mark. The mark's eyes and nose are cut out and show the background.
func renderAppIconPNG(size px: Int, to url: URL) {
  let s = CGFloat(px)
  let cs = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.interpolationQuality = .high

  let margin = s * (100.0 / 1024.0)
  let r = CGRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
  let corner = r.width * 0.2237
  let sq = CGPath(roundedRect: r, cornerWidth: corner, cornerHeight: corner, transform: nil)

  // Soft elevation shadow
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.014),
    blur: s * 0.028,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.32)
  )
  ctx.addPath(sq)
  ctx.setFillColor(CGColor(red: 0.11, green: 0.12, blue: 0.145, alpha: 1))
  ctx.fillPath()
  ctx.restoreGState()

  // Dark graphite gradient fill
  ctx.saveGState()
  ctx.addPath(sq)
  ctx.clip()

  let bgGrad = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 0.22, green: 0.245, blue: 0.30, alpha: 1),
    CGColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1),
    CGColor(red: 0.082, green: 0.088, blue: 0.11, alpha: 1),
  ] as CFArray, locations: [0.0, 0.52, 1.0])!
  ctx.drawLinearGradient(bgGrad, start: CGPoint(x: r.midX, y: r.maxY), end: CGPoint(x: r.midX, y: r.minY), options: [])

  let topGlow = CGGradient(colorsSpace: cs, colors: [
    CGColor(red: 0.56, green: 0.68, blue: 0.94, alpha: 0.20),
    CGColor(red: 0.56, green: 0.68, blue: 0.94, alpha: 0.0),
  ] as CFArray, locations: [0.0, 1.0])!
  ctx.drawRadialGradient(
    topGlow,
    startCenter: CGPoint(x: r.midX, y: r.maxY - r.height * 0.06),
    startRadius: 0,
    endCenter: CGPoint(x: r.midX, y: r.maxY - r.height * 0.06),
    endRadius: r.width * 0.72,
    options: []
  )

  // The mark, larger and with bigger eyes and nose at 16 and 32 px so its face stays readable.
  let (share, features): (CGFloat, CGFloat) = px <= 16 ? (0.86, 1.35) : px <= 32 ? (0.8, 1.2) : (0.72, 1)
  let width = r.width * share, height = width * markBounds.height / markBounds.width
  let gRect = CGRect(x: r.midX - width / 2, y: r.midY - height / 2, width: width, height: height)
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.010),
    blur: s * 0.032,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
  )
  ctx.addPath(mark(in: gRect, features: features))
  ctx.setFillColor(CGColor(red: 0.97, green: 0.978, blue: 0.995, alpha: 1.0))
  ctx.fillPath(using: .evenOdd)
  ctx.restoreGState()
  ctx.restoreGState()

  // Subtle translucent glass edge rim
  ctx.addPath(sq)
  ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
  ctx.setLineWidth(max(1.0, s * 0.0035))
  ctx.strokePath()

  let img = ctx.makeImage()!
  let rep = NSBitmapImageRep(cgImage: img)
  try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

// MARK: - Output

let review = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true) : nil
if let review { try! FileManager.default.createDirectory(at: review, withIntermediateDirectories: true) }
let pdfOut = review?.appendingPathComponent("rime-momonga.pdf")
  ?? root.appendingPathComponent("MomongaIME/resources/rime-momonga.pdf")
generateMenuBarPDF(to: pdfOut)
print("Generated \(pdfOut.path)")

let work = FileManager.default.temporaryDirectory.appendingPathComponent("momonga-brand-\(getpid())", isDirectory: true)
let iconsetDir = (review ?? work).appendingPathComponent("Momonga.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: iconsetDir)
try! FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
let specs: [(String, Int)] = [
  ("icon_16x16.png", 16),
  ("icon_16x16@2x.png", 32),
  ("icon_32x32.png", 32),
  ("icon_32x32@2x.png", 64),
  ("icon_128x128.png", 128),
  ("icon_128x128@2x.png", 256),
  ("icon_256x256.png", 256),
  ("icon_256x256@2x.png", 512),
  ("icon_512x512.png", 512),
  ("icon_512x512@2x.png", 1024),
]
for (name, px) in specs {
  renderAppIconPNG(size: px, to: iconsetDir.appendingPathComponent(name))
}
let icnsOut = review?.appendingPathComponent("Momonga.icns") ?? root.appendingPathComponent("Momonga/Resources/Momonga.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsOut.path]
try! iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
if review == nil { try? FileManager.default.removeItem(at: work) }
print("Generated \(icnsOut.path)")
