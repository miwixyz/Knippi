import AppKit
import EditorKit
import SharedKit
import XCTest
@testable import Knippi

/// Window/browser frame around screenshots (Knippi 0.10.0).
final class BeautifyChromeTests: XCTestCase {

    private func solidImage(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// RGBA of the pixel `fromTop` rows below the top edge.
    private func pixel(_ image: CGImage, x: Int, fromTop: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - fromTop), width: image.width, height: image.height))
        return bytes
    }

    private func settings(_ chrome: WindowChrome) -> BeautifySettings {
        var settings = BeautifySettings()
        settings.isEnabled = true
        settings.backgroundStyle = .solid
        settings.backgroundColor = .white
        settings.padding = 40
        settings.cornerRadius = 0
        settings.shadowEnabled = false
        settings.chrome = chrome
        return settings
    }

    func testWindowBarSitsAboveTheScreenshot() throws {
        let image = solidImage(width: 1000, height: 500)
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings(WindowChrome(kind: .window)))).image
        XCTAssertEqual(output.width, 1080)
        XCTAssertEqual(output.height, 500 + 28 + 80)
        let bar = pixel(output, x: 700, fromTop: 40 + 14)
        XCTAssertGreaterThan(bar[0], 200)
        XCTAssertLessThan(abs(Int(bar[0]) - Int(bar[2])), 4, "bar is grey, not the screenshot's blue")
        let shot = pixel(output, x: 540, fromTop: 40 + 28 + 250)
        XCTAssertLessThan(shot[0], 20)
        XCTAssertGreaterThan(shot[2], 240)
    }

    func testWithoutFrameTheOutputIsUnchanged() throws {
        let image = solidImage(width: 1000, height: 500)
        let output = try XCTUnwrap(BeautifyRenderer.render(image: image, settings: settings(WindowChrome()))).image
        XCTAssertEqual(output.height, 580)
    }

    func testSavedStyleKeepsTheFrame() {
        let defaults = UserDefaults(suiteName: "BeautifyChromeTests")!
        defaults.removePersistentDomain(forName: "BeautifyChromeTests")
        let appSettings = AppSettings(defaults: defaults)
        var style = BeautifySettings()
        style.chrome = WindowChrome(kind: .browser, title: "knippi.mwlr.dev", dark: true)
        style.saveStyle(settings: appSettings)
        XCTAssertEqual(BeautifySettings.saved(settings: appSettings).chrome, style.chrome)
    }
}
