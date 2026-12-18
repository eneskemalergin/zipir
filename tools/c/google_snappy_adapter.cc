/* Snappy peer adapter over Google's library. The library has blocks only, so this file puts them into Snappy's
   framing format. Commands: --version, compress --level N IN OUT, decompress IN OUT, compress-records --level N
   IN OUT, and decompress-records IN OUT. A path of - is standard input or output. Levels are the library's 1 and
   2, and one context serves all blocks. As snzip does it, a chunk holds 64 KiB of input and is stored unless it
   shrinks by an eighth. Every chunk's CRC-32C is compared. It comes from the CPU's instruction in three lanes
   (SSE4.2 and PCLMUL), so that it takes little of the time that is meant to show the codec's. Truncated input
   and empty input are refused. Record files hold items, each a little-endian u32 length followed by that many
   bytes; compress-records writes one stream per item and decompress-records expects one. */

#include <immintrin.h>
#include <snappy.h>

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#define NAME "google-snappy"
#define TEXT(x) #x
#define WORD(x) TEXT(x)
#define VERSION WORD(SNAPPY_MAJOR) "." WORD(SNAPPY_MINOR) "." WORD(SNAPPY_PATCHLEVEL)

namespace {

constexpr size_t PLAIN_MAX = 64 * 1024;
constexpr size_t HEADER = 4;
constexpr size_t CHECKSUM = 4;
constexpr char IDENTIFIER[] = "\xff\x06\x00\x00sNaPpY";
constexpr size_t IDENTIFIER_SIZE = sizeof IDENTIFIER - 1;

long item_index = -1; /* -1 outside the record commands */

[[noreturn]] void die(const char *message)
{
    if (item_index < 0) fprintf(stderr, NAME ": %s\n", message);
    else fprintf(stderr, NAME ": item %ld: %s\n", item_index, message);
    exit(1);
}

struct Bytes
{
    unsigned char *data = nullptr;
    size_t length = 0;
    size_t capacity = 0;

    ~Bytes() { free(data); }

    /* Room for MORE bytes behind those that are there. */
    unsigned char *reserve(size_t more)
    {
        if (!data || length + more > capacity) {
            size_t grown = capacity == 0 ? PLAIN_MAX : capacity;
            while (grown < length + more) grown *= 2;
            data = static_cast<unsigned char *>(realloc(data, grown));
            if (!data) die("memory");
            capacity = grown;
        }
        return data + length;
    }
};

/* ---- CRC-32C ---- */

constexpr size_t LANE = 1024;
/* x^(8n-33) modulo the polynomial, bit-reflected, for the bytes n between a lane's end and the last lane's. */
constexpr uint32_t ONE_LANE = 0x170076fa;
constexpr uint32_t TWO_LANES = 0xa51b6135;

uint64_t load64(const unsigned char *from)
{
    uint64_t word;
    memcpy(&word, from, sizeof word);
    return word;
}

uint64_t times(uint64_t crc, uint32_t distance)
{
    const __m128i product = _mm_clmulepi64_si128(_mm_cvtsi64_si128((long long)crc), _mm_cvtsi32_si128((int)distance), 0);
    return (uint64_t)_mm_cvtsi128_si64(product);
}

uint32_t masked_crc32c(const unsigned char *data, size_t size)
{
    uint64_t crc = 0xffffffff;
    for (; size >= 3 * LANE; data += 3 * LANE, size -= 3 * LANE) {
        uint64_t second = 0, third = 0;
        size_t at = 0;
        for (; at < LANE - 8; at += 8) {
            crc = _mm_crc32_u64(crc, load64(data + at));
            second = _mm_crc32_u64(second, load64(data + LANE + at));
            third = _mm_crc32_u64(third, load64(data + 2 * LANE + at));
        }
        crc = _mm_crc32_u64(crc, load64(data + at));
        second = _mm_crc32_u64(second, load64(data + LANE + at));
        crc = _mm_crc32_u64(third, load64(data + 2 * LANE + at) ^ times(crc, TWO_LANES) ^ times(second, ONE_LANE));
    }
    for (; size >= 8; data += 8, size -= 8) crc = _mm_crc32_u64(crc, load64(data));
    for (; size > 0; data++, size--) crc = _mm_crc32_u8((uint32_t)crc, *data);
    const uint32_t sum = ~(uint32_t)crc;
    return ((sum >> 15) | (sum << 17)) + 0xa282ead8;
}

/* ---- where bytes come from and go to: a file, or an item in memory ---- */

struct FileIn
{
    FILE *file;
    Bytes piece;

    /* The next SIZE bytes in one piece, or what is left of them: GOT says how many. */
    const unsigned char *take(size_t size, size_t &got)
    {
        unsigned char *to = piece.reserve(size);
        got = fread(to, 1, size, file);
        if (got < size && ferror(file)) die("read");
        return to;
    }
};

struct ItemIn
{
    const unsigned char *at;
    size_t left;

    const unsigned char *take(size_t size, size_t &got)
    {
        const unsigned char *from = at;
        got = size < left ? size : left;
        at += got;
        left -= got;
        return from;
    }
};

struct FileOut
{
    FILE *file;
    Bytes block;

    void write(const void *data, size_t size)
    {
        if (fwrite(data, 1, size, file) != size) die("write");
    }
    unsigned char *room(size_t size) { return block.reserve(size); }
    void made(size_t size) { write(block.data, size); }
};

struct ItemOut
{
    Bytes item;

    void write(const void *data, size_t size)
    {
        if (size > 0) memcpy(item.reserve(size), data, size);
        item.length += size;
    }
    unsigned char *room(size_t size) { return item.reserve(size); }
    void made(size_t size) { item.length += size; }
};

/* ---- the framing format ---- */

struct Encoder
{
    int level;
    snappy::CompressionContext context;
    Bytes coded;

    template <class Out>
    void chunk(const unsigned char *plain, size_t size, Out &out)
    {
        unsigned char *head = coded.reserve(HEADER + CHECKSUM + snappy::MaxCompressedLength(size));
        size_t packed;
        snappy::RawCompress((const char *)plain, size, (char *)head + HEADER + CHECKSUM, &packed,
                            snappy::CompressionOptions(level), &context);
        const bool stored = packed >= size - size / 8;
        const uint32_t length = (uint32_t)(CHECKSUM + (stored ? size : packed));
        const uint32_t word = length << 8 | (stored ? 1 : 0), sum = masked_crc32c(plain, size);
        memcpy(head, &word, sizeof word);
        memcpy(head + HEADER, &sum, sizeof sum);
        out.write(head, HEADER + CHECKSUM + (stored ? 0 : packed));
        if (stored) out.write(plain, size);
    }
};

/* The plain bytes of a chunk of type 0 (coded) or 1 (stored). */
template <class Out>
void decode_data(unsigned kind, const unsigned char *body, size_t length, Out &out)
{
    uint32_t sum;
    if (length < CHECKSUM) die("chunk without a checksum");
    memcpy(&sum, body, sizeof sum);
    body += CHECKSUM;
    length -= CHECKSUM;
    if (kind == 1) {
        if (length > PLAIN_MAX) die("chunk too long");
        if (masked_crc32c(body, length) != sum) die("checksum mismatch");
        out.write(body, length);
        return;
    }
    size_t size;
    if (!snappy::GetUncompressedLength((const char *)body, length, &size) || size > PLAIN_MAX) die("bad chunk size");
    unsigned char *plain = out.room(size);
    if (!snappy::RawUncompress((const char *)body, length, (char *)plain)) die("bad block");
    if (masked_crc32c(plain, size) != sum) die("checksum mismatch");
    out.made(size);
}

template <class In, class Out>
void decode(In &in, Out &out)
{
    for (bool open = false;; open = true) {
        size_t got;
        const unsigned char *head = in.take(HEADER, got);
        if (got == 0 && open) return;
        if (got != HEADER) die("truncated");
        const unsigned kind = head[0];
        const size_t length = (size_t)head[1] | (size_t)head[2] << 8 | (size_t)head[3] << 16;
        if (!open && kind != 0xff) die("no stream identifier");
        if (kind > 1 && kind < 0x80) die("unknown chunk type");
        const unsigned char *body = in.take(length, got);
        if (got != length) die("truncated");
        if (kind == 0xff) {
            if (length != IDENTIFIER_SIZE - HEADER || memcmp(body, IDENTIFIER + HEADER, length) != 0) die("bad stream identifier");
        } else if (kind < 0x80) {
            decode_data(kind, body, length, out);
        }
    }
}

/* ---- commands ---- */

FILE *open_path(const char *path, const char *mode)
{
    if (strcmp(path, "-") == 0) return mode[0] == 'r' ? stdin : stdout;
    FILE *file = fopen(path, mode);
    if (!file) die(path);
    return file;
}

void close_paths(FILE *in, FILE *out, const char *out_path)
{
    if (out == stdout ? fflush(out) != 0 : fclose(out) != 0) die(out_path);
    if (in != stdin) fclose(in);
}

int compress(int level, const char *in_path, const char *out_path)
{
    FileIn in{open_path(in_path, "rb"), {}};
    FileOut out{open_path(out_path, "wb"), {}};
    Encoder encoder{level, {}, {}};
    size_t got;

    out.write(IDENTIFIER, IDENTIFIER_SIZE);
    for (;;) {
        const unsigned char *plain = in.take(PLAIN_MAX, got);
        if (got == 0) break;
        encoder.chunk(plain, got, out);
    }
    close_paths(in.file, out.file, out_path);
    return 0;
}

int decompress(const char *in_path, const char *out_path)
{
    FileIn in{open_path(in_path, "rb"), {}};
    FileOut out{open_path(out_path, "wb"), {}};
    decode(in, out);
    close_paths(in.file, out.file, out_path);
    return 0;
}

/* Reads the next item into ITEM, whose old bytes it drops. Returns false at the end of the file. */
bool read_record(FILE *in, Bytes &item)
{
    unsigned char header[4];
    const size_t got = fread(header, 1, sizeof header, in);
    item_index++;
    if (ferror(in)) die("input read failed");
    if (got == 0) return false;
    if (got != sizeof header) die("truncated record length");
    const size_t size = (size_t)header[0] | (size_t)header[1] << 8 | (size_t)header[2] << 16 | (size_t)header[3] << 24;
    item.length = 0;
    item.reserve(0);
    while (item.length < size) {
        const size_t want = size - item.length < PLAIN_MAX ? size - item.length : PLAIN_MAX;
        const size_t done = fread(item.reserve(want), 1, want, in);
        item.length += done;
        if (done < want) die(ferror(in) ? "input read failed" : "truncated record body");
    }
    return true;
}

void write_record(FILE *out, const Bytes &item)
{
    if (item.length > UINT32_MAX) die("record longer than 4 GiB");
    const uint32_t length = (uint32_t)item.length;
    if (fwrite(&length, 1, sizeof length, out) != sizeof length || (length != 0 && fwrite(item.data, 1, length, out) != length)) {
        die("output write failed");
    }
}

/* One encoder serves every item. */
int compress_records(int level, const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb"), *out = open_path(out_path, "wb");
    Encoder encoder{level, {}, {}};
    ItemOut stream;
    Bytes item;

    while (read_record(in, item)) {
        stream.item.length = 0;
        stream.write(IDENTIFIER, IDENTIFIER_SIZE);
        for (size_t at = 0; at < item.length; at += PLAIN_MAX) {
            encoder.chunk(item.data + at, item.length - at < PLAIN_MAX ? item.length - at : PLAIN_MAX, stream);
        }
        write_record(out, stream.item);
    }
    close_paths(in, out, out_path);
    return 0;
}

int decompress_records(const char *in_path, const char *out_path)
{
    FILE *in = open_path(in_path, "rb"), *out = open_path(out_path, "wb");
    ItemOut plain;
    Bytes item;

    while (read_record(in, item)) {
        ItemIn stream{item.data, item.length};
        plain.item.length = 0;
        decode(stream, plain);
        write_record(out, plain.item);
    }
    close_paths(in, out, out_path);
    return 0;
}

int level_of(const char *text)
{
    char *end = nullptr;
    const long level = strtol(text, &end, 10);
    if (*text == '\0' || *end != '\0' || level < snappy::CompressionOptions::MinCompressionLevel() ||
        level > snappy::CompressionOptions::MaxCompressionLevel()) {
        die("the level must be 1 or 2");
    }
    return (int)level;
}

} // namespace

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts(NAME " " VERSION);
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "decompress") == 0) return decompress(argv[2], argv[3]);
    if (argc == 4 && strcmp(argv[1], "decompress-records") == 0) return decompress_records(argv[2], argv[3]);
    if (argc == 6 && strcmp(argv[2], "--level") == 0) {
        if (strcmp(argv[1], "compress") == 0) return compress(level_of(argv[3]), argv[4], argv[5]);
        if (strcmp(argv[1], "compress-records") == 0) return compress_records(level_of(argv[3]), argv[4], argv[5]);
    }
    die("usage: " NAME " --version | compress --level N IN OUT | decompress IN OUT | "
        "compress-records --level N IN OUT | decompress-records IN OUT");
}
