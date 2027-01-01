// Native Windows caption rendering (stb_truetype) and RGB24 PNG encoding (libavcodec).
// All caption text is generated from frame indices, times and peaks. Layout, validation
// and PNG publication match tools/frames/image.c (Linux/FreeType) so the same parity
// checks apply on Windows.
#include <windows.h>

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wall"
#pragma clang diagnostic ignored "-Wextra"
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wsign-compare"
#pragma clang diagnostic ignored "-Wmissing-field-initializers"
#pragma clang diagnostic ignored "-Wunused-but-set-variable"
#pragma clang diagnostic ignored "-Wunused-variable"
#pragma clang diagnostic ignored "-Wcast-qual"
#pragma clang diagnostic ignored "-Wimplicit-fallthrough"
#define STB_TRUETYPE_IMPLEMENTATION
#include "vendor/stb_truetype.h"
#pragma clang diagnostic pop

#include <libavcodec/avcodec.h>

extern void bloodshot_frames_win_init(void);

enum {
    FRAMES_BAR_HEIGHT = 40,
    FRAMES_MAX_LABEL_WIDTH = 512,
    FRAMES_MAX_POINTS = 18,
    FRAMES_MAX_TEXT = 128,
    FRAMES_BG_R = 0x19,
    FRAMES_BG_G = 0x1a,
    FRAMES_BG_B = 0x1c,
};

static int64_t floor_div(int64_t a, int64_t b) {
    int64_t q = a / b;
    int64_t r = a % b;
    return (r < 0) ? (q - 1) : q;
}

static size_t decode_utf8(const uint8_t *text, size_t len, uint32_t *out, size_t cap) {
    size_t i = 0;
    size_t count = 0;
    while (i < len) {
        if (count >= cap) return 0;
        const uint8_t b0 = text[i];
        uint32_t cp = 0;
        size_t step = 0;
        if (b0 < 0x80u) {
            cp = b0;
            step = 1;
        } else if (b0 >= 0xC2u && b0 <= 0xDFu) {
            if (i + 1 >= len || (text[i + 1] & 0xC0u) != 0x80u) return 0;
            cp = ((uint32_t)(b0 & 0x1Fu) << 6) | (uint32_t)(text[i + 1] & 0x3Fu);
            step = 2;
        } else if (b0 >= 0xE0u && b0 <= 0xEFu) {
            if (i + 2 >= len || (text[i + 1] & 0xC0u) != 0x80u ||
                (text[i + 2] & 0xC0u) != 0x80u) return 0;
            cp = ((uint32_t)(b0 & 0x0Fu) << 12) |
                 ((uint32_t)(text[i + 1] & 0x3Fu) << 6) |
                 (uint32_t)(text[i + 2] & 0x3Fu);
            if (cp < 0x800u || (cp >= 0xD800u && cp <= 0xDFFFu)) return 0;
            step = 3;
        } else if (b0 >= 0xF0u && b0 <= 0xF4u) {
            if (i + 3 >= len || (text[i + 1] & 0xC0u) != 0x80u ||
                (text[i + 2] & 0xC0u) != 0x80u || (text[i + 3] & 0xC0u) != 0x80u) return 0;
            cp = ((uint32_t)(b0 & 0x07u) << 18) |
                 ((uint32_t)(text[i + 1] & 0x3Fu) << 12) |
                 ((uint32_t)(text[i + 2] & 0x3Fu) << 6) |
                 (uint32_t)(text[i + 3] & 0x3Fu);
            if (cp < 0x10000u || cp > 0x10FFFFu) return 0;
            step = 4;
        } else {
            return 0;
        }
        out[count++] = cp;
        i += step;
    }
    return count;
}

static void blend_alpha(const uint8_t *bitmap, int bw, int bh,
                        int64_t gx, int64_t gy, uint8_t *pixels, size_t width) {
    for (int row = 0; row < bh; ++row) {
        const int64_t dst_y = gy + (int64_t)row;
        if (dst_y < 0 || dst_y >= FRAMES_BAR_HEIGHT) continue;
        for (int col = 0; col < bw; ++col) {
            const uint32_t alpha = bitmap[(size_t)row * (size_t)bw + (size_t)col];
            if (alpha == 0) continue;
            const int64_t dst_x = gx + (int64_t)col;
            if (dst_x < 0 || dst_x >= (int64_t)width) continue;
            uint8_t *dst = pixels + ((size_t)dst_y * width + (size_t)dst_x) * 3u;
            const uint32_t inv = 255u - alpha;
            dst[0] = (uint8_t)((dst[0] * inv + 255u * alpha + 127u) / 255u);
            dst[1] = (uint8_t)((dst[1] * inv + 255u * alpha + 127u) / 255u);
            dst[2] = (uint8_t)((dst[2] * inv + 255u * alpha + 127u) / 255u);
        }
    }
}

static unsigned char *read_font_file(const char *path) {
    wchar_t wide[4096];
    const int wn = MultiByteToWideChar(CP_UTF8, 0, path, -1, wide, (int)(sizeof wide / sizeof wide[0]));
    FILE *file = (wn > 0) ? _wfopen(wide, L"rb") : fopen(path, "rb");
    if (!file) return NULL;
    unsigned char *data = NULL;
    if (_fseeki64(file, 0, SEEK_END) == 0) {
        const int64_t size = _ftelli64(file);
        if (size > 0 && size <= 64 * 1024 * 1024 && _fseeki64(file, 0, SEEK_SET) == 0) {
            data = (unsigned char *)malloc((size_t)size);
            if (data && fread(data, 1, (size_t)size, file) != (size_t)size) {
                free(data);
                data = NULL;
            }
        }
    }
    fclose(file);
    return data;
}

typedef struct {
    char path[4096];
    unsigned char *ttf;
    stbtt_fontinfo info;
    bool loaded;
} CachedWinFont;

static _Thread_local CachedWinFont g_win_font;

static bool load_cached_font(const char *font_path, stbtt_fontinfo *out_info) {
    if (g_win_font.loaded && strcmp(g_win_font.path, font_path) == 0) {
        *out_info = g_win_font.info;
        return true;
    }
    unsigned char *ttf = read_font_file(font_path);
    if (!ttf) return false;
    stbtt_fontinfo info;
    const int offset = stbtt_GetFontOffsetForIndex(ttf, 0);
    if (offset < 0 || !stbtt_InitFont(&info, ttf, offset)) {
        free(ttf);
        return false;
    }
    free(g_win_font.ttf);
    g_win_font.ttf = ttf;
    g_win_font.info = info;
    snprintf(g_win_font.path, sizeof(g_win_font.path), "%s", font_path);
    g_win_font.loaded = true;
    *out_info = info;
    return true;
}

uint64_t bloodshot_frames_label(const uint8_t *path, size_t n, const uint8_t *text, size_t len,
                                uint64_t width, uint64_t points, uint8_t *pixels, size_t capacity) {
    if (!path || !n || n >= 4096 || memchr(path, 0, n) || !text || !len || len >= FRAMES_MAX_TEXT ||
        memchr(text, 0, len) || !pixels || !width || width > FRAMES_MAX_LABEL_WIDTH ||
        !points || points > FRAMES_MAX_POINTS ||
        capacity != (size_t)width * FRAMES_BAR_HEIGHT * 3u) return 0;
    bloodshot_frames_win_init();

    uint32_t codepoints[FRAMES_MAX_TEXT];
    const size_t count = decode_utf8(text, len, codepoints, FRAMES_MAX_TEXT);
    if (count == 0) return 0;

    char font_path[4096];
    memcpy(font_path, path, n);
    font_path[n] = 0;

    stbtt_fontinfo info;
    uint64_t ok = 0;
    unsigned char *bitmap = NULL;
    size_t bitmap_cap = 0;
    if (!load_cached_font(font_path, &info)) goto done;

    const float scale = stbtt_ScaleForPixelHeight(&info, (float)points);
    int ascent = 0;
    int descent = 0;
    int line_gap = 0;
    stbtt_GetFontVMetrics(&info, &ascent, &descent, &line_gap);
    const float asc_px = (float)ascent * scale;
    const float desc_px = (float)descent * scale;
    const int has_kern = (info.kern != 0 || info.gpos != 0);

    int glyphs[FRAMES_MAX_TEXT];
    int64_t total_units = 0;
    int prev = 0;
    for (size_t i = 0; i < count; ++i) {
        const int glyph = stbtt_FindGlyphIndex(&info, (int)codepoints[i]);
        glyphs[i] = glyph;
        if (has_kern && prev && glyph) {
            total_units += stbtt_GetGlyphKernAdvance(&info, prev, glyph);
        }
        int adv = 0;
        int lsb = 0;
        stbtt_GetGlyphHMetrics(&info, glyph, &adv, &lsb);
        total_units += adv;
        prev = glyph;
    }

    const size_t w = (size_t)width;
    const size_t total_px = w * FRAMES_BAR_HEIGHT;
    for (size_t i = 0; i < total_px; ++i) {
        pixels[i * 3u + 0u] = FRAMES_BG_R;
        pixels[i * 3u + 1u] = FRAMES_BG_G;
        pixels[i * 3u + 2u] = FRAMES_BG_B;
    }

    // Center horizontally and vertically on the typographic line box, matching
    // tools/frames/image.c and image_mac.m.
    const int64_t line_w = (int64_t)floorf((float)total_units * scale + 0.5f);
    float pen_x = (float)floor_div((int64_t)w - line_w, 2);
    const int64_t baseline_y =
        (int64_t)floorf(((float)FRAMES_BAR_HEIGHT + asc_px + desc_px + 1.0f) / 2.0f);

    prev = 0;
    for (size_t i = 0; i < count; ++i) {
        const int glyph = glyphs[i];
        if (has_kern && prev && glyph) {
            pen_x += (float)stbtt_GetGlyphKernAdvance(&info, prev, glyph) * scale;
        }
        const float whole = floorf(pen_x);
        const float shift_x = pen_x - whole;
        int ix0 = 0, iy0 = 0, ix1 = 0, iy1 = 0;
        stbtt_GetGlyphBitmapBoxSubpixel(&info, glyph, scale, scale, shift_x, 0.0f, &ix0, &iy0, &ix1, &iy1);
        const int bw = ix1 - ix0;
        const int bh = iy1 - iy0;
        if (bw > 0 && bh > 0) {
            const size_t need = (size_t)bw * (size_t)bh;
            if (need > bitmap_cap) {
                unsigned char *next = (unsigned char *)realloc(bitmap, need);
                if (!next) goto done;
                bitmap = next;
                bitmap_cap = need;
            }
            memset(bitmap, 0, need);
            stbtt_MakeGlyphBitmapSubpixel(&info, bitmap, bw, bh, bw, scale, scale, shift_x, 0.0f, glyph);
            blend_alpha(bitmap, bw, bh, (int64_t)whole + (int64_t)ix0, baseline_y + (int64_t)iy0, pixels, w);
        }
        int adv = 0;
        int lsb = 0;
        stbtt_GetGlyphHMetrics(&info, glyph, &adv, &lsb);
        pen_x += (float)adv * scale;
        prev = glyph;
    }
    ok = 1;

done:
    free(bitmap);
    return ok;
}

// One encoder, one RGB24 image. Keep publication in Blood so a failed
// conversion or encode never replaces the previous PNG.
uint64_t bloodshot_frames_png(uint64_t width, uint64_t height, const uint8_t *pixels,
                              size_t size, uint8_t *output, size_t capacity) {
    if (!width || !height || width > 16384 || height > 16384 || width * height > 40000000 ||
        !pixels || size != width * height * 3 || !output || !capacity) return 0;
    bloodshot_frames_win_init();
    const AVCodec *png = avcodec_find_encoder(AV_CODEC_ID_PNG);
    if (!png) return 0;
    AVCodecContext *ctx = avcodec_alloc_context3(png);
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    size_t n = 0;
    if (!ctx || !frame || !packet) goto done;
    ctx->pix_fmt = AV_PIX_FMT_RGB24;
    ctx->width = (int)width;
    ctx->height = (int)height;
    ctx->time_base = (AVRational){1, 1};
    ctx->thread_count = 1;
    ctx->compression_level = 3;
    if (avcodec_open2(ctx, png, NULL) < 0) goto done;
    frame->format = ctx->pix_fmt;
    frame->width = ctx->width;
    frame->height = ctx->height;
    frame->data[0] = (uint8_t *)pixels;
    frame->linesize[0] = ctx->width * 3;
    frame->pts = 0;
    if (avcodec_send_frame(ctx, frame) < 0 || avcodec_receive_packet(ctx, packet) < 0 ||
        packet->size <= 0 || (size_t)packet->size > capacity) goto done;
    n = (size_t)packet->size;
    memcpy(output, packet->data, n);
done:
    av_frame_free(&frame);
    av_packet_free(&packet);
    avcodec_free_context(&ctx);
    return n;
}
