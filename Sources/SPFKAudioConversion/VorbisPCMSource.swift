// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKAudioConverterC
import SPFKBase

/// Decodes Ogg Vorbis through libvorbisfile, whose seeks land on the frame asked for.
///
/// Opening a file of another codec throws `VorbisFileReaderError.notVorbis`.
///
/// `@unchecked Sendable` on the same terms as `MatroskaAudioDecoder`: it holds a position in a file,
/// so one consumer may drive it and no more.
public final class VorbisPCMSource: @unchecked Sendable {
    public let url: URL

    /// Deinterleaved 32-bit float at the file's own rate.
    public let processingFormat: AVAudioFormat

    private let reader: VorbisFileReader

    public init(url: URL) throws {
        self.url = url
        reader = try VorbisFileReader(path: url.path)

        guard let format = AVAudioFormat.pcmProcessingFormat(
            sampleRate: reader.sampleRate,
            channelCount: AVAudioChannelCount(reader.channelCount),
            layoutTag: OggChannelLayout.tag(channelCount: Int(reader.channelCount))
        ) else {
            throw NSError(description: "\(url.lastPathComponent) has no audio channels")
        }

        processingFormat = format
    }
}

// MARK: - SeekablePCMSource

extension VorbisPCMSource: SeekablePCMSource {
    public var totalFrameCount: AVAudioFramePosition { max(0, reader.frameCount) }

    public var framePosition: AVAudioFramePosition { reader.framePosition }

    public func readNextChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> AVAudioFrameCount {
        guard let channels = buffer.floatChannelData else {
            buffer.frameLength = 0
            return 0
        }

        let read = reader.read(channels, frames: Int64(min(frameCount, buffer.frameCapacity)))

        guard read >= 0 else {
            throw NSError(description: "libvorbisfile failed to decode \(url.lastPathComponent)")
        }

        buffer.frameLength = AVAudioFrameCount(read)
        return AVAudioFrameCount(read)
    }

    /// A frame past the end lands on the end, where the next read returns nothing.
    public func seek(toFrame frame: AVAudioFramePosition) throws {
        guard reader.seek(toFrame: min(max(0, frame), totalFrameCount)) else {
            throw NSError(description: "libvorbisfile could not seek \(url.lastPathComponent) to frame \(frame)")
        }
    }
}
