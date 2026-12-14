// Packages/EditorKit/Sources/EditorKit/WindowChrome.swift
import CoreGraphics
import CoreText
import Foundation

/// A drawn frame around a screenshot or video: a window title bar or a browser
/// bar (Knippi 0.10.0, OpenScreen idea "device frames", stage 1). Drawn in code,
/// no Apple artwork, so there is nothing to license.
public enum WindowChromeKind: String, Codable, CaseIterable, Sendable {
    case none
    case window
    case browser
}

public struct WindowChrome: Codable, Sendable, Equatable {
    public var kind: WindowChromeKind
    /// Window title or browser address; may be empty.
    public var title: String
    public var dark: Bool

    public init(kind: WindowChromeKind = .none, title: String = "", dark: Bool = false) {
        self.kind = kind
        self.title = title
        self.dark = dark
    }

    /// Every field is optional, so a saved value from a later version with more
    /// fields, or an unknown kind, loads as "no frame" instead of failing.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? nil
        kind = raw.flatMap(WindowChromeKind.init(rawValue:)) ?? .none
        title = ((try? c.decodeIfPresent(String.self, forKey: .title)) ?? nil) ?? ""
        dark = ((try? c.decodeIfPresent(Bool.self, forKey: .dark)) ?? nil) ?? false
    }

    public var isVisible: Bool { kind != .none }

    /// Height of the bar in pixels for content `contentWidth` pixels wide. Grows
    /// with the picture so a frame looks the same on a small area and on a full
    /// Retina screen: about a macOS title bar (28 pt) on a 1440 pt wide window.
    public func barHeight(forContentWidth contentWidth: CGFloat) -> CGFloat {
        guard isVisible, contentWidth > 0 else { return 0 }
        let window = min(max((contentWidth * 0.028).rounded(), 24), 64)
        return kind == .browser ? (window * 1.43).rounded() : window
    }
}

public enum WindowChromeRenderer {
    static let close = CGColor(srgbRed: 1.0, green: 0x5F / 255, blue: 0x57 / 255, alpha: 1)
    static let minimize = CGColor(srgbRed: 0xFE / 255, green: 0xBC / 255, blue: 0x2E / 255, alpha: 1)
    static let zoom = CGColor(srgbRed: 0x28 / 255, green: 0xC8 / 255, blue: 0x40 / 255, alpha: 1)

    /// The bar alone as an image, `width` × `height` pixels.
    public static func barImage(_ chrome: WindowChrome, width: Int, height: Int) -> CGImage? {
        guard chrome.isVisible, width > 0, height > 0, let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        drawBar(chrome, in: ctx, rect: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    /// Draws the bar into `rect` of a bottom-left-origin context.
    public static func drawBar(_ chrome: WindowChrome, in ctx: CGContext, rect: CGRect) {
        guard chrome.isVisible, rect.width > 0, rect.height > 0 else { return }
        // One unit = one point of a real 28 pt title bar (40 pt for the browser bar).
        let u = rect.height / (chrome.kind == .browser ? 40 : 28)
        ctx.saveGState()
        defer { ctx.restoreGState() }

        let background: CGColor = chrome.dark
            ? CGColor(srgbRed: 0.17, green: 0.17, blue: 0.18, alpha: 1)
            : CGColor(srgbRed: 0.93, green: 0.93, blue: 0.93, alpha: 1)
        ctx.setFillColor(background)
        ctx.fill(rect)

        // Hairline under the bar, separating it from the content.
        let line: CGColor = chrome.dark
            ? CGColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1)
            : CGColor(srgbRed: 0.80, green: 0.80, blue: 0.80, alpha: 1)
        ctx.setFillColor(line)
        ctx.fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(1, u.rounded())))

        // The three window buttons.
        let diameter = 12 * u
        let midY = rect.midY
        for (index, color) in [close, minimize, zoom].enumerated() {
            let centerX = rect.minX + 20 * u + CGFloat(index) * 20 * u
            let dot = CGRect(x: centerX - diameter / 2, y: midY - diameter / 2, width: diameter, height: diameter)
            ctx.setFillColor(color)
            ctx.fillEllipse(in: dot)
            ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.12))
            ctx.setLineWidth(max(0.5, 0.5 * u))
            ctx.strokeEllipse(in: dot.insetBy(dx: 0.25 * u, dy: 0.25 * u))
        }
        let buttonsEnd = rect.minX + 20 * u + 40 * u + diameter / 2

        switch chrome.kind {
        case .window:
            let textColor: CGColor = chrome.dark
                ? CGColor(srgbRed: 0.86, green: 0.86, blue: 0.86, alpha: 1)
                : CGColor(srgbRed: 0.30, green: 0.30, blue: 0.30, alpha: 1)
            let side = buttonsEnd - rect.minX + 12 * u
            let textRect = CGRect(x: rect.minX + side, y: rect.minY, width: rect.width - 2 * side, height: rect.height)
            drawText(chrome.title, in: ctx, rect: textRect, size: 13 * u, bold: true, color: textColor)

        case .browser:
            let fieldWidth = min(rect.width - 2 * (buttonsEnd - rect.minX + 16 * u), 560 * u)
            guard fieldWidth >= 60 * u else { return }
            let fieldHeight = 26 * u
            let field = CGRect(x: rect.midX - fieldWidth / 2, y: midY - fieldHeight / 2,
                               width: fieldWidth, height: fieldHeight)
            let fieldColor: CGColor = chrome.dark
                ? CGColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)
                : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            ctx.addPath(CGPath(roundedRect: field, cornerWidth: 7 * u, cornerHeight: 7 * u, transform: nil))
            ctx.setFillColor(fieldColor)
            ctx.fillPath()
            let textColor: CGColor = chrome.dark
                ? CGColor(srgbRed: 0.78, green: 0.78, blue: 0.78, alpha: 1)
                : CGColor(srgbRed: 0.35, green: 0.35, blue: 0.35, alpha: 1)
            drawText(chrome.title, in: ctx, rect: field.insetBy(dx: 12 * u, dy: 0), size: 12.5 * u, bold: false, color: textColor)

        case .none:
            break
        }
    }

    /// One line, centred in `rect`, cut off with "…" when too long.
    private static func drawText(_ text: String, in ctx: CGContext, rect: CGRect, size: CGFloat, bold: Bool, color: CGColor) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, rect.width > size else { return }
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: trimmed, attributes: attributes))
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        let fitted = CTLineCreateTruncatedLine(line, Double(rect.width), .end, ellipsis) ?? line
        let width = CGFloat(CTLineGetTypographicBounds(fitted, nil, nil, nil))
        let ascent = CTFontGetAscent(font), descent = CTFontGetDescent(font)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: rect.midX - width / 2, y: rect.midY - (ascent - descent) / 2)
        CTLineDraw(fitted, ctx)
    }
}
