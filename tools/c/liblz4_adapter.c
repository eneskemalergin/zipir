/* LZ4 peer adapter over liblz4's frame API. -DZIPIR_AOCL makes it the peer of AMD's copy of that
   library in AOCL-Compression, which has the same API. Commands: --version, compress --level N IN OUT,
   decompress IN OUT, compress-records --level N IN OUT, and decompress-records IN OUT. A path of -
   is standard input or output. Decoding is streaming and rejects truncated input and empty input.
   Compression writes a content checksum and independent blocks, of 64 KiB at level 1 and of 4 MiB
   above it. Record files hold items, each a little-endian u32 length followed by that
   many bytes; compress-records writes one frame per item and decompress-records expects one. */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "lz4.h"
#include "lz4frame.h"
#include "lz4frame_static.h"
#ifdef ZIPIR_AOCL
#include "aocl_compression.h"
#define NAME "aocl-lz4"
#else
#define NAME "liblz4"
#endif

enum { PIECE = 64 * 1024 };

static void die(const char *message)
{
    fprintf(stderr, NAME ": %s\n", message);
    exit(1);
}

static FILE *open_path(const char *path, const char *mode)
{
    FILE *file;
    if (strcmp(path, "-") == 0) return mode[0] == 'r' ? stdin : stdout;
    file = fopen(path, mode);
    if (!file) die(path);
    return file;
}

static void close_path(FILE *file, const char *path)
{
    if (strcmp(path, "-") == 0) {
        if (fflush(file) != 0) die("write");
    } else if (fclose(file) != 0) {
        die(path);
    }
}

static void write_all(const void *data, size_t size, FILE *out)
{
    if (fwrite(data, 1, size, out) != size) die("write");
}

static LZ4F_preferences_t preferences(int level)
{
    LZ4F_preferences_t prefs = LZ4F_INIT_PREFERENCES;
    prefs.frameInfo.blockSizeID = level <= 1 ? LZ4F_max64KB : LZ4F_max4MB;
    prefs.frameInfo.blockMode = LZ4F_blockIndependent;
    prefs.frameInfo.contentChecksumFlag = LZ4F_contentChecksumEnabled;
    prefs.compressionLevel = level;
    return prefs;
}

static int decompress(const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    char *in_buf = malloc(PIECE), *out_buf = malloc(PIECE);
    LZ4F_dctx *ctx = NULL;
    size_t read, last = 1; /* 1 until a frame completes, so empty input is refused */

    if (!in_buf || !out_buf || LZ4F_isError(LZ4F_createDecompressionContext(&ctx, LZ4F_VERSION))) die("memory");
    while ((read = fread(in_buf, 1, PIECE, in)) > 0) {
        size_t at = 0, made;
        do {
            size_t taken = read - at;
            made = PIECE;
            last = LZ4F_decompress(ctx, out_buf, &made, in_buf + at, &taken, NULL);
            if (LZ4F_isError(last)) die(LZ4F_getErrorName(last));
            write_all(out_buf, made, out);
            at += taken;
        } while (at < read || (made == PIECE && last != 0));
    }
    if (ferror(in)) die("read");
    if (last != 0) die("truncated");
    LZ4F_freeDecompressionContext(ctx);
    free(in_buf);
    free(out_buf);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

static int compress(int level, const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    LZ4F_preferences_t prefs = preferences(level);
    size_t out_size = LZ4F_compressBound(PIECE, &prefs) + LZ4F_HEADER_SIZE_MAX;
    char *in_buf = malloc(PIECE), *out_buf = malloc(out_size);
    LZ4F_cctx *ctx = NULL;
    size_t read, size;

    if (!in_buf || !out_buf || LZ4F_isError(LZ4F_createCompressionContext(&ctx, LZ4F_VERSION))) die("memory");
    size = LZ4F_compressBegin(ctx, out_buf, out_size, &prefs);
    if (LZ4F_isError(size)) die(LZ4F_getErrorName(size));
    write_all(out_buf, size, out);
    while ((read = fread(in_buf, 1, PIECE, in)) > 0) {
        size = LZ4F_compressUpdate(ctx, out_buf, out_size, in_buf, read, NULL);
        if (LZ4F_isError(size)) die(LZ4F_getErrorName(size));
        write_all(out_buf, size, out);
    }
    if (ferror(in)) die("read");
    size = LZ4F_compressEnd(ctx, out_buf, out_size, NULL);
    if (LZ4F_isError(size)) die(LZ4F_getErrorName(size));
    write_all(out_buf, size, out);
    LZ4F_freeCompressionContext(ctx);
    free(in_buf);
    free(out_buf);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

struct bytes
{
    unsigned char *data;
    size_t length;
    size_t capacity;
};

enum { RECORD_CHUNK = 64 * 1024 };

static void bytes_reserve(struct bytes *buffer, size_t capacity)
{
    size_t grown = buffer->capacity == 0 ? RECORD_CHUNK : buffer->capacity;
    unsigned char *next;
    if (buffer->data && capacity <= buffer->capacity) return;
    while (grown < capacity) grown *= 2;
    next = realloc(buffer->data, grown);
    if (!next) die("memory");
    buffer->data = next;
    buffer->capacity = grown;
}

static void die_item(size_t index, const char *message)
{
    fprintf(stderr, NAME ": item %zu: %s\n", index, message);
    exit(1);
}

/* Reads the next item into ITEM. Returns 0 at the end of the file. */
static int read_record(FILE *in, struct bytes *item, size_t index)
{
    unsigned char header[4];
    size_t got = fread(header, 1, sizeof header, in);
    size_t size, done;

    if (ferror(in)) die_item(index, "input read failed");
    if (got == 0) return 0;
    if (got != sizeof header) die_item(index, "truncated record length");
    size = (size_t)header[0] | (size_t)header[1] << 8 | (size_t)header[2] << 16 | (size_t)header[3] << 24;
    item->length = 0;
    bytes_reserve(item, 0);
    while (item->length < size) {
        size_t want = size - item->length < RECORD_CHUNK ? size - item->length : RECORD_CHUNK;
        bytes_reserve(item, item->length + want);
        done = fread(item->data + item->length, 1, want, in);
        item->length += done;
        if (done < want) {
            if (ferror(in)) die_item(index, "input read failed");
            die_item(index, "truncated record body");
        }
    }
    return 1;
}

static void write_record(FILE *out, const unsigned char *data, size_t length, size_t index)
{
    unsigned char header[4];
    if (length > UINT32_MAX) die_item(index, "record longer than 4 GiB");
    header[0] = (unsigned char)(length & 0xff);
    header[1] = (unsigned char)((length >> 8) & 0xff);
    header[2] = (unsigned char)((length >> 16) & 0xff);
    header[3] = (unsigned char)((length >> 24) & 0xff);
    if (fwrite(header, 1, sizeof header, out) != sizeof header ||
        (length != 0 && fwrite(data, 1, length, out) != length)) {
        die_item(index, "output write failed");
    }
}

/* One context serves every item. */
static int compress_records(int level, const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    LZ4F_preferences_t prefs = preferences(level);
    LZ4F_cctx *ctx = NULL;
    struct bytes item = { NULL, 0, 0 };
    struct bytes encoded = { NULL, 0, 0 };
    size_t index = 0;

    if (LZ4F_isError(LZ4F_createCompressionContext(&ctx, LZ4F_VERSION))) die("memory");
    while (read_record(in, &item, index)) {
        bytes_reserve(&encoded, LZ4F_compressFrameBound(item.length, &prefs));
        encoded.length = LZ4F_compressFrame_usingCDict(ctx, encoded.data, encoded.capacity, item.data, item.length, NULL, &prefs);
        if (LZ4F_isError(encoded.length)) die_item(index, LZ4F_getErrorName(encoded.length));
        write_record(out, encoded.data, encoded.length, index);
        index++;
    }
    LZ4F_freeCompressionContext(ctx);
    free(item.data);
    free(encoded.data);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

/* Each item is one frame, decoded with one context that is reset before each item. */
static int decompress_records(const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    LZ4F_dctx *ctx = NULL;
    struct bytes item = { NULL, 0, 0 };
    struct bytes plain = { NULL, 0, 0 };
    size_t index = 0;

    if (LZ4F_isError(LZ4F_createDecompressionContext(&ctx, LZ4F_VERSION))) die("memory");
    while (read_record(in, &item, index)) {
        size_t at = 0, remaining = 1; /* 1 until the frame completes, so an empty item is refused */
        LZ4F_resetDecompressionContext(ctx);
        plain.length = 0;
        while (remaining != 0) {
            size_t taken = item.length - at, made;
            bytes_reserve(&plain, plain.length + PIECE);
            made = plain.capacity - plain.length;
            remaining = LZ4F_decompress(ctx, plain.data + plain.length, &made, item.data + at, &taken, NULL);
            if (LZ4F_isError(remaining)) die_item(index, LZ4F_getErrorName(remaining));
            at += taken;
            plain.length += made;
            if (remaining != 0 && taken == 0 && made == 0) die_item(index, "truncated LZ4 frame");
        }
        if (at != item.length) die_item(index, "trailing LZ4 data");
        write_record(out, plain.data, plain.length, index);
        index++;
    }
    LZ4F_freeDecompressionContext(ctx);
    free(item.data);
    free(plain.data);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

static int usage(void)
{
    die("usage: " NAME " --version | compress --level N IN OUT | decompress IN OUT | "
        "compress-records --level N IN OUT | decompress-records IN OUT");
    return 1;
}

int main(int argc, char **argv)
{
    char *end = NULL;
    long level;

    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
#ifdef ZIPIR_AOCL
        puts(AOCL_COMPRESSION_LIBRARY_VERSION);
#else
        printf(NAME " %s\n", LZ4_versionString());
#endif
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "decompress") == 0) return decompress(argv[2], argv[3]);
    if (argc == 6 && strcmp(argv[1], "compress") == 0 && strcmp(argv[2], "--level") == 0) {
        level = strtol(argv[3], &end, 10);
        if (*argv[3] == '\0' || *end != '\0') return usage();
        return compress((int)level, argv[4], argv[5]);
    }
    if (argc == 4 && strcmp(argv[1], "decompress-records") == 0) return decompress_records(argv[2], argv[3]);
    if (argc == 6 && strcmp(argv[1], "compress-records") == 0 && strcmp(argv[2], "--level") == 0) {
        level = strtol(argv[3], &end, 10);
        if (*argv[3] == '\0' || *end != '\0') return usage();
        return compress_records((int)level, argv[4], argv[5]);
    }
    return usage();
}
