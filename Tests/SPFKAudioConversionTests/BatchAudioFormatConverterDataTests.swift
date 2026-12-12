// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

import Foundation
import SPFKAudioBase
import Testing

@testable import SPFKAudioConversion

@Suite(.tags(.file))
struct BatchAudioFormatConverterDataTests {
    private func makeSources(count: Int) -> [AudioFormatConverterSource] {
        (0 ..< count).map { i in
            AudioFormatConverterSource(
                input: URL(fileURLWithPath: "/input_\(i).wav"),
                output: URL(fileURLWithPath: "/output_\(i).m4a"),
                options: AudioFormatConverterOptions(format: .m4a)
            )
        }
    }

    // MARK: - update(sources:)

    @Test func updateSetsSources() async {
        let data = BatchAudioFormatConverterData()
        let sources = makeSources(count: 5)
        data.update(sources: sources)

        let count = data.count
        let batchSize = data.batchSize
        let completed = data.completed

        #expect(count == 5)
        #expect(batchSize == 5)
        #expect(completed == 0)
    }

    @Test func updateResetsCompletedCount() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 3))
        data.increment()
        data.increment()

        // Reset
        data.update(sources: makeSources(count: 2))

        let completed = data.completed
        #expect(completed == 0)
    }

    // MARK: - batchSize clamping

    @Test func batchSizeClampedTo8() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 20))

        let batchSize = data.batchSize
        #expect(batchSize == 8)
    }

    @Test func batchSizeMatchesCountWhenSmall() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 3))

        let batchSize = data.batchSize
        #expect(batchSize == 3)
    }

    @Test func batchSizeIsZeroForEmptySources() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: [])

        let batchSize = data.batchSize
        #expect(batchSize == 0)
    }

    // MARK: - increment and percent

    @Test func incrementAdvancesCompletedCount() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 4))

        data.increment()
        let completed = data.completed
        #expect(completed == 1)
    }

    @Test func percentTracksProgress() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 4))

        data.increment()
        data.increment()

        let percent = data.percent
        #expect(percent == 0.5)
    }

    @Test func percentIsOneWhenAllComplete() async {
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: 2))

        data.increment()
        data.increment()

        let percent = data.percent
        #expect(percent == 1.0)
    }

    @Test func concurrentIncrementsReturnEveryFractionOnce() async {
        let count = 50
        let data = BatchAudioFormatConverterData()
        data.update(sources: makeSources(count: count))

        let fractions = await withTaskGroup(of: Double.self) { group in
            for _ in 0 ..< count {
                group.addTask { data.increment() }
            }
            return await group.reduce(into: [Double]()) { $0.append($1) }
        }

        #expect(fractions.sorted() == (1 ... count).map { Double($0) / Double(count) })
        #expect(data.completed == count)
    }

    @Test func percentIsZeroForEmptyData() async {
        let data = BatchAudioFormatConverterData()
        let percent = data.percent
        #expect(percent == 0)
    }
}
