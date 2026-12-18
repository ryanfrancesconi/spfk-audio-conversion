// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

import AVFoundation
import Foundation
import SPFKBaseTesting
import os
import SPFKAudioBase
import SPFKBase
import SPFKTesting
import Testing

@testable import SPFKAudioConversion

/// The M4A writer suspends until AVFoundation's media callback resumes it, so every way out
/// has to be shown to arrive. Each conversion is bounded, so a hang fails by name.
@Suite(.tags(.file, .slow))
class AssetWriterWaitTests: BinTestCase {
    private struct TimedOut: Error {}

    /// Awaits `task`, failing if it has not finished within `limit`.
    ///
    /// Not a task group: a group cannot return while a child still awaits a task that never ends.
    private func value(of task: Task<Void, Error>, within limit: Duration) async throws -> Result<Void, Error> {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        var timer: Task<Void, Never>?

        let result: Result<Void, Error>? = await withCheckedContinuation { continuation in
            let finish: @Sendable (Result<Void, Error>?) -> Void = { value in
                let isFirst = resumed.withLock { wasResumed in
                    defer { wasResumed = true }
                    return !wasResumed
                }
                if isFirst { continuation.resume(returning: value) }
            }
            Task { finish(await task.result) }
            timer = Task {
                try? await Task.sleep(for: limit)
                finish(nil)
            }
        }
        timer?.cancel()

        guard let result else { throw TimedOut() }
        return result
    }

    private func makeSine(seconds: Int, name: String) throws -> URL {
        let url = bin.appending(component: name, directoryHint: .notDirectory)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48000))
        buffer.frameLength = 48000

        let channels = try #require(buffer.floatChannelData)
        for frame in 0 ..< 48000 {
            let value = Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 48000))
            channels[0][frame] = value
            channels[1][frame] = value
        }

        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        for _ in 0 ..< seconds { try file.write(from: buffer) }
        return url
    }

    @Test func cancellationPartwayAlwaysEndsTheWait() async throws {
        let input = try makeSine(seconds: 20, name: "wait-cancel.wav")

        for iteration in 0 ..< 200 {
            let output = bin.appending(component: "wait-cancel-\(iteration).m4a", directoryHint: .notDirectory)
            let converter = AudioFormatConverter(
                inputURL: input, outputURL: output, options: AudioFormatConverterOptions(format: .m4a)
            )
            let task = Task { try await converter.start() }

            while !output.exists {
                try await Task.sleep(for: .microseconds(200))
            }
            try await Task.sleep(for: .microseconds(Int.random(in: 0 ... 20000)))
            task.cancel()

            do {
                _ = try await value(of: task, within: .seconds(10))
            } catch {
                Issue.record("Cancelled conversion \(iteration) never returned")
                return
            }
            try? output.delete()
        }
    }

    @Test(.tags(.exclusive)) func concurrentConversionsUnderLoadAllFinish() async throws {
        let resources = TestBundleResources.shared
        let inputs = [
            resources.tabla_wav, resources.tabla_aif, resources.tabla_mp3, resources.tabla_flac,
            resources.tabla_ogg, resources.tabla_mka, resources.tabla_pcm_mka, resources.sample_mkv,
        ]

        let stop = OSAllocatedUnfairLockFlag()
        let burners = (0 ..< ProcessInfo.processInfo.activeProcessorCount).map { _ in
            Thread {
                var x = 0.0
                while !stop.value { x += sin(x) }
            }
        }
        burners.forEach { $0.start() }
        defer { stop.set() }

        for round in 0 ..< 10 {
            var tasks: [(String, Task<Void, Error>)] = []
            for copy in 0 ..< 3 {
                for input in inputs {
                    let name = "\(input.lastPathComponent)-\(round)-\(copy).m4a"
                    let output = bin.appending(component: name, directoryHint: .notDirectory)
                    let converter = AudioFormatConverter(
                        inputURL: input, outputURL: output, options: AudioFormatConverterOptions(format: .m4a)
                    )
                    tasks.append((name, Task { try await converter.start() }))
                }
            }
            for (name, task) in tasks {
                do {
                    let result = try await value(of: task, within: .seconds(60))
                    if case let .failure(error) = result {
                        Issue.record("\(name) failed: \(error)")
                    }
                } catch {
                    Issue.record("\(name) never returned")
                    return
                }
            }
        }
    }
}

private final class OSAllocatedUnfairLockFlag: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    var value: Bool { lock.withLock { $0 } }
    func set() { lock.withLock { $0 = true } }
}
