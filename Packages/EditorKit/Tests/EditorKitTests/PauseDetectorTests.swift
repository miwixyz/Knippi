import Testing
import Foundation
@testable import EditorKit
import EffectsKit

@Suite("PauseDetector")
struct PauseDetectorTests {
    private let window = PauseDetector.window

    /// Loudness levels from (seconds, dBFS) pieces.
    private func levels(_ pieces: [(TimeInterval, Float)]) -> [Float] {
        pieces.flatMap { seconds, db in Array(repeating: db, count: Int((seconds / window).rounded())) }
    }

    private func cuts(_ outcome: PauseDetector.Outcome) -> [TrimRegion.TimeRange] {
        if case .cuts(let ranges) = outcome { return ranges }
        Issue.record("expected cuts, got \(outcome)")
        return []
    }

    private func close(_ a: TimeInterval, _ b: TimeInterval) -> Bool { abs(a - b) < 0.011 }

    @Test("no audio track")
    func noAudio() {
        #expect(PauseDetector.detect(levels: nil, duration: 5) == .noAudio)
    }

    @Test("even sound without contrast is not cut")
    func flatSound() {
        let flat = levels([(6, -40)])
        #expect(PauseDetector.detect(levels: flat, duration: 6) == .noClearSound)
    }

    @Test("pause between speech is cut, with air on both sides")
    func pauseBetweenSpeech() {
        let l = levels([(2, -20), (3, -70), (2, -20)])
        let out = cuts(PauseDetector.detect(levels: l, duration: 7))
        #expect(out.count == 1)
        #expect(close(out[0].start, 2.3))
        #expect(close(out[0].end, 4.7))
    }

    @Test("a click inside the pause keeps its surroundings")
    func clickProtects() {
        let l = levels([(2, -20), (3, -70), (2, -20)])
        let click = CursorEvent(timestamp: 3.5, x: 0.5, y: 0.5, type: .leftClick)
        let out = cuts(PauseDetector.detect(levels: l, duration: 7, events: [click]))
        #expect(out.count == 2)
        #expect(close(out[0].start, 2.3) && close(out[0].end, 2.9))
        #expect(close(out[1].start, 4.1) && close(out[1].end, 4.7))
    }

    @Test("mouse moves alone don't protect a pause")
    func moveDoesNotProtect() {
        let l = levels([(2, -20), (3, -70), (2, -20)])
        let move = CursorEvent(timestamp: 3.5, x: 0.5, y: 0.5, type: .move)
        #expect(cuts(PauseDetector.detect(levels: l, duration: 7, events: [move])).count == 1)
    }

    @Test("quiet start is trimmed up to shortly before the sound")
    func leadingQuiet() {
        let l = levels([(2, -70), (3, -20)])
        let out = cuts(PauseDetector.detect(levels: l, duration: 5))
        #expect(out.count == 1)
        #expect(out[0].start == 0)
        #expect(close(out[0].end, 1.7))
    }

    @Test("quiet end is trimmed to the end")
    func trailingQuiet() {
        let l = levels([(3, -20), (2, -70)])
        let out = cuts(PauseDetector.detect(levels: l, duration: 5))
        #expect(out.count == 1)
        #expect(close(out[0].start, 3.3))
        #expect(out[0].end == 5)
    }

    @Test("a short breath is not cut")
    func shortPause() {
        let l = levels([(2, -20), (1, -70), (2, -20)])
        #expect(cuts(PauseDetector.detect(levels: l, duration: 5)).isEmpty)
    }

    @Test("quiet passages in music are not pauses")
    func quietMusic() {
        let l = levels([(3, -10), (3, -36), (3, -10)])
        #expect(cuts(PauseDetector.detect(levels: l, duration: 9)).isEmpty)
    }

    @Test("quiet loudness everywhere is no clear sound")
    func onlyNoise() {
        let l = levels([(2, -75), (3, -95), (2, -75)])
        #expect(PauseDetector.detect(levels: l, duration: 7) == .noClearSound)
    }
}
