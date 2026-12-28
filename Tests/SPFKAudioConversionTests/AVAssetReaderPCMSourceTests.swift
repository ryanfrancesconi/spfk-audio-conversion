// Copyright Ryan Francesconi. All Rights Reserved.

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKTesting
import SPFKVideo
import Testing

@testable import SPFKAudioConversion

/// Decoding a *named* audio track, which `AVAudioFile` cannot do at all.
@Suite(.tags(.file), .serialized)
struct AVAssetReaderPCMSourceTests {
    private var url: URL { TestBundleResources.shared.sample_dualaudio_mov }

    /// The fixture's two tracks are a 440 Hz and an 880 Hz tone, so the dominant frequency says
    /// *which* track was decoded - where two arbitrary tracks would only support "these differ".
    private func dominantFrequency(
        of source: AVAssetReaderPCMSource,
        seconds: Double = 1
    ) async throws -> Double {
        let wanted = AVAudioFrameCount(source.processingFormat.sampleRate * seconds)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: wanted) else {
            return 0
        }

        var samples: [Float] = []

        while samples.count < Int(wanted) {
            let written = try await source.readNextChunk(into: buffer, frameCount: wanted)

            guard written > 0, let data = buffer.floatChannelData else { break }

            samples.append(contentsOf: UnsafeBufferPointer(start: data[0], count: Int(written)))
        }

        guard samples.count > 32 else { return 0 }

        // Zero crossings rather than an FFT: a pure tone crosses twice per cycle, which is exact
        // enough to tell 440 from 880 and needs no transform. A small guard band ignores the noise
        // either side of zero that lossy coding leaves.
        let threshold: Float = 0.05
        var crossings = 0
        var lastSign = 0

        for sample in samples where abs(sample) > threshold {
            let sign = sample > 0 ? 1 : -1

            if lastSign != 0, sign != lastSign {
                crossings += 1
            }

            lastSign = sign
        }

        let duration = Double(samples.count) / source.processingFormat.sampleRate

        return Double(crossings) / 2 / duration
    }

    private func tracks() async -> [AudioTrackDescription] {
        await AudioTrackReader.read(from: url)
    }

    /// **The whole reason this type exists.** `AVAudioFile` has no track parameter, so the ordinary
    /// decode path can only ever reach the first track.
    @Test func decodesTheTrackItWasAskedForRatherThanTheFirst() async throws {
        let tracks = await tracks()

        let english = try #require(tracks.first { $0.language == "eng" })
        let japanese = try #require(tracks.first { $0.language == "jpn" })

        let first = try await AVAssetReaderPCMSource(url: url, audioTrack: english.id)
        let second = try await AVAssetReaderPCMSource(url: url, audioTrack: japanese.id)

        let firstFrequency = try await dominantFrequency(of: first)
        #expect(abs(firstFrequency - 440) < 15)
        let secondFrequency = try await dominantFrequency(of: second)
        #expect(abs(secondFrequency - 880) < 25)
    }

    /// No selection takes the first track, matching every other entry point's default.
    @Test func defaultsToTheFirstTrack() async throws {
        let source = try await AVAssetReaderPCMSource(url: url)

        let sourceFrequency = try await dominantFrequency(of: source)
        #expect(abs(sourceFrequency - 440) < 15)
    }

    /// A selection can outlive the file it was made against; falling back beats throwing, and beats
    /// decoding silence.
    @Test func fallsBackToTheFirstTrackForAnUnknownSelection() async throws {
        let source = try await AVAssetReaderPCMSource(
            url: url,
            audioTrack: AudioTrackDescription.ID(rawValue: 999999)
        )

        let sourceFrequency = try await dominantFrequency(of: source)
        #expect(abs(sourceFrequency - 440) < 15)
    }

    /// The track's own format, not a resample - a waveform drawn at the wrong rate is the wrong
    /// shape.
    @Test func reportsTheTracksOwnFormatAndLength() async throws {
        let source = try await AVAssetReaderPCMSource(url: url)

        #expect(source.processingFormat.sampleRate == 44100)
        #expect(source.processingFormat.channelCount == 1)

        // 2.066s at 44.1kHz. Loose because a container's declared duration and a track's decoded
        // length differ by codec priming.
        #expect(abs(source.totalFrameCount - 91110) < 3000)
    }

    /// `SeekablePCMSource` says landing exactly is the contract, and a caller scrubbing a waveform
    /// cannot compensate for "approximately". Asserted on the samples, since the position is only
    /// what the seek recorded: the audio after the seek is found in a full decode, searched near
    /// the target, and has to sit at it.
    @Test(arguments: [0.5, 1.0, 1.37])
    func seekingLandsExactlyWhereAsked(seconds: Double) async throws {
        let source = try await AVAssetReaderPCMSource(url: url)
        let reference = try await decode(source)
        let target = AVAudioFramePosition(source.processingFormat.sampleRate * seconds)
        try await source.seek(toFrame: target)

        let window = 2048
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: source.processingFormat,
            frameCapacity: AVAudioFrameCount(window)
        ))
        let landed = try await source.readNextChunk(into: buffer, frameCount: AVAudioFrameCount(window))
        #expect(landed == AVAudioFrameCount(window))

        let afterSeek = try Array(UnsafeBufferPointer(start: #require(buffer.floatChannelData)[0], count: window))

        // Within a packet either side; AAC decodes in 1024-frame packets.
        let search = 1024
        let offsets = (-search ... search).filter {
            Int(target) + $0 >= 0 && Int(target) + $0 + window <= reference.count
        }

        let best = try #require(offsets.min { lhs, rhs in
            squaredDifference(afterSeek, reference, at: Int(target) + lhs)
                < squaredDifference(afterSeek, reference, at: Int(target) + rhs)
        })

        #expect(best == 0, "landed \(best) frames from \(target)")
    }

    private func decode(_ source: AVAssetReaderPCMSource) async throws -> [Float] {
        let chunk: AVAudioFrameCount = 4096
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: chunk))
        var samples: [Float] = []

        while try await source.readNextChunk(into: buffer, frameCount: chunk) > 0 {
            let channel = try #require(buffer.floatChannelData)[0]
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        return samples
    }

    private func squaredDifference(_ samples: [Float], _ reference: [Float], at start: Int) -> Float {
        samples.withUnsafeBufferPointer { samples in
            reference.withUnsafeBufferPointer { reference in
                var sum: Float = 0

                for index in 0 ..< samples.count {
                    let difference = samples[index] - reference[start + index]
                    sum += difference * difference
                }

                return sum
            }
        }
    }

    /// And the samples after a seek are still the right track's, so the reposition did not quietly
    /// rebuild against a different one.
    @Test func stillDecodesTheSelectedTrackAfterASeek() async throws {
        let japanese = try #require(await tracks().first { $0.language == "jpn" })

        let source = try await AVAssetReaderPCMSource(url: url, audioTrack: japanese.id)

        try await source.seek(toFrame: AVAudioFramePosition(source.processingFormat.sampleRate * 0.5))

        let sourceFrequency = try await dominantFrequency(of: source, seconds: 0.5)
        #expect(abs(sourceFrequency - 880) < 30)
    }

    /// Reading past the end stops rather than spinning or repeating the tail.
    @Test func reportsExhaustionAtTheEnd() async throws {
        let source = try await AVAssetReaderPCMSource(url: url)

        try await source.seek(toFrame: source.totalFrameCount)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 4096) else {
            return
        }

        var total = 0

        for _ in 0 ..< 8 {
            try await total += Int(source.readNextChunk(into: buffer, frameCount: 4096))
        }

        // Priming can leave a little past the declared length; what matters is that it terminates.
        #expect(total < 44100)
    }

    /// The last packet is only partly used, and `AVAssetReader` can complete without it.
    @Test func readsAPartialLastPacket() async throws {
        let source = try await AVAssetReaderPCMSource(url: TestBundleResources.shared.aac_partial_last_packet_m4a)
        let samples = try await decode(source)

        #expect(samples.count >= Int(source.totalFrameCount))
    }

    /// Repeated because `AVAssetReader` drops the last packet of this track in only some reads.
    @Test func readsToTheEndAfterASeek() async throws {
        let url = TestBundleResources.shared.dualaudio_m4a
        let second = try #require(await AudioTrackReader.read(from: url).last)
        let source = try await AVAssetReaderPCMSource(url: url, audioTrack: second.id)
        let wanted = 3000

        for _ in 0 ..< 40 {
            try await source.seek(toFrame: source.totalFrameCount - AVAudioFramePosition(wanted))
            let samples = try await decode(source)

            #expect(samples.count >= wanted)
        }
    }

    @Test func seekingPastTheEndReadsNothing() async throws {
        let source = try await AVAssetReaderPCMSource(url: url)
        let past = AVAudioFramePosition(source.processingFormat.sampleRate * 10)

        try await source.seek(toFrame: source.totalFrameCount + past)
        let samples = try await decode(source)

        #expect(samples.isEmpty)
    }

    /// A block buffer may hold its bytes in separate pieces, and a pointer to it covers only the first.
    @Test func readsASampleBufferSplitAcrossBlocks() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
        let frameCount = 512
        let interleaved = (0 ..< frameCount * 2).map { Float($0) }
        let sampleBuffer = try splitSampleBuffer(interleaved, frameCount: frameCount)

        let buffer = try #require(AVAssetReaderPCMSource.pcmBuffer(from: sampleBuffer, format: format))
        let channels = try #require(buffer.floatChannelData)
        let left = Array(UnsafeBufferPointer(start: channels[0], count: frameCount))
        let right = Array(UnsafeBufferPointer(start: channels[1], count: frameCount))

        #expect(Int(buffer.frameLength) == frameCount)
        #expect(left == stride(from: 0, to: interleaved.count, by: 2).map { interleaved[$0] })
        #expect(right == stride(from: 1, to: interleaved.count, by: 2).map { interleaved[$0] })
    }

    /// Interleaved stereo at 44.1 kHz, its bytes in two halves with a gap of zeros between them in memory.
    private func splitSampleBuffer(_ samples: [Float], frameCount: Int) throws -> CMSampleBuffer {
        let half = samples.count / 2
        let halfByteCount = half * MemoryLayout<Float>.size
        let spaced = samples[..<half] + [Float](repeating: 0, count: half) + samples[half...]

        var backingBlock: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: halfByteCount * 3,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: halfByteCount * 3,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &backingBlock
        )
        let backing = try #require(backingBlock)

        let replaced = Array(spaced).withUnsafeBytes { bytes in
            bytes.baseAddress.map {
                CMBlockBufferReplaceDataBytes(
                    with: $0,
                    blockBuffer: backing,
                    offsetIntoDestination: 0,
                    dataLength: bytes.count
                )
            }
        }
        try #require(replaced == noErr)

        var emptyBlock: CMBlockBuffer?
        CMBlockBufferCreateEmpty(allocator: nil, capacity: 2, flags: 0, blockBufferOut: &emptyBlock)
        let block = try #require(emptyBlock)

        for offset in [0, halfByteCount * 2] {
            let status = CMBlockBufferAppendBufferReference(
                block,
                targetBBuf: backing,
                offsetToData: offset,
                dataLength: halfByteCount,
                flags: 0
            )
            try #require(status == noErr)
        }

        let interleaved = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44100,
            channels: 2,
            interleaved: true
        ))

        var sampleBuffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil,
            dataBuffer: block,
            formatDescription: interleaved.formatDescription,
            sampleCount: frameCount,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )

        return try #require(sampleBuffer)
    }
}
