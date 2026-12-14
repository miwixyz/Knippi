import EditorKit
import EffectsKit
import XCTest
@testable import Knippi

/// "Style New Recordings" (0.8.1): a fresh recording opens with the Graphite
/// background and zooms on the clicks.
@MainActor
final class EditorStartLookTests: XCTestCase {
    private func project(telemetryURL: URL?) -> RecordingProject {
        RecordingProject(
            sourceVideoURL: URL(fileURLWithPath: "/nonexistent/knippi-start-look.mov"),
            cursorTelemetryURL: telemetryURL,
            videoDuration: 10,
            videoSize: CGSize(width: 1920, height: 1080),
            recordingAreaSize: CGSize(width: 1920, height: 1080)
        )
    }

    func testStartLookSetsBackgroundAndZoomsOnClick() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("knippi-start-look-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let data = CursorTelemetryData(
            recordingAreaWidth: 1920, recordingAreaHeight: 1080,
            events: [CursorEvent(timestamp: 5, x: 0.3, y: 0.7, type: .leftClick)]
        )
        try JSONEncoder().encode(data).write(to: url)

        let coordinator = EditorCoordinator(project: project(telemetryURL: url), outputFormat: .mp4)
        XCTAssertFalse(coordinator.project.backgroundStyle.enabled, "Ausgangslage: ohne Hintergrund")

        let zooms = coordinator.applyStartLook()

        XCTAssertEqual(zooms, 1)
        XCTAssertEqual(coordinator.project.zoomSegments.count, 1)
        XCTAssertEqual(coordinator.project.backgroundStyle, .styled)
        XCTAssertTrue(coordinator.project.backgroundStyle.enabled)
    }

    func testStartLookWithoutCursorDataStillStyles() {
        let coordinator = EditorCoordinator(project: project(telemetryURL: nil), outputFormat: .mp4)

        XCTAssertEqual(coordinator.applyStartLook(), 0)
        XCTAssertTrue(coordinator.project.zoomSegments.isEmpty)
        XCTAssertEqual(coordinator.project.backgroundStyle, .styled)
    }
}
