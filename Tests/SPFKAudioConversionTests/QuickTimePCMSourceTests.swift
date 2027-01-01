// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Testing

@testable import SPFKAudioConversion

/// Core Audio leaves a QuickTime movie open after closing it, so one is read through the asset
/// reader, which has to decode what `AVAudioFile` did.
@Suite(.tags(.file))
struct QuickTimePCMSourceTests {
    enum Encoding: CaseIterable {
        case aac, highEfficiencyAAC, pcm

        var settings: [String: Any] {
            var settings: [String: Any] = [AVSampleRateKey: 48000.0, AVNumberOfChannelsKey: 2]

            switch self {
            case .aac:
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
            case .highEfficiencyAAC:
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC_HE
                settings[AVEncoderBitRateKey] = 64000
            case .pcm:
                settings[AVFormatIDKey] = kAudioFormatLinearPCM
                settings[AVLinearPCMBitDepthKey] = 24
            }

            return settings
        }

        var pathExtension: String { self == .pcm ? "wav" : "m4a" }
    }

    @Test(arguments: Encoding.allCases)
    func aMovieDecodesAsAVAudioFileReadsItAndIsClosed(encoding: Encoding) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // `AVAudioFile` reads a copy, which it leaves open.
        let movie = try await makeMovie(encoding, in: folder)
        let copy = folder.appendingPathComponent("copy.mov")
        try FileManager.default.copyItem(at: movie, to: copy)
        let file = try AVAudioFilePCMSource(url: copy)
        let expected = try await samples(of: file)
        try #require(expected.count == Int(file.totalFrameCount))

        do {
            let source = try #require(try await TrackPCMSource.source(for: movie, audioTrack: nil))

            #expect(source.processingFormat == file.processingFormat)
            #expect(source.totalFrameCount == file.totalFrameCount)
            #expect(try await samples(of: source) == expected)

            let start = 70001
            try await source.seek(toFrame: AVAudioFramePosition(start))
            let rest = try await samples(of: source)

            #expect(rest.count == expected.count - start)
            #expect(zip(rest, expected[start...]).allSatisfy { abs($0 - $1) < 0.0001 })
        }

        try await waitUntil("the movie is closed") { OpenFileDescriptors.suffixesHeld(for: movie).isEmpty }
    }

    /// The first channel, read to the end.
    private func samples(of source: any SeekablePCMSource) async throws -> [Float] {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 8192))
        var samples: [Float] = []

        while case let read = try await source.readNextChunk(into: buffer, frameCount: 8192), read > 0 {
            let channels = try #require(buffer.floatChannelData)
            samples += UnsafeBufferPointer(start: channels[0], count: Int(read))
        }

        return samples
    }

    /// A rising tone, so that a shifted read cannot match.
    private func makeMovie(_ encoding: Encoding, in folder: URL) async throws -> URL {
        let source = folder.appendingPathComponent("source").appendingPathExtension(encoding.pathExtension)

        do {
            let file = try AVAudioFile(forWriting: source, settings: encoding.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 160_176))
            let channels = try #require(buffer.floatChannelData)
            buffer.frameLength = buffer.frameCapacity

            for frame in 0 ..< Int(buffer.frameLength) {
                let time = Double(frame) / 48000
                let value = Float(0.4 * sin(2 * .pi * (200 + 900 * time) * time))
                channels[0][frame] = value
                channels[1][frame] = value
            }

            try file.write(from: buffer)
        }

        let movie = folder.appendingPathComponent("movie.mov")
        let export = try #require(AVAssetExportSession(
            asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough
        ))
        try await export.export(to: movie, as: .mov)
        return movie
    }
}
