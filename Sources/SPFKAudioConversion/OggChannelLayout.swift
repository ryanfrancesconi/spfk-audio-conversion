// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi/spfk-audio-conversion

import CoreAudioTypes

enum OggChannelLayout {
    /// The layout Core Audio gives an Ogg file of `channelCount` channels, for the decoders that pass
    /// Vorbis channel order through and report no channel map. Only 5.1 has been measured; other
    /// counts are `nil`.
    static func tag(channelCount: Int) -> AudioChannelLayoutTag? {
        channelCount == 6 ? kAudioChannelLayoutTag_Ogg_5_1 : nil
    }
}
