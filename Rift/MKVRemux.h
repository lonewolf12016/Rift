#ifndef RIFT_MKV_REMUX_H
#define RIFT_MKV_REMUX_H
#include <stdint.h>

typedef int32_t (*RiftRemuxRead)(void *context, uint8_t *buffer, int32_t capacity);
typedef int64_t (*RiftRemuxSeek)(void *context, int64_t offset, int32_t whence);
typedef int32_t (*RiftRemuxContinue)(void *context, double seconds);
typedef void (*RiftRemuxAudioInfo)(void *context, int32_t channels);
typedef void (*RiftRemuxTimeline)(void *context, double start, double duration);
typedef void (*RiftRemuxSubtitle)(void *context, double start, double end, const uint8_t *data, int32_t size,
                                 int32_t x, int32_t y, int32_t width, int32_t height,
                                 int32_t canvasWidth, int32_t canvasHeight);

int32_t riftRemuxMKV(const char *playlist, void *context, int32_t audioIndex, int32_t expectedChannels,
                    int32_t decodeAudio, int32_t copyFLAC, int32_t transcodeVideo, int32_t subtitleIndex,
                    int32_t subtitleFormat, double startSeconds, RiftRemuxRead read, RiftRemuxSeek seek,
                    RiftRemuxContinue keepGoing, RiftRemuxAudioInfo audioInfo, RiftRemuxTimeline timeline,
                    RiftRemuxSubtitle subtitle);

enum RiftBlurayError {
    RiftBlurayUnreadable = -12001,
    RiftBlurayProtected = -12002,
    RiftBlurayNoMainTitle = -12003,
    RiftBlurayChangingTracks = -12004,
    RiftBlurayUnsupportedTracks = -12005,
    RiftBlurayMenuUnavailable = -12006
};

typedef int32_t (*RiftBlurayTitleInfo)(void *context, uint32_t playlist, double duration,
                                       uint32_t clips, int32_t mainTitle, int32_t hasMenu);
typedef void (*RiftBlurayChapterInfo)(void *context, uint32_t playlist, uint32_t number, double start);
typedef void (*RiftBlurayDiscMetadata)(void *context, void *disc, const char *volume, const uint8_t *discID,
                                      int32_t bdj, const uint8_t *xml, int32_t xmlSize);
// The caller owns the returned buffer and frees it with free().
int32_t riftReadBlurayMetadataImage(void *disc, const char *name, uint8_t **image);

int32_t riftInspectBluray(void *context, RiftRemuxRead read, RiftRemuxSeek seek,
                         RiftBlurayTitleInfo titleInfo, RiftBlurayChapterInfo chapterInfo,
                         RiftBlurayDiscMetadata metadata);

int32_t riftRemuxBluray(const char *playlist, void *context, int32_t discPlaylist, int32_t menuBackground,
                       const char *audioLanguage,
                       const char *alternateLanguage, double startSeconds,
                       RiftRemuxRead read, RiftRemuxSeek seek, RiftRemuxContinue keepGoing,
                       RiftRemuxAudioInfo audioInfo, RiftRemuxTimeline timeline);

typedef void (*RiftBlurayMenuImage)(void *context, const uint8_t *rgba, uint32_t width, uint32_t height);
typedef void (*RiftBlurayMenuPlaylist)(void *context, int32_t playlist, double start, int32_t selected);
typedef int32_t (*RiftBlurayMenuInput)(void *context, double position, int32_t still, int32_t *x, int32_t *y);

int32_t riftRunBlurayMenu(void *context, RiftRemuxRead read, RiftRemuxSeek seek,
                          RiftBlurayMenuImage image, RiftBlurayMenuPlaylist playlist,
                          RiftBlurayMenuInput input);

typedef int32_t (*RiftSampleVideoFormat)(void *context, const uint8_t *config, int32_t size,
                                        int32_t width, int32_t height, int32_t primaries,
                                        int32_t transfer, int32_t matrix, int32_t fullRange, double frameRate);
typedef int32_t (*RiftSampleVideo)(void *context, const uint8_t *data, int32_t size,
                                  double pts, double dts, double duration, int32_t key);
typedef int32_t (*RiftSamplePCM)(void *context, const float *data, int32_t frames,
                                int32_t rate, int32_t channels, uint64_t layout, double pts);

int32_t riftReadSamples(void *context, int32_t audioIndex, int32_t expectedChannels, double start,
                        RiftRemuxRead read, RiftRemuxSeek seek, RiftRemuxTimeline timeline,
                        RiftSampleVideoFormat videoFormat, RiftSampleVideo video, RiftSamplePCM pcm);

int32_t riftReadThemeAudio(const char *path, double start, double length, void *context,
                           RiftRemuxContinue keepGoing, RiftRemuxTimeline timeline, RiftSamplePCM emit);
#endif
