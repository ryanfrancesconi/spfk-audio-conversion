# SPFKAudioConversion

[![Version](https://img.shields.io/github/v/tag/ryanfrancesconi/spfk-audio-conversion)](https://github.com/ryanfrancesconi/spfk-audio-conversion/tags)
[![Swift](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fryanfrancesconi%2Fspfk-audio-conversion%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/ryanfrancesconi/spfk-audio-conversion)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fryanfrancesconi%2Fspfk-audio-conversion%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/ryanfrancesconi/spfk-audio-conversion)

Audio file conversion and edit rendering for macOS.

## Features

- Convert to PCM (WAV, AIFF, CAF), AAC, MP3, FLAC, Ogg Vorbis or Opus, one file at a time or as a
  concurrent batch (`AudioFormatConverter`, `BatchAudioFormatConverter`)
- Copy tags, BEXT, iXML, artwork, markers and Finder tags to the output
- Render a pending `AudioEditDescription` (`AudioEditRenderer`)
- Split a file into its detected segments (`SegmentDivider`)
- Build reversed copies (`ReversedAudioBuilder`)
- Decode Matroska audio to PCM (`MatroskaAudioDecoder`)
- MP3 is encoded with LAME, and FLAC, Vorbis and Opus through libsndfile

## Concurrency

Swift 6 language mode with strict concurrency checking.

- `AudioFormatConverter`, `BatchAudioFormatConverter`, `AudioEditRenderer` and `SegmentDivider`
  are actors. Cancelling the calling task stops the work: decode and encode loops check for it,
  and the `AVAssetWriter` path passes it to the writer's own queue.
- The PCM sources are `@unchecked Sendable` so they can be handed to another task, but each holds a
  file position: one consumer drives a source at a time.
- `AVAssetReaderPCMSource` blocks its thread while decoding, so reads and seeks are admitted through
  `BlockingCallAdmission`; pass `.ownThread` for a source a player feeds from.

## Notes

- Converting with no markers to copy does not remove markers already in the output. Call
  `AudioFormatConverter.removeMarkers(from:outputType:)` when the output should have none.

## About

[Spongefork](https://spongefork.com) is a small software studio in Portland, Oregon. Founded in [1999](https://spongefork.com/history/) by musician and developer [Ryan Francesconi](https://ryanfrancesconi.com/), Spongefork began as a live audio improvisation instrument of the same name. From 2026, it returns as a home for media tools and experiments for anyone curating collections of sound, photos or video. Alongside the apps, Spongefork shares open source components on [GitHub](https://github.com/ryanfrancesconi).
