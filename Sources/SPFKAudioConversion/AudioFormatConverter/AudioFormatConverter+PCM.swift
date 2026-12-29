// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import SPFKAudioBase
import SPFKBase
import SPFKUtils

extension AudioFormatConverter {
    /// Converts the source file to PCM (WAV, AIFF, or CAF) using CoreAudio's `ExtAudioFile` API.
    ///
    /// If the input and output formats are identical, the file is copied instead of re-encoded.
    /// WAV output past 4 GiB becomes RF64; AIFF output has no long form and is refused above 2 GiB.
    ///
    /// Internal: ``start()`` is the supported way in. Reached directly, it fails on every input
    /// ``start()`` handles by demuxing first, and skips conflict handling and metadata copying.
    func convertToPCM() async throws {
        guard let outputFormat = source.options.format else {
            throw NSError(description: "Options can't be nil.")
        }

        let inputURL = source.input
        let outputURL = source.output

        guard outputFormat == .aiff || outputFormat == .wav || outputFormat == .caf,
              let format = outputFormat.audioFileTypeID
        else {
            throw NSError(description: "Output file must be caf, wav or aif but it is \(outputFormat)")
        }

        var inputFile: ExtAudioFileRef?
        var outputFile: ExtAudioFileRef?
        var status: OSStatus = noErr

        func closeFiles() {
            if let inputFile {
                if noErr != ExtAudioFileDispose(inputFile) {
                    Log.error("Error disposing input file at \(inputURL)")
                }
            }

            if let outputFile {
                if noErr != ExtAudioFileDispose(outputFile) {
                    Log.error("Error disposing output file at \(outputURL)")
                }
            }

            inputFile = nil
            outputFile = nil
        }

        // make sure these are closed on any exit to avoid leaking the file objects
        defer {
            closeFiles()
        }

        if noErr != ExtAudioFileOpenURL(inputURL as CFURL, &inputFile) {
            throw NSError(description: "Unable to open the input file.")
        }

        guard let strongInputFile = inputFile else {
            throw NSError(description: "Unable to open the input file.")
        }

        var inputDescription = AudioStreamBasicDescription()
        var inputDescriptionSize = UInt32(MemoryLayout.stride(ofValue: inputDescription))

        if noErr
            != ExtAudioFileGetProperty(
                strongInputFile,
                kExtAudioFileProperty_FileDataFormat,
                &inputDescriptionSize,
                &inputDescription
            )
        {
            throw NSError(description: "Unable to get the input file data format.")
        }

        var outputDescription = AudioFormatConverter.createOutputDescription(
            options: source.options,
            outputFormatID: format,
            inputDescription: inputDescription
        )

        // AIFF states its chunk sizes in a signed 32-bit field and Core Audio has no long-form
        // AIFF to promote to, so this is a real ceiling rather than a courtesy. WAV promotes to
        // RF64 below and CAF is 64-bit throughout, so neither needs a limit.
        //
        // Keyed on the estimated output size: an input size test misses a small file that grows
        // under a sample-rate or bit-depth increase, and refuses a large one that shrinks.
        if format == kAudioFileAIFFType {
            let estimatedBytes = AudioFormatConverter.estimatedOutputBytes(
                file: strongInputFile,
                inputDescription: inputDescription,
                outputDescription: outputDescription
            )

            if estimatedBytes >= ByteCount.gigabyte.rawValue * 2 {
                let size = ByteCount.toString(Int64(estimatedBytes)) ?? "\(estimatedBytes) bytes"

                throw NSError(
                    description:
                    "\(inputURL.lastPathComponent) would be \(size) as AIFF, past the 2 GB limit of the format. Convert it to WAV or CAF instead."
                )
            }
        }

        let inputFileType = AudioFileType(pathExtension: inputURL.pathExtension)

        // A copy carries all of the source's metadata. A CAF that has to leave some out is re-encoded,
        // which is bit-exact at these settings: removing it from a copy would keep another app's loop
        // chunk, and everything in a file CAFFileC refuses to write.
        let mustLeaveMetadataBehind = outputFormat == .caf && source.metadataCopyScheme != .copyAll

        guard
            mustLeaveMetadataBehind
            || inputFileType != outputFormat
            || outputDescription.mSampleRate != inputDescription.mSampleRate
            || outputDescription.mChannelsPerFrame != inputDescription.mChannelsPerFrame
            || outputDescription.mBitsPerChannel != inputDescription.mBitsPerChannel
        else {
            Log.error("No conversion is needed, formats are the same. Copying to", outputURL)

            var frames: Int64 = 0
            var size = UInt32(MemoryLayout<Int64>.size)

            guard noErr == ExtAudioFileGetProperty(strongInputFile, kExtAudioFileProperty_FileLengthFrames, &size, &frames),
                  frames > 0
            else {
                throw NSError(description: "No audio could be read from \(inputURL.lastPathComponent)")
            }

            didFileCopy = true
            try FileManager.default.copyItem(at: inputURL, to: outputURL)
            return
        }

        // Create destination file.
        //
        // RF64 rather than WAVE for `.wav`: Core Audio emits a plain RIFF/WAVE with a 28-byte
        // JUNK placeholder at offset 12 until the data actually crosses 4 GiB, and only then
        // writes RF64 magic and fills that placeholder in as ds64. So short output is unchanged
        // in kind, and output past 4 GiB is a valid file rather than a
        // `kAudioFileDoesNotAllow64BitDataSizeError`. The extension stays `wav` either way, which is why
        // `AudioFileType.audioFileTypeID` is left alone - this is a writer choice, not the
        // container's identity, and `format` above still decides the sample layout.
        let writerFileType = format == kAudioFileWAVEType ? kAudioFileRF64Type : format

        // A layout cannot describe a different channel count.
        let layout = outputDescription.mChannelsPerFrame == inputDescription.mChannelsPerFrame
            ? Self.channelLayoutData(of: strongInputFile)
            : nil

        status = Self.createFile(
            at: outputURL,
            type: writerFileType,
            description: outputDescription,
            layout: layout,
            file: &outputFile
        )

        if status != noErr {
            let message =
                "Unable to create output file at \(outputURL.path) (error: \(status.string) \(status.fourCC))"

            throw NSError(description: message)
        }

        guard let strongOutputFile = outputFile else {
            throw NSError(description: "Output file is nil.")
        }

        // The format must be linear PCM (kAudioFormatLinearPCM).
        // You must set this in order to encode or decode a non-PCM file data format.
        // You may set this on PCM files to specify the data format used in your calls
        // to read/write.
        if noErr
            != ExtAudioFileSetProperty(
                strongInputFile,
                kExtAudioFileProperty_ClientDataFormat,
                inputDescriptionSize,
                &outputDescription
            )
        {
            throw NSError(description: "Unable to set data format on input file.")
        }

        if outputDescription.mChannelsPerFrame < inputDescription.mChannelsPerFrame {
            try Self.enableDownmix(on: strongInputFile, to: outputDescription.mChannelsPerFrame)
        }

        if noErr
            != ExtAudioFileSetProperty(
                strongOutputFile,
                kExtAudioFileProperty_ClientDataFormat,
                inputDescriptionSize,
                &outputDescription
            )
        {
            throw NSError(description: "Unable to set the output file data format.")
        }

        try Task.checkCancellation()

        let bufferByteSize: UInt32 = 32768
        var srcBuffer = [UInt8](repeating: 0, count: Int(bufferByteSize))
        var iteration = 0
        var framesWritten: Int64 = 0

        var error: Error?

        srcBuffer.withUnsafeMutableBytes { srcBufferPtr in
            while true {
                // Counted in iterations rather than frames: how often a frame offset lands on a
                // given multiple depends on the frame size, so the same test fires every 25th
                // read at 16-bit stereo and every 100th at 24-bit.
                iteration += 1

                if iteration % 32 == 0, Task.isCancelled {
                    error = CancellationError()
                    break
                }

                let mBuffer = AudioBuffer(
                    mNumberChannels: outputDescription.mChannelsPerFrame,
                    mDataByteSize: bufferByteSize,
                    mData: srcBufferPtr.baseAddress
                )

                var fillBufList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: mBuffer
                )
                var frameCount: UInt32 = 0

                if outputDescription.mBytesPerFrame > 0 {
                    frameCount = bufferByteSize / outputDescription.mBytesPerFrame
                }

                let readError = ExtAudioFileRead(strongInputFile, &frameCount, &fillBufList)

                if noErr != readError {
                    error = NSError(code: Int(readError), description: "Error reading from the input file.")
                    break
                }

                // EOF
                if frameCount == 0 {
                    break
                }

                let writeError = ExtAudioFileWrite(strongOutputFile, frameCount, &fillBufList)

                if noErr != writeError {
                    error = NSError(code: Int(writeError), description: "Error writing to the output file.")
                    break
                }

                framesWritten += Int64(frameCount)
            }
        }

        // A description Core Audio cannot use reads as an immediate end of file, with no error.
        if error == nil, framesWritten == 0 {
            error = NSError(description: "No audio could be read from \(inputURL.lastPathComponent)")
        }

        if let error {
            // Clean up partial output file on cancellation or error
            if outputURL.exists {
                try? FileManager.default.removeItem(at: outputURL)
            }

            throw error
        }
    }
}

extension AudioFormatConverter {
    /// The channel layout `file` states, or `nil` when it has none.
    ///
    /// Kept as bytes, since a layout's length varies with the channels it describes.
    static func channelLayoutData(of file: ExtAudioFileRef) -> Data? {
        var size: UInt32 = 0

        guard ExtAudioFileGetPropertyInfo(file, kExtAudioFileProperty_FileChannelLayout, &size, nil) == noErr,
              size > 0
        else { return nil }

        // A layout named by its tag is shorter than `AudioChannelLayout`, which has room for one description.
        var data = Data(count: max(Int(size), MemoryLayout<AudioChannelLayout>.size))

        let status = data.withUnsafeMutableBytes { bytes in
            bytes.baseAddress.map {
                ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileChannelLayout, &size, $0)
            }
        }

        return status == noErr ? data : nil
    }

    /// Creates `file` at `url`, replacing any file already there.
    ///
    /// - Parameter layout: The bytes of an `AudioChannelLayout`, as ``channelLayoutData(of:)`` returns them.
    private static func createFile(
        at url: URL,
        type: AudioFileTypeID,
        description: AudioStreamBasicDescription,
        layout: Data?,
        file: inout ExtAudioFileRef?
    ) -> OSStatus {
        var description = description
        let flags = AudioFileFlags.eraseFile.rawValue

        guard let layout else {
            return ExtAudioFileCreateWithURL(url as CFURL, type, &description, nil, flags, &file)
        }

        return layout.withUnsafeBytes {
            let layout = $0.baseAddress?.assumingMemoryBound(to: AudioChannelLayout.self)
            return ExtAudioFileCreateWithURL(url as CFURL, type, &description, layout, flags, &file)
        }
    }

    /// Estimates the size in bytes of the PCM the conversion will write.
    ///
    /// Frame count is scaled by the sample-rate ratio, so a resample is accounted for. Returns 0
    /// when the input's length or sample rate cannot be read, which leaves any size limit unenforced
    /// rather than failing a conversion on a number that could not be established.
    static func estimatedOutputBytes(
        file: ExtAudioFileRef,
        inputDescription: AudioStreamBasicDescription,
        outputDescription: AudioStreamBasicDescription
    ) -> UInt64 {
        var frames: Int64 = 0
        var size = UInt32(MemoryLayout<Int64>.size)

        guard noErr
            == ExtAudioFileGetProperty(file, kExtAudioFileProperty_FileLengthFrames, &size, &frames),
            frames > 0,
            inputDescription.mSampleRate > 0,
            outputDescription.mBytesPerFrame > 0
        else {
            return 0
        }

        let ratio = outputDescription.mSampleRate > 0
            ? outputDescription.mSampleRate / inputDescription.mSampleRate
            : 1

        return UInt64(Double(frames) * ratio * Double(outputDescription.mBytesPerFrame))
    }

    /// Builds a linear PCM `AudioStreamBasicDescription` from the given options and input description.
    ///
    /// Options values override the input description; `nil` options adopt the input's values.
    /// The ``AudioFormatConverterOptions/bitDepthRule`` is applied here.
    public static func createOutputDescription(
        options: AudioFormatConverterOptions,
        outputFormatID: AudioFormatID,
        inputDescription: AudioStreamBasicDescription
    ) -> AudioStreamBasicDescription {
        let mFormatID: AudioFormatID = kAudioFormatLinearPCM

        let mSampleRate = options.sampleRate ?? inputDescription.mSampleRate
        let mChannelsPerFrame = options.channels ?? inputDescription.mChannelsPerFrame
        // Rounded up to whole bytes, so a 20-bit lossless source is written as 24.
        let sourceBits = inputDescription.sourceBitsPerChannel.map { UInt32(($0 + 7) / 8 * 8) }
        var mBitsPerChannel = options.bitsPerChannel ?? sourceBits ?? 0

        // For example: don't allow upsampling to 24bit if the src is 16. A source with no depth of
        // its own, such as AAC, sets no ceiling.
        if options.bitDepthRule == .lessThanOrEqual, let sourceBits, mBitsPerChannel > sourceBits {
            mBitsPerChannel = sourceBits
        }

        var mBytesPerFrame = mBitsPerChannel * mChannelsPerFrame / 8
        var mBytesPerPacket = mBytesPerFrame

        if mBitsPerChannel == 0 {
            mBitsPerChannel = 16
            mBytesPerPacket = 2 * mChannelsPerFrame
            mBytesPerFrame = 2 * mChannelsPerFrame
        }

        var mFormatFlags: AudioFormatFlags = kLinearPCMFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger
        if outputFormatID == kAudioFileAIFFType {
            mFormatFlags = mFormatFlags | kLinearPCMFormatFlagIsBigEndian
        }

        if outputFormatID == kAudioFileWAVEType, mBitsPerChannel == 8 {
            // if is 8 BIT PER CHANNEL, remove kAudioFormatFlagIsSignedInteger
            mFormatFlags &= ~kAudioFormatFlagIsSignedInteger
        }

        return AudioStreamBasicDescription(
            mSampleRate: mSampleRate,
            mFormatID: mFormatID,
            mFormatFlags: mFormatFlags,
            mBytesPerPacket: mBytesPerPacket,
            mFramesPerPacket: 1,
            mBytesPerFrame: mBytesPerFrame,
            mChannelsPerFrame: mChannelsPerFrame,
            mBitsPerChannel: mBitsPerChannel,
            mReserved: 0
        )
    }
}
