import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CardSpec: Decodable {
  let outputPath: String
  let eyebrow: String
  let title: String
  let description: String
  let footerLeft: String
  let footerRight: String
}

struct Manifest: Decodable {
  let bannerPath: String?
  let cards: [CardSpec]
}

func makeColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
  CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r / 255.0, g / 255.0, b / 255.0, a])!
}

func drawHomeMark(in ctx: CGContext, rect: CGRect, colorSpace: CGColorSpace) {
  // Maps 64x64 SVG coordinates (top-left origin) into CoreGraphics rect (bottom-left origin).
  let scale = min(rect.width, rect.height) / 64.0
  let ox = rect.origin.x + (rect.width - 64.0 * scale) * 0.5
  let oy = rect.origin.y + (rect.height - 64.0 * scale) * 0.5
  func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
    CGPoint(x: ox + x * scale, y: oy + (64.0 - y) * scale)
  }

  func fillGradientPoly(_ points: [(CGFloat, CGFloat)], start: (CGFloat, CGFloat), end: (CGFloat, CGFloat), colors: [CGColor], locations: [CGFloat]) {
    ctx.saveGState()
    ctx.beginPath()
    ctx.move(to: pt(points[0].0, points[0].1))
    for p in points.dropFirst() {
      ctx.addLine(to: pt(p.0, p.1))
    }
    ctx.closePath()
    ctx.clip()
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations) {
      ctx.drawLinearGradient(gradient, start: pt(start.0, start.1), end: pt(end.0, end.1), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    ctx.restoreGState()
  }

  func fillSolidPoly(_ points: [(CGFloat, CGFloat)], color: CGColor) {
    ctx.saveGState()
    ctx.beginPath()
    ctx.move(to: pt(points[0].0, points[0].1))
    for p in points.dropFirst() {
      ctx.addLine(to: pt(p.0, p.1))
    }
    ctx.closePath()
    ctx.setFillColor(color)
    ctx.fillPath()
    ctx.restoreGState()
  }

  // Left hearth wall
  fillGradientPoly(
    [(11, 22), (21.5, 16), (32, 34), (11, 46)],
    start: (11, 16),
    end: (32, 46),
    colors: [makeColor(244, 63, 28), makeColor(220, 38, 38)],
    locations: [0.0, 1.0]
  )

  // Inner base shadow facet
  fillGradientPoly(
    [(11, 46), (32, 34), (32, 58)],
    start: (11, 46),
    end: (32, 58),
    colors: [makeColor(185, 28, 28), makeColor(153, 27, 27)],
    locations: [0.0, 1.0]
  )

  // Right ember wall
  fillGradientPoly(
    [(32, 34), (53, 22), (53, 46), (32, 58)],
    start: (32, 58),
    end: (53, 22),
    colors: [makeColor(234, 88, 12), makeColor(249, 115, 22), makeColor(251, 146, 60)],
    locations: [0.0, 0.55, 1.0]
  )

  // Rising ember spark
  fillSolidPoly([(39, 8), (44.25, 11), (39, 14), (33.75, 11)], color: makeColor(185, 28, 28))
  fillSolidPoly([(33.75, 11), (39, 14), (39, 20.5), (33.75, 17.5)], color: makeColor(239, 68, 68))
  fillGradientPoly(
    [(39, 14), (44.25, 11), (44.25, 17.5), (39, 20.5)],
    start: (39, 20.5),
    end: (44.25, 11),
    colors: [makeColor(249, 115, 22), makeColor(253, 186, 116)],
    locations: [0.0, 1.0]
  )
}

func drawWrappedText(
  in ctx: CGContext,
  text: String,
  rect: CGRect,
  fontName: String,
  fontSize: CGFloat,
  lineHeightMultiple: CGFloat,
  color: CGColor,
  maxLines: Int
) -> CGFloat {
  let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
  var mult = lineHeightMultiple
  var lineBreak = CTLineBreakMode.byWordWrapping
  let paragraphStyle = withUnsafePointer(to: &mult) { multPtr in
    withUnsafePointer(to: &lineBreak) { lbPtr in
      var settings = [
        CTParagraphStyleSetting(
          spec: .lineHeightMultiple,
          valueSize: MemoryLayout<CGFloat>.size,
          value: multPtr
        ),
        CTParagraphStyleSetting(
          spec: .lineBreakMode,
          valueSize: MemoryLayout<CTLineBreakMode>.size,
          value: lbPtr
        ),
      ]
      return CTParagraphStyleCreate(&settings, settings.count)
    }
  }

  let attrs: [NSAttributedString.Key: Any] = [
    NSAttributedString.Key(kCTFontAttributeName as String): font,
    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
  ]

  let attributed = NSAttributedString(string: text, attributes: attrs)
  let framesetter = CTFramesetterCreateWithAttributedString(attributed)
  let path = CGPath(rect: rect, transform: nil)
  let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
  let lines = CTFrameGetLines(frame) as! [CTLine]
  let lineCount = min(lines.count, maxLines)
  if lineCount == 0 { return 0 }

  var origins = Array(repeating: CGPoint.zero, count: lines.count)
  CTFrameGetLineOrigins(frame, CFRange(location: 0, length: lines.count), &origins)

  var lowestY = rect.maxY
  for idx in 0..<lineCount {
    var line = lines[idx]
    if idx == lineCount - 1 && lines.count > maxLines {
      let range = CTLineGetStringRange(line)
      let start = text.index(text.startIndex, offsetBy: range.location)
      let end = text.index(start, offsetBy: min(range.length, text.distance(from: start, to: text.endIndex)))
      let trimmed = String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
      let truncated = NSAttributedString(string: trimmed + "…", attributes: attrs)
      let truncLine = CTLineCreateWithAttributedString(truncated)
      let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
      line = CTLineCreateTruncatedLine(truncLine, Double(rect.width), .end, token) ?? truncLine
    }
    let origin = origins[idx]
    let y = rect.origin.y + origin.y
    ctx.textPosition = CGPoint(x: rect.origin.x + origin.x, y: y)
    CTLineDraw(line, ctx)
    var ascent: CGFloat = 0
    var descent: CGFloat = 0
    var leading: CGFloat = 0
    CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
    lowestY = min(lowestY, y - descent)
  }

  return rect.maxY - lowestY
}

func renderCard(_ card: CardSpec) throws {
  let width = 1200
  let height = 630
  let colorSpace = CGColorSpaceCreateDeviceRGB()
  guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: width * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  ) else {
    throw NSError(domain: "render-og-cards", code: 1, userInfo: [NSLocalizedDescriptionKey: "failed to create CGContext"])
  }

  ctx.setAllowsAntialiasing(true)
  ctx.setShouldAntialias(true)
  ctx.setAllowsFontSmoothing(true)
  ctx.setShouldSmoothFonts(true)

  // Background: #fdfcfb
  let bg = makeColor(253, 252, 251)
  ctx.setFillColor(bg)
  ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

  // Warm radial glow on right half (y is flipped in CoreGraphics: bottom-left origin)
  let glowColors = [makeColor(244, 96, 32, 0.14), makeColor(244, 96, 32, 0.0)] as CFArray
  let glowLocations: [CGFloat] = [0.0, 1.0]
  if let gradient = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: glowLocations) {
    let center = CGPoint(x: 1056, y: 630 - 214)
    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: 560, options: [.drawsBeforeStartLocation])
  }

  // Subtle top accent bar (#c2410c)
  let accent = makeColor(194, 65, 12)
  ctx.setFillColor(accent)
  ctx.fill(CGRect(x: 0, y: height - 8, width: width, height: 8))

  // Vector isometric hearth mark on the right
  let markRect = CGRect(x: 1200 - 76 - 270, y: 196, width: 270, height: 270)
  drawHomeMark(in: ctx, rect: markRect, colorSpace: colorSpace)

  let textX: CGFloat = 76
  let textWidth: CGFloat = 710
  let dark = makeColor(28, 25, 23)
  let muted = makeColor(87, 83, 78)
  let divider = makeColor(231, 229, 228)

  // Wordmark + section eyebrow
  let eyebrowText = card.eyebrow.isEmpty ? "Home" : "Home  ·  \(card.eyebrow)"
  _ = drawWrappedText(
    in: ctx,
    text: eyebrowText,
    rect: CGRect(x: textX, y: 630 - 122, width: textWidth, height: 42),
    fontName: "HelveticaNeue-Bold",
    fontSize: 25,
    lineHeightMultiple: 1.15,
    color: accent,
    maxLines: 1
  )

  // Title (auto-scale slightly for longer titles so they stay balanced)
  let titleSize: CGFloat = card.title.count > 44 ? 44 : (card.title.count > 28 ? 50 : 56)
  let titleBoxTop: CGFloat = 630 - 142
  let titleBoxHeight: CGFloat = 210
  let titleUsed = drawWrappedText(
    in: ctx,
    text: card.title,
    rect: CGRect(x: textX, y: titleBoxTop - titleBoxHeight, width: textWidth, height: titleBoxHeight),
    fontName: "HelveticaNeue-Bold",
    fontSize: titleSize,
    lineHeightMultiple: 1.12,
    color: dark,
    maxLines: 3
  )

  // Description positioned cleanly below title
  let descTop = max(230.0, titleBoxTop - titleUsed - 24.0)
  let descHeight = max(80.0, descTop - 142.0)
  _ = drawWrappedText(
    in: ctx,
    text: card.description,
    rect: CGRect(x: textX, y: descTop - descHeight, width: textWidth, height: descHeight),
    fontName: "HelveticaNeue",
    fontSize: 25,
    lineHeightMultiple: 1.42,
    color: muted,
    maxLines: 3
  )

  // Footer divider
  ctx.setFillColor(divider)
  ctx.fill(CGRect(x: 76, y: 112, width: 1200 - 152, height: 1.5))

  // Footer left (path) and right (home-lang.org)
  _ = drawWrappedText(
    in: ctx,
    text: card.footerLeft,
    rect: CGRect(x: 76, y: 52, width: 780, height: 38),
    fontName: "Menlo-Regular",
    fontSize: 20,
    lineHeightMultiple: 1.1,
    color: muted,
    maxLines: 1
  )

  let rightFont = CTFontCreateWithName("Menlo-Bold" as CFString, 20, nil)
  let rightAttr = NSAttributedString(
    string: card.footerRight,
    attributes: [
      NSAttributedString.Key(kCTFontAttributeName as String): rightFont,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): accent,
    ]
  )
  let rightLine = CTLineCreateWithAttributedString(rightAttr)
  let rightWidth = CGFloat(CTLineGetTypographicBounds(rightLine, nil, nil, nil))
  ctx.textPosition = CGPoint(x: 1200 - 76 - rightWidth, y: 66)
  CTLineDraw(rightLine, ctx)

  guard let image = ctx.makeImage() else {
    throw NSError(domain: "render-og-cards", code: 2, userInfo: [NSLocalizedDescriptionKey: "failed to finalize image"])
  }

  let outputURL = URL(fileURLWithPath: card.outputPath)
  try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true,
    attributes: nil
  )
  guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    throw NSError(domain: "render-og-cards", code: 3, userInfo: [NSLocalizedDescriptionKey: "failed to open PNG destination \(card.outputPath)"])
  }
  CGImageDestinationAddImage(dest, image, nil)
  if !CGImageDestinationFinalize(dest) {
    throw NSError(domain: "render-og-cards", code: 4, userInfo: [NSLocalizedDescriptionKey: "failed to write PNG \(card.outputPath)"])
  }
}

guard CommandLine.arguments.count >= 2 else {
  fputs("usage: swift scripts/render-og-cards.swift <manifest.json>\n", stderr)
  exit(1)
}

let manifestURL = URL(fileURLWithPath: CommandLine.arguments[1])
let data = try Data(contentsOf: manifestURL)
let manifest = try JSONDecoder().decode(Manifest.self, from: data)

for card in manifest.cards {
  try renderCard(card)
}
