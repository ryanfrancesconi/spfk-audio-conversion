// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import SPFKAudioBase
import SPFKBase
import SPFKVideo

/// An `AVAudioFile` read front to back or from a frame, for a file ``TrackPCMSource`` needs no
/// decoder for.
///
/// `@unchecked Sendable` on the terms of every ``SeekablePCMSource``: it holds a position in a
/// file, so one consumer may drive it and no more.
public final class AVAudioFilePCMSource: SeekablePCMSource, @unchecked Sendable {
    private let file: AVAudioFile

    public var processingFormat: AVAudioFormat { file.processingFormat }
    public var totalFrameCount: AVAudioFramePosition { max(0, file.length) }

    /// Counted here, since `AVAudioFile` raises from its own position when it has no converter
    /// for the file's format.
    public private(set) var framePosition: AVAudioFramePosition = 0

    public init(url: URL) throws {
        var file: AVAudioFile?

        do {
            try ExceptionTrap.withThrowing { file = try AVAudioFile(forReading: url) }
        } catch {
            throw AudioFileReadError.openFailed(url, underlying: error)
        }

        guard let file else {
            throw NSError(description: "Unable to open \(url.lastPathComponent)")
        }

        self.file = file
    }

    public func readNextChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> AVAudioFrameCount {
        try file.readUpToLength(into: buffer, frameCount: frameCount)
        framePosition += AVAudioFramePosition(buffer.frameLength)
        return buffer.frameLength
    }

    /// A frame past the end lands on the end, where the next read returns nothing.
    public func seek(toFrame frame: AVAudioFramePosition) throws {
        let target = min(max(0, frame), totalFrameCount)
        let file = file

        try ExceptionTrap.withThrowing { file.framePosition = target }
        framePosition = target
    }
}

extension TrackPCMSource {
    /// A front-to-back reader for `audioTrack` of `url`: its decoder, or the ordinary file read
    /// when it needs none.
    public static func reader(
        for url: URL,
        audioTrack: AudioTrackDescription.ID?,
        admission: BlockingCallAdmission = .limited
    ) async throws -> any SequentialPCMSource {
        if let source = try await source(for: url, audioTrack: audioTrack, admission: admission) {
            return source
        }

        return try AVAudioFilePCMSource(url: url)
    }
}
