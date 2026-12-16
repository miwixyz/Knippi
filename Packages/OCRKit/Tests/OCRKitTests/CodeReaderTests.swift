import CoreImage
import CoreGraphics
import Testing
@testable import OCRKit

@Suite struct CodeReaderTests {
    private func qrImage(_ text: String) throws -> CGImage {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        let output = try #require(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        // White border so Vision finds the code as on a real screen.
        let padded = output.composited(over: CIImage(color: .white).cropped(to: output.extent.insetBy(dx: -40, dy: -40)))
        return try #require(CIContext().createCGImage(padded, from: padded.extent))
    }

    @Test func readsQRCode() throws {
        #expect(try CodeReader.read(image: qrImage("https://example.com/knippi")) == ["https://example.com/knippi"])
    }

    @Test func noCodeInPlainImage() throws {
        let image = try #require(CIContext().createCGImage(CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200)),
                                                           from: CGRect(x: 0, y: 0, width: 200, height: 200)))
        #expect(try CodeReader.read(image: image).isEmpty)
    }

    @Test func cleanDropsEmptyAndRepeatsAndApplieslimits() {
        #expect(CodeReader.clean(["a", " ", "a", "b"]) == ["a", "b"])
        #expect(CodeReader.clean([String(repeating: "x", count: 5000)]).first?.count == CodeReader.maxLength)
        #expect(CodeReader.clean((0..<30).map(String.init)).count == CodeReader.maxCodes)
    }

    @Test func linkDetection() {
        #expect(CodeReader.isLink("https://example.com"))
        #expect(CodeReader.isLink("HTTP://example.com"))
        #expect(!CodeReader.isLink("WIFI:S:Netz;T:WPA;P:geheim;;"))
        #expect(!CodeReader.isLink("Hallo"))
    }
}
