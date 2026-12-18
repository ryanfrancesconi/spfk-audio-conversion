// swift-tools-version: 6.2
// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

import PackageDescription

let package = Package(
    name: "spfk-audio-conversion",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [
        .library(
            name: "SPFKAudioConversion",
            targets: ["SPFKAudioConversion"]
        ),

        // Timings for the read paths -- see Sources/AudioConversionBench.
        // An executable rather than a test suite because the numbers only mean anything compiled
        // `-O`, and `-configuration Release` cannot run tests that use `@testable`.
        .executable(name: "spfk-audio-conversion-bench", targets: ["AudioConversionBench"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ryanfrancesconi/spfk-base", from: "1.2.2"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-audio-base", from: "1.6.1"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-waveform", from: "1.0.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-matroska", from: "2.0.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-tempo", from: "1.2.5"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-video", from: "2.0.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-metadata", from: "3.0.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-lame", from: "1.0.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-testing", from: "1.1.0"),
        .package(url: "https://github.com/ryanfrancesconi/spfk-utils", from: "1.6.1"),
        .package(url: "https://github.com/sbooth/sndfile-binary-xcframework", from: "0.1.2"),
        .package(url: "https://github.com/sbooth/ogg-binary-xcframework", from: "0.1.3"),
        .package(url: "https://github.com/sbooth/flac-binary-xcframework", from: "0.2.0"),
        .package(url: "https://github.com/sbooth/vorbis-binary-xcframework", from: "0.1.2"),
        .package(url: "https://github.com/sbooth/opus-binary-xcframework", from: "0.2.2"),
        .package(url: "https://github.com/apple/swift-numerics", from: "1.1.1"),
    ],
    targets: [
        .target(
            name: "SPFKAudioConverterC",
            dependencies: [
                .product(name: "sndfile", package: "sndfile-binary-xcframework"),
                .product(name: "ogg", package: "ogg-binary-xcframework"),
                .product(name: "FLAC", package: "flac-binary-xcframework"),
                .product(name: "vorbis", package: "vorbis-binary-xcframework"),
                .product(name: "opus", package: "opus-binary-xcframework"),
                .product(name: "lame", package: "spfk-lame"),
                .product(name: "mpg123", package: "spfk-lame"),
            ],
            path: "Sources/SPFKAudioConverterC",
            publicHeadersPath: "include"
        ),

        .target(
            name: "SPFKAudioConversion",
            dependencies: [
                "SPFKAudioConverterC",
                .product(name: "SPFKBase", package: "spfk-base"),
                .product(name: "SPFKAudioBase", package: "spfk-audio-base"),
                .product(name: "SPFKWaveform", package: "spfk-waveform"),
                .product(name: "SPFKMatroska", package: "spfk-matroska"),
                .product(name: "SPFKTempo", package: "spfk-tempo"),
                .product(name: "SPFKVideo", package: "spfk-video"),
                .product(name: "SPFKMetadata", package: "spfk-metadata"),
                .product(name: "SPFKUtils", package: "spfk-utils"),
            ],
        ),

        .executableTarget(
            name: "AudioConversionBench",
            dependencies: [
                "SPFKAudioConversion",
                .product(name: "SPFKAudioBase", package: "spfk-audio-base"),
                .product(name: "SPFKWaveform", package: "spfk-waveform"),
                .product(name: "SPFKUtils", package: "spfk-utils"),
                .product(name: "SPFKBench", package: "spfk-testing"),
            ],
        ),

        .testTarget(
            name: "SPFKAudioConversionTests",
            dependencies: [
                .targetItem(name: "SPFKAudioConversion", condition: nil),
                .targetItem(name: "SPFKAudioConverterC", condition: nil),
                .product(name: "SPFKBase", package: "spfk-base"),
                .product(name: "SPFKTempo", package: "spfk-tempo"),
                .product(name: "SPFKTesting", package: "spfk-testing"),
                .product(name: "SPFKBaseTesting", package: "spfk-base"),
                .product(name: "Numerics", package: "swift-numerics"),
            ],
        ),
    ],
    cxxLanguageStandard: .cxx20
)
