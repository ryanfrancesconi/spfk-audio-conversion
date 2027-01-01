// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKVideo

public enum AVAssetReaderPCMSourceError: LocalizedError {
    case noAudioTrack(URL)
    case unreadable(URL)

    public var errorDescription: String? {
        switch self {
        case let .noAudioTrack(url):
            "\(url.lastPathComponent) has no audio track"
        case let .unreadable(url):
            "\(url.lastPathComponent) could not be opened for reading"
        }
    }
}

/// Decodes **one named audio track** of an AVFoundation-readable file to PCM.
///
/// Exists because `AVAudioFile` cannot name a track: its initializers take a URL and nothing else,
/// and ExtAudioFile underneath offers no selection either - so the ordinary decode path always gets
/// whichever track the container lists first. A commentary or a dub is unreachable through it.
/// `AVAssetReader` can be pointed at a specific `AVAssetTrack`, which is the whole reason this type
/// exists alongside the simpler one.
///
/// The Matroska counterpart is `MatroskaAudioDecoder`, which answers the same protocols for a
/// container AVFoundation will not open at all. Between them every container this app reads can have
/// any of its audio tracks scanned or played.
///
/// `@unchecked Sendable` on the same terms as the Matroska decoder: this holds a position in a file,
/// so **one consumer may drive it and no more**. The conformance exists so a player can hand it to a
/// feed `Task`, and states that invariant rather than claiming thread safety.
public final class AVAssetReaderPCMSource: @unchecked Sendable {
    public let url: URL

    /// The track being decoded.
    public let track: AVAssetTrack

    /// Deinterleaved 32-bit float at the track's own rate - what the waveform scan and the audio
    /// engine both consume.
    public let processingFormat: AVAudioFormat

    private let asset: AVURLAsset

    /// Rebuilt on every seek: `AVAssetReader` cannot be repositioned, only re-created with a new
    /// `timeRange`. That is the same shape `MatroskaAudioDecoder` uses for an index-less file.
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?

    /// Decoder output not yet handed to a caller, and how far into it we have got. A reader emits
    /// whatever a sample buffer held; callers ask for an exact frame count.
    private var pending: AVAudioPCMBuffer?
    private var pendingOffset: AVAudioFrameCount = 0

    private var reachedEnd = false

    /// Where the next read starts, in frames of ``processingFormat``.
    public private(set) var framePosition: AVAudioFramePosition = 0

    private let frameCount: AVAudioFramePosition

    /// Where every reader's `timeRange` ends. Without an end `AVAssetReader` can finish without the
    /// last partial packet, and some files hold more than they declare, so this is past the declared end.
    private let readingEnd: CMTime

    /// Whether reads stop at ``totalFrameCount``, as `AVAudioFile`'s do.
    private let endsAtDeclaredLength: Bool

    /// How each read and seek is admitted: both block their thread inside `copyNextSampleBuffer`.
    private let admission: BlockingCallAdmission

    /// Opens `url` and prepares to decode one of its audio tracks.
    ///
    /// - Parameters:
    ///   - audioTrack: which track, or `nil` for the first. An identifier the file does not
    ///     carry falls back to the first rather than throwing - a selection can outlive the file it
    ///     was made against.
    ///   - endsAtDeclaredLength: stops at the length the track declares. An AAC movie holds about
    ///     2,100 frames of encoder padding after it, heard as a gap when looped.
    ///   - admission: `.ownThread` for a source a player feeds from, where queueing for a slot is
    ///     an audible dropout.
    public init(
        url: URL,
        audioTrack: AudioTrackDescription.ID? = nil,
        endsAtDeclaredLength: Bool = false,
        admission: BlockingCallAdmission = .limited
    ) async throws {
        self.url = url
        self.endsAtDeclaredLength = endsAtDeclaredLength
        self.admission = admission

        let asset = AVURLAsset(url: url)
        self.asset = asset

        let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []

        let requested = audioTrack.flatMap { id in
            tracks.first { AudioTrackDescription.ID(persistentTrackID: $0.trackID) == id }
        }

        guard let track = requested ?? tracks.first else {
            throw AVAssetReaderPCMSourceError.noAudioTrack(url)
        }

        self.track = track

        // The rate and channel count the track decodes to, so nothing is resampled on the way to a
        // waveform. HE-AAC states half its decoded rate, and its second version one channel of two.
        let descriptions = (try? await track.load(.formatDescriptions)) ?? []

        guard
            let description = descriptions.first,
            let trackFormat = await AudioTrackReader.format(of: track),
            let streamDescription = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
            let processingFormat = Self.processingFormat(
                trackFormat: trackFormat,
                // The stated layout labels the stated channels only.
                channelLayout: streamDescription.mChannelsPerFrame == trackFormat.channelCount
                    ? CMAudioFormatDescriptionGetChannelLayout(description, sizeOut: nil)
                    : nil
            )
        else {
            throw AVAssetReaderPCMSourceError.unreadable(url)
        }

        self.processingFormat = processingFormat

        let timeRange = (try? await track.load(.timeRange)) ?? .zero
        let seconds = CMTimeGetSeconds(timeRange.duration)

        if seconds.isFinite, seconds > 0 {
            frameCount = trackFormat.frameCount
            readingEnd = timeRange.end + CMTime(value: 1, timescale: 1)
        } else {
            frameCount = 0
            readingEnd = .positiveInfinity
        }

        try startReading(atFrame: 0)
    }

    /// The track's decoded rate, channel count and layout. The reader outputs channels in the track's
    /// order, so its layout labels them.
    private static func processingFormat(
        trackFormat: AudioTrackFormat,
        channelLayout: UnsafePointer<AudioChannelLayout>?
    ) -> AVAudioFormat? {
        AVAudioFormat.pcmProcessingFormat(
            sampleRate: trackFormat.sampleRate,
            channelCount: trackFormat.channelCount,
            layout: channelLayout.map { AVAudioChannelLayout(layout: $0) }
        )
    }

    // MARK: - Reading

    /// Builds a reader positioned at `frame`.
    ///
    /// The output is asked for **interleaved** float, which is what `AVAssetReader` will produce
    /// without a second conversion; the deinterleave into the processing format happens per buffer.
    private func startReading(atFrame frame: AVAudioFramePosition) throws {
        reader?.cancelReading()

        let reader: AVAssetReader

        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw AVAssetReaderPCMSourceError.unreadable(url)
        }

        let start = CMTime(
            value: CMTimeValue(frame),
            timescale: CMTimeScale(processingFormat.sampleRate)
        )
        reader.timeRange = CMTimeRange(start: start, end: readingEnd)

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: processingFormat.sampleRate,
            AVNumberOfChannelsKey: Int(processingFormat.channelCount),
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false

        guard reader.canAdd(output) else {
            throw AVAssetReaderPCMSourceError.unreadable(url)
        }

        reader.add(output)

        guard reader.startReading() else {
            throw AVAssetReaderPCMSourceError.unreadable(url)
        }

        self.reader = reader
        self.output = output

        pending = nil
        pendingOffset = 0
        reachedEnd = false
        framePosition = frame
    }

    /// The next decoded buffer, or `nil` at the end of the track.
    private func nextBuffer() throws -> AVAudioPCMBuffer? {
        guard reachedEnd == false, let reader, let output else { return nil }

        while true {
            guard let sampleBuffer = output.copyNextSampleBuffer() else {
                if reader.status == .failed {
                    throw reader.error ?? AVAssetReaderPCMSourceError.unreadable(url)
                }

                reachedEnd = true
                return nil
            }

            guard let buffer = Self.pcmBuffer(from: sampleBuffer, format: processingFormat),
                  buffer.frameLength > 0
            else {
                // An empty or undescribable buffer is not the end - keep pulling.
                continue
            }

            return buffer
        }
    }

    /// Deinterleaves one sample buffer into the processing format.
    static func pcmBuffer(
        from sampleBuffer: CMSampleBuffer,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)

        guard frameCount > 0,
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer).flatMap(contiguous),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData
        else {
            return nil
        }

        let channelCount = Int(format.channelCount)
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?

        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        ) == noErr,
            let dataPointer,
            totalLength >= frameCount * channelCount * MemoryLayout<Float>.size
        else {
            return nil
        }

        withExtendedLifetime(blockBuffer) {
            dataPointer.withMemoryRebound(to: Float.self, capacity: frameCount * channelCount) { source in
                for channel in 0 ..< channelCount {
                    for frame in 0 ..< frameCount {
                        channelData[channel][frame] = source[frame * channelCount + channel]
                    }
                }
            }
        }

        buffer.frameLength = AVAudioFrameCount(frameCount)

        return buffer
    }

    /// `blockBuffer` itself when its bytes are in one piece, otherwise a copy that is.
    private static func contiguous(_ blockBuffer: CMBlockBuffer) -> CMBlockBuffer? {
        let length = CMBlockBufferGetDataLength(blockBuffer)

        guard CMBlockBufferIsRangeContiguous(blockBuffer, atOffset: 0, length: length) == false else {
            return blockBuffer
        }

        var copy: CMBlockBuffer?

        let status = CMBlockBufferCreateContiguous(
            allocator: nil,
            sourceBuffer: blockBuffer,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &copy
        )

        return status == noErr ? copy : nil
    }

    /// The buffer to read from next, decoding another once the held one is spent.
    private func pendingBuffer() throws -> AVAudioPCMBuffer? {
        if let pending, pendingOffset < pending.frameLength {
            return pending
        }

        pending = try nextBuffer()
        pendingOffset = 0

        return pending
    }

    /// Copies up to `frameCount` frames into `buffer`, buffering whatever the reader over-produced.
    private func consume(
        frameCount: AVAudioFrameCount,
        into destination: AVAudioPCMBuffer
    ) throws -> AVAudioFrameCount {
        guard let destinationData = destination.floatChannelData else { return 0 }

        let channelCount = Int(processingFormat.channelCount)
        var written: AVAudioFrameCount = 0
        var frameCount = frameCount

        if endsAtDeclaredLength, self.frameCount > 0 {
            frameCount = min(frameCount, AVAudioFrameCount(clamping: max(0, self.frameCount - framePosition)))
        }

        while written < frameCount {
            guard let source = try pendingBuffer(), let sourceData = source.floatChannelData else {
                break
            }

            let available = source.frameLength - pendingOffset
            let take = min(available, frameCount - written)

            guard take > 0 else { break }

            for channel in 0 ..< channelCount {
                let from = sourceData[channel] + Int(pendingOffset)
                let to = destinationData[channel] + Int(written)
                to.update(from: from, count: Int(take))
            }

            pendingOffset += take
            written += take
        }

        framePosition += AVAudioFramePosition(written)

        return written
    }
}

// MARK: - SeekablePCMSource

extension AVAssetReaderPCMSource: SeekablePCMSource {
    /// The track's own length. Reported from its time range rather than the asset's, which a longer
    /// sibling video track would overstate.
    public var totalFrameCount: AVAudioFramePosition { frameCount }

    public func readNextChunk(
        into buffer: AVAudioPCMBuffer,
        frameCount: AVAudioFrameCount
    ) async throws -> AVAudioFrameCount {
        buffer.frameLength = 0

        // The caller is suspended for the length of the call, so nothing else touches the buffer.
        nonisolated(unsafe) let destination = buffer

        let written = try await admission.admit {
            try self.consume(frameCount: frameCount, into: destination)
        }

        buffer.frameLength = written

        return written
    }

    /// Repositions by rebuilding the reader, then discarding the difference.
    ///
    /// **Landing exactly is the contract.** The reader is built slightly early and the surplus
    /// decoded and thrown away, as `MatroskaAudioDecoder` does, so the landing does not depend on
    /// where `AVAssetReader.timeRange` starts for a given codec.
    public func seek(toFrame frame: AVAudioFramePosition) async throws {
        try await admission.admit { try self.reposition(toFrame: frame) }
    }

    private func reposition(toFrame frame: AVAudioFramePosition) throws {
        let target = max(0, frame)

        let preroll = AVAudioFramePosition(processingFormat.sampleRate * Self.seekPrerollSeconds)
        var restart = max(0, target - preroll)

        // A range starting after `readingEnd` is refused.
        if frameCount > 0 {
            restart = min(restart, frameCount)
        }

        try startReading(atFrame: restart)

        var remaining = target - restart

        while remaining > 0 {
            guard let source = try pendingBuffer() else { break }

            let available = AVAudioFramePosition(source.frameLength - pendingOffset)
            let skip = min(available, remaining)

            pendingOffset += AVAudioFrameCount(skip)
            remaining -= skip
        }

        framePosition = target
    }

    /// Enough to cover a packet boundary on every codec here, and cheap enough that a scrub does not
    /// notice it.
    private static var seekPrerollSeconds: Double { 0.5 }
}
