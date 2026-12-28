// Copyright Ryan Francesconi. All Rights Reserved. Revision History at https://github.com/ryanfrancesconi

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const VorbisFileReaderErrorDomain;

typedef NS_ERROR_ENUM(VorbisFileReaderErrorDomain, VorbisFileReaderError) {
    /// The file is not Ogg, or its first stream holds another codec.
    VorbisFileReaderErrorNotVorbis = 1,
    VorbisFileReaderErrorCannotOpen,
};

/// Decodes the first stream of an Ogg Vorbis file through libvorbisfile as planar 32-bit float.
///
/// Holds a read position, so one caller may drive an instance at a time.
@interface VorbisFileReader : NSObject

- (nullable instancetype)initWithPath:(NSString *)path error:(NSError **)error;

- (instancetype)init NS_UNAVAILABLE;

@property (nonatomic, readonly) double sampleRate;
@property (nonatomic, readonly) int channelCount;

/// Frames in the first stream, the only one read.
@property (nonatomic, readonly) int64_t frameCount;

/// The frame the next read starts at. Moves past the lost frames when a read crosses damage.
@property (nonatomic, readonly) int64_t framePosition;

/// Reads `frames` frames into `channels`, one buffer per channel. Returns the frames read, fewer
/// only at the end, or -1 on a decode error.
- (int64_t)readFloat:(float *const _Nonnull *_Nonnull)channels frames:(int64_t)frames;

/// Moves the read position to `frame`, from 0 to `frameCount`. Returns NO when libvorbisfile refuses.
- (BOOL)seekToFrame:(int64_t)frame;

@end

NS_ASSUME_NONNULL_END
