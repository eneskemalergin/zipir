#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* zlib container by default; -DZIPIR_RAW selects raw DEFLATE (windowBits -15, no header or trailer). */
#if defined(ZIPIR_RAW)
#define ZIPIR_WINDOW_BITS (-15)
#define ZIPIR_FORMAT_NAME "deflate"
#else
#define ZIPIR_WINDOW_BITS 15
#define ZIPIR_FORMAT_NAME "zlib"
#endif

#if defined(ZIPIR_ZLIB_NG_NATIVE)
#include <zlib-ng.h>
#define ZIPIR_STREAM zng_stream
#define ZIPIR_INFLATE_INIT2 zng_inflateInit2
#define ZIPIR_INFLATE_END zng_inflateEnd
#define ZIPIR_INFLATE zng_inflate
#define ZIPIR_DEFLATE_INIT2 zng_deflateInit2
#define ZIPIR_DEFLATE_END zng_deflateEnd
#define ZIPIR_DEFLATE zng_deflate
#define ZIPIR_DEFLATE_RESET zng_deflateReset
#define ZIPIR_INFLATE_RESET zng_inflateReset
#define ZIPIR_OK Z_OK
#define ZIPIR_STREAM_END Z_STREAM_END
#define ZIPIR_NO_FLUSH Z_NO_FLUSH
#define ZIPIR_VERSION_TEXT ZLIBNG_VERSION
#else
#include <zlib.h>
#define ZIPIR_STREAM z_stream
#define ZIPIR_INFLATE_INIT2 inflateInit2
#define ZIPIR_INFLATE_END inflateEnd
#define ZIPIR_INFLATE inflate
#define ZIPIR_DEFLATE_INIT2 deflateInit2
#define ZIPIR_DEFLATE_END deflateEnd
#define ZIPIR_DEFLATE deflate
#define ZIPIR_DEFLATE_RESET deflateReset
#define ZIPIR_INFLATE_RESET inflateReset
#define ZIPIR_OK Z_OK
#define ZIPIR_STREAM_END Z_STREAM_END
#define ZIPIR_NO_FLUSH Z_NO_FLUSH
#define ZIPIR_VERSION_TEXT zlibVersion()
#endif

enum {
    IO_BUFFER_SIZE = 64 * 1024,
};

static int is_dash(const char *path) {
    return strcmp(path, "-") == 0;
}

static int open_input(const char *path, FILE **file) {
    if (is_dash(path)) {
        *file = stdin;
        return 0;
    }
    *file = fopen(path, "rb");
    if (*file == NULL) {
        fprintf(stderr, "zlib-adapter: cannot open input %s: %s\n", path, strerror(errno));
        return 1;
    }
    return 0;
}

static int open_output(const char *path, FILE **file) {
    if (is_dash(path)) {
        *file = stdout;
        return 0;
    }
    *file = fopen(path, "wb");
    if (*file == NULL) {
        fprintf(stderr, "zlib-adapter: cannot open output %s: %s\n", path, strerror(errno));
        return 1;
    }
    return 0;
}

static void close_file(FILE *file, const char *path) {
    if (!is_dash(path)) fclose(file);
}

static int trailing_data(FILE *input, ZIPIR_STREAM *stream) {
    int next;
    if (stream->avail_in != 0) {
        fprintf(stderr, "zlib-adapter: trailing " ZIPIR_FORMAT_NAME " data\n");
        return 1;
    }
    next = fgetc(input);
    if (next != EOF) {
        fprintf(stderr, "zlib-adapter: trailing " ZIPIR_FORMAT_NAME " data\n");
        return 1;
    }
    if (ferror(input)) {
        fprintf(stderr, "zlib-adapter: input read failed\n");
        return 1;
    }
    return 0;
}

static int stream_decompress(FILE *input, FILE *output) {
    unsigned char input_buffer[IO_BUFFER_SIZE];
    unsigned char output_buffer[IO_BUFFER_SIZE];
    ZIPIR_STREAM stream;
    int result;

    memset(&stream, 0, sizeof(stream));
    result = ZIPIR_INFLATE_INIT2(&stream, ZIPIR_WINDOW_BITS);
    if (result != ZIPIR_OK) {
        fprintf(stderr, "zlib-adapter: inflateInit failed: %d\n", result);
        return 1;
    }

    for (;;) {
        size_t read_count = fread(input_buffer, 1, sizeof(input_buffer), input);
        if (ferror(input)) {
            fprintf(stderr, "zlib-adapter: input read failed\n");
            ZIPIR_INFLATE_END(&stream);
            return 1;
        }
        if (read_count == 0) {
            fprintf(stderr, "zlib-adapter: truncated " ZIPIR_FORMAT_NAME " stream\n");
            ZIPIR_INFLATE_END(&stream);
            return 1;
        }

        stream.next_in = input_buffer;
        stream.avail_in = (uInt)read_count;
        do {
            size_t written;
            stream.next_out = output_buffer;
            stream.avail_out = (uInt)sizeof(output_buffer);
            result = ZIPIR_INFLATE(&stream, ZIPIR_NO_FLUSH);
            written = sizeof(output_buffer) - stream.avail_out;
            if (written != 0 && fwrite(output_buffer, 1, written, output) != written) {
                fprintf(stderr, "zlib-adapter: output write failed\n");
                ZIPIR_INFLATE_END(&stream);
                return 1;
            }
            if (result == ZIPIR_STREAM_END) {
                int trailing = trailing_data(input, &stream);
                ZIPIR_INFLATE_END(&stream);
                return trailing == 0 ? 0 : 1;
            }
            if (result != ZIPIR_OK) {
                fprintf(stderr, "zlib-adapter: inflate failed: %d\n", result);
                ZIPIR_INFLATE_END(&stream);
                return 1;
            }
        } while (stream.avail_in != 0);
    }
}

/* Streaming compression: default memLevel 8 and strategy, the same settings as each library's CLI. */
static int stream_compress(FILE *input, FILE *output, int level) {
    unsigned char input_buffer[IO_BUFFER_SIZE];
    unsigned char output_buffer[IO_BUFFER_SIZE];
    ZIPIR_STREAM stream;
    int result;
    int flush;

    memset(&stream, 0, sizeof(stream));
    result = ZIPIR_DEFLATE_INIT2(&stream, level, Z_DEFLATED, ZIPIR_WINDOW_BITS, 8, Z_DEFAULT_STRATEGY);
    if (result != ZIPIR_OK) {
        fprintf(stderr, "zlib-adapter: deflateInit2 failed: %d\n", result);
        return 1;
    }

    do {
        size_t read_count = fread(input_buffer, 1, sizeof(input_buffer), input);
        if (ferror(input)) {
            fprintf(stderr, "zlib-adapter: input read failed\n");
            ZIPIR_DEFLATE_END(&stream);
            return 1;
        }
        flush = feof(input) ? Z_FINISH : ZIPIR_NO_FLUSH;
        stream.next_in = input_buffer;
        stream.avail_in = (uInt)read_count;
        do {
            size_t written;
            stream.next_out = output_buffer;
            stream.avail_out = (uInt)sizeof(output_buffer);
            result = ZIPIR_DEFLATE(&stream, flush);
            if (result != ZIPIR_OK && result != ZIPIR_STREAM_END && result != Z_BUF_ERROR) {
                fprintf(stderr, "zlib-adapter: deflate failed: %d\n", result);
                ZIPIR_DEFLATE_END(&stream);
                return 1;
            }
            written = sizeof(output_buffer) - stream.avail_out;
            if (written != 0 && fwrite(output_buffer, 1, written, output) != written) {
                fprintf(stderr, "zlib-adapter: output write failed\n");
                ZIPIR_DEFLATE_END(&stream);
                return 1;
            }
        } while (stream.avail_out == 0);
    } while (flush != Z_FINISH);
    ZIPIR_DEFLATE_END(&stream);
    if (result != ZIPIR_STREAM_END) {
        fprintf(stderr, "zlib-adapter: deflate did not finish: %d\n", result);
        return 1;
    }
    return 0;
}

/* Record files hold items, each a little-endian u32 length followed by that many bytes. Item indexes count from 0. */
struct bytes {
    unsigned char *data;
    size_t length;
    size_t capacity;
};

static int bytes_reserve(struct bytes *buffer, size_t capacity) {
    size_t grown = buffer->capacity == 0 ? IO_BUFFER_SIZE : buffer->capacity;
    unsigned char *next;
    if (buffer->data != NULL && capacity <= buffer->capacity) return 0;
    while (grown < capacity) {
        if (grown > SIZE_MAX / 2) return 1;
        grown *= 2;
    }
    next = realloc(buffer->data, grown);
    if (next == NULL) return 1;
    buffer->data = next;
    buffer->capacity = grown;
    return 0;
}

static int bytes_append(struct bytes *buffer, const void *data, size_t count) {
    if (count > SIZE_MAX - buffer->length) return 1;
    if (bytes_reserve(buffer, buffer->length + count) != 0) return 1;
    memcpy(buffer->data + buffer->length, data, count);
    buffer->length += count;
    return 0;
}

/* Returns 1 with the next item in ITEM, 0 at the end of the file, and -1 after a malformed or unreadable record. */
static int read_record(FILE *input, struct bytes *item, size_t index) {
    unsigned char header[4];
    size_t got = fread(header, 1, sizeof(header), input);
    uint32_t size;

    if (ferror(input)) {
        fprintf(stderr, "zlib-adapter: item %zu: input read failed\n", index);
        return -1;
    }
    if (got == 0) return 0;
    if (got != sizeof(header)) {
        fprintf(stderr, "zlib-adapter: item %zu: truncated record length\n", index);
        return -1;
    }
    size = (uint32_t)header[0] | (uint32_t)header[1] << 8 | (uint32_t)header[2] << 16 | (uint32_t)header[3] << 24;
    item->length = 0;
    if (bytes_reserve(item, 0) != 0) {
        fprintf(stderr, "zlib-adapter: item %zu: allocation failed\n", index);
        return -1;
    }
    while (item->length < size) {
        size_t want = size - item->length;
        size_t read_count;
        if (want > IO_BUFFER_SIZE) want = IO_BUFFER_SIZE;
        if (bytes_reserve(item, item->length + want) != 0) {
            fprintf(stderr, "zlib-adapter: item %zu: allocation failed\n", index);
            return -1;
        }
        read_count = fread(item->data + item->length, 1, want, input);
        item->length += read_count;
        if (read_count < want) {
            if (ferror(input)) {
                fprintf(stderr, "zlib-adapter: item %zu: input read failed\n", index);
                return -1;
            }
            fprintf(stderr, "zlib-adapter: item %zu: truncated record body\n", index);
            return -1;
        }
    }
    return 1;
}

static int write_record(FILE *output, const unsigned char *data, size_t length, size_t index) {
    unsigned char header[4];
    if (length > UINT32_MAX) {
        fprintf(stderr, "zlib-adapter: item %zu: record longer than 4 GiB\n", index);
        return 1;
    }
    header[0] = (unsigned char)(length & 0xff);
    header[1] = (unsigned char)((length >> 8) & 0xff);
    header[2] = (unsigned char)((length >> 16) & 0xff);
    header[3] = (unsigned char)((length >> 24) & 0xff);
    if (fwrite(header, 1, sizeof(header), output) != sizeof(header) ||
        (length != 0 && fwrite(data, 1, length, output) != length)) {
        fprintf(stderr, "zlib-adapter: item %zu: output write failed\n", index);
        return 1;
    }
    return 0;
}

/* Each item becomes one complete stream, with the same settings as stream_compress; one deflate
   state serves every item and is reset before each. */
static int records_compress(FILE *input, FILE *output, int level) {
    ZIPIR_STREAM stream;
    struct bytes item = { NULL, 0, 0 };
    struct bytes encoded = { NULL, 0, 0 };
    unsigned char chunk[IO_BUFFER_SIZE];
    size_t index = 0;
    int status = 0;
    int result;
    int read_status;

    memset(&stream, 0, sizeof(stream));
    result = ZIPIR_DEFLATE_INIT2(&stream, level, Z_DEFLATED, ZIPIR_WINDOW_BITS, 8, Z_DEFAULT_STRATEGY);
    if (result != ZIPIR_OK) {
        fprintf(stderr, "zlib-adapter: deflateInit2 failed: %d\n", result);
        return 1;
    }

    for (;;) {
        read_status = read_record(input, &item, index);
        if (read_status == 0) break;
        if (read_status < 0) {
            status = 1;
            goto done;
        }
        result = ZIPIR_DEFLATE_RESET(&stream);
        if (result != ZIPIR_OK) {
            fprintf(stderr, "zlib-adapter: item %zu: deflateReset failed: %d\n", index, result);
            status = 1;
            goto done;
        }
        encoded.length = 0;
        stream.next_in = item.data;
        stream.avail_in = (uInt)item.length;
        do {
            stream.next_out = chunk;
            stream.avail_out = sizeof(chunk);
            result = ZIPIR_DEFLATE(&stream, Z_FINISH);
            if (result != ZIPIR_OK && result != ZIPIR_STREAM_END && result != Z_BUF_ERROR) {
                fprintf(stderr, "zlib-adapter: item %zu: deflate failed: %d\n", index, result);
                status = 1;
                goto done;
            }
            if (result == Z_BUF_ERROR && stream.avail_out != 0) {
                fprintf(stderr, "zlib-adapter: item %zu: deflate made no progress\n", index);
                status = 1;
                goto done;
            }
            if (bytes_append(&encoded, chunk, sizeof(chunk) - stream.avail_out) != 0) {
                fprintf(stderr, "zlib-adapter: item %zu: allocation failed\n", index);
                status = 1;
                goto done;
            }
        } while (result != ZIPIR_STREAM_END);
        if (write_record(output, encoded.data, encoded.length, index) != 0) {
            status = 1;
            goto done;
        }
        index++;
    }

done:
    ZIPIR_DEFLATE_END(&stream);
    free(item.data);
    free(encoded.data);
    return status;
}

/* Each item is one complete stream, decoded with one inflate state reset before each item. */
static int records_decompress(FILE *input, FILE *output) {
    ZIPIR_STREAM stream;
    struct bytes item = { NULL, 0, 0 };
    struct bytes plain = { NULL, 0, 0 };
    unsigned char chunk[IO_BUFFER_SIZE];
    size_t index = 0;
    int status = 0;
    int result;
    int read_status;

    memset(&stream, 0, sizeof(stream));
    result = ZIPIR_INFLATE_INIT2(&stream, ZIPIR_WINDOW_BITS);
    if (result != ZIPIR_OK) {
        fprintf(stderr, "zlib-adapter: inflateInit failed: %d\n", result);
        return 1;
    }

    for (;;) {
        read_status = read_record(input, &item, index);
        if (read_status == 0) break;
        if (read_status < 0) {
            status = 1;
            goto done;
        }
        result = ZIPIR_INFLATE_RESET(&stream);
        if (result != ZIPIR_OK) {
            fprintf(stderr, "zlib-adapter: item %zu: inflateReset failed: %d\n", index, result);
            status = 1;
            goto done;
        }
        plain.length = 0;
        stream.next_in = item.data;
        stream.avail_in = (uInt)item.length;
        for (;;) {
            stream.next_out = chunk;
            stream.avail_out = sizeof(chunk);
            result = ZIPIR_INFLATE(&stream, ZIPIR_NO_FLUSH);
            if (result != ZIPIR_OK && result != ZIPIR_STREAM_END && result != Z_BUF_ERROR) {
                fprintf(stderr, "zlib-adapter: item %zu: inflate failed: %d\n", index, result);
                status = 1;
                goto done;
            }
            if (bytes_append(&plain, chunk, sizeof(chunk) - stream.avail_out) != 0) {
                fprintf(stderr, "zlib-adapter: item %zu: allocation failed\n", index);
                status = 1;
                goto done;
            }
            if (result == ZIPIR_STREAM_END) break;
            if (result == Z_BUF_ERROR && stream.avail_out != 0) {
                fprintf(stderr, "zlib-adapter: item %zu: truncated " ZIPIR_FORMAT_NAME " stream\n", index);
                status = 1;
                goto done;
            }
        }
        if (stream.avail_in != 0) {
            fprintf(stderr, "zlib-adapter: item %zu: trailing " ZIPIR_FORMAT_NAME " data\n", index);
            status = 1;
            goto done;
        }
        if (write_record(output, plain.data, plain.length, index) != 0) {
            status = 1;
            goto done;
        }
        index++;
    }

done:
    ZIPIR_INFLATE_END(&stream);
    free(item.data);
    free(plain.data);
    return status;
}

static int parse_level(const char *text, int *level) {
    char *end = NULL;
    long value = strtol(text, &end, 10);
    if (end == text || *end != '\0' || value < 0 || value > 9) return 1;
    *level = (int)value;
    return 0;
}

static int print_version(void) {
#if defined(ZIPIR_ZLIB_NG_NATIVE)
    printf("zlib-ng-" ZIPIR_FORMAT_NAME " %s\n", ZIPIR_VERSION_TEXT);
#else
    printf("system-" ZIPIR_FORMAT_NAME " %s\n", ZIPIR_VERSION_TEXT);
#endif
    return 0;
}

int main(int argc, char **argv) {
    FILE *input = NULL;
    FILE *output = NULL;
    int status;

    if (argc == 2 && strcmp(argv[1], "--version") == 0) return print_version();
    if (argc == 4 && strcmp(argv[1], "decompress") == 0) {
        if (open_input(argv[2], &input) != 0 || open_output(argv[3], &output) != 0) {
            if (input != NULL && !is_dash(argv[2])) fclose(input);
            return 2;
        }
        status = stream_decompress(input, output);
        close_file(input, argv[2]);
        close_file(output, argv[3]);
        return status;
    }
    if (argc == 6 && strcmp(argv[1], "compress") == 0 && strcmp(argv[2], "--level") == 0) {
        int level;
        if (parse_level(argv[3], &level) != 0) {
            fprintf(stderr, "zlib-adapter: invalid level: %s\n", argv[3]);
            return 2;
        }
        if (open_input(argv[4], &input) != 0 || open_output(argv[5], &output) != 0) {
            if (input != NULL && !is_dash(argv[4])) fclose(input);
            return 2;
        }
        status = stream_compress(input, output, level);
        close_file(input, argv[4]);
        close_file(output, argv[5]);
        return status;
    }
    if (argc == 6 && strcmp(argv[1], "compress-records") == 0 && strcmp(argv[2], "--level") == 0) {
        int level;
        if (parse_level(argv[3], &level) != 0) {
            fprintf(stderr, "zlib-adapter: invalid level: %s\n", argv[3]);
            return 2;
        }
        if (open_input(argv[4], &input) != 0 || open_output(argv[5], &output) != 0) {
            if (input != NULL && !is_dash(argv[4])) fclose(input);
            return 2;
        }
        status = records_compress(input, output, level);
        close_file(input, argv[4]);
        close_file(output, argv[5]);
        return status;
    }
    if (argc == 4 && strcmp(argv[1], "decompress-records") == 0) {
        if (open_input(argv[2], &input) != 0 || open_output(argv[3], &output) != 0) {
            if (input != NULL && !is_dash(argv[2])) fclose(input);
            return 2;
        }
        status = records_decompress(input, output);
        close_file(input, argv[2]);
        close_file(output, argv[3]);
        return status;
    }

    fprintf(stderr,
        "usage: zlib-adapter --version\n"
        "       zlib-adapter compress --level N IN OUT\n"
        "       zlib-adapter decompress IN OUT\n"
        "       zlib-adapter compress-records --level N IN OUT\n"
        "       zlib-adapter decompress-records IN OUT\n");
    return 2;
}
