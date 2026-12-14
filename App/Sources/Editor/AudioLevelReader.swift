import AVFoundation
import Foundation

/// Reads a recording's sound as loudness per short window (dBFS), for
/// `PauseDetector`. All audio tracks are mixed (system audio and microphone).
enum AudioLevelReader {
    /// Loudness per `window` seconds, or `nil` when the file has no audio track.
    static func levels(of url: URL, window: TimeInterval) async throws -> [Float]? {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { return nil }

        let sampleRate = 16_000.0
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let perWindow = max(1, Int(sampleRate * window))
        var levels: [Float] = []
        var sumOfSquares: Float = 0
        var count = 0
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            let status = samples.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            for sample in samples {
                sumOfSquares += sample * sample
                count += 1
                if count == perWindow {
                    levels.append(decibels(sumOfSquares, count))
                    sumOfSquares = 0
                    count = 0
                }
            }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
        if count > 0 { levels.append(decibels(sumOfSquares, count)) }
        return levels
    }

    private static func decibels(_ sumOfSquares: Float, _ count: Int) -> Float {
        let rms = (sumOfSquares / Float(count)).squareRoot()
        return rms > 0 ? max(-120, 20 * log10(rms)) : -120
    }
}
