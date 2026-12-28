// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKMetadata
import SPFKUtils

/// Divides a single audio file into separate files, one per detected segment.
///
/// Provide a source URL and an array of ``TrimDescription`` values (from ``SegmentDetector``
/// or read back from "In NN" region markers), then call ``divide()`` to render each segment
/// to its own file. Segments render ``BatchWorkKind/render`` at a time.
///
/// Output files are named `{stem}_{index:03d}.{ext}` - e.g. `FX_Hits_001.wav`, `FX_Hits_002.wav`.
///
/// Pass ``markers`` to carry through any cue markers (those without an `endTime`) from the
/// source file. Each cue that falls within a segment's time window is written to that segment's
/// output with its time shifted relative to the segment's start. Region markers (with an `endTime`)
/// are treated as segment boundaries and are never written to output files.
public actor SegmentDivider {
    /// The audio file to divide.
    public let sourceURL: URL

    /// Pre-detected segment boundaries. Each entry produces one output file.
    public let segments: [TrimDescription]

    /// Directory where output files are written. Defaults to the same directory as ``sourceURL``.
    public let outputDirectory: URL

    /// Options controlling per-segment processing and output format.
    public var options: SegmentDividerOptions

    /// Markers from the source file. Cue markers (no `endTime`) that fall within a segment's
    /// time window are written to that segment's output, time-adjusted to be relative to the
    /// segment start. Region markers (with an `endTime`) are skipped.
    public let markers: [AudioMarkerDescription]

    /// - Parameters:
    ///   - sourceURL: The audio file to divide.
    ///   - segments: Detected segments - each becomes one output file.
    ///   - outputDirectory: Where to write output files. Pass `nil` to use the source file's directory.
    ///   - options: Processing and format options.
    ///   - markers: Markers from the source. Cue markers within each segment are written to that
    ///     segment's output with times adjusted relative to the segment start.
    public init(
        sourceURL: URL,
        segments: [TrimDescription],
        outputDirectory: URL? = nil,
        options: SegmentDividerOptions = SegmentDividerOptions(),
        markers: [AudioMarkerDescription] = []
    ) {
        self.sourceURL = sourceURL
        self.segments = segments
        self.outputDirectory = outputDirectory ?? sourceURL.deletingLastPathComponent()
        self.options = options
        self.markers = markers
    }

    /// Divides the source into one file per segment and returns the output URLs in segment order.
    ///
    /// Segments render ``BatchWorkKind/render`` at a time, each taking a ``BatchBudget`` slot. The
    /// returned array is ordered by segment index and has the same length as ``segments``.
    ///
    /// - Throws: If the source cannot be read or any segment fails to render.
    public func divide() async throws -> [URL] {
        guard !segments.isEmpty else { return [] }

        let gains: [Float]
        if options.normalizeEach {
            gains = try await computePeakGains()
        } else {
            gains = [Float](repeating: 1.0, count: segments.count)
        }

        let outputExt = options.outputFormat?.pathExtension ?? sourceURL.pathExtension
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        // Resolve once here; passed to each renderSegment so writeNonSegmentMarkers
        // can stamp cue marker positions without reopening the source per segment.
        let sourceSampleRate: Double? = markers.isEmpty
            ? nil
            : (try? AVAudioFile(forReading: sourceURL))?.processingFormat.sampleRate

        let segments = segments
        let outputURLs = segments.indices.map { makeOutputURL(stem: stem, index: $0 + 1, extension: outputExt) }

        return try await batchMap(segments.indices, kind: .render) { [self] i in
            try await renderSegment(
                segment: segments[i], gain: gains[i], outputURL: outputURLs[i], sourceSampleRate: sourceSampleRate
            )
        }
    }

    // MARK: - Private

    private func makeOutputURL(stem: String, index: Int, extension ext: String) -> URL {
        outputDirectory
            .appendingPathComponent("\(stem)_\(String(format: "%03d", index))")
            .appendingPathExtension(ext)
    }

    private func renderSegment(
        segment: TrimDescription,
        gain: Float,
        outputURL: URL,
        sourceSampleRate: Double?
    ) async throws -> URL {
        let normalize = abs(gain - 1.0) >= 0.001
            ? NormalizeDescription(gain: gain)
            : NormalizeDescription()

        let fade = FadeDescription(
            inTime: options.fadeInTime,
            outTime: options.fadeOutTime
        )

        let edit = AudioEditDescription(trim: segment, normalize: normalize, fade: fade)

        let sourceExt = sourceURL.pathExtension.lowercased()
        let needsConversion = options.outputFormat.map { $0.pathExtension != sourceExt } ?? false

        guard needsConversion else {
            let renderer = AudioEditRenderer(
                sourceURL: sourceURL,
                edit: edit,
                outputURL: outputURL,
                fileConflictScheme: options.fileConflictScheme,
                metadataCopyScheme: .copyTextAndAssets
            )
            let resolvedOutput = try await renderer.render()
            writeNonSegmentMarkers(segment: segment, to: resolvedOutput, sourceSampleRate: sourceSampleRate)
            return resolvedOutput
        }

        // Render to an intermediate WAV, then convert to target format.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("wav")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let renderer = AudioEditRenderer(
            sourceURL: sourceURL,
            edit: edit,
            outputURL: tempURL,
            fileConflictScheme: .overwrite,
            metadataCopyScheme: .copyTextAndAssets
        )
        try await renderer.render()

        var convOptions = options.conversionOptions ?? AudioFormatConverterOptions()
        convOptions.format = options.outputFormat
        convOptions.conflictScheme = options.fileConflictScheme

        let convSource = AudioFormatConverterSource(
            input: tempURL,
            output: outputURL,
            options: convOptions,
            metadataCopyScheme: .copyTextAndAssets
        )
        let converter = AudioFormatConverter(source: convSource)
        try await converter.start()

        let output = await converter.source.output
        writeNonSegmentMarkers(segment: segment, to: output, sourceSampleRate: sourceSampleRate)
        return output
    }

    /// Filters ``markers`` to cue markers (no `endTime`) within `segment`'s time window,
    /// shifts their times relative to the segment start, and writes them to `outputURL`.
    private func writeNonSegmentMarkers(segment: TrimDescription, to outputURL: URL, sourceSampleRate: Double?) {
        guard !markers.isEmpty else { return }
        guard let outputType = AudioFileType(pathExtension: outputURL.pathExtension) else { return }

        let inPoint = segment.inPoint
        let outPoint = segment.outPoint

        let adjusted: [AudioMarkerDescription] = markers.compactMap { desc in
            guard desc.endTime == nil else { return nil }
            guard desc.startTime >= inPoint else { return nil }
            if outPoint > 0, desc.startTime >= outPoint { return nil }

            var copy = desc
            copy.startTime = max(0, desc.startTime - inPoint)
            if copy.sampleRate == nil { copy.sampleRate = sourceSampleRate }
            return copy
        }

        guard adjusted.isNotEmpty else { return }
        AudioFormatConverter.writeMarkers(adjusted, to: outputURL, outputType: outputType)
    }

    /// Reads the source file once and computes the peak-normalizing gain for each segment.
    /// Gains are capped at 10× (~20 dB) to prevent runaway boost on near-silent segments.
    private func computePeakGains() async throws -> [Float] {
        let source = try await TrackPCMSource.reader(for: sourceURL, audioTrack: nil)
        let sampleRate = source.processingFormat.sampleRate
        let totalFrames = source.totalFrameCount

        guard let chunk = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AudioEditRenderer.decodeChunkFrames) else {
            throw NSError(description: "Failed to allocate PCM buffer for \(sourceURL.lastPathComponent)")
        }

        var gains: [Float] = []

        for segment in segments {
            let startFrame = AVAudioFramePosition(segment.inPoint * sampleRate)
            let endFrame: AVAudioFramePosition = segment.outPoint > 0
                ? min(AVAudioFramePosition(segment.outPoint * sampleRate), totalFrames)
                : totalFrames

            var remaining = max(0, endFrame - startFrame)
            var peak: Float = 0

            if remaining > 0 {
                try await source.seek(toFrame: startFrame)
            }

            while remaining > 0 {
                try Task.checkCancellation()

                let wanted = AVAudioFrameCount(min(remaining, AVAudioFramePosition(chunk.frameCapacity)))
                let read = try await source.readNextChunk(into: chunk, frameCount: wanted)
                guard read > 0 else { break }

                peak = try max(peak, chunk.peak().amplitude)
                remaining -= AVAudioFramePosition(read)
            }

            gains.append(peak > 0.001 ? min(1.0 / peak, 10.0) : 1.0)
        }

        return gains
    }
}
