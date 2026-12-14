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

func loadCroppedMark(from path: String?) -> CGImage? {
  guard let path = path, !path.isEmpty else { return nil }
  let url = URL(fileURLWithPath: path)
  guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    return nil
  }
  // Matches .config/og/card.html crop box on the 2000x400 banner, excluding outer banner dot
  let scaleX = CGFloat(image.width) / 2000.0
  let scaleY = CGFloat(image.height) / 400.0
  let cropRect = CGRect(
    x: round(1592.0 * scaleX),
    y: round(62.0 * scaleY),
    width: round(318.0 * scaleX),
    height: round(270.0 * scaleY)
  )
  return image.cropping(to: cropRect)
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

func renderCard(_ card: CardSpec, mark: CGImage?) throws {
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
    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 10, endCenter: center, endRadius: 560, options: [])
  }

  // Subtle top accent bar (#c2410c)
  let accent = makeColor(194, 65, 12)
  ctx.setFillColor(accent)
  ctx.fill(CGRect(x: 0, y: height - 8, width: width, height: 8))

  // Cropped brand mark on the right, multiplied onto the warm ground
  if let mark = mark {
    ctx.saveGState()
    ctx.setBlendMode(.multiply)
    let markRect = CGRect(x: 1200 - 76 - 280, y: 214, width: 280, height: 238)
    ctx.draw(mark, in: markRect)
    ctx.restoreGState()
  }

  let textX: CGFloat = 76
  let textWidth: CGFloat = mark != nil ? 710 : 1048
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
let mark = loadCroppedMark(from: manifest.bannerPath)

for card in manifest.cards {
  try renderCard(card, mark: mark)
}
