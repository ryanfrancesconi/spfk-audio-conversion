// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

import AVFoundation
import SPFKAudioBase
import SPFKBase
import SPFKBaseTesting
import SPFKTesting
import SPFKUtils
import Testing

@testable import SPFKAudioConversion

@Suite(.tags(.file))
class AssetWriterErrorTests: BinTestCase {
    // MARK: - Nil format throws

    @Test func nilFormatThrows() async throws {
        let input = TestBundleResources.shared.tabla_wav
        let output = bin.appending(component: "\(#function).m4a", directoryHint: .notDirectory)

        var options = AudioFormatConverterOptions()
        options.format = nil

        let source = AudioFormatConverterSource(input: input, output: output, options: options)
        let writer = AssetWriter(source: source)

        await #expect(throws: Error.self) {
            try await writer.start()
        }
    }

    // MARK: - Unsupported format throws

    @Test func unsupportedFormatThrows() async throws {
        let input = TestBundleResources.shared.tabla_wav
        let output = bin.appending(component: "\(#function).flac", directoryHint: .notDirectory)

        var options = AudioFormatConverterOptions()
        options.format = .flac // rejected by setter, stays nil

        let source = AudioFormatConverterSource(input: input, output: output, options: options)
        let writer = AssetWriter(source: source)

        await #expect(throws: Error.self) {
            try await writer.start()
        }
    }

    // MARK: - M4A caps sample rate at 48kHz

    @Test func m4aCapsHighSampleRate() async throws {
        let input = TestBundleResources.shared.tabla_wav
        let output = bin.appending(component: "\(#function).m4a", directoryHint: .notDirectory)

        var options = AudioFormatConverterOptions()
        options.format = .m4a
        options.sampleRate = 96000

        let converter = AudioFormatConverter(inputURL: input, outputURL: output, options: options)
        try await converter.start()

        #expect(output.exists)

        let outputFile = try AVAudioFile(forReading: output)
        // M4A should cap at 48kHz
        #expect(outputFile.fileFormat.sampleRate <= 48000)

        // supportedSampleRates offers 88200 and 96000, so a caller can ask for a rate .m4a will
        // not encode. What it got instead has to reach them.
        let adjustments = await converter.source.adjustments
        #expect(adjustments == [.sampleRate(requested: 96000, applied: 48000, format: .m4a)])
    }

    // MARK: - An output format the converter cannot write

    @Test func unwritableOutputFormatNamesItself() async throws {
        let output = bin.appending(component: "\(#function).mkv", directoryHint: .notDirectory)

        let converter = AudioFormatConverter(
            inputURL: TestBundleResources.shared.tabla_wav,
            outputURL: output
        )

        let error = await #expect(throws: Error.self) {
            try await converter.start()
        }

        #expect(error?.localizedDescription.contains("MKV") == true)
    }

    // MARK: - A failed writer is reported

    /// Runs the conversion onto a volume with less free space than the output needs.
    ///
    /// The reader completes normally in this case and `append` keeps returning `true` - only
    /// `finishWriting()` reports the failure, and the file it leaves at the destination is removed.
    @Test func fullDiskConversionThrows() async throws {
        deleteBinOnExit = true

        let image = bin.appending(component: "tiny.dmg", directoryHint: .notDirectory)
        let mount = bin.appending(component: "tiny", directoryHint: .isDirectory)

        try await hdiutil(["create", "-size", "8m", "-fs", "HFS+", "-volname", "tiny", "-quiet", image.path])
        try await hdiutil(["attach", image.path, "-nobrowse", "-quiet", "-mountpoint", mount.path])

        defer { _ = try? await hdiutil(["detach", mount.path, "-force", "-quiet"]) }

        // Leave less headroom than 4.8 seconds of 320 kbps AAC needs, and more than the writer
        // needs to start.
        let available = try mount.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity ?? 0
        let filler = mount.appending(component: "filler", directoryHint: .notDirectory)
        try Data(count: max(0, available - 64 * 1024)).write(to: filler)

        var options = AudioFormatConverterOptions()
        options.format = .m4a
        options.bitRate = 320_000

        let output = mount.appending(component: "out.m4a", directoryHint: .notDirectory)

        let converter = AudioFormatConverter(
            inputURL: TestBundleResources.shared.tabla_wav,
            outputURL: output,
            options: options
        )

        await #expect(throws: Error.self) {
            try await converter.start()
        }

        #expect(!output.exists)
    }

    /// libsndfile and LAME write through their own file handles, so a short write is theirs to
    /// report.
    @Test(arguments: [AudioFileType.flac, .mp3, .ogg])
    func fullDiskDirectConversionThrows(format: AudioFileType) async throws {
        deleteBinOnExit = true

        let image = bin.appending(component: "tiny.dmg", directoryHint: .notDirectory)
        let mount = bin.appending(component: "tiny", directoryHint: .isDirectory)

        try await hdiutil(["create", "-size", "8m", "-fs", "HFS+", "-volname", "tiny", "-quiet", image.path])
        try await hdiutil(["attach", image.path, "-nobrowse", "-quiet", "-mountpoint", mount.path])

        defer { _ = try? await hdiutil(["detach", mount.path, "-force", "-quiet"]) }

        // Each of these encodes tabla.wav to well over 16 KB.
        let available = try mount.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity ?? 0
        let filler = mount.appending(component: "filler", directoryHint: .notDirectory)
        try Data(count: max(0, available - 16 * 1024)).write(to: filler)

        let output = mount.appending(component: "out.\(format.pathExtension)", directoryHint: .notDirectory)

        let converter = AudioFormatConverter(
            inputURL: TestBundleResources.shared.tabla_wav,
            outputURL: output,
            options: AudioFormatConverterOptions(format: format)
        )

        await #expect(throws: Error.self) {
            try await converter.start()
        }

        #expect(!output.exists)
    }

    @discardableResult
    private func hdiutil(_ args: [String]) async throws -> String {
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: args, timeout: .seconds(60))

        guard output.status == 0, output.reason == .exit else {
            throw NSError(description: "hdiutil \(args.first ?? "") failed: \(output.stdout + output.stderr)")
        }

        return output.stdout
    }

    // MARK: - PCM to M4A succeeds

    @Test func pcmToM4ASucceeds() async throws {
        let input = TestBundleResources.shared.tabla_wav
        let output = bin.appending(component: "\(#function).m4a", directoryHint: .notDirectory)

        var options = AudioFormatConverterOptions()
        options.format = .m4a

        let source = AudioFormatConverterSource(input: input, output: output, options: options)
        let writer = AssetWriter(source: source)
        try await writer.start()

        #expect(output.exists)
        let outputFile = try AVAudioFile(forReading: output)
        #expect(outputFile.duration > 0)
    }
}
