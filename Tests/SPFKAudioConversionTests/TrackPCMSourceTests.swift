// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import SPFKVideo
import Testing

@testable import SPFKAudioConversion

@Suite(.tags(.file))
struct TrackPCMSourceTests {
    private let resources = TestBundleResources.shared

    @Test func theFirstTrackNeedsNoDecoder() async throws {
        let url = resources.dualaudio_m4a

        #expect(try await TrackPCMSource.source(for: url, audioTrack: nil) == nil)
        #expect(try await TrackPCMSource.source(for: url, audioTrack: .init(persistentTrackID: 1)) == nil)
    }

    @Test func aTrackTheFileDoesNotCarryNeedsNoDecoder() async throws {
        #expect(try await TrackPCMSource.source(for: resources.dualaudio_m4a, audioTrack: .init(persistentTrackID: 9)) == nil)
    }

    @Test func anotherTrackIsReadThroughTheAssetReader() async throws {
        let source = try await TrackPCMSource.source(for: resources.dualaudio_m4a, audioTrack: .init(persistentTrackID: 2))

        let reader = try #require(source as? AVAssetReaderPCMSource)
        #expect(reader.track.trackID == 2)
    }

    @Test func matroskaIsAlwaysDecoded() async throws {
        let source = try await TrackPCMSource.source(for: resources.dualaudio_mka, audioTrack: nil)

        #expect(source is MatroskaAudioDecoder)
    }

    @Test func theReaderFallsBackToTheFileReadAndReadsItAll() async throws {
        let url = resources.tabla_wav
        let reader = try await TrackPCMSource.reader(for: url, audioTrack: nil)
        #expect(reader is AVAudioFilePCMSource)

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4096))
        var total: AVAudioFramePosition = 0
        while case let read = try await reader.readNextChunk(into: buffer, frameCount: 4096), read > 0 {
            total += AVAudioFramePosition(read)
        }

        #expect(try total == AVAudioFile(forReading: url).length)
    }

    @Test func theFileReadSeeksToAFrame() async throws {
        let url = resources.tabla_wav
        let file = try AVAudioFile(forReading: url)
        let whole = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: whole)
        let expected = try #require(whole.floatChannelData)

        let source = try AVAudioFilePCMSource(url: url)
        let start = file.length / 2
        try source.seek(toFrame: start)
        #expect(source.framePosition == start)

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 1000))
        let read = try source.readNextChunk(into: buffer, frameCount: 1000)
        let got = try #require(buffer.floatChannelData)

        #expect(read == 1000)
        #expect(source.framePosition == start + 1000)
        #expect(Array(UnsafeBufferPointer(start: got[0], count: 1000)) == Array(UnsafeBufferPointer(start: expected[0] + Int(start), count: 1000)))

        try source.seek(toFrame: file.length + 5000)
        #expect(source.framePosition == file.length)
        #expect(try source.readNextChunk(into: buffer, frameCount: 1000) == 0)
    }

    @Test func theReaderUsesTheDecoderForAnotherTrack() async throws {
        let reader = try await TrackPCMSource.reader(for: resources.dualaudio_m4a, audioTrack: .init(persistentTrackID: 2))
        #expect(reader is AVAssetReaderPCMSource)
    }

    /// Opus decodes from a state the packets before a frame build up, so a seek has to run them.
    @Test func anOpusSeekLandsOnItsSample() throws {
        let whole = try SndFilePCMSource(url: resources.sine_opus)
        let frameCount = AVAudioFrameCount(whole.totalFrameCount)
        let expected = try #require(AVAudioPCMBuffer(pcmFormat: whole.processingFormat, frameCapacity: frameCount))
        try #require(whole.readNextChunk(into: expected, frameCount: frameCount) == frameCount)

        let source = try SndFilePCMSource(url: resources.sine_opus)
        let start: AVAudioFramePosition = 8001
        try source.seek(toFrame: start)

        let count = 1000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: AVAudioFrameCount(count)))
        #expect(try source.readNextChunk(into: buffer, frameCount: AVAudioFrameCount(count)) == AVAudioFrameCount(count))
        #expect(source.framePosition == start + AVAudioFramePosition(count))

        let got = try #require(buffer.floatChannelData)[0]
        let want = try #require(expected.floatChannelData)[0] + Int(start)
        let difference = (0 ..< count).map { abs(got[$0] - want[$0]) }.max() ?? .infinity
        #expect(difference < 0.0001)
    }

    @Test func vorbisIsDecodedThroughLibvorbisfileAndOpusThroughLibsndfile() async throws {
        #expect(try await TrackPCMSource.source(for: resources.tabla_ogg, audioTrack: nil) is VorbisPCMSource)
        #expect(try await TrackPCMSource.source(for: resources.sine_opus, audioTrack: nil) is SndFilePCMSource)
    }
}
