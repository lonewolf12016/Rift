#include "MKVRemux.h"

#ifdef RIFT_MKV_REMUX
#include <errno.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <TargetConditionals.h>
#include <libbluray/bluray.h>
#include <libbluray/keys.h>
#include <libbluray/overlay.h>
#include <libbluray/filesystem.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavcodec/packet.h>
#include <libavformat/avformat.h>
#include <libavutil/avstring.h>
#include <libavutil/audio_fifo.h>
#include <libavutil/dict.h>
#include <libavutil/intreadwrite.h>
#include <libavutil/mem.h>
#include <libavutil/parseutils.h>
#include <libswresample/swresample.h>

typedef struct {
    AVCodecContext *decoder;
    AVCodecContext *encoder;
    SwrContext *resampler;
    AVAudioFifo *fifo;
    AVFrame *decoded;
    AVPacket *encoded;
    int64_t nextPTS;
} DecodedAudio;

static void closeDecodedAudio(DecodedAudio *audio) {
    avcodec_free_context(&audio->decoder);
    avcodec_free_context(&audio->encoder);
    swr_free(&audio->resampler);
    av_audio_fifo_free(audio->fifo);
    av_frame_free(&audio->decoded);
    av_packet_free(&audio->encoded);
}

static int openAudioDecoder(DecodedAudio *audio, AVStream *stream) {
    const AVCodec *decoder = avcodec_find_decoder(stream->codecpar->codec_id);
    if (!decoder) return AVERROR_DECODER_NOT_FOUND;
    audio->decoder = avcodec_alloc_context3(decoder);
    audio->decoded = av_frame_alloc();
    audio->encoded = av_packet_alloc();
    if (!audio->decoder || !audio->decoded || !audio->encoded) return AVERROR(ENOMEM);
    int result = avcodec_parameters_to_context(audio->decoder, stream->codecpar);
    if (result < 0) return result;
    audio->decoder->pkt_timebase = stream->time_base;
    return avcodec_open2(audio->decoder, decoder, NULL);
}

static int prepareLosslessAudio(DecodedAudio *audio, int expectedChannels, AVRational inputTime, int64_t firstPTS) {
    const AVCodec *encoder = avcodec_find_encoder(AV_CODEC_ID_FLAC);
    if (!encoder) return AVERROR_ENCODER_NOT_FOUND;
    AVFrame *first = audio->decoded;
    int channels = first->ch_layout.nb_channels;
    if (channels < 1 || channels > 8 || (expectedChannels > 0 && channels != expectedChannels) ||
        first->sample_rate < 8000 || first->sample_rate > 192000 || firstPTS == AV_NOPTS_VALUE) return AVERROR_INVALIDDATA;

    audio->encoder = avcodec_alloc_context3(encoder);
    if (!audio->encoder) return AVERROR(ENOMEM);
    AVCodecContext *output = audio->encoder;
    output->sample_fmt = AV_SAMPLE_FMT_S32;
    output->sample_rate = first->sample_rate;
    output->bits_per_raw_sample = 24;
    output->compression_level = 2;
    output->time_base = (AVRational){1, first->sample_rate};
    output->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;
    int result = av_channel_layout_copy(&output->ch_layout, &first->ch_layout);
    if (result < 0) return result;
    result = avcodec_open2(output, encoder, NULL);
    if (result < 0) return result;

    audio->fifo = av_audio_fifo_alloc(output->sample_fmt, channels, output->frame_size);
    if (!audio->fifo) return AVERROR(ENOMEM);
    result = swr_alloc_set_opts2(&audio->resampler, &output->ch_layout, output->sample_fmt, output->sample_rate,
                                 &first->ch_layout, first->format, first->sample_rate, 0, NULL);
    if (result < 0) return result;
    audio->nextPTS = av_rescale_q(firstPTS, inputTime, output->time_base);
    return swr_init(audio->resampler);
}

static int writeAudioPackets(DecodedAudio *audio, AVFormatContext *output, AVFrame *frame) {
    int result = avcodec_send_frame(audio->encoder, frame);
    if (result < 0) return result;
    while ((result = avcodec_receive_packet(audio->encoder, audio->encoded)) >= 0) {
        audio->encoded->stream_index = 1;
        av_packet_rescale_ts(audio->encoded, audio->encoder->time_base, output->streams[1]->time_base);
        if (audio->encoded->size > 0) result = av_interleaved_write_frame(output, audio->encoded);
        av_packet_unref(audio->encoded);
        if (result < 0) return result;
    }
    return result == AVERROR(EAGAIN) || result == AVERROR_EOF ? 0 : result;
}

static int drainAudio(DecodedAudio *audio, AVFormatContext *output, int finishing) {
    int available;
    const int block = audio->encoder->frame_size;
    while ((available = av_audio_fifo_size(audio->fifo)) >= block || (finishing && available > 0)) {
        AVFrame *frame = av_frame_alloc();
        if (!frame) return AVERROR(ENOMEM);
        frame->nb_samples = FFMIN(available, block);
        frame->sample_rate = audio->encoder->sample_rate;
        frame->format = audio->encoder->sample_fmt;
        frame->pts = audio->nextPTS;
        int result = av_channel_layout_copy(&frame->ch_layout, &audio->encoder->ch_layout);
        if (result >= 0) result = av_frame_get_buffer(frame, 0);
        if (result >= 0 && av_audio_fifo_read(audio->fifo, (void **)frame->extended_data, frame->nb_samples) != frame->nb_samples)
            result = AVERROR(EIO);
        if (result >= 0) {
            audio->nextPTS += frame->nb_samples;
            result = writeAudioPackets(audio, output, frame);
        }
        av_frame_free(&frame);
        if (result < 0) return result;
    }
    return finishing ? writeAudioPackets(audio, output, NULL) : 0;
}

static int queueDecodedAudio(DecodedAudio *audio, AVFormatContext *output) {
    AVFrame *decoded = audio->decoded;
    if (av_channel_layout_compare(&decoded->ch_layout, &audio->encoder->ch_layout) != 0 ||
        decoded->sample_rate != audio->encoder->sample_rate) return AVERROR_INVALIDDATA;
    AVFrame *converted = av_frame_alloc();
    if (!converted) return AVERROR(ENOMEM);
    converted->nb_samples = decoded->nb_samples;
    converted->sample_rate = audio->encoder->sample_rate;
    converted->format = audio->encoder->sample_fmt;
    int result = av_channel_layout_copy(&converted->ch_layout, &audio->encoder->ch_layout);
    if (result >= 0) result = av_frame_get_buffer(converted, 0);
    if (result >= 0) {
        result = swr_convert(audio->resampler, converted->extended_data, converted->nb_samples,
                             (const uint8_t **)decoded->extended_data, decoded->nb_samples);
    }
    if (result > 0 && av_audio_fifo_write(audio->fifo, (void **)converted->extended_data, result) != result)
        result = AVERROR(ENOMEM);
    av_frame_free(&converted);
    av_frame_unref(decoded);
    return result < 0 ? result : drainAudio(audio, output, 0);
}

static int decodeAudioPacket(DecodedAudio *audio, AVFormatContext *output, AVPacket *packet) {
    int result = avcodec_send_packet(audio->decoder, packet);
    if (result < 0) return result;
    while ((result = avcodec_receive_frame(audio->decoder, audio->decoded)) >= 0) {
        result = queueDecodedAudio(audio, output);
        if (result < 0) return result;
    }
    return result == AVERROR(EAGAIN) || result == AVERROR_EOF ? 0 : result;
}

typedef struct {
    AVCodecContext *decoder;
    AVCodecContext *encoder;
    AVFrame *frame;
    AVPacket *encoded;
    int64_t frameIndex;
} LegacyVideo;

static void closeLegacyVideo(LegacyVideo *video) {
    avcodec_free_context(&video->decoder);
    avcodec_free_context(&video->encoder);
    av_frame_free(&video->frame);
    av_packet_free(&video->encoded);
}

static int openLegacyVideo(LegacyVideo *video, const AVStream *source, AVRational frameRate) {
    const AVCodec *decoder = avcodec_find_decoder(source->codecpar->codec_id);
    const AVCodec *encoder = avcodec_find_encoder_by_name("h264_videotoolbox");
    if (!decoder || !encoder) return AVERROR(ENOSYS);

    video->decoder = avcodec_alloc_context3(decoder);
    video->encoder = avcodec_alloc_context3(encoder);
    video->frame = av_frame_alloc();
    video->encoded = av_packet_alloc();
    if (!video->decoder || !video->encoder || !video->frame || !video->encoded) return AVERROR(ENOMEM);

    const AVCodecParameters *format = source->codecpar;
    if (format->width <= 0 || format->height <= 0 || format->width > 1920 || format->height > 1080 ||
        (format->width & 1) || (format->height & 1)) return AVERROR_INVALIDDATA;

    int result = avcodec_parameters_to_context(video->decoder, format);
    if (result < 0) return result;
    video->decoder->pkt_timebase = source->time_base;
    result = avcodec_open2(video->decoder, decoder, NULL);
    if (result < 0) return result;

    AVCodecContext *output = video->encoder;
    output->width = format->width;
    output->height = format->height;
    output->pix_fmt = AV_PIX_FMT_YUV420P;
    output->sample_aspect_ratio = format->sample_aspect_ratio;
    output->color_primaries = format->color_primaries;
    output->color_trc = format->color_trc;
    output->colorspace = format->color_space;
    output->color_range = format->color_range;
    output->time_base = av_inv_q(frameRate);
    output->framerate = frameRate;
    output->bit_rate = FFMAX(1500000, FFMIN(8000000, (int64_t)(format->width * format->height * av_q2d(frameRate) / 4)));
    output->gop_size = (int)(2 * av_q2d(frameRate));
    output->max_b_frames = 0;
    output->flags |= AV_CODEC_FLAG_GLOBAL_HEADER;

    AVDictionary *options = NULL;
    av_dict_set(&options, "realtime", "1", 0);
    result = avcodec_open2(output, encoder, &options);
    av_dict_free(&options);
    return result;
}

static int encodeLegacyFrame(LegacyVideo *video, AVFormatContext *output, AVFrame *frame) {
    int result = avcodec_send_frame(video->encoder, frame);
    if (result < 0) return result;
    while ((result = avcodec_receive_packet(video->encoder, video->encoded)) >= 0) {
        video->encoded->stream_index = 0;
        // VideoToolbox does not always return the input frame duration.
        if (video->encoded->duration <= 0) video->encoded->duration = 1;
        av_packet_rescale_ts(video->encoded, video->encoder->time_base, output->streams[0]->time_base);
        result = av_interleaved_write_frame(output, video->encoded);
        av_packet_unref(video->encoded);
        if (result < 0) return result;
    }
    return result == AVERROR(EAGAIN) || result == AVERROR_EOF ? 0 : result;
}

static int transcodeLegacyPacket(LegacyVideo *video, AVFormatContext *output, AVPacket *packet,
                                void *context, RiftRemuxContinue keepGoing) {
    int result = avcodec_send_packet(video->decoder, packet);
    if (result < 0) return result;
    while ((result = avcodec_receive_frame(video->decoder, video->frame)) >= 0) {
        AVFrame *frame = video->frame;
        if (frame->format != video->encoder->pix_fmt || frame->width != video->encoder->width ||
            frame->height != video->encoder->height) return AVERROR_INVALIDDATA;
        frame->pts = video->frameIndex++;
        if (!keepGoing(context, frame->pts * av_q2d(video->encoder->time_base))) return AVERROR_EXIT;
        frame->pict_type = AV_PICTURE_TYPE_NONE;
        frame->duration = 1;
        result = encodeLegacyFrame(video, output, frame);
        av_frame_unref(frame);
        if (result < 0) return result;
    }
    if (result != AVERROR(EAGAIN) && result != AVERROR_EOF) return result;
    return packet ? 0 : encodeLegacyFrame(video, output, NULL);
}

static int emitBitmapSubtitle(const AVSubtitle *picture, AVCodecContext *decoder, void *context,
                              RiftRemuxSubtitle emit, double start, double end) {
    if (!picture->num_rects) {
        emit(context, start, end, NULL, 0, 0, 0, 0, 0, 0, 0);
        return 0;
    }
    const int canvasWidth = decoder->width, canvasHeight = decoder->height;
    if (canvasWidth <= 0 || canvasHeight <= 0 || canvasWidth > 4096 || canvasHeight > 2160)
        return AVERROR_INVALIDDATA;
    int left = canvasWidth, top = canvasHeight, right = 0, bottom = 0;
    for (unsigned i = 0; i < picture->num_rects; i++) {
        const AVSubtitleRect *rect = picture->rects[i];
        if (rect->type != SUBTITLE_BITMAP || !rect->data[0] || !rect->data[1] || rect->linesize[0] < rect->w ||
            rect->x < 0 || rect->y < 0 || rect->w <= 0 || rect->h <= 0 ||
            rect->x > canvasWidth - rect->w || rect->y > canvasHeight - rect->h ||
            rect->nb_colors <= 0 || rect->nb_colors > 256) return AVERROR_INVALIDDATA;
        left = FFMIN(left, rect->x);
        top = FFMIN(top, rect->y);
        right = FFMAX(right, rect->x + rect->w);
        bottom = FFMAX(bottom, rect->y + rect->h);
    }
    const int width = right - left, height = bottom - top;
    uint8_t *rgba = av_mallocz((size_t)width * height * 4);
    if (!rgba) return AVERROR(ENOMEM);
    for (unsigned i = 0; i < picture->num_rects; i++) {
        const AVSubtitleRect *rect = picture->rects[i];
        for (int row = 0; row < rect->h; row++) {
            const uint8_t *source = rect->data[0] + (size_t)row * rect->linesize[0];
            uint8_t *target = rgba + ((size_t)(rect->y - top + row) * width + rect->x - left) * 4;
            for (int column = 0; column < rect->w; column++, target += 4) {
                if (source[column] >= rect->nb_colors) continue;
                const uint32_t pixel = AV_RN32(rect->data[1] + source[column] * 4);
                if (!(pixel >> 24)) continue;
                target[0] = pixel >> 16;
                target[1] = pixel >> 8;
                target[2] = pixel;
                target[3] = pixel >> 24;
            }
        }
    }
    emit(context, start, end, rgba, width * height * 4, left, top, width, height, canvasWidth, canvasHeight);
    av_free(rgba);
    return 0;
}

static int readSubtitle(AVStream *track, AVCodecContext *decoder, AVPacket *packet, double origin,
                        void *context, RiftRemuxSubtitle emit) {
    const double start = packet->pts == AV_NOPTS_VALUE ? NAN : packet->pts * av_q2d(track->time_base) - origin;
    if (!decoder) {
        if (isfinite(start) && packet->duration > 0 && packet->size > 0 && packet->size <= 64 * 1024)
            emit(context, start, start + packet->duration * av_q2d(track->time_base), packet->data,
                 packet->size, 0, 0, 0, 0, 0, 0);
        return 0;
    }
    AVSubtitle picture = {0};
    int got = 0;
    int result = avcodec_decode_subtitle2(decoder, &picture, &got, packet);
    if (result >= 0 && got) {
        const double time = picture.pts == AV_NOPTS_VALUE ? start : picture.pts / (double)AV_TIME_BASE - origin;
        if (isfinite(time)) {
            const double stop = picture.end_display_time && picture.end_display_time != UINT32_MAX
                ? time + picture.end_display_time / 1000.0
                : packet->duration > 0 ? start + packet->duration * av_q2d(track->time_base) : INFINITY;
            const double display = time + picture.start_display_time / 1000.0;
            const double end = decoder->codec_id == AV_CODEC_ID_DVD_SUBTITLE && (stop <= display || stop - display > 60)
                ? display + 5 : stop;
            result = emitBitmapSubtitle(&picture, decoder, context, emit, display, end);
        }
    }
    avsubtitle_free(&picture);
    return result < 0 ? result : 0;
}

static int filterADTS(AVBSFContext *filter, AVPacket *packet) {
    const int streamIndex = packet->stream_index;
    int result = av_bsf_send_packet(filter, packet);
    if (result < 0) return result;
    result = av_bsf_receive_packet(filter, packet);
    if (result >= 0) packet->stream_index = streamIndex;
    return result;
}

typedef struct {
    void *context;
    RiftRemuxRead read;
    RiftRemuxSeek seek;
    BLURAY *disc;
    BLURAY_TITLE_INFO *title;
    const char *audioLanguage;
    const char *alternateLanguage;
    int atEnd;
    int menuBackground;
    uint64_t *clipOffsets;
    unsigned videoClip;
    unsigned audioClip;
} BlurayInput;

static int blurayReadBlocks(void *opaque, void *buffer, int lba, int blocks) {
    BlurayInput *input = opaque;
    const int blockSize = 2048;
    if (lba < 0 || blocks <= 0 || blocks > INT32_MAX / blockSize) return -1;
    const int64_t offset = (int64_t)lba * blockSize;
    if (input->seek(input->context, offset, SEEK_SET) != offset) return -1;
    uint8_t *bytes = buffer;
    const int size = blocks * blockSize;
    int received = 0;
    while (received < size) {
        const int result = input->read(input->context, bytes + received, size - received);
        if (result <= 0) return received ? received / blockSize : -1;
        received += result;
    }
    return blocks;
}

static int blurayRead(void *opaque, uint8_t *buffer, int size) {
    BlurayInput *input = opaque;
    if (input->atEnd) return AVERROR_EOF;
    const int result = bd_read(input->disc, buffer, size);
    return result > 0 ? result : result == 0 ? AVERROR_EOF : AVERROR(EIO);
}

static int64_t bluraySeek(void *opaque, int64_t offset, int whence) {
    BlurayInput *input = opaque;
    const uint64_t length = bd_get_title_size(input->disc);
    if (length > INT64_MAX) return AVERROR(EINVAL);
    if (whence & AVSEEK_SIZE) return (int64_t)length;
    int64_t base;
    switch (whence & ~AVSEEK_FORCE) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = input->atEnd ? (int64_t)length : (int64_t)bd_tell(input->disc); break;
        case SEEK_END: base = (int64_t)length; break;
        default: return AVERROR(EINVAL);
    }
    if (offset < -base || offset > (int64_t)length - base) return AVERROR(EINVAL);
    const int64_t position = base + offset;
    input->atEnd = position == (int64_t)length;
    if (input->atEnd) return position;
    int64_t actual = (int64_t)bd_tell(input->disc);
    if (actual != position) actual = bd_seek(input->disc, position);
    if (actual < 0 || actual > position) return AVERROR(EIO);
    uint8_t discard[6144];
    while (actual < position) {
        const int result = bd_read(input->disc, discard, (int)FFMIN(position - actual, sizeof(discard)));
        if (result <= 0) return AVERROR(EIO);
        actual += result;
    }
    return position;
}

static int blurayAudioScore(const BlurayInput *input, const AVStream *track, int *decode) {
    const BLURAY_CLIP_INFO *clip = input->title->clips;
    for (unsigned i = 0; i < clip->audio_stream_count; i++) {
        const BLURAY_STREAM_INFO *audio = clip->audio_streams + i;
        if (audio->pid != track->id) continue;
        const enum AVCodecID codec = track->codecpar->codec_id;
        const int decodable = codec == AV_CODEC_ID_DTS || codec == AV_CODEC_ID_TRUEHD ||
                              codec == AV_CODEC_ID_PCM_BLURAY;
        if (!decodable && codec != AV_CODEC_ID_AAC && codec != AV_CODEC_ID_AC3 && codec != AV_CODEC_ID_EAC3)
            return -1;
        const char *lang = (const char *)audio->lang;
        const int language = !strncmp(lang, input->audioLanguage, 3) ||
                             !strncmp(lang, input->alternateLanguage, 3);
        *decode = decodable;
        // Keep the disc's track order within a language, preferring TrueHD over its
        // AC-3 compatibility stream when FFmpeg exposes both under the same PID.
        return language * 1024 + (256 - (int)i) * 2 + decodable;
    }
    return -1;
}

static unsigned blurayClipAt(const BlurayInput *input, uint64_t position) {
    unsigned low = 0, high = input->title->clip_count;
    while (high - low > 1) {
        const unsigned middle = low + (high - low) / 2;
        if (input->clipOffsets[middle] > position) high = middle;
        else low = middle;
    }
    return low;
}

static int64_t blurayPlaylistTimestamp(int64_t timestamp, const BLURAY_CLIP_INFO *clip, AVRational clock) {
    if (timestamp == AV_NOPTS_VALUE) return timestamp;
    const int64_t wrap = INT64_C(1) << 33;
    const AVRational discClock = {1, 90000};
    int64_t ticks = av_rescale_q(timestamp, clock, discClock);
    // FFmpeg and a playlist can describe the same clock on either side of the MPEG-TS wrap.
    const int64_t offset = ticks - (int64_t)clip->in_time;
    ticks = offset % wrap;
    if (ticks > wrap / 2) ticks -= wrap;
    if (ticks < -wrap / 2) ticks += wrap;
    return av_rescale_q(ticks + (int64_t)clip->start_time, discClock, clock);
}

static void blurayNormalizePacket(BlurayInput *disc, const AVFormatContext *input, AVPacket *packet,
                                  int video, int audio) {
    if (!disc || !disc->clipOffsets) return;
    unsigned *clipIndex = packet->stream_index == video ? &disc->videoClip
        : packet->stream_index == audio ? &disc->audioClip : NULL;
    if (!clipIndex) return;
    if (packet->pos >= 0) *clipIndex = blurayClipAt(disc, (uint64_t)packet->pos);
    const BLURAY_CLIP_INFO *clip = &disc->title->clips[*clipIndex];
    const AVRational clock = input->streams[packet->stream_index]->time_base;
    packet->pts = blurayPlaylistTimestamp(packet->pts, clip, clock);
    packet->dts = blurayPlaylistTimestamp(packet->dts, clip, clock);
}

static int blurayReadFrame(BlurayInput *disc, AVFormatContext *input, AVPacket *packet, int video, int audio) {
    const int result = av_read_frame(input, packet);
    if (result >= 0) blurayNormalizePacket(disc, input, packet, video, audio);
    return result;
}

static int blurayTracksStayCompatible(const BlurayInput *disc, int videoPID, int audioPID) {
    const BLURAY_CLIP_INFO *first = disc->title->clips;
    const BLURAY_STREAM_INFO *audio = NULL;
    for (unsigned i = 0; i < first->audio_stream_count; i++) {
        if (first->audio_streams[i].pid == audioPID) { audio = &first->audio_streams[i]; break; }
    }
    if (audioPID >= 0 && !audio) return 0;
    for (unsigned i = 1; i < disc->title->clip_count; i++) {
        const BLURAY_CLIP_INFO *clip = &disc->title->clips[i];
        if (!clip->video_stream_count) return 0;
        const BLURAY_STREAM_INFO *picture = clip->video_streams;
        if (picture->pid != videoPID || picture->coding_type != first->video_streams[0].coding_type ||
            picture->format != first->video_streams[0].format || picture->rate != first->video_streams[0].rate)
            return 0;
        if (!audio) continue;
        unsigned j = 0;
        for (; j < clip->audio_stream_count; j++) {
            const BLURAY_STREAM_INFO *sound = &clip->audio_streams[j];
            if (sound->pid == audioPID && sound->coding_type == audio->coding_type &&
                sound->format == audio->format && sound->rate == audio->rate) break;
        }
        if (j == clip->audio_stream_count) return 0;
    }
    return 1;
}

static int32_t remux(const char *playlist, void *context, int32_t audioIndex, int32_t expectedChannels,
                    int32_t decodeAudio, int32_t copyFLAC, int32_t transcodeVideo, int32_t subtitleIndex,
                    int32_t subtitleFormat, double startSeconds, RiftRemuxRead read, RiftRemuxSeek seek,
                    RiftRemuxContinue keepGoing, RiftRemuxAudioInfo audioInfo, RiftRemuxTimeline timeline,
                    RiftRemuxSubtitle subtitle, BlurayInput *disc) {
    if (!isfinite(startSeconds) || startSeconds < 0 || startSeconds >= (double)INT64_MAX / AV_TIME_BASE)
        return AVERROR(EINVAL);
    int result = AVERROR(ENOMEM);
    AVFormatContext *input = avformat_alloc_context();
    AVFormatContext *output = NULL;
    AVPacket *packet = av_packet_alloc();
    enum { maxInitialPackets = 96 };
    AVPacket *initial[maxInitialPackets] = {0};
    unsigned queued = 0;
    DecodedAudio decoded = {0};
    LegacyVideo legacy = {0};
    AVStream *subtitleTrack = NULL;
    AVCodecContext *subtitleDecoder = NULL;
    AVBSFContext *aacFilter = NULL;
    AVDictionary *options = NULL;
    uint8_t *buffer = av_malloc(64 * 1024);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 64 * 1024, 0, disc ? (void *)disc : context,
                                                       disc ? blurayRead : read, NULL, disc ? bluraySeek : seek) : NULL;
    if (!input || !packet || !io) goto done;

    input->pb = io;
    input->flags |= AVFMT_FLAG_CUSTOM_IO;
    if (disc) input->skip_estimate_duration_from_pts = 1;
    input->probesize = 2 * 1024 * 1024;
    input->max_analyze_duration = 2 * AV_TIME_BASE;
    result = avformat_open_input(&input, NULL, disc ? av_find_input_format("mpegts") : NULL, NULL);
    if (result < 0) goto done;
    result = avformat_find_stream_info(input, NULL);
    if (result < 0) goto done;

    int video = -1, audio = -1, videoCount = 0, audioCount = 0, bestAudio = -1;
    for (unsigned index = 0; index < input->nb_streams; index++) {
        AVStream *track = input->streams[index];
        const AVCodecParameters *format = track->codecpar;
        if (format->codec_type == AVMEDIA_TYPE_VIDEO && !(track->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            if (disc && (!disc->title->clips[0].video_stream_count ||
                         track->id != disc->title->clips[0].video_streams[0].pid)) continue;
            videoCount++;
            if (transcodeVideo ? (format->codec_id == AV_CODEC_ID_MPEG4 || format->codec_id == AV_CODEC_ID_MSMPEG4V3) :
                (format->codec_id == AV_CODEC_ID_H264 || format->codec_id == AV_CODEC_ID_HEVC ||
                 format->codec_id == AV_CODEC_ID_AV1)) video = (int)index;
        }
        if (format->codec_type == AVMEDIA_TYPE_AUDIO) {
            audioCount++;
            if (disc) {
                int decode = 0;
                const int score = blurayAudioScore(disc, track, &decode);
                if (score > bestAudio) {
                    bestAudio = score;
                    audio = (int)index;
                    decodeAudio = decode;
                }
            } else if (audioIndex < 0 || (int)index == audioIndex) {
                const enum AVCodecID codec = format->codec_id;
                const int canCopy = copyFLAC ? codec == AV_CODEC_ID_FLAC
                    : codec == AV_CODEC_ID_AAC || codec == AV_CODEC_ID_AC3 || codec == AV_CODEC_ID_EAC3;
                const int canDecode = codec == AV_CODEC_ID_DTS || codec == AV_CODEC_ID_TRUEHD || codec == AV_CODEC_ID_OPUS ||
                                      codec == AV_CODEC_ID_VORBIS ||
                                      (transcodeVideo && codec == AV_CODEC_ID_MP3);
                if (decodeAudio ? canDecode : canCopy) audio = (int)index;
            }
        }
    }

    // Until the local player can expose multiple tracks, preserve the server's selection path for those files.
    result = disc ? RiftBlurayUnsupportedTracks : AVERROR(EINVAL);
    if (video < 0 || (audio < 0 && !(disc && disc->menuBackground)) || videoCount != 1 ||
        (!disc && audioIndex < 0 && audioCount != 1)) goto done;
    if (transcodeVideo && strcmp(input->iformat->name, "avi") != 0) goto done;
    if (disc && disc->clipOffsets &&
        !blurayTracksStayCompatible(disc, input->streams[video]->id, audio >= 0 ? input->streams[audio]->id : -1)) {
        result = RiftBlurayChangingTracks;
        goto done;
    }
    AVStream *inputVideo = input->streams[video];
    const AVRational videoTimebase = inputVideo->time_base;
    const int64_t startPTS = (disc && disc->clipOffsets) || inputVideo->start_time == AV_NOPTS_VALUE
        ? 0 : inputVideo->start_time;
    const double subtitleOrigin = startPTS * av_q2d(videoTimebase);
    if (subtitleIndex >= 0) {
        if (!subtitle || subtitleIndex >= input->nb_streams) goto done;
        subtitleTrack = input->streams[subtitleIndex];
        const enum AVCodecID expected = subtitleFormat == 1 ? AV_CODEC_ID_SUBRIP
            : subtitleFormat == 2 ? AV_CODEC_ID_HDMV_PGS_SUBTITLE
            : subtitleFormat == 3 ? AV_CODEC_ID_DVD_SUBTITLE : AV_CODEC_ID_NONE;
        if (expected == AV_CODEC_ID_NONE || subtitleTrack->codecpar->codec_id != expected) goto done;
        if (expected != AV_CODEC_ID_SUBRIP) {
            const AVCodec *decoder = avcodec_find_decoder(expected);
            if (!decoder) goto done;
            subtitleDecoder = avcodec_alloc_context3(decoder);
            if (!subtitleDecoder) { result = AVERROR(ENOMEM); goto done; }
            result = avcodec_parameters_to_context(subtitleDecoder, subtitleTrack->codecpar);
            if (result < 0) goto done;
            if (expected == AV_CODEC_ID_DVD_SUBTITLE &&
                (subtitleDecoder->width <= 0 || subtitleDecoder->height <= 0)) {
                const char *size = subtitleDecoder->extradata
                    ? av_stristr((const char *)subtitleDecoder->extradata, "size:") : NULL;
                int width = 0, height = 0;
                if (size) sscanf(size + 5, "%5dx%5d", &width, &height);
                subtitleDecoder->width = width > 0 ? width : 720;
                subtitleDecoder->height = height > 0 ? height : inputVideo->codecpar->height == 576 ? 576 : 480;
            }
            subtitleDecoder->pkt_timebase = subtitleTrack->time_base;
            result = avcodec_open2(subtitleDecoder, decoder, NULL);
            if (result < 0) goto done;
        }
    }
    const int transportStream = !strcmp(input->iformat->name, "mpegts");
    int64_t timestampOrigin = transportStream ? startPTS : 0;
    double sourceStart = 0;
    double sourceDuration = disc ? disc->title->duration / 90000.0
        : input->duration > 0 ? input->duration / (double)AV_TIME_BASE : 0;
    if (subtitleTrack) {
        // Subtitle metadata can extend the reported container duration beyond the picture.
        const AVDictionaryEntry *durationTag = av_dict_get(inputVideo->metadata, "DURATION", NULL, 0);
        int64_t videoDuration = 0;
        if (durationTag && av_parse_time(&videoDuration, durationTag->value, 1) >= 0 && videoDuration > 0)
            sourceDuration = videoDuration / (double)AV_TIME_BASE;
        else if (inputVideo->duration > 0) sourceDuration = inputVideo->duration * av_q2d(videoTimebase);
    }
    if (startSeconds > 0 || transportStream) {
        // Seek slightly earlier so the requested frame follows a decodable keyframe.
        const double seekSeconds = FFMAX(0, startSeconds - (subtitleTrack ? 12 : 2));
        const int64_t seekPTS = startPTS + av_rescale_q((int64_t)(seekSeconds * AV_TIME_BASE),
                                                       AV_TIME_BASE_Q, videoTimebase);
        if (startSeconds > 0) {
            if (disc) {
                const int64_t position = bd_seek_time(disc->disc, (uint64_t)(seekSeconds * 90000));
                input->pb->buf_ptr = input->pb->buf_end;
                if (position < 0 || avio_seek(input->pb, position, SEEK_SET) < 0) {
                    result = AVERROR(EIO);
                    goto done;
                }
                disc->atEnd = 0;
                if (disc->clipOffsets) {
                    disc->audioClip = disc->videoClip = blurayClipAt(disc, (uint64_t)position);
                }
                avformat_flush(input);
            } else {
                result = av_seek_frame(input, video, seekPTS, AVSEEK_FLAG_BACKWARD);
                if (result < 0) goto done;
            }
        }
        for (unsigned examined = 0; examined < 4096; examined++) {
            result = blurayReadFrame(disc, input, packet, video, audio);
            if (result < 0) goto done;
            if (subtitleTrack && packet->stream_index == subtitleIndex) {
                result = readSubtitle(subtitleTrack, subtitleDecoder, packet, subtitleOrigin, context, subtitle);
                if (result < 0) goto done;
            }
            const int64_t keyPTS = transcodeVideo && packet->pts == AV_NOPTS_VALUE ? packet->dts : packet->pts;
            if (packet->stream_index == video && (packet->flags & AV_PKT_FLAG_KEY) && keyPTS >= 0) {
                sourceStart = (keyPTS - startPTS) * av_q2d(videoTimebase);
                timestampOrigin = keyPTS;
                initial[queued] = av_packet_clone(packet);
                if (!initial[queued]) { result = AVERROR(ENOMEM); goto done; }
                queued++;
                break;
            }
            av_packet_unref(packet);
        }
        av_packet_unref(packet);
        if (!queued || (startSeconds > 0 && sourceStart > startSeconds + 0.25)) {
            result = AVERROR_INVALIDDATA;
            goto done;
        }
    }
    timeline(context, FFMAX(0, sourceStart), sourceDuration);
    const AVStream *inputSound = audio >= 0 ? input->streams[audio] : NULL;
    const AVCodecParameters *inputAudio = inputSound ? inputSound->codecpar : NULL;
    const int64_t audioTimestampOrigin = inputSound
        ? av_rescale_q(timestampOrigin, videoTimebase, inputSound->time_base) : 0;
    const int sourceChannels = inputAudio ? inputAudio->ch_layout.nb_channels : 0;
    if (copyFLAC && (sourceChannels < 1 || sourceChannels > 8 ||
                    (expectedChannels > 0 && sourceChannels != expectedChannels))) {
        result = AVERROR_INVALIDDATA;
        goto done;
    }
    if (decodeAudio) {
        result = openAudioDecoder(&decoded, input->streams[audio]);
        if (result < 0) goto done;
        int64_t firstPTS = AV_NOPTS_VALUE;
        int64_t queuedBytes = 0;
        const int primingAVI = transcodeVideo && startSeconds > 0 && inputAudio->codec_id == AV_CODEC_ID_MP3;
        for (unsigned examined = 0; examined < 512 &&
             queued < maxInitialPackets && queuedBytes < 16 * 1024 * 1024; examined++) {
            const int64_t beforeRead = primingAVI ? avio_tell(input->pb) : 0;
            result = blurayReadFrame(disc, input, packet, video, audio);
            // An AVI index can land just before a truncated MP3 packet or its bit reservoir.
            if (primingAVI && result == AVERROR_INVALIDDATA && avio_tell(input->pb) > beforeRead) continue;
            if (result < 0) goto done;
            if (subtitleTrack && packet->stream_index == subtitleIndex) {
                result = readSubtitle(subtitleTrack, subtitleDecoder, packet, subtitleOrigin, context, subtitle);
                if (result < 0) goto done;
            }
            if (packet->stream_index == audio) {
                firstPTS = transcodeVideo && packet->pts == AV_NOPTS_VALUE ? packet->dts : packet->pts;
                result = avcodec_send_packet(decoded.decoder, packet);
                av_packet_unref(packet);
                if (primingAVI && result == AVERROR_INVALIDDATA) continue;
                if (result < 0) goto done;
                result = avcodec_receive_frame(decoded.decoder, decoded.decoded);
                if (result == AVERROR(EAGAIN) || (primingAVI && result == AVERROR_INVALIDDATA)) continue;
                if (result < 0) goto done;
                break;
            }
            if (packet->stream_index == video) {
                queuedBytes += packet->size;
                initial[queued] = av_packet_clone(packet);
                if (!initial[queued]) { result = AVERROR(ENOMEM); goto done; }
                queued++;
            }
            av_packet_unref(packet);
        }
        if (inputAudio->codec_id == AV_CODEC_ID_OPUS && decoded.decoded->pts != AV_NOPTS_VALUE)
            firstPTS = decoded.decoded->pts;
        if (firstPTS != AV_NOPTS_VALUE) firstPTS -= audioTimestampOrigin;
        result = prepareLosslessAudio(&decoded, expectedChannels, input->streams[audio]->time_base, firstPTS);
        if (result < 0) goto done;
    }

    if (transportStream && inputAudio && inputAudio->codec_id == AV_CODEC_ID_AAC) {
        const AVBitStreamFilter *filter = av_bsf_get_by_name("aac_adtstoasc");
        if (!filter) { result = AVERROR_BSF_NOT_FOUND; goto done; }
        result = av_bsf_alloc(filter, &aacFilter);
        if (result < 0) goto done;
        result = avcodec_parameters_copy(aacFilter->par_in, inputAudio);
        if (result < 0) goto done;
        aacFilter->time_base_in = input->streams[audio]->time_base;
        result = av_bsf_init(aacFilter);
        if (result < 0) goto done;
        int foundAudio = 0;
        int64_t queuedBytes = 0;
        for (unsigned examined = 0; examined < 512 && queued < maxInitialPackets && queuedBytes < 16 * 1024 * 1024; examined++) {
            result = blurayReadFrame(disc, input, packet, video, audio);
            if (result < 0) goto done;
            if (packet->stream_index == audio) {
                result = filterADTS(aacFilter, packet);
                if (result < 0) goto done;
                size_t size = 0;
                const uint8_t *extra = av_packet_get_side_data(packet, AV_PKT_DATA_NEW_EXTRADATA, &size);
                if (extra && size > 0 && size <= 4096) {
                    av_freep(&aacFilter->par_out->extradata);
                    aacFilter->par_out->extradata = av_mallocz(size + AV_INPUT_BUFFER_PADDING_SIZE);
                    if (!aacFilter->par_out->extradata) { result = AVERROR(ENOMEM); goto done; }
                    memcpy(aacFilter->par_out->extradata, extra, size);
                    aacFilter->par_out->extradata_size = (int)size;
                }
                if (!aacFilter->par_out->extradata_size) { result = AVERROR_INVALIDDATA; goto done; }
                foundAudio = 1;
            }
            if (packet->stream_index == video || packet->stream_index == audio ||
                (subtitleTrack && packet->stream_index == subtitleIndex)) {
                queuedBytes += packet->size;
                initial[queued] = av_packet_clone(packet);
                if (!initial[queued]) { result = AVERROR(ENOMEM); goto done; }
                queued++;
            }
            av_packet_unref(packet);
            if (foundAudio) break;
        }
        if (!foundAudio) { result = AVERROR_INVALIDDATA; goto done; }
    }

    AVRational frameRate = input->streams[video]->avg_frame_rate;
    if (frameRate.num <= 0 || frameRate.den <= 0 || av_q2d(frameRate) > 120) {
        result = AVERROR_INVALIDDATA;
        goto done;
    }
    AVRational frameTime = av_inv_q(frameRate);
    if (transcodeVideo) {
        result = openLegacyVideo(&legacy, inputVideo, frameRate);
        if (result < 0) goto done;
    }

    result = avformat_alloc_output_context2(&output, NULL, "hls", playlist);
    if (result < 0) goto done;

    const int tracks[] = {video, audio};
    for (unsigned index = 0; index < sizeof(tracks) / sizeof(tracks[0]); index++) {
        if (tracks[index] < 0) continue;
        AVStream *source = input->streams[tracks[index]];
        AVStream *target = avformat_new_stream(output, NULL);
        if (!target) {
            result = AVERROR(ENOMEM);
            goto done;
        }
        AVCodecContext *encoder = index == 0 ? legacy.encoder : decoded.encoder;
        AVCodecParameters *parameters = index != 0 && aacFilter ? aacFilter->par_out : source->codecpar;
        result = encoder ? avcodec_parameters_from_context(target->codecpar, encoder)
                         : avcodec_parameters_copy(target->codecpar, parameters);
        if (result < 0) goto done;
        target->codecpar->codec_tag = target->codecpar->codec_id == AV_CODEC_ID_HEVC ? MKTAG('h','v','c','1') : 0;
        target->time_base = encoder ? encoder->time_base : source->time_base;
        av_dict_copy(&target->metadata, source->metadata, 0);
    }

    av_dict_set(&options, "hls_time", "3", 0);
    av_dict_set(&options, "hls_list_size", "0", 0);
    av_dict_set(&options, "hls_playlist_type", "event", 0);
    av_dict_set(&options, "hls_segment_type", "fmp4", 0);
    av_dict_set(&options, "hls_fmp4_init_filename", "init.mp4", 0);
    av_dict_set(&options, "hls_flags", "temp_file+independent_segments", 0);
    if (decodeAudio || copyFLAC)
        av_dict_set(&options, "hls_segment_options", "strict=experimental", 0);
    result = avformat_write_header(output, &options);
    if (result < 0) goto done;
    int64_t origin = AV_NOPTS_VALUE;
    int firstVideo = 1;
    int64_t frame = 0;
    if (decodeAudio) {
        audioInfo(context, decoded.encoder->ch_layout.nb_channels);
        result = queueDecodedAudio(&decoded, output);
        if (result < 0) goto done;
    }
    if (copyFLAC) audioInfo(context, sourceChannels);
    unsigned pending = 0;
    while (1) {
        const int fromInitialQueue = pending < queued;
        if (fromInitialQueue) av_packet_move_ref(packet, initial[pending++]);
        else {
            result = blurayReadFrame(disc, input, packet, video, audio);
            if (result < 0) break;
        }
        if (subtitleTrack && packet->stream_index == subtitleIndex) {
            result = readSubtitle(subtitleTrack, subtitleDecoder, packet, subtitleOrigin, context, subtitle);
            av_packet_unref(packet);
            if (result < 0) break;
            continue;
        }
        int index = packet->stream_index == video ? 0 : packet->stream_index == audio ? 1 : -1;
        if (index == 0 && transcodeVideo) {
            result = transcodeLegacyPacket(&legacy, output, packet, context, keepGoing);
            av_packet_unref(packet);
            if (result < 0) break;
            continue;
        }
        if (index == 1 && decodeAudio) {
            result = decodeAudioPacket(&decoded, output, packet);
            av_packet_unref(packet);
            if (result < 0) break;
            continue;
        }
        if (index == 1 && aacFilter && !fromInitialQueue) {
            result = filterADTS(aacFilter, packet);
            if (result < 0) break;
        }
        if (index >= 0) {
            if (index == 0 && firstVideo) {
                firstVideo = 0;
                if (!(packet->flags & AV_PKT_FLAG_KEY)) { result = AVERROR_INVALIDDATA; break; }
            }
            AVRational timebase = input->streams[packet->stream_index]->time_base;
            if (index == 0) {
                // A disc's last access unit can be cut off at the playlist out point.
                const BLURAY_CLIP_INFO *clip = disc ? &disc->title->clips[disc->videoClip] : NULL;
                const double clipEnd = clip ? (clip->start_time + clip->out_time - clip->in_time) / 90000.0 : 0;
                if (clip && packet->pts == AV_NOPTS_VALUE &&
                    sourceStart + frame * av_q2d(frameTime) >= clipEnd - 0.15) {
                    av_packet_unref(packet);
                    continue;
                }
                if (packet->pts < 0 || packet->pts > INT64_MAX / 2) { result = AVERROR_INVALIDDATA; break; }
                if (origin == AV_NOPTS_VALUE) origin = packet->pts;
                // Matroska can omit DTS and stores H.264 packets in decode order.
                // Give the initial constant-rate path a monotonic decode clock
                // with room for H.264 picture reordering. Preserve all PTS.
                const int reorderWindow = 16;
                const int64_t nominal = av_rescale_q(frame, frameTime, timebase);
                const int64_t tolerance = av_rescale_q(reorderWindow, frameTime, timebase);
                int64_t display = packet->pts - origin;
                if (display < nominal - tolerance || display > nominal + tolerance) {
                    result = AVERROR_INVALIDDATA;
                    break;
                }
                if (!keepGoing(context, (packet->pts - origin) * av_q2d(timebase))) {
                    result = AVERROR_EXIT;
                    break;
                }
            }
            const int64_t offset = index == 0 ? timestampOrigin : audioTimestampOrigin;
            if (packet->pts != AV_NOPTS_VALUE) packet->pts -= offset;
            if (packet->dts != AV_NOPTS_VALUE) packet->dts -= offset;
            AVRational outputTimebase = output->streams[index]->time_base;
            av_packet_rescale_ts(packet, timebase, outputTimebase);
            if (index == 0) {
                const int reorderWindow = 16;
                const int64_t tick = frame++ - reorderWindow;
                const int64_t decodeTime = av_rescale_q(tick, frameTime, outputTimebase);
                packet->dts = av_rescale_q(origin - timestampOrigin, timebase, outputTimebase) + decodeTime;
                packet->duration = av_rescale_q(tick + 1, frameTime, outputTimebase) - decodeTime;
            }
            packet->stream_index = index;
            packet->pos = -1;
            result = av_interleaved_write_frame(output, packet);
            if (result < 0) break;
        }
        av_packet_unref(packet);
    }
    if (result == AVERROR_EOF) {
        result = decodeAudio ? decodeAudioPacket(&decoded, output, NULL) : 0;
        if (result >= 0 && decodeAudio) result = drainAudio(&decoded, output, 1);
        if (result >= 0 && transcodeVideo) result = transcodeLegacyPacket(&legacy, output, NULL, context, keepGoing);
        if (result >= 0) result = av_write_trailer(output);
    }

done:
    for (unsigned index = 0; index < queued; index++) av_packet_free(&initial[index]);
    closeDecodedAudio(&decoded);
    closeLegacyVideo(&legacy);
    avcodec_free_context(&subtitleDecoder);
    av_bsf_free(&aacFilter);
    av_dict_free(&options);
    av_packet_free(&packet);
    avformat_close_input(&input);
    if (io) {
        av_freep(&io->buffer);
        avio_context_free(&io);
    } else {
        av_free(buffer);
    }
    avformat_free_context(output);
    return result;
}

typedef struct {
    DecodedAudio audio;
    void *context;
    RiftSamplePCM emit;
    double origin, start;
    int expectedChannels;
    int rate, channels;
    uint64_t layout;
    int64_t nextSample;
    uint8_t *converted;
    unsigned convertedCapacity;
} SampleAudio;

enum { pcmBatch = 1024 };

static int emitPCM(SampleAudio *pcm, int final) {
    float samples[pcmBatch * 8];
    void *buffer = samples;
    int count;
    while ((count = av_audio_fifo_size(pcm->audio.fifo)) >= pcmBatch || (final && count)) {
        count = FFMIN(count, pcmBatch);
        if (av_audio_fifo_read(pcm->audio.fifo, &buffer, count) != count) return AVERROR_INVALIDDATA;
        const int64_t timestamp = pcm->nextSample;
        pcm->nextSample += count;
        const int skip = (int)av_clip64((int64_t)(pcm->start * pcm->rate) - timestamp, 0, count);
        if (skip < count && !pcm->emit(pcm->context, samples + skip * pcm->channels, count - skip,
                                       pcm->rate, pcm->channels, pcm->layout, (timestamp + skip) / (double)pcm->rate))
            return AVERROR_EXIT;
    }
    return 0;
}

static int receivePCM(SampleAudio *pcm, AVPacket *packet, AVRational timeBase) {
    DecodedAudio *audio = &pcm->audio;
    int result = avcodec_send_packet(audio->decoder, packet);
    if (result < 0) return result;
    while ((result = avcodec_receive_frame(audio->decoder, audio->decoded)) >= 0) {
        AVFrame *frame = audio->decoded;
        if (frame->sample_rate <= 0 || frame->sample_rate > 192000 || frame->nb_samples <= 0 ||
            frame->nb_samples > 16384 || frame->ch_layout.order != AV_CHANNEL_ORDER_NATIVE ||
            frame->ch_layout.nb_channels < 1 || frame->ch_layout.nb_channels > 8 ||
            (pcm->expectedChannels > 0 && frame->ch_layout.nb_channels != pcm->expectedChannels)) return AVERROR_INVALIDDATA;
        int64_t framePTS = AV_NOPTS_VALUE;
        if (frame->pts != AV_NOPTS_VALUE) {
            const double seconds = frame->pts * av_q2d(timeBase) - pcm->origin;
            if (!isfinite(seconds) || fabs(seconds) > INT32_MAX) return AVERROR_INVALIDDATA;
            framePTS = (int64_t)llround(seconds * frame->sample_rate);
        }
        if (!audio->resampler) {
            pcm->rate = frame->sample_rate;
            pcm->channels = frame->ch_layout.nb_channels;
            pcm->layout = frame->ch_layout.u.mask;
            pcm->nextSample = framePTS == AV_NOPTS_VALUE ? (int64_t)(pcm->start * pcm->rate) : framePTS;
            result = swr_alloc_set_opts2(&audio->resampler, &frame->ch_layout, AV_SAMPLE_FMT_FLT, pcm->rate,
                                         &frame->ch_layout, frame->format, pcm->rate, 0, NULL);
            if (result < 0) return result;
            result = swr_init(audio->resampler);
            if (result < 0) return result;
            audio->fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLT, pcm->channels, pcmBatch);
            if (!audio->fifo) return AVERROR(ENOMEM);
        } else if (frame->sample_rate != pcm->rate || frame->ch_layout.u.mask != pcm->layout) {
            return AVERROR_INVALIDDATA;
        }
        const int64_t expected = pcm->nextSample + av_audio_fifo_size(audio->fifo);
        if (framePTS != AV_NOPTS_VALUE && llabs(framePTS - expected) > pcm->rate / 4) {
            result = emitPCM(pcm, 1);
            if (result < 0) return result;
            if (framePTS < pcm->nextSample) return AVERROR_INVALIDDATA;
            pcm->nextSample = framePTS;
        }
        const size_t bytes = (size_t)frame->nb_samples * pcm->channels * sizeof(float);
        av_fast_malloc(&pcm->converted, &pcm->convertedCapacity, bytes);
        if (!pcm->converted) return AVERROR(ENOMEM);
        result = swr_convert(audio->resampler, &pcm->converted, frame->nb_samples,
                             (const uint8_t **)frame->extended_data, frame->nb_samples);
        if (result > 0) {
            void *samples = pcm->converted;
            if (av_audio_fifo_write(audio->fifo, &samples, result) != result) result = AVERROR(ENOMEM);
        }
        av_frame_unref(frame);
        if (result < 0) return result;
        result = emitPCM(pcm, 0);
        if (result < 0) return result;
    }
    return result == AVERROR(EAGAIN) || result == AVERROR_EOF ? 0 : result;
}

#if TARGET_OS_MACCATALYST
typedef struct {
    void *context;
    RiftRemuxContinue keepGoing;
    RiftSamplePCM emit;
    double end;
    int reachedEnd;
} ThemeAudio;

static int themeInterrupted(void *opaque) {
    ThemeAudio *theme = opaque;
    return !theme->keepGoing(theme->context, 0);
}

static int32_t emitThemeAudio(void *opaque, const float *samples, int32_t frames, int32_t rate,
                              int32_t channels, uint64_t layout, double pts) {
    ThemeAudio *theme = opaque;
    if (!theme->keepGoing(theme->context, pts)) return 0;
    int count = (int)av_clip64((int64_t)llround((theme->end - pts) * rate), 0, frames);
    if (count && !theme->emit(theme->context, samples, count, rate, channels, layout, pts)) return 0;
    if (count == frames) return 1;
    theme->reachedEnd = 1;
    return 0;
}

int32_t riftReadThemeAudio(const char *path, double start, double length, void *context,
                           RiftRemuxContinue keepGoing, RiftRemuxTimeline timeline, RiftSamplePCM emit) {
    if (!isfinite(start) || fabs(start) > INT32_MAX || !isfinite(length) || length <= 0 || length > 180)
        return AVERROR(EINVAL);
    ThemeAudio theme = {.context = context, .keepGoing = keepGoing, .emit = emit};
    SampleAudio pcm = {.context = &theme, .emit = emitThemeAudio};
    AVFormatContext *input = avformat_alloc_context();
    AVPacket *packet = av_packet_alloc();
    int result = AVERROR(ENOMEM);
    if (!input || !packet) goto cleanup;
    input->interrupt_callback = (AVIOInterruptCB){themeInterrupted, &theme};
    input->probesize = 2 * 1024 * 1024;
    input->max_analyze_duration = 2 * AV_TIME_BASE;
    AVDictionary *options = NULL;
    av_dict_set(&options, "protocol_whitelist", "file", 0);
    result = avformat_open_input(&input, path, NULL, &options);
    av_dict_free(&options);
    if (result < 0) goto cleanup;
    result = avformat_find_stream_info(input, NULL);
    if (result < 0) goto cleanup;
    const double duration = input->duration / (double)AV_TIME_BASE;
    if (duration <= 0 || duration > INT32_MAX) {
        result = AVERROR_INVALIDDATA;
        goto cleanup;
    }
    const int track = av_find_best_stream(input, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    if (track < 0) { result = track; goto cleanup; }
    AVStream *stream = input->streams[track];
    pcm.start = start < 0 ? FFMAX(0, duration + start) : start;
    if (pcm.start >= duration) { result = AVERROR(EINVAL); goto cleanup; }
    theme.end = FFMIN(duration, pcm.start + length);
    pcm.origin = input->start_time != AV_NOPTS_VALUE ? input->start_time / (double)AV_TIME_BASE :
        stream->start_time != AV_NOPTS_VALUE ? stream->start_time * av_q2d(stream->time_base) : 0;
    timeline(context, pcm.start, duration);
    if (pcm.start > 0) {
        result = av_seek_frame(input, track, (int64_t)((pcm.origin + pcm.start) / av_q2d(stream->time_base)),
                               AVSEEK_FLAG_BACKWARD);
        if (result < 0) goto cleanup;
    }
    result = openAudioDecoder(&pcm.audio, stream);
    if (result < 0) goto cleanup;
    while (!themeInterrupted(&theme) && (result = av_read_frame(input, packet)) >= 0) {
        if (packet->stream_index == track) result = receivePCM(&pcm, packet, stream->time_base);
        av_packet_unref(packet);
        if (result < 0) break;
    }
    if (themeInterrupted(&theme)) result = AVERROR_EXIT;
    else if (theme.reachedEnd) result = 0;
    else if (result == AVERROR_EOF) {
        result = receivePCM(&pcm, NULL, stream->time_base);
        if (result >= 0 && pcm.rate) result = emitPCM(&pcm, 1);
        if (theme.reachedEnd) result = 0;
    }
cleanup:
    av_free(pcm.converted);
    closeDecodedAudio(&pcm.audio);
    av_packet_free(&packet);
    avformat_close_input(&input);
    return result;
}
#endif

int32_t riftRemuxMKV(const char *playlist, void *context, int32_t audioIndex, int32_t expectedChannels,
                    int32_t decodeAudio, int32_t copyFLAC, int32_t transcodeVideo, int32_t subtitleIndex,
                    int32_t subtitleFormat, double startSeconds, RiftRemuxRead read, RiftRemuxSeek seek,
                    RiftRemuxContinue keepGoing, RiftRemuxAudioInfo audioInfo, RiftRemuxTimeline timeline,
                    RiftRemuxSubtitle subtitle) {
    return remux(playlist, context, audioIndex, expectedChannels, decodeAudio, copyFLAC, transcodeVideo,
                 subtitleIndex, subtitleFormat, startSeconds, read, seek, keepGoing, audioInfo, timeline,
                 subtitle, NULL);
}

static int openBluray(BlurayInput *disk) {
    disk->disc = bd_init();
    if (!disk->disc) return AVERROR(ENOMEM);
    if (!bd_open_stream(disk->disc, disk, blurayReadBlocks)) return RiftBlurayUnreadable;
    const BLURAY_DISC_INFO *info = bd_get_disc_info(disk->disc);
    if (!info || !info->bluray_detected) return RiftBlurayUnreadable;
    if (info->aacs_detected || info->bdplus_detected) return RiftBlurayProtected;
    return 0;
}

static int32_t readBlurayMetadataFile(BLURAY *disc, const char *name, int32_t limit, uint8_t **data) {
    *data = NULL;
    if (!name || !name[0] || strchr(name, '/') || strchr(name, '\\') || !strcmp(name, ".") || !strcmp(name, "..")) return 0;
    char path[1024];
    int written = snprintf(path, sizeof(path), "BDMV/META/DL/%s", name);
    if (written < 0 || (size_t)written >= sizeof(path)) return 0;
    BD_FILE_H *file = bd_open_file_dec(disc, path);
    if (!file) return 0;
    int32_t length = 0;
    int64_t size = file->seek(file, 0, SEEK_END);
    if (size > 0 && size <= limit && file->seek(file, 0, SEEK_SET) == 0) {
        uint8_t *buffer = malloc((size_t)size);
        if (buffer && file->read(file, buffer, size) == size) {
            *data = buffer;
            length = (int32_t)size;
        } else {
            free(buffer);
        }
    }
    file->close(file);
    return length;
}

int32_t riftReadBlurayMetadataImage(void *disc, const char *name, uint8_t **image) {
    return readBlurayMetadataFile(disc, name, 3 * 1024 * 1024, image);
}

static void readBlurayDiscMetadata(BLURAY *disc, const BLURAY_DISC_INFO *info, void *context,
                                  RiftBlurayDiscMetadata callback) {
    uint8_t *xml = NULL;
    int32_t size = readBlurayMetadataFile(disc, "bdmt_eng.xml", 128 * 1024, &xml);
    if (size == 0) {
        BD_DIR_H *directory = bd_open_dir(disc, "BDMV/META/DL");
        if (directory) {
            BD_DIRENT entry;
            while (directory->read(directory, &entry) == 0) {
                if (strlen(entry.d_name) == 12 && !strncmp(entry.d_name, "bdmt_", 5) &&
                    !strcmp(entry.d_name + 8, ".xml")) {
                    size = readBlurayMetadataFile(disc, entry.d_name, 128 * 1024, &xml);
                    if (size > 0) break;
                }
            }
            directory->close(directory);
        }
    }
    callback(context, disc, info->udf_volume_id, info->disc_id, info->bdj_detected, xml, size);
    free(xml);
}

int32_t riftInspectBluray(void *context, RiftRemuxRead read, RiftRemuxSeek seek,
                         RiftBlurayTitleInfo titleInfo, RiftBlurayChapterInfo chapterInfo,
                         RiftBlurayDiscMetadata metadata) {
    BlurayInput disk = {.context = context, .read = read, .seek = seek};
    int result = openBluray(&disk);
    if (result >= 0) {
        const uint32_t count = bd_get_titles(disk.disc, TITLES_FILTER_DUP_TITLE, 0);
        const int main = bd_get_main_title(disk.disc);
        const BLURAY_DISC_INFO *info = bd_get_disc_info(disk.disc);
        readBlurayDiscMetadata(disk.disc, info, context, metadata);
        const int hasMenu = info->top_menu_supported && info->top_menu && !info->top_menu->bdj;
        result = RiftBlurayNoMainTitle;
        // Put the main feature first, even on discs with many playlists.
        for (uint32_t n = 0; n < count && n <= 512; n++) {
            const uint32_t index = main < 0 ? n : n == 0 ? (uint32_t)main
                : n <= (uint32_t)main ? n - 1 : n;
            BLURAY_TITLE_INFO *title = bd_get_title_info(disk.disc, index, 0);
            if (!title) continue;
            int32_t keepReading = 1;
            if (title->duration > 0 && title->clip_count) {
                result = 0;
                int hasInteractiveGraphics = 0;
                for (uint32_t i = 0; hasMenu && i < title->clip_count; i++) {
                    if (title->clips[i].ig_stream_count) { hasInteractiveGraphics = 1; break; }
                }
                keepReading = titleInfo(context, title->playlist, title->duration / 90000.0,
                                        title->clip_count, (int)index == main, hasInteractiveGraphics);
                for (uint32_t i = 0; keepReading && i < title->chapter_count && i < 1000; i++) {
                    const uint64_t start = title->chapters[i].start;
                    if (start < title->duration) chapterInfo(context, title->playlist, i + 1, start / 90000.0);
                }
            }
            bd_free_title_info(title);
            if (!keepReading) break;
        }
    }
    if (disk.disc) bd_close(disk.disc);
    return result;
}

int32_t riftRemuxBluray(const char *playlist, void *context, int32_t discPlaylist, int32_t menuBackground,
                       const char *audioLanguage,
                       const char *alternateLanguage, double startSeconds,
                       RiftRemuxRead read, RiftRemuxSeek seek, RiftRemuxContinue keepGoing,
                       RiftRemuxAudioInfo audioInfo, RiftRemuxTimeline timeline) {
    BlurayInput disk = {.context = context, .read = read, .seek = seek, .audioLanguage = audioLanguage,
                        .alternateLanguage = alternateLanguage, .menuBackground = menuBackground};
    int result = openBluray(&disk);
    if (result < 0) goto done;
    result = RiftBlurayNoMainTitle;
    if (discPlaylist >= 0) {
        disk.title = bd_get_playlist_info(disk.disc, (uint32_t)discPlaylist, 0);
    } else if (bd_get_titles(disk.disc, TITLES_FILTER_DUP_TITLE, 0)) {
        const int main = bd_get_main_title(disk.disc);
        if (main >= 0) disk.title = bd_get_title_info(disk.disc, (uint32_t)main, 0);
    }
    if (!disk.title || !disk.title->duration || !disk.title->clip_count) goto done;
    if (!bd_select_playlist(disk.disc, disk.title->playlist)) {
        result = RiftBlurayUnreadable;
        goto done;
    }
    if (disk.title->clip_count > 1) {
        disk.clipOffsets = av_calloc(disk.title->clip_count, sizeof(*disk.clipOffsets));
        if (!disk.clipOffsets) { result = AVERROR(ENOMEM); goto done; }
        uint64_t offset = 0;
        for (unsigned i = 0; i < disk.title->clip_count; i++) {
            const BLURAY_CLIP_INFO *clip = &disk.title->clips[i];
            if (!clip->pkt_count || clip->in_time >= clip->out_time ||
                clip->start_time >= disk.title->duration) {
                result = AVERROR_INVALIDDATA;
                goto done;
            }
            disk.clipOffsets[i] = offset;
            offset += (uint64_t)clip->pkt_count * 192;
        }
        if (offset != bd_get_title_size(disk.disc)) { result = AVERROR_INVALIDDATA; goto done; }
    }
    result = remux(playlist, context, -1, 0, 0, 0, 0, -1, 0, startSeconds,
                   read, seek, keepGoing, audioInfo, timeline, NULL, &disk);

done:
    av_free(disk.clipOffsets);
    if (disk.title) bd_free_title_info(disk.title);
    if (disk.disc) bd_close(disk.disc);
    return result;
}

typedef struct {
    BlurayInput source;
    RiftBlurayMenuImage image;
    uint8_t *pixels;
    unsigned width, height;
    int showedMenu;
} BlurayMenu;

static int blurayChannel(int value) {
    return av_clip_uint8((value + 128) >> 8);
}

static void blurayDrawMenu(BlurayMenu *menu, const BD_OVERLAY *event) {
    if (!event->img || !event->palette || !event->w || !event->h) return;
    const size_t count = (size_t)event->w * event->h;
    size_t pixel = 0;
    for (const BD_PG_RLE_ELEM *run = event->img; pixel < count; run++) {
        if (!run->len || run->len > count - pixel || run->color > 255) return;
        const BD_PG_PALETTE_ENTRY color = event->palette[run->color];
        const int y = 298 * (color.Y - 16), cb = color.Cb - 128, cr = color.Cr - 128;
        const uint8_t rgba[] = {blurayChannel(y + 459 * cr),
                                blurayChannel(y - 55 * cb - 136 * cr),
                                blurayChannel(y + 541 * cb),
                                run->color == 255 ? 0 : color.T};
        for (unsigned i = 0; i < run->len; i++, pixel++) {
            const size_t x = event->x + pixel % event->w;
            const size_t y = event->y + pixel / event->w;
            if (x < menu->width && y < menu->height)
                memcpy(menu->pixels + (y * menu->width + x) * 4, rgba, 4);
        }
    }
}

static void blurayMenuOverlay(void *opaque, const BD_OVERLAY *event) {
    BlurayMenu *menu = opaque;
    if (event && event->plane != BD_OVERLAY_IG) return;
    if (!event || event->cmd == BD_OVERLAY_CLOSE || event->cmd == BD_OVERLAY_INIT) {
        av_freep(&menu->pixels);
        menu->width = menu->height = 0;
        if (!event || event->cmd == BD_OVERLAY_CLOSE) {
            menu->image(menu->source.context, NULL, 0, 0);
            return;
        }
        if (!event->w || !event->h || event->w > 3840 || event->h > 2160) return;
        menu->pixels = av_calloc((size_t)event->w * event->h, 4);
        if (!menu->pixels) return;
        menu->width = event->w;
        menu->height = event->h;
    }
    if (!menu->pixels) return;
    switch (event->cmd) {
        case BD_OVERLAY_DRAW:
            blurayDrawMenu(menu, event);
            break;
        case BD_OVERLAY_WIPE: {
            const unsigned x = FFMIN(event->x, menu->width);
            const unsigned count = FFMIN(event->w, menu->width - x);
            for (unsigned y = event->y; y < event->y + event->h && y < menu->height; y++)
                memset(menu->pixels + ((size_t)y * menu->width + x) * 4, 0, (size_t)count * 4);
            break;
        }
        case BD_OVERLAY_CLEAR:
        case BD_OVERLAY_HIDE:
            memset(menu->pixels, 0, (size_t)menu->width * menu->height * 4);
            break;
        case BD_OVERLAY_FLUSH:
            menu->showedMenu = 1;
            menu->image(menu->source.context, menu->pixels, menu->width, menu->height);
            break;
        default:
            break;
    }
}

static int blurayPlaylistHasMenu(BLURAY *disc, unsigned playlist) {
    BLURAY_TITLE_INFO *title = bd_get_playlist_info(disc, playlist, 0);
    if (!title) return 0;
    int menu = 0;
    for (unsigned i = 0; i < title->clip_count; i++) {
        if (title->clips[i].ig_stream_count) { menu = 1; break; }
    }
    bd_free_title_info(title);
    return menu;
}

int32_t riftRunBlurayMenu(void *context, RiftRemuxRead read, RiftRemuxSeek seek,
                          RiftBlurayMenuImage image, RiftBlurayMenuPlaylist playlist,
                          RiftBlurayMenuInput input) {
    BlurayMenu menu = {.source = {.context = context, .read = read, .seek = seek}, .image = image};
    int result = openBluray(&menu.source);
    BLURAY *disc = menu.source.disc;
    if (result < 0) goto done;
    const BLURAY_DISC_INFO *info = bd_get_disc_info(disc);
    result = RiftBlurayMenuUnavailable;
    if (!info->top_menu_supported || !info->top_menu || info->top_menu->bdj) goto done;
    bd_register_overlay_proc(disc, &menu, blurayMenuOverlay);
    if (!bd_play(disc) || bd_menu_call(disc, -1) <= 0) goto done;

    int selected = -1;
    unsigned logicalTitle = 0;
    int acceptSelection = 0;
    int still = 0;
    int idle = 0;
    uint8_t buffer[6144];
    for (;;) {
        const double position = bd_tell_time(disc) / 90000.0;
        int32_t x = -1, y = -1;
        int32_t key = input(context, position, still ? still : idle ? -1 : 0, &x, &y);
        if (key == -2) { result = AVERROR_EXIT; break; }
        if (key == -3) {
            if (still) bd_read_skip_still(disc);
            still = 0;
        } else if (key == -4) {
            continue;
        } else if (key >= 0) {
            still = 0;
            if (x >= 0 && y >= 0) {
                if (bd_mouse_select(disc, -1, (uint16_t)x, (uint16_t)y) > 0)
                    acceptSelection |= bd_user_input(disc, -1, BD_VK_MOUSE_ACTIVATE) >= 0;
            } else {
                const int accepted = bd_user_input(disc, -1, (uint32_t)key);
                if (key == BD_VK_ENTER) acceptSelection |= accepted >= 0;
            }
        }
        BD_EVENT event = {0};
        const int readBytes = bd_read_ext(disc, buffer, sizeof(buffer), &event);
        if (readBytes < 0) {
            if (selected >= 0) {
                playlist(context, selected, bd_tell_time(disc) / 90000.0, 1);
                result = 0;
            }
            break;
        }
        idle = readBytes == 0 && event.event == BD_EVENT_NONE;
        if (event.event == BD_EVENT_TITLE) {
            logicalTitle = event.param;
        } else if (event.event == BD_EVENT_PLAYLIST && event.param <= 99999) {
            still = 0;
            const int movie = logicalTitle > 0 && logicalTitle <= info->num_titles && info->titles &&
                info->titles[logicalTitle] && !info->titles[logicalTitle]->interactive;
            if (menu.showedMenu && acceptSelection && (movie || !blurayPlaylistHasMenu(disc, event.param))) {
                selected = (int)event.param;
            } else {
                playlist(context, (int)event.param, 0, 0);
            }
            acceptSelection = 0;
        } else if (selected >= 0 && (readBytes > 0 || event.event == BD_EVENT_CHAPTER)) {
            double start = bd_tell_time(disc) / 90000.0;
            if (event.event == BD_EVENT_CHAPTER && event.param > 0) {
                BLURAY_TITLE_INFO *title = bd_get_playlist_info(disc, (uint32_t)selected, 0);
                if (title && event.param <= title->chapter_count) {
                    start = title->chapters[event.param - 1].start / 90000.0;
                }
                if (title) bd_free_title_info(title);
            }
            playlist(context, selected, start, 1);
            result = 0;
            break;
        } else if (event.event == BD_EVENT_STILL_TIME) {
            still = (int)event.param + 1;
        } else if (event.event == BD_EVENT_ERROR || event.event == BD_EVENT_ENCRYPTED) {
            break;
        }
    }

done:
    if (disc) bd_close(disc);
    av_free(menu.pixels);
    return result;
}

int32_t riftReadSamples(void *context, int32_t audioIndex, int32_t expectedChannels, double start,
                        RiftRemuxRead read, RiftRemuxSeek seek, RiftRemuxTimeline timeline,
                        RiftSampleVideoFormat videoFormat, RiftSampleVideo video, RiftSamplePCM emit) {
    if (!isfinite(start) || start < 0 || start > INT32_MAX) return AVERROR(EINVAL);
    int result = AVERROR(ENOMEM);
    SampleAudio pcm = {.context = context, .emit = emit, .start = start, .expectedChannels = expectedChannels};
    AVFormatContext *input = avformat_alloc_context();
    AVPacket *packet = av_packet_alloc();
    uint8_t *buffer = av_malloc(64 * 1024);
    AVIOContext *io = buffer ? avio_alloc_context(buffer, 64 * 1024, 0, context, read, NULL, seek) : NULL;
    if (!input || !packet || !io) goto cleanup;
    input->pb = io;
    input->flags |= AVFMT_FLAG_CUSTOM_IO;
    input->probesize = 2 * 1024 * 1024;
    input->max_analyze_duration = 2 * AV_TIME_BASE;
    result = avformat_open_input(&input, NULL, NULL, NULL);
    if (result < 0) goto cleanup;
    result = avformat_find_stream_info(input, NULL);
    if (result < 0) goto cleanup;
    int picture = -1, sound = -1, videoCount = 0, audioCount = 0;
    for (unsigned i = 0; i < input->nb_streams; i++) {
        AVStream *stream = input->streams[i];
        if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
            videoCount++;
            if (stream->codecpar->codec_id == AV_CODEC_ID_HEVC) picture = (int)i;
        } else if (stream->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) {
            audioCount++;
            if ((audioIndex < 0 || audioIndex == (int)i) &&
                (stream->codecpar->codec_id == AV_CODEC_ID_DTS || stream->codecpar->codec_id == AV_CODEC_ID_TRUEHD)) sound = (int)i;
        }
    }
    result = AVERROR_INVALIDDATA;
    if (picture < 0 || sound < 0 || videoCount != 1 || (audioIndex < 0 && audioCount != 1)) goto cleanup;
    const AVStream *stream = input->streams[picture];
    const AVCodecParameters *format = stream->codecpar;
    // Matroska and MP4 carry the HEVC configuration record and length-prefixed video samples.
    if (format->extradata_size < 23 || format->extradata[0] != 1) goto cleanup;
    const AVRational frameRate = stream->avg_frame_rate.num > 0 ? stream->avg_frame_rate : stream->r_frame_rate;
    if (!videoFormat(context, format->extradata, format->extradata_size, format->width, format->height,
                     format->color_primaries, format->color_trc, format->color_space,
                     format->color_range == AVCOL_RANGE_JPEG, av_q2d(frameRate))) {
        result = AVERROR_EXIT;
        goto cleanup;
    }
    const int64_t origin = stream->start_time == AV_NOPTS_VALUE ? 0 : stream->start_time;
    const double scale = av_q2d(stream->time_base);
    pcm.origin = origin * scale;
    if (start > 0) {
        const int64_t keyTarget = origin + av_rescale_q((int64_t)(FFMAX(0, start - 2) * AV_TIME_BASE),
                                                       AV_TIME_BASE_Q, stream->time_base);
        result = av_seek_frame(input, picture, keyTarget, AVSEEK_FLAG_BACKWARD);
        if (result < 0) goto cleanup;
    }
    result = openAudioDecoder(&pcm.audio, input->streams[sound]);
    if (result < 0) goto cleanup;
    timeline(context, start, input->duration > 0 ? input->duration / (double)AV_TIME_BASE : 0);
    int foundKey = 0;
    while ((result = av_read_frame(input, packet)) >= 0) {
        if (packet->stream_index == picture && packet->pts != AV_NOPTS_VALUE) {
            const int key = (packet->flags & AV_PKT_FLAG_KEY) != 0;
            if (key) foundKey = 1;
            const double dts = packet->dts == AV_NOPTS_VALUE ? NAN : (packet->dts - origin) * scale;
            if (foundKey && !video(context, packet->data, packet->size, (packet->pts - origin) * scale,
                                   dts, packet->duration * scale, key)) result = AVERROR_EXIT;
        } else if (packet->stream_index == sound && foundKey) {
            result = receivePCM(&pcm, packet, input->streams[sound]->time_base);
        }
        av_packet_unref(packet);
        if (result < 0) break;
    }
    if (result == AVERROR_EOF && io->error < 0 && io->error != AVERROR_EOF)
        result = io->error;
    if (result == AVERROR_EOF && foundKey) {
        result = receivePCM(&pcm, NULL, input->streams[sound]->time_base);
        if (result >= 0 && pcm.rate) result = emitPCM(&pcm, 1);
    }

cleanup:
    av_free(pcm.converted);
    closeDecodedAudio(&pcm.audio);
    av_packet_free(&packet);
    avformat_close_input(&input);
    if (io) {
        av_freep(&io->buffer);
        avio_context_free(&io);
    } else av_free(buffer);
    return result;
}
#endif
