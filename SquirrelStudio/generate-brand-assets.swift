import AppKit
import CoreGraphics
import Foundation

/// Symmetric cubic-Bezier Momonga head mark:
/// - Outer head silhouette
/// - Left eye: 4-point star
/// - Right eye: 8° tilted oval
/// - Centered nose
func momongaHeadPath(in rect: CGRect, flippedY: Bool = true) -> CGPath {
  let path = CGMutablePath()
  let minX: CGFloat = 11.0
  let minY: CGFloat = 17.3
  let srcW: CGFloat = 78.0
  let srcH: CGFloat = 64.2
  let scale = min(rect.width / srcW, rect.height / srcH)
  let drawW = srcW * scale
  let drawH = srcH * scale
  let ox = rect.midX - drawW * 0.5
  let oy = rect.midY - drawH * 0.5

  func P(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    let nx = (x - minX) / srcW
    let ny = (y - minY) / srcH
    return CGPoint(
      x: ox + nx * drawW,
      y: flippedY ? (oy + (1.0 - ny) * drawH) : (oy + ny * drawH)
    )
  }

  // Outer head contour
  path.move(to: P(50.0, 28.0))
  path.addCurve(to: P(62.2, 30.8), control1: P(54.8, 28.0), control2: P(59.0, 29.0))
  // Ears
  path.addCurve(to: P(81.5, 17.5), control1: P(67.2, 21.8), control2: P(74.8, 16.2))
  path.addCurve(to: P(81.0, 35.5), control1: P(85.5, 20.5), control2: P(84.5, 29.0))
  path.addCurve(to: P(76.2, 43.2), control1: P(79.4, 38.8), control2: P(77.8, 41.2))
  // Cheeks and chin
  path.addCurve(to: P(89.0, 59.8), control1: P(83.2, 47.6), control2: P(89.0, 53.2))
  path.addCurve(to: P(72.0, 76.2), control1: P(89.0, 68.0), control2: P(81.5, 73.8))
  path.addCurve(to: P(50.0, 81.5), control1: P(64.5, 78.4), control2: P(56.5, 81.5))

  // Mirror left half
  path.addCurve(to: P(28.0, 76.2), control1: P(43.5, 81.5), control2: P(35.5, 78.4))
  path.addCurve(to: P(11.0, 59.8), control1: P(18.5, 73.8), control2: P(11.0, 68.0))
  path.addCurve(to: P(23.8, 43.2), control1: P(11.0, 53.2), control2: P(16.8, 47.6))
  path.addCurve(to: P(19.0, 35.5), control1: P(22.2, 41.2), control2: P(20.6, 38.8))
  path.addCurve(to: P(18.5, 17.5), control1: P(15.5, 29.0), control2: P(14.5, 20.5))
  path.addCurve(to: P(37.8, 30.8), control1: P(25.2, 16.2), control2: P(32.8, 21.8))
  path.addCurve(to: P(50.0, 28.0), control1: P(41.0, 29.0), control2: P(45.2, 28.0))
  path.closeSubpath()

  // Left eye (4-point star)
  let starCenter = P(33.2, 54.0)
  let starRx = 9.0 * scale
  let starRy = 9.8 * scale
  let innerK: CGFloat = 0.34
  let sSign: CGFloat = flippedY ? 1.0 : -1.0
  let star = CGMutablePath()
  star.move(to: CGPoint(x: 0, y: sSign * starRy))
  star.addQuadCurve(to: CGPoint(x: starRx, y: 0), control: CGPoint(x: starRx * innerK, y: sSign * starRy * innerK))
  star.addQuadCurve(to: CGPoint(x: 0, y: -sSign * starRy), control: CGPoint(x: starRx * innerK, y: -sSign * starRy * innerK))
  star.addQuadCurve(to: CGPoint(x: -starRx, y: 0), control: CGPoint(x: -starRx * innerK, y: -sSign * starRy * innerK))
  star.addQuadCurve(to: CGPoint(x: 0, y: sSign * starRy), control: CGPoint(x: -starRx * innerK, y: sSign * starRy * innerK))
  star.closeSubpath()
  path.addPath(star, transform: CGAffineTransform(translationX: starCenter.x, y: starCenter.y))

  // Right eye (8° tilted oval)
  let eyeCenter = P(66.8, 54.0)
  let eyeRx = 7.4 * scale
  let eyeRy = 8.2 * scale
  let tiltRad: CGFloat = -8.0 * .pi / 180.0 * (flippedY ? 1 : -1)
  let oval = CGPath(ellipseIn: CGRect(x: -eyeRx, y: -eyeRy, width: eyeRx * 2, height: eyeRy * 2), transform: nil)
  path.addPath(oval, transform: CGAffineTransform(translationX: eyeCenter.x, y: eyeCenter.y).rotated(by: tiltRad))

  // Nose
  let nTop: CGFloat = 60.2
  let noseH: CGFloat = 5.6
  let noseHalfW: CGFloat = 4.6
  let nBot: CGFloat = nTop + noseH
  let nMidY: CGFloat = nTop + noseH * 0.34
  path.move(to: P(50.0, nTop))
  path.addCurve(to: P(50.0 + noseHalfW, nMidY), control1: P(50.0 + noseHalfW * 0.65, nTop), control2: P(50.0 + noseHalfW * 1.06, nTop + noseH * 0.10))
  path.addCurve(to: P(50.0, nBot), control1: P(50.0 + noseHalfW * 0.94, nTop + noseH * 0.72), control2: P(50.0 + noseHalfW * 0.42, nBot))
  path.addCurve(to: P(50.0 - noseHalfW, nMidY), control1: P(50.0 - noseHalfW * 0.42, nBot), control2: P(50.0 - noseHalfW * 0.94, nTop + noseH * 0.72))
  path.addCurve(to: P(50.0, nTop), control1: P(50.0 - noseHalfW * 1.06, nTop + noseH * 0.10), control2: P(50.0 - noseHalfW * 0.65, nTop))
  path.closeSubpath()

  return path
}

// 1) Generate 22x16pt monochrome template vector PDF for macOS Menu Bar & System Settings
func generateMenuBarPDF(to path: String) {
  var box = CGRect(x: 0, y: 0, width: 22, height: 16)
  guard let ctx = CGContext(URL(fileURLWithPath: path) as CFURL, mediaBox: &box, nil) else {
    fatalError("Cannot create PDF context")
  }
  ctx.beginPDFPage(nil)
  // Fill pure black vector on transparent canvas (macOS treats pure black PDFs as template icons)
  let glyphBox = CGRect(x: 1.8, y: 0.7, width: 18.4, height: 14.6)
  ctx.addPath(momongaHeadPath(in: glyphBox, flippedY: true))
  ctx.setFillColor(CGColor(gray: 0.0, alpha: 1.0))
  ctx.fillPath(using: .evenOdd)
  ctx.endPDFPage()
  ctx.closePDF()
}

// 2) Render macOS App Icon PNG at given pixel size (macOS squircle canvas with standard ~10% Apple icon margin)
func renderAppIconPNG(size px: Int, to url: URL) {
  let s = CGFloat(px)
  let cs = CGColorSpaceCreateDeviceRGB()
  let ctx = CGContext(
    data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  )!
  ctx.interpolationQuality = .high

  // Standard macOS app icon squircle grid (~824/1024 centered)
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

  // Foreground Momonga head mark
  let gRect = r.insetBy(dx: r.width * 0.14, dy: r.height * 0.155)
  ctx.saveGState()
  ctx.setShadow(
    offset: CGSize(width: 0, height: -s * 0.010),
    blur: s * 0.032,
    color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
  )
  ctx.addPath(momongaHeadPath(in: gRect, flippedY: true))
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

let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let root = scriptURL.deletingLastPathComponent().deletingLastPathComponent().path
let pdfOut = "\(root)/squirrel/resources/rime-momonga.pdf"
generateMenuBarPDF(to: pdfOut)
print("Generated \(pdfOut)")

let iconsetDir = URL(fileURLWithPath: "\(root)/SquirrelStudio/.build/Momonga.iconset", isDirectory: true)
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
print("Generated iconset at \(iconsetDir.path)")
