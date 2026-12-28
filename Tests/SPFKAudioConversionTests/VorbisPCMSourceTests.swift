// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Testing

@testable import SPFKAudioConversion

@Suite(.tags(.file))
struct VorbisPCMSourceTests {
    private let resources = TestBundleResources.shared

    /// Up to `count` frames of the first channel from the source's position, in one read.
    private func readOnce(_ source: some SeekablePCMSource, count: Int) async throws -> [Float] {
        let frames = AVAudioFrameCount(count)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: frames))
        let read = try await source.readNextChunk(into: buffer, frameCount: frames)
        let samples = try #require(buffer.floatChannelData)[0]
        return Array(UnsafeBufferPointer(start: samples, count: Int(read)))
    }

    private func readToEnd(_ source: some SeekablePCMSource) async throws -> [Float] {
        var samples: [Float] = []
        while case let chunk = try await readOnce(source, count: 8192), chunk.isNotEmpty {
            samples += chunk
        }
        return samples
    }

    private func largestDifference(_ lhs: some Collection<Float>, _ rhs: some Collection<Float>) -> Float {
        guard lhs.count == rhs.count else { return .infinity }
        return zip(lhs, rhs).map { abs($0 - $1) }.max() ?? .infinity
    }

    /// Frames a libsndfile seek misses on a fresh open.
    @Test(arguments: [202_464, 204_573, 206_682])
    func aSeekLandsOnItsSample(frame: Int) async throws {
        let whole = try await readToEnd(SndFilePCMSource(url: resources.tabla_ogg))

        let source = try VorbisPCMSource(url: resources.tabla_ogg)
        try source.seek(toFrame: AVAudioFramePosition(frame))
        let got = try await readOnce(source, count: 4096)

        #expect(largestDifference(got, whole[frame ..< frame + 4096]) < 0.0001)
    }

    /// A player takes a short read as the end of the file, and libvorbisfile returns a block at a time.
    @Test func aReadMidFileIsFull() async throws {
        let source = try VorbisPCMSource(url: resources.tabla_ogg)
        try source.seek(toFrame: 50000)

        #expect(try await readOnce(source, count: 8192).count == 8192)
        #expect(source.framePosition == 58192)
    }

    // MARK: - Cut files

    /// `tabla.ogg` with the audio before frame 35480 dropped and no packet re-encoded, so its first
    /// page still decodes audio from before the cut.
    private func makeCutFile(in folder: URL) throws -> URL {
        let pages = try OggPackets(contentsOf: resources.tabla_ogg).pages
        var data = Data()

        for (index, page) in (pages[..<2] + pages[4...]).enumerated() {
            data += OggPackets.Page(
                headerType: page.headerType,
                granulePosition: page.granulePosition - (index < 2 ? 0 : 35480),
                serialNumber: page.serialNumber,
                sequenceNumber: UInt32(index),
                lacingValues: page.lacingValues,
                body: page.body
            ).encoded
        }

        let url = folder.appendingPathComponent("cut.ogg")
        try data.write(to: url)
        return url
    }

    @Test func aCutFileStartsAtItsCut() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = try makeCutFile(in: folder)
        let original = try await readToEnd(VorbisPCMSource(url: resources.tabla_ogg))
        let whole = try await readToEnd(VorbisPCMSource(url: url))

        try #require(whole.count == 175_420)
        #expect(try VorbisPCMSource(url: url).totalFrameCount == 175_420)
        #expect(largestDifference(whole[1000...], original[36480...]) < 0.0001)

        for frame in [0, 500, 1000, 5000] {
            let source = try VorbisPCMSource(url: url)
            try source.seek(toFrame: AVAudioFramePosition(frame))
            let got = try await readOnce(source, count: 4096)

            #expect(largestDifference(got, whole[frame ..< frame + 4096]) < 0.0001, "seek to \(frame)")
            #expect(source.framePosition == AVAudioFramePosition(frame + 4096))
        }
    }

    // MARK: - Other contents

    /// Several streams joined end to end can change format partway, so only the first is read.
    @Test func aChainedFileEndsWithItsFirstStream() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("chained.ogg")
        try (Data(contentsOf: resources.tabla_ogg) + Data(contentsOf: resources.surround_vorbis_ogg)).write(to: url)

        let source = try VorbisPCMSource(url: url)
        #expect(source.processingFormat.channelCount == 2)
        #expect(source.totalFrameCount == 210_900)
        #expect(try await readToEnd(source).count == 210_900)
    }

    @Test func opusUnderAnOggNameIsReadThroughLibsndfile() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("opus.ogg")
        try FileManager.default.copyItem(at: resources.sine_opus, to: url)

        #expect(try await TrackPCMSource.source(for: url, audioTrack: nil) is SndFilePCMSource)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}
