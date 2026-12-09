// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import os
import SPFKAudioBase
import SPFKBase

/// One conversion's reader and writer, handed between the task and AVFoundation's media queue.
///
/// `@unchecked Sendable` as a single-owner handoff: the task configures the objects, AVFoundation's
/// queue alone drives them until the continuation resumes, and the task then finishes writing.
struct AssetWriterContainer: @unchecked Sendable {
    let reader: AVAssetReader
    let writer: AVAssetWriter
    let writerInput: AVAssetWriterInput
    let readerOutput: AVAssetReaderTrackOutput

    init(
        reader: AVAssetReader,
        writer: AVAssetWriter,
        writerInput: AVAssetWriterInput,
        readerOutput: AVAssetReaderTrackOutput
    ) {
        self.reader = reader
        self.writer = writer
        self.writerInput = writerInput
        self.readerOutput = readerOutput
    }

    // Uses `requestMediaDataWhenReady` rather than the macOS 26 async writer APIs
    // (`outputProvider(for:)`, `inputReceiver(for:)`), which crashed ("Must start a session") or
    // hung at `append()` here.
    func start() async throws {
        try await _startLegacy()
    }

    private func _startLegacy() async throws {
        try Task.checkCancellation()

        writer.add(writerInput)
        reader.add(readerOutput)

        if !writer.startWriting() {
            throw writer.error ?? NSError(description: "Failed to start writing")
        }

        writer.startSession(atSourceTime: .zero)

        if !reader.startReading() {
            throw reader.error ?? NSError(description: "Failed to start reading")
        }

        // The block below runs on AVFoundation's queue, outside any task, where `Task.isCancelled`
        // is always false; `isCancelled` is how a cancellation reaches it.
        let state = OSAllocatedUnfairLock(initialState: WriteState())

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let queue = DispatchQueue(label: "com.spongefork.AudioFormatConverter")

                writerInput.requestMediaDataWhenReady(
                    on: queue,
                    using: {
                        while writerInput.isReadyForMoreMediaData {
                            if state.withLock({ $0.isCancelled }) {
                                writerInput.markAsFinished()
                                reader.cancelReading()
                                writer.cancelWriting()

                                if state.withLock({ $0.tryResume() }) {
                                    continuation.resume(throwing: CancellationError())
                                }

                                return
                            }

                            guard reader.status == .reading,
                                let buffer = readerOutput.copyNextSampleBuffer()
                            else {
                                writerInput.markAsFinished()

                                if state.withLock({ $0.tryResume() }) {
                                    if reader.status != .completed {
                                        writer.cancelWriting()
                                        continuation.resume(
                                            throwing: reader.error ?? NSError(description: "Conversion failed with error"))
                                    } else if state.withLock({ $0.appendedFrames }) == 0 {
                                        // The encoder still writes its priming, so an empty source would otherwise come
                                        // out as a short silent file.
                                        writer.cancelWriting()
                                        continuation.resume(throwing: NSError(description: "No audio could be read from the input file"))
                                    } else {
                                        continuation.resume()
                                    }
                                }

                                break
                            }

                            // A rejected buffer leaves the reader completing normally, so nothing
                            // below reports it.
                            let frames = CMSampleBufferGetNumSamples(buffer)
                            state.withLock { $0.appendedFrames += frames }

                            if !writerInput.append(buffer) {
                                let error = writer.error ?? NSError(description: "The writer rejected a sample buffer")

                                writerInput.markAsFinished()
                                reader.cancelReading()
                                writer.cancelWriting()

                                if state.withLock({ $0.tryResume() }) {
                                    continuation.resume(throwing: error)
                                }

                                return
                            }
                        }
                    }
                )
            }
        } onCancel: {
            state.withLock { $0.isCancelled = true }
        }

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw writer.error ?? NSError(description: "Writing \(writer.outputURL.lastPathComponent) failed")
        }
    }
}

/// What the writer block and the cancellation handler share.
private struct WriteState: Sendable {
    /// Raised by the cancellation handler, read on AVFoundation's queue.
    var isCancelled = false
    /// Frames handed to the writer.
    var appendedFrames = 0
    private var didResume = false

    /// Returns `true` exactly once; subsequent calls return `false`.
    mutating func tryResume() -> Bool {
        guard !didResume else { return false }
        didResume = true
        return true
    }
}
