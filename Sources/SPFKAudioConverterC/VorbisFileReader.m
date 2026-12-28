// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

#import "VorbisFileReader.h"

#define OV_EXCLUDE_STATIC_CALLBACKS
#import <vorbis/vorbisfile.h>

NSErrorDomain const VorbisFileReaderErrorDomain = @"VorbisFileReader";

static const int maxBlockFrames = 4096;

@implementation VorbisFileReader {
    OggVorbis_File _file;
    BOOL _isOpen;

    /// Frames libvorbisfile decodes ahead of frame 0, in a file cut without re-encoding.
    int64_t _lead;

    /// Frames the first audio page decodes to, `_lead` included.
    int64_t _firstPageFrames;
}

- (nullable instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    self = [super init];
    if (self == nil) {
        return nil;
    }

    int result = ov_fopen(path.fileSystemRepresentation, &_file);

    if (result != 0) {
        if (error != NULL) {
            BOOL isNotVorbis = result == OV_ENOTVORBIS;
            NSString *reason = isNotVorbis ? @"not an Ogg Vorbis file"
                                           : [NSString stringWithFormat:@"error %d", result];
            *error = [NSError errorWithDomain:VorbisFileReaderErrorDomain
                                         code:isNotVorbis ? VorbisFileReaderErrorNotVorbis : VorbisFileReaderErrorCannotOpen
                                     userInfo:@{ NSLocalizedDescriptionKey:
                                                     [NSString stringWithFormat:@"libvorbisfile could not open %@: %@",
                                                      path.lastPathComponent, reason] }];
        }
        return nil;
    }

    _isOpen = YES;

    const vorbis_info *info = ov_info(&_file, 0);
    _sampleRate = info->rate;
    _channelCount = info->channels;
    _frameCount = ov_pcm_total(&_file, 0);

    [self measureLead];

    if (![self seekToFrame:0]) {
        if (error != NULL) {
            *error = [NSError errorWithDomain:VorbisFileReaderErrorDomain
                                         code:VorbisFileReaderErrorCannotOpen
                                     userInfo:@{ NSLocalizedDescriptionKey:
                                                     [NSString stringWithFormat:@"libvorbisfile could not seek %@",
                                                      path.lastPathComponent] }];
        }
        return nil;
    }

    return self;
}

- (void)dealloc {
    if (_isOpen) {
        ov_clear(&_file);
    }
}

/// Decodes until the second audio page is fetched, where `ov_pcm_tell` first agrees with the
/// stream's own positions.
- (void)measureLead {
    int64_t firstPageEnd = -1;
    int64_t position = 0;

    while (YES) {
        float **decoded;
        long read = [self decode:&decoded frames:maxBlockFrames];

        if (read <= 0) {
            break;
        }

        _firstPageFrames += read;
        position = ov_pcm_tell(&_file);

        int64_t raw = ov_raw_tell(&_file);
        if (firstPageEnd < 0) {
            firstPageEnd = raw;
        } else if (raw != firstPageEnd) {
            break;
        }
    }

    _lead = MAX(0, _firstPageFrames - position);
}

/// One block of the first stream, at most `frames` frames, read past any gap. Returns 0 at the
/// stream's end or a negative libvorbisfile error.
- (long)decode:(float ***)decoded frames:(int)frames {
    int stream = 0;
    long read;

    do {
        read = ov_read_float(&_file, decoded, frames, &stream);
    } while (read == OV_HOLE);

    return read > 0 && stream != 0 ? 0 : read;
}

- (int64_t)readFloat:(float *const *)channels frames:(int64_t)frames {
    int64_t filled = 0;

    while (filled < frames && _framePosition < _frameCount) {
        int64_t wanted = MIN(MIN(frames - filled, _frameCount - _framePosition), maxBlockFrames);
        float **decoded;
        long read = [self decode:&decoded frames:(int)wanted];

        if (read < 0) {
            return -1;
        }
        if (read == 0) {
            break;
        }

        for (int channel = 0; channel < _channelCount; channel++) {
            memcpy(channels[channel] + filled, decoded[channel], (size_t)read * sizeof(float));
        }

        filled += read;

        // `ov_pcm_tell` is wrong inside the first page of a cut file.
        BOOL isInFirstPage = _lead > 0 && _framePosition + read < _firstPageFrames;
        _framePosition = isInFirstPage ? _framePosition + read : ov_pcm_tell(&_file);
    }

    return filled;
}

- (BOOL)seekToFrame:(int64_t)frame {
    BOOL decodesFromStart = _lead > 0 && frame < _firstPageFrames;

    if (ov_pcm_seek(&_file, decodesFromStart ? 0 : frame) != 0) {
        return NO;
    }

    int64_t discard = decodesFromStart ? _lead + frame : 0;

    while (discard > 0) {
        float **decoded;
        long read = [self decode:&decoded frames:(int)MIN(discard, maxBlockFrames)];

        if (read <= 0) {
            return NO;
        }
        discard -= read;
    }

    _framePosition = frame;
    return YES;
}

@end
