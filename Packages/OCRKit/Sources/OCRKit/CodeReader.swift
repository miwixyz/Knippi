// Packages/OCRKit/Sources/OCRKit/CodeReader.swift
import CoreGraphics
import Foundation
import Vision

/// Reads QR codes and barcodes from a captured image, locally with Apple Vision (idea from Vorssaint 3.4.5).
/// The content is foreign: Knippi only copies it, never opens a link or runs anything.
public enum CodeReader {
    /// At most this many codes per image, each cut to `maxLength` characters.
    public static let maxCodes = 20
    public static let maxLength = 4096

    /// Payloads of all codes in the image, top to bottom, without duplicates.
    public static func read(image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let observations = (request.results ?? [])
            .sorted { $0.boundingBox.maxY > $1.boundingBox.maxY } // Vision: origin bottom-left
        return clean(observations.compactMap(\.payloadStringValue))
    }

    /// Drops empty and repeated payloads, applies the limits.
    static func clean(_ payloads: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for payload in payloads {
            let trimmed = String(payload.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxLength))
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
            if result.count == maxCodes { break }
        }
        return result
    }

    /// True when a payload looks like a web link: the toast then reminds to check it before opening.
    public static func isLink(_ payload: String) -> Bool {
        guard let scheme = URL(string: payload)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}
