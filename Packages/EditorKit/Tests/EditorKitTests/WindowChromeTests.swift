// Packages/EditorKit/Tests/EditorKitTests/WindowChromeTests.swift

import Testing
import Foundation
import CoreImage
import CoreGraphics
@testable import EditorKit

@Suite("WindowChrome")
struct WindowChromeTests {

    private func pixel(_ image: CIImage, x: CGFloat, y: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        CIContext().render(image, toBitmap: &bytes, rowBytes: 4,
                           bounds: CGRect(x: x, y: y, width: 1, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return bytes
    }

    @Test("Bar height grows with the content and stays within its bounds")
    func barHeight() {
        let window = WindowChrome(kind: .window)
        let browser = WindowChrome(kind: .browser)
        #expect(WindowChrome().barHeight(forContentWidth: 1920) == 0)
        #expect(window.barHeight(forContentWidth: 800) == 24)
        #expect(window.barHeight(forContentWidth: 1920) == 54)
        #expect(window.barHeight(forContentWidth: 5000) == 64)
        #expect(browser.barHeight(forContentWidth: 800) == 34)
        #expect(browser.barHeight(forContentWidth: 5000) == 92)
    }

    @Test("Saved values from older or newer versions load without failing")
    func decoding() throws {
        let unknown = try JSONDecoder().decode(WindowChrome.self, from: Data(#"{"kind":"phone","extra":1}"#.utf8))
        #expect(unknown == WindowChrome())
        let partial = try JSONDecoder().decode(WindowChrome.self, from: Data(#"{"kind":"browser"}"#.utf8))
        #expect(partial == WindowChrome(kind: .browser))
        // A project saved before 0.10.0 has no `chrome` key.
        let old = try JSONEncoder().encode(BackgroundStyle(enabled: true))
        var dict = try #require(JSONSerialization.jsonObject(with: old) as? [String: Any])
        dict.removeValue(forKey: "chrome")
        let style = try JSONDecoder().decode(BackgroundStyle.self, from: JSONSerialization.data(withJSONObject: dict))
        #expect(style.chrome == nil)
    }

    @Test("Bar image has the requested size and draws the window buttons")
    func barImage() throws {
        let image = try #require(WindowChromeRenderer.barImage(WindowChrome(kind: .window, title: "Knippi"), width: 600, height: 28))
        #expect(image.width == 600 && image.height == 28)
        let ci = CIImage(cgImage: image)
        let red = pixel(ci, x: 20, y: 14)          // centre of the close button
        #expect(red[0] > 200 && red[1] < 140 && red[2] < 140)
        let plain = pixel(ci, x: 560, y: 20)       // empty bar
        #expect(abs(Int(plain[0]) - Int(plain[2])) < 4 && plain[0] > 200)
    }

    @Test("Compositor puts the bar above the video and keeps the video untouched")
    func compositorAddsBar() {
        let source = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        let style = BackgroundStyle(enabled: true, padding: 40, cornerRadius: 12, shadowEnabled: false,
                                    shadowRadius: 0, shadowOpacity: 0, chrome: WindowChrome(kind: .window))
        let compositor = FrameCompositor(sourceSize: CGSize(width: 1920, height: 1080), backgroundStyle: style, outputScale: 1.0)
        #expect(compositor.outputSize == CGSize(width: 2000, height: 1214))
        let result = compositor.compose(frame: source, zoomTransform: .identity, cursorPosition: nil, cursorImage: nil)
        #expect(result.extent.size == compositor.outputSize)
        let video = pixel(result, x: 1000, y: 600)
        #expect(video[0] > 240 && video[1] < 20)
        let bar = pixel(result, x: 1000, y: 40 + 1080 + 27)
        #expect(bar[0] > 200 && abs(Int(bar[0]) - Int(bar[1])) < 4)
    }

    @Test("Without a frame the compositor output is unchanged")
    func compositorWithoutBar() {
        let style = BackgroundStyle(enabled: true, padding: 40, chrome: WindowChrome(kind: .none, title: "x"))
        let compositor = FrameCompositor(sourceSize: CGSize(width: 1920, height: 1080), backgroundStyle: style, outputScale: 1.0)
        #expect(compositor.outputSize == CGSize(width: 2000, height: 1160))
    }
}
