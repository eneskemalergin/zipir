//! A structure-aware tar fuzz target. Archives are built from fuzzer-chosen entries in every encoding the reader
//! parses: plain ustar names and the ustar prefix split, GNU `L` and `K` records with and without their NUL, pax
//! `path`, `linkpath` and `size` records (empty ones fall back to the header), pax records the reader ignores, global
//! pax headers, octal, space-padded and base-256 numbers, the POSIX, GNU and pre-POSIX magics, signed checksums, sizes
//! on kinds that carry no data, and every way an archive can end. An undamaged archive must read back as its model
//! (name, link, kind, size, mode, mtime, data, at any write split, skipping some entries) or fail with the error the
//! model names; a damaged one ends in entries or a documented error. A second shape writes a model through
//! `tar.Writer` and reads it back. The seeded sweep checks that the generator reaches every encoding; it draws its
//! choices from a PRNG (`Choices`), because Smith replays raw input bytes, which rarely fall inside a choice's range.
//! An entry that must fail the reader (a name over `MAX_NAME + 1`, a sparse entry) sets `Gen.failure` and ends the
//! archive.

const std = @import("std");
const zipir = @import("zipir");
const support = @import("support");

const tar = zipir.tar;
const Smith = std.testing.Smith;
const BLOCK = 512;
const NAME_ROOM = tar.MAX_NAME + 1;
const MAX_ENTRIES = 6;
const POOL = 128 * 1024;
const ARCHIVE = 160 * 1024;
const ALPHABET = "abcdefghijklmnopqrstuvwxyz0123456789._-/\xc3\xa9";

pub const Feature = enum {
    ustar_name,
    prefix_split,
    gnu_name,
    gnu_link,
    gnu_no_nul,
    pax_path,
    pax_linkpath,
    pax_size,
    pax_ignored,
    pax_empty,
    global_header,
    octal_spaces,
    base256_size,
    base256_mtime,
    negative_mtime,
    signed_checksum,
    gnu_magic,
    old_magic,
    typeflag_nul,
    old_directory,
    dataless_size,
    other_kind,
    skipped,
    name_too_long,
    sparse,
    end_marker,
    one_zero_block,
    no_end,
    after_end,
    damaged,
    writer,
    writer_long_name,
    writer_long_link,
    writer_error,
};

pub const Features = std.EnumSet(Feature);

const Expected = struct {
    name: []const u8,
    link: []const u8,
    kind: tar.Kind,
    size: u64,
    mode: u32,
    mtime: i64,
    data: []const u8,
    skip: bool,
};

const Outcome = union(enum) { ok: tar.Summary, fail: anyerror };

const Form = enum { octal, spaces, base256 };
const Magic = enum { posix, gnu, old };
const Method = enum { direct, prefix, gnu, pax, pax_empty };

const KINDS = [_]struct { flag: u8, kind: tar.Kind }{
    .{ .flag = '0', .kind = .file },
    .{ .flag = 0, .kind = .file },
    .{ .flag = '7', .kind = .file },
    .{ .flag = '1', .kind = .hardlink },
    .{ .flag = '2', .kind = .symlink },
    .{ .flag = '5', .kind = .directory },
    .{ .flag = '3', .kind = .char_device },
    .{ .flag = '4', .kind = .block_device },
    .{ .flag = '6', .kind = .fifo },
    .{ .flag = 'V', .kind = .other },
    .{ .flag = 'S', .kind = .other },
};

const IGNORED_KEYS = [_][]const u8{ "mtime", "comment", "uname", "SCHILY.xattr.user.k", "pat", "sizes", "linkpathx" };

const Choices = union(enum) {
    smith: *Smith,
    rng: std.Random,

    fn index(c: Choices, len: usize) usize {
        return switch (c) {
            .smith => |s| s.index(len),
            .rng => |r| r.uintLessThan(usize, len),
        };
    }

    fn boolWeighted(c: Choices, false_weight: u32, true_weight: u32) bool {
        return switch (c) {
            .smith => |s| s.boolWeighted(false_weight, true_weight),
            .rng => |r| r.uintLessThan(u32, false_weight + true_weight) >= false_weight,
        };
    }

    fn valueRangeAtMost(c: Choices, comptime T: type, at_least: T, at_most: T) T {
        return switch (c) {
            .smith => |s| s.valueRangeAtMost(T, at_least, at_most),
            .rng => |r| r.intRangeAtMost(T, at_least, at_most),
        };
    }

    fn value(c: Choices, comptime T: type) T {
        return switch (c) {
            .smith => |s| s.value(T),
            .rng => |r| if (T == bool) r.boolean() else r.int(T),
        };
    }
};

const Pool = struct {
    buf: []u8,
    used: usize = 0,

    fn take(self: *Pool, n: usize) error{NoSpaceLeft}![]u8 {
        if (n > self.buf.len - self.used) return error.NoSpaceLeft;
        defer self.used += n;
        return self.buf[self.used..][0..n];
    }
};

const Builder = struct {
    out: []u8,
    len: usize = 0,

    fn block(self: *Builder) error{NoSpaceLeft}!*[BLOCK]u8 {
        if (self.out.len - self.len < BLOCK) return error.NoSpaceLeft;
        defer self.len += BLOCK;
        return self.out[self.len..][0..BLOCK];
    }

    fn payload(self: *Builder, bytes: []const u8, filler: u8) error{NoSpaceLeft}!void {
        const padded = bytes.len + (BLOCK - bytes.len % BLOCK) % BLOCK;
        if (self.out.len - self.len < padded) return error.NoSpaceLeft;
        @memcpy(self.out[self.len..][0..bytes.len], bytes);
        @memset(self.out[self.len + bytes.len ..][0 .. padded - bytes.len], filler);
        self.len += padded;
    }
};

const Header = struct {
    name: []const u8 = "",
    prefix: []const u8 = "",
    link: []const u8 = "",
    typeflag: u8,
    size: u64 = 0,
    size_form: Form = .octal,
    mode: u32 = 0o644,
    mtime: i64 = 0,
    mtime_form: Form = .octal,
    magic: Magic = .posix,
    signed: bool = false,
    junk: u8 = 0,
};

fn fitsOctal(field: []const u8, value: i64) bool {
    return value >= 0 and @as(u64, @intCast(value)) >> @intCast(3 * (field.len - 1)) == 0;
}

fn putNumber(field: []u8, value: i64, form: Form) void {
    if (form == .base256 or !fitsOctal(field, value)) {
        var v: i128 = value;
        var i = field.len;
        while (i > 0) {
            i -= 1;
            field[i] = @truncate(@as(u128, @bitCast(v)));
            v >>= 8;
        }
        if (value >= 0) field[0] = 0x80;
        return;
    }
    var digits: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{o}", .{value}) catch unreachable;
    if (form == .octal) {
        @memset(field, '0');
        @memcpy(field[field.len - 1 - text.len ..][0..text.len], text);
        field[field.len - 1] = 0;
    } else {
        @memset(field, ' ');
        @memcpy(field[field.len - 1 - text.len ..][0..text.len], text);
    }
}

fn writeHeader(h: *[BLOCK]u8, f: Header) bool {
    @memset(h, 0);
    @memcpy(h[0..f.name.len], f.name);
    putNumber(h[100..108], f.mode, .octal);
    putNumber(h[108..116], 0, .octal);
    putNumber(h[116..124], 0, .octal);
    putNumber(h[124..136], @intCast(f.size), f.size_form);
    putNumber(h[136..148], f.mtime, f.mtime_form);
    h[156] = f.typeflag;
    @memcpy(h[157..][0..f.link.len], f.link);
    switch (f.magic) {
        .posix => {
            @memcpy(h[257..265], "ustar\x0000");
            @memcpy(h[345..][0..f.prefix.len], f.prefix);
        },
        .gnu => {
            @memcpy(h[257..265], "ustar  \x00");
            @memset(h[345..500], f.junk);
        },
        .old => @memset(h[345..500], f.junk),
    }
    @memset(h[148..156], ' ');
    var unsigned: u32 = 0;
    var signed: i64 = 0;
    for (h) |b| {
        unsigned += b;
        signed += @as(i8, @bitCast(b));
    }
    const use_signed = f.signed and signed >= 0 and signed != unsigned;
    const sum: u64 = if (use_signed) @intCast(signed) else unsigned;
    _ = std.fmt.bufPrint(h[148..156], "{o:0>6}\x00 ", .{sum}) catch unreachable;
    return use_signed;
}

fn paxRecord(out: []u8, key: []const u8, value: []const u8) error{NoSpaceLeft}!usize {
    const body = 1 + key.len + 1 + value.len + 1;
    var len = body + 1;
    while (std.math.log10_int(len) + 1 + body != len) len = std.math.log10_int(len) + 1 + body;
    const text = try std.fmt.bufPrint(out, "{d} {s}={s}\n", .{ len, key, value });
    std.debug.assert(text.len == len);
    return len;
}

fn nameLength(smith: Choices) usize {
    const lengths = [_]u32{ 0, 1, 37, 99, 100, 101, 154, 155, 156, 200, 255, 256, 257, 700, 4095, 4096, 4097 };
    if (smith.boolWeighted(1, 3)) return lengths[smith.index(lengths.len)];
    return smith.valueRangeAtMost(u32, 0, 4200);
}

fn dataLength(smith: Choices) usize {
    const lengths = [_]u32{ 0, 1, 100, 511, 512, 513, 1024, 1500, 4097 };
    if (smith.boolWeighted(1, 1)) return lengths[smith.index(lengths.len)];
    return smith.valueRangeAtMost(u32, 0, 6000);
}

fn splitRange(len: usize) ?[2]usize {
    if (len < 2) return null;
    const lo = @max(1, len -| 101);
    const hi = @min(155, len - 2);
    return if (lo > hi) null else .{ lo, hi };
}

const Gen = struct {
    smith: Choices,
    rng: std.Random,
    pool: Pool,
    out: Builder,
    features: Features = .empty,
    model: [MAX_ENTRIES]Expected = undefined,
    count: usize = 0,
    failure: ?tar.Error = null,

    fn text(g: *Gen, len: usize) ![]u8 {
        const bytes = try g.pool.take(len);
        for (bytes) |*b| b.* = ALPHABET[g.rng.uintLessThan(usize, ALPHABET.len)];
        return bytes;
    }

    fn form(g: *Gen) Form {
        return @enumFromInt(g.smith.index(3));
    }

    fn magic(g: *Gen) Magic {
        const m: Magic = @enumFromInt(g.smith.index(3));
        switch (m) {
            .gnu => g.features.insert(.gnu_magic),
            .old => g.features.insert(.old_magic),
            .posix => {},
        }
        return m;
    }

    fn method(g: *Gen, len: usize, allow_prefix: bool) Method {
        const m: Method = @enumFromInt(g.smith.index(5));
        return switch (m) {
            .direct, .pax_empty => if (len <= 100) m else .gnu,
            .prefix => if (allow_prefix and splitRange(len) != null) m else if (len <= 100) .direct else .pax,
            else => m,
        };
    }

    fn sizeForm(g: *Gen, size: u64) Form {
        const f = g.form();
        if (f == .spaces) g.features.insert(.octal_spaces);
        if (f == .base256 or size >> 33 != 0) g.features.insert(.base256_size);
        return f;
    }

    fn header(g: *Gen, f: Header) !void {
        if (writeHeader(try g.out.block(), f)) g.features.insert(.signed_checksum);
    }

    fn filler(g: *Gen) u8 {
        return if (g.smith.boolWeighted(1, 1)) 0 else 'z';
    }

    fn meta(g: *Gen, typeflag: u8, payload: []const u8) !void {
        const name = if (typeflag == 'L' or typeflag == 'K') "././@LongLink" else "PaxHeaders/entry";
        try g.header(.{
            .name = name,
            .typeflag = typeflag,
            .size = payload.len,
            .size_form = g.sizeForm(payload.len),
            .magic = g.magic(),
            .signed = g.smith.boolWeighted(3, 1),
            .junk = g.smith.value(u8),
        });
        try g.out.payload(payload, g.filler());
    }

    fn longRecord(g: *Gen, typeflag: u8, value: []const u8) !void {
        const shape = g.smith.index(3);
        const payload = try g.pool.take(value.len + 1 + if (shape == 2) @as(usize, 7) else 0);
        @memcpy(payload[0..value.len], value);
        if (shape == 0) {
            g.features.insert(.gnu_no_nul);
            return g.meta(typeflag, payload[0..value.len]);
        }
        payload[value.len] = 0;
        if (shape == 2) @memcpy(payload[value.len + 1 ..], "garbage");
        try g.meta(typeflag, payload);
    }

    fn entry(g: *Gen) !void {
        const s = g.smith;
        const pick = KINDS[s.index(KINDS.len)];
        if (pick.flag == 0) g.features.insert(.typeflag_nul);

        const name_len = nameLength(s);
        const name = try g.text(name_len);
        if (pick.flag == 0 and name_len != 0 and s.boolWeighted(3, 1)) name[name_len - 1] = '/';
        const name_method = g.method(name_len, true);
        var split: usize = 0;
        if (name_method == .prefix) {
            const range = splitRange(name_len).?;
            split = range[0] + s.index(range[1] - range[0] + 1);
            name[split] = '/';
        }
        const link_len: usize = switch (pick.kind) {
            .hardlink, .symlink => nameLength(s),
            else => if (s.boolWeighted(3, 1)) @as(usize, s.valueRangeAtMost(u32, 0, 100)) else 0,
        };
        const link = try g.text(link_len);
        const link_method = g.method(link_len, false);

        const too_long = (name_len > NAME_ROOM and (name_method == .gnu or name_method == .pax)) or
            (link_len > NAME_ROOM and (link_method == .gnu or link_method == .pax));

        var kind = pick.kind;
        if (pick.flag == 0 and name_len != 0 and name[name_len - 1] == '/') kind = .directory;
        const carries_data = kind == .file or kind == .other;
        const size: usize = if (carries_data) dataLength(s) else 0;
        const size_method = s.index(4);
        var header_size: u64 = size;
        if (!carries_data or size_method == 2) header_size = s.valueRangeAtMost(u32, 0, 5000);
        if (!carries_data and header_size != 0) g.features.insert(.dataless_size);

        var records: [6][2][]const u8 = undefined;
        var record_count: usize = 0;
        switch (name_method) {
            .pax => records[record_count] = .{ "path", name },
            .pax_empty => records[record_count] = .{ "path", "" },
            else => {},
        }
        if (name_method == .pax or name_method == .pax_empty) record_count += 1;
        switch (link_method) {
            .pax => records[record_count] = .{ "linkpath", link },
            .pax_empty => records[record_count] = .{ "linkpath", "" },
            else => {},
        }
        if (link_method == .pax or link_method == .pax_empty) record_count += 1;
        var size_text: [24]u8 = undefined;
        if (carries_data and size_method >= 2) {
            const value = if (size_method == 2) std.fmt.bufPrint(&size_text, "{d}", .{size}) catch unreachable else "";
            records[record_count] = .{ "size", value };
            record_count += 1;
            g.features.insert(if (size_method == 2) .pax_size else .pax_empty);
        }
        if (name_method == .pax_empty or link_method == .pax_empty) g.features.insert(.pax_empty);
        if (s.boolWeighted(1, 1)) {
            for (0..1 + s.index(3)) |_| {
                records[record_count] = .{ IGNORED_KEYS[s.index(IGNORED_KEYS.len)], try g.text(s.index(40)) };
                record_count += 1;
            }
            g.features.insert(.pax_ignored);
        }
        for (0..record_count) |i| std.mem.swap([2][]const u8, &records[i], &records[i + s.index(record_count - i)]);

        if (s.boolWeighted(5, 1)) {
            try g.meta('g', try g.text(s.index(700)));
            g.features.insert(.global_header);
        }
        var metas = [_]u8{ 'L', 'K', 'x' };
        for (0..3) |i| std.mem.swap(u8, &metas[i], &metas[i + s.index(3 - i)]);
        for (metas) |flag| switch (flag) {
            'L' => if (name_method == .gnu) {
                try g.longRecord('L', name);
                g.features.insert(.gnu_name);
            },
            'K' => if (link_method == .gnu) {
                try g.longRecord('K', link);
                g.features.insert(.gnu_link);
            },
            else => if (record_count != 0) {
                var payload_len: usize = 0;
                for (records[0..record_count]) |r| payload_len += r[0].len + r[1].len + 12;
                const payload = try g.pool.take(payload_len);
                var at: usize = 0;
                for (records[0..record_count]) |r| at += try paxRecord(payload[at..], r[0], r[1]);
                try g.meta('x', payload[0..at]);
            },
        };
        if (name_method == .pax) g.features.insert(.pax_path);
        if (link_method == .pax) g.features.insert(.pax_linkpath);
        if (too_long) {
            g.features.insert(.name_too_long);
            g.failure = error.NameTooLong;
            return;
        }

        const mtime: i64 = switch (s.index(4)) {
            0 => 0,
            1 => s.valueRangeAtMost(u32, 0, std.math.maxInt(u32)),
            2 => s.value(i64),
            else => -@as(i64, s.valueRangeAtMost(u32, 1, std.math.maxInt(u32))),
        };
        const mtime_form = g.form();
        if (mtime < 0) g.features.insert(.negative_mtime);
        if (mtime_form == .base256 or !fitsOctal("123456789012", mtime)) g.features.insert(.base256_mtime);
        const mode = s.valueRangeAtMost(u32, 0, 0o7777777);
        const header_name = switch (name_method) {
            .direct, .pax_empty => name,
            .prefix => name[split + 1 ..],
            .gnu, .pax => name[0..@min(100, name_len)],
        };
        if (name_method == .direct) g.features.insert(.ustar_name);
        if (name_method == .prefix) g.features.insert(.prefix_split);
        try g.header(.{
            .name = header_name,
            .prefix = if (name_method == .prefix) name[0..split] else "",
            .link = link[0..@min(100, link_len)],
            .typeflag = pick.flag,
            .size = header_size,
            .size_form = g.sizeForm(header_size),
            .mode = mode,
            .mtime = mtime,
            .mtime_form = mtime_form,
            .magic = if (name_method == .prefix) .posix else g.magic(),
            .signed = s.boolWeighted(3, 1),
            .junk = s.value(u8),
        });
        if (pick.flag == 'S') {
            g.features.insert(.sparse);
            g.failure = error.UnsupportedEntry;
            return;
        }
        const data = try g.pool.take(size);
        g.rng.bytes(data);
        try g.out.payload(data, g.filler());
        if (kind == .directory and pick.flag == 0) g.features.insert(.old_directory);
        if (kind == .other) g.features.insert(.other_kind);
        const skip = s.boolWeighted(3, 1);
        if (skip and size != 0) g.features.insert(.skipped);
        g.model[g.count] = .{
            .name = name,
            .link = link,
            .kind = kind,
            .size = size,
            .mode = mode & 0o7777,
            .mtime = mtime,
            .data = data,
            .skip = skip,
        };
        g.count += 1;
    }

    fn end(g: *Gen) !bool {
        const s = g.smith;
        switch (s.index(5)) {
            0, 1 => |variant| {
                @memset(try g.out.block(), 0);
                @memset(try g.out.block(), 0);
                g.features.insert(.end_marker);
                if (variant == 1) {
                    const junk = try g.pool.take(1 + s.index(1500));
                    g.rng.bytes(junk);
                    try g.out.payload(junk, 'z');
                    g.features.insert(.after_end);
                }
                return true;
            },
            2 => {
                @memset(try g.out.block(), 0);
                g.features.insert(.one_zero_block);
            },
            3 => {
                @memset(try g.out.block(), 0);
                @memset(try g.out.block(), 'z');
                g.features.insert(.after_end);
            },
            else => g.features.insert(.no_end),
        }
        return false;
    }
};

const Check = struct {
    expected: []const Expected,
    strict: bool,
    seen: usize = 0,
    at: usize = 0,

    pub fn entry(self: *Check, e: tar.Entry) !tar.Action {
        if (!self.strict) return if (e.size % 3 == 0) .skip else .read;
        if (self.seen >= self.expected.len) return error.TestUnexpectedResult;
        const x = self.expected[self.seen];
        try std.testing.expectEqualSlices(u8, x.name, e.name);
        try std.testing.expectEqualSlices(u8, x.link, e.link_name);
        try std.testing.expectEqual(x.kind, e.kind);
        try std.testing.expectEqual(x.size, e.size);
        try std.testing.expectEqual(x.mode, e.mode);
        try std.testing.expectEqual(x.mtime, e.mtime);
        self.at = 0;
        return if (x.skip) .skip else .read;
    }

    pub fn data(self: *Check, bytes: []const u8) !void {
        if (!self.strict) return;
        const x = self.expected[self.seen];
        try std.testing.expect(!x.skip);
        try std.testing.expect(bytes.len <= x.data.len - self.at);
        try std.testing.expectEqualSlices(u8, x.data[self.at..][0..bytes.len], bytes);
        self.at += bytes.len;
    }

    pub fn entryEnd(self: *Check) !void {
        if (self.strict and !self.expected[self.seen].skip) {
            try std.testing.expectEqual(self.expected[self.seen].data.len, self.at);
        }
        self.seen += 1;
    }
};

fn read(bytes: []const u8, split: usize, check: *Check) tar.Reader(Check).ReadError!tar.Summary {
    var name: [NAME_ROOM]u8 = undefined;
    var link: [NAME_ROOM]u8 = undefined;
    var reader: tar.Reader(Check) = .init(check, .{ .name = &name, .link = &link });
    var at: usize = 0;
    while (at < bytes.len) : (at += split) {
        reader.writer.writeAll(bytes[at..@min(bytes.len, at + split)]) catch break;
    }
    return reader.finish();
}

fn writeSplit(smith: Choices, len: usize) usize {
    const splits = [_]usize{ 1, 7, 511, 512, 513, 4096 };
    if (smith.boolWeighted(1, 3)) return @max(1, len);
    const split = splits[smith.index(splits.len)];
    return if (split == 1 and len > 8192) 513 else split;
}

fn expectRead(bytes: []const u8, split: usize, expected: []const Expected, outcome: Outcome) !void {
    var check: Check = .{ .expected = expected, .strict = true };
    const result = read(bytes, split, &check);
    switch (outcome) {
        .ok => |want| {
            const got = try result;
            try std.testing.expectEqual(want.entries, got.entries);
            try std.testing.expectEqual(want.end_marker, got.end_marker);
        },
        .fail => |err| try std.testing.expectError(err, result),
    }
    try std.testing.expectEqual(expected.len, check.seen);
}

const Source = struct {
    entries: []const Expected,
    sizes: []const u64,
    at: usize = 0,
    reader: std.Io.Reader = undefined,

    pub fn next(self: *Source) error{}!?tar.Entry {
        if (self.at == self.entries.len) return null;
        const x = self.entries[self.at];
        self.reader = .fixed(x.data);
        defer self.at += 1;
        const size = self.sizes[self.at];
        return .{ .name = x.name, .link_name = x.link, .kind = x.kind, .size = size, .mode = x.mode, .mtime = 0 };
    }

    pub fn data(self: *Source) *std.Io.Reader {
        return &self.reader;
    }
};

fn writerRoundTrip(g: *Gen) !void {
    const s = g.smith;
    const kinds = [_]tar.Kind{ .file, .hardlink, .symlink, .directory };
    var sizes: [MAX_ENTRIES]u64 = undefined;
    var modes: [MAX_ENTRIES]u32 = undefined;
    var expect_error: ?anyerror = null;
    const mtime: i64 = if (s.boolWeighted(1, 1)) s.value(i64) else s.valueRangeAtMost(u32, 0, std.math.maxInt(u32));
    const count = s.index(MAX_ENTRIES + 1);
    for (0..count) |i| {
        const kind = kinds[s.index(kinds.len)];
        const name = try g.text(@min(nameLength(s), NAME_ROOM));
        const link = try g.text(switch (kind) {
            .hardlink, .symlink => @min(nameLength(s), NAME_ROOM),
            else => s.index(40),
        });
        if (name.len > tar.MAX_NAME or link.len > tar.MAX_NAME) expect_error = error.NameTooLong;
        if (name.len > 100) g.features.insert(.writer_long_name);
        if (link.len > 100) g.features.insert(.writer_long_link);
        const data = try g.pool.take(if (kind == .file) dataLength(s) else 0);
        g.rng.bytes(data);
        sizes[i] = if (kind == .file) data.len else s.valueRangeAtMost(u32, 0, 3000);
        if (expect_error == null and kind == .file and data.len != 0 and s.boolWeighted(15, 1)) {
            sizes[i] = data.len + 1;
            expect_error = error.SourceTooShort;
        }
        modes[i] = s.value(u32);
        g.model[i] = .{
            .name = name,
            .link = link,
            .kind = kind,
            .size = data.len,
            .mode = modes[i],
            .mtime = mtime,
            .data = data,
            .skip = s.boolWeighted(3, 1),
        };
        g.count += 1;
        if (expect_error != null) break;
    }
    var source: Source = .{ .entries = g.model[0..g.count], .sizes = &sizes };
    const buffer_sizes = [_]usize{ 1, 100, 4096 };
    var buffer: [4096]u8 = undefined;
    const room = buffer[0..buffer_sizes[s.index(buffer_sizes.len)]];
    var writer: tar.Writer(Source) = .init(&source, room, .{ .mtime = mtime });
    var sink = std.Io.Writer.fixed(g.out.out);
    _ = writer.reader.streamRemaining(&sink) catch |err| switch (err) {
        error.ReadFailed => {
            if (expect_error == null) {
                _ = try writer.finish();
                return error.TestUnexpectedResult;
            }
            try std.testing.expectError(expect_error.?, writer.finish());
            g.features.insert(.writer_error);
            return;
        },
        error.WriteFailed => return,
    };
    try std.testing.expectEqual(@as(?anyerror, null), expect_error);
    try std.testing.expectEqual(@as(u64, g.count), try writer.finish());
    const bytes = sink.buffered();
    try std.testing.expectEqual(@as(usize, 0), bytes.len % BLOCK);

    var expected: [MAX_ENTRIES]Expected = undefined;
    for (g.model[0..g.count], expected[0..g.count], modes[0..g.count]) |x, *e, mode| {
        e.* = x;
        e.mode = mode & 0o7777;
        if (x.kind != .file) e.size = 0;
    }
    const outcome: Outcome = .{ .ok = .{ .entries = g.count, .end_marker = true } };
    try expectRead(bytes, writeSplit(s, bytes.len), expected[0..g.count], outcome);
    g.features.insert(.writer);
}

pub fn archives(features: *Features, smith: Choices) anyerror!void {
    const pool = try std.testing.allocator.alloc(u8, POOL);
    defer std.testing.allocator.free(pool);
    const out = try std.testing.allocator.alloc(u8, ARCHIVE);
    defer std.testing.allocator.free(out);
    var prng = std.Random.DefaultPrng.init(smith.value(u64));
    var g: Gen = .{ .smith = smith, .rng = prng.random(), .pool = .{ .buf = pool }, .out = .{ .out = out } };

    if (smith.boolWeighted(3, 1)) {
        writerRoundTrip(&g) catch |err| switch (err) {
            error.NoSpaceLeft => return,
            else => return err,
        };
        features.setUnion(g.features);
        return;
    }

    var outcome: ?Outcome = null;
    const count = smith.index(MAX_ENTRIES + 1);
    for (0..count) |_| {
        g.entry() catch return;
        if (g.failure) |err| {
            outcome = .{ .fail = err };
            break;
        }
    }
    if (outcome == null) {
        const marker = g.end() catch return;
        outcome = .{ .ok = .{ .entries = g.count, .end_marker = marker } };
    }

    var bytes = g.out.out[0..g.out.len];
    if (bytes.len != 0 and smith.boolWeighted(4, 1)) {
        if (smith.value(bool)) {
            bytes[smith.index(bytes.len)] ^= @as(u8, 1) << smith.value(u3);
        } else bytes = bytes[0..smith.index(bytes.len)];
        var check: Check = .{ .expected = &.{}, .strict = false };
        _ = read(bytes, writeSplit(smith, bytes.len), &check) catch |err| try support.expectDataError(tar.Error, err);
        features.insert(.damaged);
        return;
    }
    try expectRead(bytes, writeSplit(smith, bytes.len), g.model[0..g.count], outcome.?);
    features.setUnion(g.features);
}

fn fuzzArchives(_: void, smith: *Smith) anyerror!void {
    var features: Features = .empty;
    try archives(&features, .{ .smith = smith });
}

test "[fuzz] - [tar archives]: every encoding reads back as its model, and damage ends in a documented error" {
    try std.testing.fuzz({}, fuzzArchives, .{ .corpus = &.{ "", support.repeat("\x01", 64), support.repeat("\xff", 64) } });
}

test "[property] - [tar archives]: a seeded sweep reaches every encoding, and every archive reads back as its model" {
    var features: Features = .empty;
    var prng = std.Random.DefaultPrng.init(0x7a12_0333);
    for (0..support.pick(usize, 500, 2000, 30000)) |_| {
        try archives(&features, .{ .rng = prng.random() });
    }
    var missing = Features.full;
    missing.setIntersection(features.complement());
    var it = missing.iterator();
    while (it.next()) |feature| std.debug.print("tar sweep did not reach {t}\n", .{feature});
    try std.testing.expect(missing.count() == 0);
}
