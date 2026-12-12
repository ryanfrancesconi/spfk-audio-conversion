// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import Foundation
import SPFKBase
import SPFKUtils
import Synchronization

/// Mutable state for a ``BatchAudioFormatConverter``, tracking sources and progress. Synchronized
/// by a lock.
public final class BatchAudioFormatConverterData: Sendable {
    private struct State {
        var sources: [AudioFormatConverterSource] = []
        var batchSize: Int = 0
        var completed: Int = 0

        var percent: UnitInterval {
            guard sources.count > 0 else { return 0 }

            return completed.double / sources.count.double
        }
    }

    private let state = Mutex(State())

    /// The conversion sources queued for processing.
    public var sources: [AudioFormatConverterSource] {
        state.withLock { $0.sources }
    }

    /// Total number of sources in this batch.
    public var count: Int {
        state.withLock { $0.sources.count }
    }

    /// Maximum number of concurrent conversions (capped at `count`, default 8).
    public var batchSize: Int {
        state.withLock { $0.batchSize }
    }

    /// Number of conversions completed so far.
    public var completed: Int {
        state.withLock { $0.completed }
    }

    /// Fraction of conversions completed (0.0-1.0).
    public var percent: UnitInterval {
        state.withLock { $0.percent }
    }

    /// Creates empty batch data.
    public init() {}

    /// Creates batch data pre-loaded with sources.
    public init(sources: [AudioFormatConverterSource]) {
        update(sources: sources)
    }

    /// Replaces the source list and resets progress.
    public func update(sources: [AudioFormatConverterSource]) {
        state.withLock { state in
            state.sources = sources
            state.completed = 0
            state.batchSize = BatchWorkKind.blocking.width.clamped(to: 0 ... sources.count)
        }
    }

    /// Advances the completed count by one, returning the fraction it reached.
    @discardableResult
    public func increment() -> UnitInterval {
        state.withLock { state in
            state.completed += 1
            return state.percent
        }
    }
}
