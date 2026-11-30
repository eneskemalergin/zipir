/* zstd peer adapter over libzstd's C API. Commands: --version, compress --level N IN OUT, and
   decompress IN OUT. A path of - is standard input or output. Decoding is streaming and rejects
   truncated input and empty input. Compression requests no worker threads and writes a content
   checksum, as the zstd command-line tool does by default. */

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

static int usage(void)
{
    die("usage: libzstd --version | compress --level N IN OUT | decompress IN OUT");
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
    return usage();
}
