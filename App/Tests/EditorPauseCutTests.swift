import AVFoundation
import EditorKit
import XCTest
@testable import Knippi

/// "Cut Pauses" end to end: a real sound file (tone, quiet, tone) goes through
/// AudioLevelReader and PauseDetector into the editor's cuts.
@MainActor
final class EditorPauseCutTests: XCTestCase {
    /// 2 s tone, 3 s near-silence, 2 s tone at 16 kHz mono.
    private func makeSoundFile() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("knippi-pauses-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for (seconds, amplitude) in [(2.0, Float(0.3)), (3.0, Float(0.0003)), (2.0, Float(0.3))] {
            let frames = AVAudioFrameCount(seconds * 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let data = try XCTUnwrap(buffer.floatChannelData?[0])
            for i in 0..<Int(frames) {
                data[i] = amplitude * sin(Float(i) * 2 * .pi * 440 / 16_000)
            }
            try file.write(from: buffer)
        }
        return url
    }

    private func coordinator(source: URL) -> EditorCoordinator {
        EditorCoordinator(project: RecordingProject(
            sourceVideoURL: source,
            videoDuration: 7,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080)
        ), outputFormat: .mp4)
    }

    func testPauseIsCutAndUndone() async throws {
        let url = try makeSoundFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let editor = coordinator(source: url)
        editor.addTrimRegion(start: 6.5, end: 6.8)   // set by hand, must survive

        let result = await editor.cutPauses()

        guard case .cut(let count, let seconds) = result else {
            return XCTFail("expected cuts, got \(result)")
        }
        XCTAssertEqual(count, 1)
        XCTAssertEqual(seconds, 2.4, accuracy: 0.1)
        let pause = try XCTUnwrap(editor.project.trimRegions.first { $0.isPauseCut == true })
        XCTAssertEqual(pause.startTime, 2.3, accuracy: 0.06)
        XCTAssertEqual(pause.endTime, 4.7, accuracy: 0.06)
        XCTAssertEqual(editor.pauseCutCount, 1)

        // Running again replaces instead of stacking.
        _ = await editor.cutPauses()
        XCTAssertEqual(editor.pauseCutCount, 1)

        editor.removePauseCuts()
        XCTAssertEqual(editor.pauseCutCount, 0)
        XCTAssertEqual(editor.project.trimRegions.count, 1, "der von Hand gesetzte Schnitt bleibt")
    }

    func testVideoWithoutSoundSaysSo() async {
        let editor = coordinator(source: URL(fileURLWithPath: "/nonexistent/knippi-no-sound.mov"))
        let result = await editor.cutPauses()
        XCTAssertTrue(result == .failed || result == .noAudio, "\(result)")
        XCTAssertTrue(editor.project.trimRegions.isEmpty)
    }
}
