// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKAudioConverterC
import SPFKBase
import SPFKVideo

/// Chooses the decoder for one audio track of a file, when `ExtAudioFile` cannot reach it or
/// seek it exactly.
public enum TrackPCMSource {
    /// A decoder for `audioTrack` of `url`, or `nil` when the ordinary file read already gets it.
    ///
    /// `ExtAudioFile` reads only the first audio track, opens neither Matroska nor MXF, does not
    /// seek Ogg to the exact frame, and keeps a QuickTime movie open after closing it. A selection
    /// naming the first track, or one the file does not carry, is the ordinary read.
    ///
    /// - Parameter admission: how an asset reader's blocking reads are admitted (MXF, QuickTime, a second track).
    public static func source(
        for url: URL,
        audioTrack: AudioTrackDescription.ID?,
        admission: BlockingCallAdmission = .limited
    ) async throws -> (any SeekablePCMSource)? {
        let fileType = AudioFileType(pathExtension: url.pathExtension)

        if fileType == .ogg || fileType == .opus {
            return try oggSource(for: url)
        }

        if fileType?.isMatroska == true {
            return try MatroskaAudioDecoder(url: url, audioTrack: audioTrack)
        }

        if fileType?.isAVAudioFileReadable == false {
            return try await AVAssetReaderPCMSource(url: url, audioTrack: audioTrack, admission: admission)
        }

        // Works around a macOS bug (seen on 27.2): once `AVAudioFile` or `ExtAudioFile` has opened a
        // QuickTime movie, the process keeps it open, up to the last 100, until it quits, and the
        // movie's disk can't be ejected. `AVAssetReader` closes it, and decodes the same samples.
        if await AudioTrackReader.quickTimeFormat(of: url) != nil {
            return try await AVAssetReaderPCMSource(
                url: url, audioTrack: audioTrack, endsAtDeclaredLength: true, admission: admission
            )
        }

        guard let audioTrack,
              await AVURLAsset(url: url).holdsAudioTrackOtherThanTheFirst(audioTrack)
        else { return nil }

        return try await AVAssetReaderPCMSource(url: url, audioTrack: audioTrack, admission: admission)
    }

    /// The decoder is chosen by the codec in the file, since either extension can hold either codec.
    private static func oggSource(for url: URL) throws -> any SeekablePCMSource {
        do {
            return try VorbisPCMSource(url: url)
        } catch VorbisFileReaderError.notVorbis {
            return try SndFilePCMSource(url: url)
        }
    }
}
