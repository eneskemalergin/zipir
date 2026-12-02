/* zstd peer adapter over libzstd's C API. Commands: --version, compress --level N IN OUT,
   decompress IN OUT, compress-records --level N IN OUT, and decompress-records IN OUT. A path of -
   is standard input or output. Decoding is streaming and rejects truncated input and empty input.
   Compression requests no worker threads and writes a content checksum, as the zstd command-line
   tool does by default. Record files hold items, each a little-endian u32 length followed by that
   many bytes; compress-records writes one zstd frame per item and decompress-records expects one. */

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "zstd.h"

static void die(const char *message)
{
    fprintf(stderr, "libzstd: %s\n", message);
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

static int decompress(const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    size_t in_size = ZSTD_DStreamInSize(), out_size = ZSTD_DStreamOutSize();
    char *in_buf = malloc(in_size), *out_buf = malloc(out_size);
    ZSTD_DStream *stream = ZSTD_createDStream();
    size_t read, last = 1; /* 1 until a frame completes, so empty input is refused */

    if (!in_buf || !out_buf || !stream) die("memory");
    if (ZSTD_isError(ZSTD_initDStream(stream))) die("init");
    while ((read = fread(in_buf, 1, in_size, in)) > 0) {
        ZSTD_inBuffer input = { in_buf, read, 0 };
        while (input.pos < input.size) {
            ZSTD_outBuffer output = { out_buf, out_size, 0 };
            last = ZSTD_decompressStream(stream, &output, &input);
            if (ZSTD_isError(last)) die(ZSTD_getErrorName(last));
            write_all(out_buf, output.pos, out);
        }
    }
    if (ferror(in)) die("read");
    if (last != 0) die("truncated");
    ZSTD_freeDStream(stream);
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
    size_t in_size = ZSTD_CStreamInSize(), out_size = ZSTD_CStreamOutSize();
    char *in_buf = malloc(in_size), *out_buf = malloc(out_size);
    ZSTD_CCtx *ctx = ZSTD_createCCtx();

    if (!in_buf || !out_buf || !ctx) die("memory");
    if (ZSTD_isError(ZSTD_CCtx_setParameter(ctx, ZSTD_c_compressionLevel, level))) die("level");
    if (ZSTD_isError(ZSTD_CCtx_setParameter(ctx, ZSTD_c_checksumFlag, 1))) die("checksum");
    for (;;) {
        size_t read = fread(in_buf, 1, in_size, in);
        int last = read < in_size;
        ZSTD_EndDirective mode = last ? ZSTD_e_end : ZSTD_e_continue;
        ZSTD_inBuffer input = { in_buf, read, 0 };
        size_t remaining;
        if (ferror(in)) die("read");
        do {
            ZSTD_outBuffer output = { out_buf, out_size, 0 };
            remaining = ZSTD_compressStream2(ctx, &output, &input, mode);
            if (ZSTD_isError(remaining)) die(ZSTD_getErrorName(remaining));
            write_all(out_buf, output.pos, out);
        } while (last ? remaining != 0 : input.pos < input.size);
        if (last) break;
    }
    ZSTD_freeCCtx(ctx);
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

static void bytes_append(struct bytes *buffer, const void *data, size_t count)
{
    bytes_reserve(buffer, buffer->length + count);
    memcpy(buffer->data + buffer->length, data, count);
    buffer->length += count;
}

static void die_item(size_t index, const char *message)
{
    fprintf(stderr, "libzstd: item %zu: %s\n", index, message);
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

/* One context serves every item: the parameters are set once and the session is reset before each. */
static int compress_records(int level, const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    size_t in_size = ZSTD_CStreamInSize(), out_size = ZSTD_CStreamOutSize();
    unsigned char *out_buf = malloc(out_size);
    ZSTD_CCtx *ctx = ZSTD_createCCtx();
    struct bytes item = { NULL, 0, 0 };
    struct bytes encoded = { NULL, 0, 0 };
    size_t index = 0;

    if (!out_buf || !ctx) die("memory");
    if (ZSTD_isError(ZSTD_CCtx_setParameter(ctx, ZSTD_c_compressionLevel, level))) die("level");
    if (ZSTD_isError(ZSTD_CCtx_setParameter(ctx, ZSTD_c_checksumFlag, 1))) die("checksum");
    while (read_record(in, &item, index)) {
        size_t offset = 0;
        encoded.length = 0;
        if (ZSTD_isError(ZSTD_CCtx_reset(ctx, ZSTD_reset_session_only))) die("reset");
        for (;;) {
            size_t chunk = item.length - offset < in_size ? item.length - offset : in_size;
            int last = offset + chunk == item.length;
            ZSTD_EndDirective mode = last ? ZSTD_e_end : ZSTD_e_continue;
            ZSTD_inBuffer input = { item.data + offset, chunk, 0 };
            size_t remaining;
            do {
                ZSTD_outBuffer output = { out_buf, out_size, 0 };
                remaining = ZSTD_compressStream2(ctx, &output, &input, mode);
                if (ZSTD_isError(remaining)) die_item(index, ZSTD_getErrorName(remaining));
                bytes_append(&encoded, out_buf, output.pos);
            } while (last ? remaining != 0 : input.pos < input.size);
            offset += chunk;
            if (last) break;
        }
        write_record(out, encoded.data, encoded.length, index);
        index++;
    }
    ZSTD_freeCCtx(ctx);
    free(item.data);
    free(encoded.data);
    free(out_buf);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

/* Each item is one frame, decoded with one context whose session is reset before each item. */
static int decompress_records(const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb");
    FILE *out = open_path(out_path, "wb");
    size_t out_size = ZSTD_DStreamOutSize();
    unsigned char *out_buf = malloc(out_size);
    ZSTD_DCtx *ctx = ZSTD_createDCtx();
    struct bytes item = { NULL, 0, 0 };
    struct bytes plain = { NULL, 0, 0 };
    size_t index = 0;

    if (!out_buf || !ctx) die("memory");
    while (read_record(in, &item, index)) {
        ZSTD_inBuffer input = { item.data, item.length, 0 };
        size_t remaining = 1; /* 1 until the frame completes, so an empty item is refused */
        if (ZSTD_isError(ZSTD_DCtx_reset(ctx, ZSTD_reset_session_only))) die("reset");
        plain.length = 0;
        while (remaining != 0) {
            ZSTD_outBuffer output = { out_buf, out_size, 0 };
            remaining = ZSTD_decompressStream(ctx, &output, &input);
            if (ZSTD_isError(remaining)) die_item(index, ZSTD_getErrorName(remaining));
            bytes_append(&plain, out_buf, output.pos);
            if (remaining != 0 && input.pos == input.size && output.pos < output.size) {
                die_item(index, "truncated zstd frame");
            }
        }
        if (input.pos != input.size) die_item(index, "trailing zstd data");
        write_record(out, plain.data, plain.length, index);
        index++;
    }
    ZSTD_freeDCtx(ctx);
    free(item.data);
    free(plain.data);
    free(out_buf);
    close_path(out, out_path);
    if (in != stdin) fclose(in);
    return 0;
}

static int usage(void)
{
    die("usage: libzstd --version | compress --level N IN OUT | decompress IN OUT | "
        "compress-records --level N IN OUT | decompress-records IN OUT");
    return 1;
}

int main(int argc, char **argv)
{
    char *end = NULL;
    long level;

    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        printf("libzstd %s\n", ZSTD_versionString());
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
