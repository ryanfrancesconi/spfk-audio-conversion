// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKVideo

/// Chooses the decoder for one audio track of a file, when `ExtAudioFile` cannot reach it.
public enum TrackPCMSource {
    /// A decoder for `audioTrack` of `url`, or `nil` when the ordinary file read already gets it.
    ///
    /// `ExtAudioFile` reads only the first audio track, and opens neither Ogg, Matroska nor MXF. A
    /// selection naming the first track, or one the file does not carry, is the ordinary read.
    ///
    /// - Parameter admission: how an asset reader's blocking reads are admitted (MXF, a second track).
    public static func source(
        for url: URL,
        audioTrack: AudioTrackDescription.ID?,
        admission: BlockingCallAdmission = .limited
    ) async throws -> (any SeekablePCMSource)? {
        let fileType = AudioFileType(pathExtension: url.pathExtension)

        if fileType == .ogg || fileType == .opus {
            return try SndFilePCMSource(url: url)
        }

        if fileType?.isMatroska == true {
            return try MatroskaAudioDecoder(url: url, audioTrack: audioTrack)
        }

        if fileType?.isAVAudioFileReadable == false {
            return try await AVAssetReaderPCMSource(url: url, audioTrack: audioTrack, admission: admission)
        }

        guard let audioTrack,
              await AVURLAsset(url: url).holdsAudioTrackOtherThanTheFirst(audioTrack)
        else { return nil }

        return try await AVAssetReaderPCMSource(url: url, audioTrack: audioTrack, admission: admission)
    }
}
