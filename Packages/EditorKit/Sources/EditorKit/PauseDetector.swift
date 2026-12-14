// Packages/EditorKit/Sources/EditorKit/PauseDetector.swift

import Foundation
import EffectsKit

/// Finds pauses in a recording's sound and proposes cuts for them.
///
/// Works on loudness levels (dBFS per short window), not on words: the quiet
/// floor of the recording is measured, everything clearly above it counts as
/// sound. A quiet stretch becomes a cut only when it is long enough, keeps a
/// little air on both sides of the sound around it, and contains no click or
/// key press (in a screen recording the action often happens while nobody talks).
/// Idea from OpenScreen (14.12.2026), rule-based, nothing leaves the Mac.
public enum PauseDetector {

    public enum Outcome: Equatable, Sendable {
        /// The recording has no audio track.
        case noAudio
        /// Audio exists but shows no clear difference between sound and quiet.
        case noClearSound
        case cuts([TrimRegion.TimeRange])
    }

    /// Length of one loudness window in seconds.
    public static let window: TimeInterval = 0.05
    /// Shortest quiet stretch that is cut.
    static let minimumPause: TimeInterval = 1.2
    /// Quiet kept before and after sound so speech doesn't sound clipped.
    static let keepPadding: TimeInterval = 0.3
    /// Quiet kept around a click or key press.
    static let eventGuard: TimeInterval = 0.6
    /// Pieces shorter than this (after guards) are not worth a cut.
    static let minimumCut: TimeInterval = 0.5
    /// Sound must stand this far above the quiet floor to be told apart.
    static let minimumContrast: Float = 15
    /// Loud parts quieter than this count as no sound at all.
    static let minimumLoudness: Float = -60
    /// Nothing louder than this is a pause. Quiet music or a quiet passage sits
    /// around -40 to -30 dBFS, a real pause near the room's floor (-50 and below).
    /// Measured 14.12. on a music video: without this cap 9 quiet passages (10 %) were cut.
    static let maximumThreshold: Float = -45

    /// - Parameters:
    ///   - levels: loudness per `window` in dBFS, starting at 0 s; `nil` = no audio track.
    ///   - duration: video duration; cuts never reach past it.
    ///   - events: cursor telemetry; clicks and key presses protect their surroundings.
    public static func detect(
        levels: [Float]?,
        window: TimeInterval = window,
        duration: TimeInterval,
        events: [CursorEvent] = []
    ) -> Outcome {
        guard let levels else { return .noAudio }
        guard !levels.isEmpty, duration > 0 else { return .noClearSound }

        let sorted = levels.sorted()
        let floor = percentile(sorted, 0.10)
        let loud = percentile(sorted, 0.90)
        guard loud >= minimumLoudness, loud - floor >= minimumContrast else { return .noClearSound }
        let threshold = min(maximumThreshold, floor + max(6, (loud - floor) * 0.3))

        // Quiet runs in seconds.
        var runs: [TrimRegion.TimeRange] = []
        var runStart: Int?
        for (index, level) in levels.enumerated() {
            if level < threshold {
                if runStart == nil { runStart = index }
            } else if let start = runStart {
                runs.append(range(start, index, window, duration))
                runStart = nil
            }
        }
        if let start = runStart { runs.append(range(start, levels.count, window, duration)) }

        let guards = events
            .filter { $0.type == .leftClick || $0.type == .rightClick || $0.type == .keyDown }
            .map { TrimRegion.TimeRange(start: $0.timestamp - eventGuard, end: $0.timestamp + eventGuard) }

        var cuts: [TrimRegion.TimeRange] = []
        for run in runs where run.duration >= minimumPause {
            // Air next to sound; none needed at the very start or end of the video.
            let start = run.start <= 0.001 ? 0 : run.start + keepPadding
            let end = run.end >= duration - 0.001 ? duration : run.end - keepPadding
            guard end > start else { continue }
            for piece in subtract(guards, from: TrimRegion.TimeRange(start: start, end: end))
            where piece.duration >= minimumCut {
                cuts.append(piece)
            }
        }
        return .cuts(cuts)
    }

    private static func range(_ from: Int, _ to: Int, _ window: TimeInterval, _ duration: TimeInterval) -> TrimRegion.TimeRange {
        TrimRegion.TimeRange(start: min(duration, Double(from) * window), end: min(duration, Double(to) * window))
    }

    private static func percentile(_ sorted: [Float], _ p: Double) -> Float {
        sorted[min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))]
    }

    private static func subtract(_ holes: [TrimRegion.TimeRange], from range: TrimRegion.TimeRange) -> [TrimRegion.TimeRange] {
        var pieces = [range]
        for hole in holes {
            pieces = pieces.flatMap { piece -> [TrimRegion.TimeRange] in
                guard hole.end > piece.start, hole.start < piece.end else { return [piece] }
                var out: [TrimRegion.TimeRange] = []
                if hole.start > piece.start { out.append(.init(start: piece.start, end: hole.start)) }
                if hole.end < piece.end { out.append(.init(start: hole.end, end: piece.end)) }
                return out
            }
        }
        return pieces
    }
}
