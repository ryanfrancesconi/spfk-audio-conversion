// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import AVFoundation
import Foundation
import os
import SPFKAudioBase
import SPFKBase

/// One conversion's reader and writer, handed between the task and AVFoundation's media queue.
///
/// `@unchecked Sendable` as a single-owner handoff: the task configures the objects, the conversion's
/// queue alone drives them until the continuation resumes, and the task then finishes writing. The
/// readiness observer only reads `isReadyForMoreMediaData`.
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

        let state = OSAllocatedUnfairLock(initialState: WriteState())
        let queue = DispatchQueue(label: "com.spongefork.AudioFormatConverter")
        let pump: @Sendable () -> Void = { pumpMediaData(state: state) }

        // The input can become ready again without invoking its block, so readiness and
        // cancellation also re-enter it, on the same queue.
        let observation = writerInput.observe(\.isReadyForMoreMediaData, options: [.new]) { input, _ in
            if input.isReadyForMoreMediaData, state.withLock({ $0.isIdle }) {
                queue.async(execute: pump)
            }
        }
        defer { observation.invalidate() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                state.withLock { $0.continuation = continuation }
                writerInput.requestMediaDataWhenReady(on: queue, using: pump)
            }
        } onCancel: {
            let isIdle = state.withLock {
                $0.isCancelled = true
                return $0.isIdle
            }
            if isIdle { queue.async(execute: pump) }
        }

        await writer.finishWriting()

        guard writer.status == .completed else {
            throw writer.error ?? NSError(description: "Writing \(writer.outputURL.lastPathComponent) failed")
        }
    }

    /// Appends sample buffers while the input is ready. Runs only on the conversion's queue.
    private func pumpMediaData(state: OSAllocatedUnfairLock<WriteState>) {
        guard state.withLock({ $0.enter() }) else { return }

        while true {
            // `Task.isCancelled` is always false on this queue; `isCancelled` is how a cancellation arrives.
            if state.withLock({ $0.isCancelled }) {
                writerInput.markAsFinished()
                reader.cancelReading()
                writer.cancelWriting()
                finish(.failure(CancellationError()), state: state)
                return
            }

            guard writerInput.isReadyForMoreMediaData else {
                // Readiness or a cancellation landing before `isIdle` is set does not re-enter, so check again.
                let isCancelled = state.withLock {
                    $0.isIdle = true
                    return $0.isCancelled
                }
                guard isCancelled || writerInput.isReadyForMoreMediaData else { return }
                state.withLock { $0.isIdle = false }
                continue
            }

            guard reader.status == .reading, let buffer = readerOutput.copyNextSampleBuffer() else {
                writerInput.markAsFinished()

                if reader.status != .completed {
                    writer.cancelWriting()
                    finish(.failure(reader.error ?? NSError(description: "Conversion failed with error")), state: state)
                } else if state.withLock({ $0.appendedFrames }) == 0 {
                    // The encoder still writes its priming, so an empty source would otherwise come
                    // out as a short silent file.
                    writer.cancelWriting()
                    finish(.failure(NSError(description: "No audio could be read from the input file")), state: state)
                } else {
                    finish(.success(()), state: state)
                }
                return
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
                finish(.failure(error), state: state)
                return
            }
        }
    }

    private func finish(_ result: Result<Void, Error>, state: OSAllocatedUnfairLock<WriteState>) {
        state.withLock { $0.takeContinuation() }?.resume(with: result)
    }
}

/// What the writer's queue, the readiness observer and the cancellation handler share.
private struct WriteState: Sendable {
    var continuation: CheckedContinuation<Void, Error>?
    var isCancelled = false
    /// The block has returned with the input not ready, so nothing is feeding the writer.
    var isIdle = false
    /// Frames handed to the writer.
    var appendedFrames = 0
    private var isFinished = false

    /// Marks the block running; `false` once the conversion has finished.
    mutating func enter() -> Bool {
        guard !isFinished else { return false }
        isIdle = false
        return true
    }

    /// Returns the continuation exactly once.
    mutating func takeContinuation() -> CheckedContinuation<Void, Error>? {
        guard !isFinished else { return nil }
        isFinished = true
        defer { continuation = nil }
        return continuation
    }
}
