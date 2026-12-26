//! Checks command output, also into files that several runs share, failures, format and preset selection, standard
//! input, recorded input sizes, and file preservation. The build runs this program in the folder that holds the `zipir`
//! it just built.

const std = @import("std");
const builtin = @import("builtin");

const COMMAND = "zipir";

test "[cli] - [gzip]: command status and byte streams preserve source files" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const seed = @embedFile("data/synthetic/repeat-zero.gz");
    try tmp.dir.writeFile(io, .{ .sub_path = "-input with spaces.gz", .data = seed });
    try tmp.dir.writeFile(io, .{ .sub_path = "truncated.gz", .data = seed[0 .. seed.len - 1] });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.gz", .data = seed ++ seed });
    try tmp.dir.writeFile(io, .{ .sub_path = "junk.gz", .data = seed ++ "junk" });
    try tmp.dir.writeFile(io, .{ .sub_path = "-plain with spaces", .data = "A" });
    const compressed = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\x73\x04\x00\x8b\x9e\xd9\xd3\x01\x00\x00\x00";
    const cases = .{
        .{ &.{executable}, @as(u8, 0), "zipir 0.6.0\n", "" },
        .{ &.{ executable, "--version" }, @as(u8, 0), "zipir 0.6.0\n", "" },
        .{ &.{ executable, "decompress", "--", "-input with spaces.gz" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "test", "--", "-input with spaces.gz" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "decompress", "--max-output-bytes", "0", "--", "-input with spaces.gz" }, @as(u8, 1), "", "zipir: -input with spaces.gz: OutputLimitExceeded\n" },
        .{ &.{ executable, "decompress", "--max-output-bytes", "1", "two.gz" }, @as(u8, 1), "A", "zipir: two.gz: OutputLimitExceeded\n" },
        .{ &.{ executable, "decompress", "--max-output-bytes", "2", "two.gz" }, @as(u8, 0), "AA", "" },
        .{ &.{ executable, "decompress", "junk.gz" }, @as(u8, 1), "A", "zipir: junk.gz: TrailingData\n" },
        .{ &.{ executable, "decompress", "truncated.gz" }, @as(u8, 1), "A", "zipir: truncated.gz: Truncated\n" },
        .{ &.{ executable, "decompress", "missing.gz" }, @as(u8, 1), "", "zipir: missing.gz: FileNotFound\n" },
        .{ &.{ executable, "compress", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--level", "1", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--level", "5", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--level", "9", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--fast", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--even", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "--dense", "--", "-plain with spaces" }, @as(u8, 0), compressed, "" },
        .{ &.{ executable, "compress", "missing.plain" }, @as(u8, 1), "", "zipir: missing.plain: FileNotFound\n" },
    };
    inline for (cases) |case| {
        const result = try std.process.run(allocator, io, .{ .argv = case[0], .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case[1] }, result.term);
        try std.testing.expectEqualStrings(case[2], result.stdout);
        try std.testing.expectEqualStrings(case[3], result.stderr);
    }
    const help = try std.process.run(allocator, io, .{ .argv = &.{ executable, "--help" } });
    defer allocator.free(help.stdout);
    defer allocator.free(help.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, help.term);
    try std.testing.expectEqualStrings("", help.stderr);
    var contents: [seed.len]u8 = undefined;
    const file = try tmp.dir.openFile(io, "-input with spaces.gz", .{});
    defer file.close(io);
    var reader = file.readerStreaming(io, &.{});
    try reader.interface.readSliceAll(&contents);
    try std.testing.expectEqualSlices(u8, seed, &contents);
    const plain = try tmp.dir.openFile(io, "-plain with spaces", .{});
    defer plain.close(io);
    var plain_reader = plain.readerStreaming(io, &.{});
    var original: [1]u8 = undefined;
    try plain_reader.interface.readSliceAll(&original);
    try std.testing.expectEqualSlices(u8, "A", &original);
}

test "[cli] - [format]: --format selects the codec and auto detects every format with a signature" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\x73\x04\x00\x8b\x9e\xd9\xd3\x01\x00\x00\x00";
    const zlib = "\x78\x5e\x73\x04\x00\x00\x42\x00\x42";
    const raw = "\x73\x04\x00";
    const zstd = "\x28\xb5\x2f\xfd\x24\x01\x0b\x00\x00\x41\x84\xb6\x95\xd0";
    const zstd_empty = "\x28\xb5\x2f\xfd\x24\x00\x01\x00\x00\x99\xe9\xd8\x51";
    const zstd_block = "\x28\xb5\x2f\xfd\xa4\x00\x00\x02\x00\x03\x00\x10\x00\x73\x50\x95\x7a";
    const zstd_wide = "\x28\xb5\x2f\xfd\x00\x70\x01\x00\x00";
    const lz4 = "\x04\x22\x4d\x18\x44\x40\x5e\x01\x00\x00\x80\x41\x00\x00\x00\x00\x4d\x9a\x65\x10";
    const lz4_empty = "\x04\x22\x4d\x18\x44\x40\x5e\x00\x00\x00\x00\x05\x5d\xcc\x02";
    const snappy_empty = "\xff\x06\x00\x00sNaPpY";
    const snappy = snappy_empty ++ "\x01\x05\x00\x00\xb3\xad\x60\x3e\x41";
    const unknown = "unknown input format; use --format\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "A" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.gz", .data = gzip });
    try tmp.dir.writeFile(io, .{ .sub_path = "extra.gz", .data = gzip[0..3] ++ "\x04" ++ gzip[4..10] ++ "\x06\x00XY\x02\x00\x01\x02" ++ gzip[10..] });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zlib", .data = zlib });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.raw", .data = raw });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zst", .data = zstd });
    try tmp.dir.writeFile(io, .{ .sub_path = "wide.zst", .data = zstd_wide });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.lz4", .data = lz4 });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.sz", .data = snappy });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "text", .data = "hello" });
    try tmp.dir.writeFile(io, .{ .sub_path = "block", .data = &@as([131072]u8, @splat(0)) });
    const cases = .{
        .{ &.{ executable, "compress", "--format", "gzip", "plain" }, @as(u8, 0), gzip, "" },
        .{ &.{ executable, "compress", "--format", "zlib", "plain" }, @as(u8, 0), zlib, "" },
        .{ &.{ executable, "compress", "--level", "9", "--format", "deflate", "plain" }, @as(u8, 0), raw, "" },
        .{ &.{ executable, "compress", "--format", "zstd", "plain" }, @as(u8, 0), zstd, "" },
        .{ &.{ executable, "compress", "--format", "zstd", "empty" }, @as(u8, 0), zstd_empty, "" },
        .{ &.{ executable, "compress", "--format", "zstd", "block" }, @as(u8, 0), zstd_block, "" },
        .{ &.{ executable, "compress", "--format", "lz4", "plain" }, @as(u8, 0), lz4, "" },
        .{ &.{ executable, "compress", "--format", "lz4", "empty" }, @as(u8, 0), lz4_empty, "" },
        .{ &.{ executable, "compress", "--format", "snappy", "plain" }, @as(u8, 0), snappy, "" },
        .{ &.{ executable, "compress", "--format", "snappy", "empty" }, @as(u8, 0), snappy_empty, "" },
        .{ &.{ executable, "decompress", "a.zst" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "a.lz4" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "a.sz" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "--format", "lz4", "a.sz" }, @as(u8, 1), "", "zipir: a.sz: BadHeader\n" },
        .{ &.{ executable, "decompress", "--format", "snappy", "a.lz4" }, @as(u8, 1), "", "zipir: a.lz4: BadHeader\n" },
        .{ &.{ executable, "test", "--format", "zstd", "a.zst" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "decompress", "wide.zst" }, @as(u8, 1), "", "zipir: wide.zst: WindowTooLarge\nzipir: wide.zst: the frame needs a window over 8 MiB, as zstd --long and --ultra write; decompress it with zstd -d, or in a program with zipir.zstd.SliceDecoder, which takes any window\n" },
        .{ &.{ executable, "decompress", "--format", "gzip", "a.zst" }, @as(u8, 1), "", "zipir: a.zst: BadHeader\n" },
        .{ &.{ executable, "decompress", "a.gz" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "extra.gz" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "a.zlib" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "--format", "auto", "a.zlib" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "decompress", "--format", "deflate", "a.raw" }, @as(u8, 0), "A", "" },
        .{ &.{ executable, "test", "--format", "zlib", "--", "a.zlib" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "decompress", "--format", "zlib", "a.gz" }, @as(u8, 1), "", "zipir: a.gz: UnsupportedMethod\n" },
        .{ &.{ executable, "decompress", "--format", "gzip", "a.zlib" }, @as(u8, 1), "", "zipir: a.zlib: BadHeader\n" },
        .{ &.{ executable, "decompress", "a.raw" }, @as(u8, 2), "", "zipir: a.raw: " ++ unknown },
        .{ &.{ executable, "test", "text" }, @as(u8, 2), "", "zipir: text: " ++ unknown },
        .{ &.{ executable, "decompress", "empty" }, @as(u8, 1), "", "zipir: empty: Truncated\n" },
    };
    inline for (cases) |case| {
        const result = try std.process.run(allocator, io, .{ .argv = case[0], .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case[1] }, result.term);
        try std.testing.expectEqualStrings(case[2], result.stdout);
        try std.testing.expectEqualStrings(case[3], result.stderr);
    }
}

test "[cli] - [input]: standard input is read by default and as -, and only a file's frame holds the size" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain: [131_073]u8 = undefined;
    for (&plain, 0..) |*byte, i| byte.* = @truncate(i ^ i >> 8);
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = &plain });
    const runs = [_]struct { []const []const u8, []const u8, []const u8 }{
        .{ &.{ executable, "compress", "--format", "zstd" }, "plain", "read.zst" },
        .{ &.{ executable, "compress", "--format", "zstd", "-" }, "plain", "dash.zst" },
        .{ &.{ executable, "compress", "--format", "zstd", "plain" }, "dash.zst", "named.zst" },
        .{ &.{ executable, "decompress" }, "read.zst", "back" },
        .{ &.{ executable, "decompress", "-" }, "read.zst", "dashed back" },
        .{ &.{ executable, "test" }, "read.zst", "nothing" },
    };
    for (runs) |run| {
        const from = try tmp.dir.openFile(io, run[1], .{});
        defer from.close(io);
        const to = try tmp.dir.createFile(io, run[2], .{});
        defer to.close(io);
        var child = try std.process.spawn(io, .{ .argv = run[0], .cwd = .{ .dir = tmp.dir }, .stdin = .{ .file = from }, .stdout = .{ .file = to }, .stderr = .ignore });
        defer child.kill(io);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    }
    var held: [plain.len + 100]u8 = undefined;
    for ([_][]const u8{ "back", "dashed back" }) |name| try std.testing.expectEqualSlices(u8, &plain, try tmp.dir.readFile(io, name, &held));
    try std.testing.expectEqual(0, (try tmp.dir.readFile(io, "nothing", &held)).len);
    for ([_][]const u8{ "read.zst", "dash.zst" }) |name| try std.testing.expectEqual(0, (try tmp.dir.readFile(io, name, &held))[4] & 0xE0);
    const named = try tmp.dir.readFile(io, "named.zst", &held);
    try std.testing.expectEqual(0x80, named[4] & 0xC0);
    try std.testing.expectEqual(plain.len, std.mem.readInt(u32, named[if (named[4] & 0x20 != 0) 5 else 6..][0..4], .little));
}

test "[cli] - [presets]: each has its name and its older number, even is the default, and each is smaller than the last" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var plain: [30_000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(0);
    var at: usize = 0;
    while (at < plain.len) {
        const words = "every preset reads the same words and finds more or fewer of them again ";
        const n = @min(plain.len - at, random.random().intRangeAtMost(usize, 3, 12));
        @memcpy(plain[at..][0..n], words[random.random().uintLessThan(usize, words.len - 12)..][0..n]);
        at += n;
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = &plain });
    var before: usize = plain.len;
    for ([_][]const []const []const u8{ &.{ &.{"--fast"}, &.{ "--level", "1" } }, &.{ &.{"--even"}, &.{ "--level", "5" }, &.{} }, &.{ &.{"--dense"}, &.{ "--level", "9" } } }) |spellings| {
        var first: ?[]u8 = null;
        defer if (first) |bytes| allocator.free(bytes);
        for (spellings) |spelling| {
            const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ executable, "compress" }, spelling, &.{"plain"} });
            defer allocator.free(argv);
            const result = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
            defer allocator.free(result.stderr);
            try std.testing.expectEqualStrings("", result.stderr);
            if (first) |bytes| {
                defer allocator.free(result.stdout);
                try std.testing.expectEqualSlices(u8, bytes, result.stdout);
            } else first = result.stdout;
        }
        try std.testing.expect(first.?.len < before);
        before = first.?.len;
    }
}

test "[cli] - [zstd size]: a kernel file that reports a size it does not hold is compressed whole" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "/proc/version", "/sys/devices/system/cpu/online" }) |path| {
        const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = file.readerStreaming(io, &.{});
        const held = buffer[0..try reader.interface.readSliceShort(&buffer)];
        try std.testing.expect(held.len != 0);
        const frame = try std.process.run(allocator, io, .{ .argv = &.{ executable, "compress", "--format", "zstd", path } });
        defer allocator.free(frame.stdout);
        defer allocator.free(frame.stderr);
        try std.testing.expectEqualStrings("", frame.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, frame.term);
        try tmp.dir.writeFile(io, .{ .sub_path = "held.zst", .data = frame.stdout });
        const plain = try std.process.run(allocator, io, .{ .argv = &.{ executable, "decompress", "held.zst" }, .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(plain.stdout);
        defer allocator.free(plain.stderr);
        try std.testing.expectEqualStrings("", plain.stderr);
        try std.testing.expectEqualStrings(held, plain.stdout);
    }
}

fn expectFailure(io: std.Io, child: *std.process.Child, message: []const u8) !void {
    var buffer: [64]u8 = undefined;
    var stderr = child.stderr.?.readerStreaming(io, &.{});
    const len = try stderr.interface.readSliceShort(&buffer);
    try std.testing.expectEqualStrings(message, buffer[0..len]);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(io));
}

test "[cli] - [zstd size]: a file cut or extended after its size is recorded is InputSizeChanged" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const noise = try allocator.alloc(u8, 1 << 21);
    defer allocator.free(noise);
    var prng = std.Random.DefaultPrng.init(0);
    prng.random().bytes(noise);
    for ([_]u64{ noise.len - 1, noise.len + 1 }) |changed| {
        try tmp.dir.writeFile(io, .{ .sub_path = "noise", .data = noise });
        const file = try tmp.dir.openFile(io, "noise", .{ .mode = .read_write });
        defer file.close(io);
        var child = try std.process.spawn(io, .{ .argv = &.{ executable, "compress", "--format", "zstd", "noise" }, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
        defer child.kill(io);
        var buffer: [4096]u8 = undefined;
        var stdout = child.stdout.?.readerStreaming(io, &buffer);
        _ = try stdout.interface.peekByte();
        try file.setLength(io, changed);
        _ = try stdout.interface.discardRemaining();
        try expectFailure(io, &child, "zipir: noise: InputSizeChanged\n");
    }
}

fn bgzfBlockSizes(stream: []const u8, sizes: []u32) []u32 {
    var at: usize = 0;
    var n: usize = 0;
    while (at < stream.len) : (n += 1) {
        const size = @as(usize, std.mem.readInt(u16, stream[at + 16 ..][0..2], .little)) + 1;
        sizes[n] = std.mem.readInt(u32, stream[at + size - 4 ..][0..4], .little);
        at += size;
    }
    return sizes[0..n];
}

test "[cli] - [bgzf]: compress, EOF policy, and index follow bgzip's behavior" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = try allocator.alloc(u8, 150000);
    defer allocator.free(text);
    @memcpy(text[0..8], "#header\n");
    for (text[8..], 8..) |*b, i| b.* = if (i % 61 == 0) '\n' else "ACGT"[i * 7 % 4];
    try tmp.dir.writeFile(io, .{ .sub_path = "text", .data = text });
    try tmp.dir.writeFile(io, .{ .sub_path = "plain.gz", .data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\x73\x04\x00\x8b\x9e\xd9\xd3\x01\x00\x00\x00" });
    const Run = struct {
        fn run(argv: []const []const u8, dir: std.Io.Dir) !std.process.RunResult {
            return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdout_limit = .limited(1 << 20) });
        }
    };
    var sizes: [8]u32 = undefined;
    const lines = try Run.run(&.{ executable, "compress", "--format", "bgzf", "text" }, tmp.dir);
    defer allocator.free(lines.stdout);
    defer allocator.free(lines.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, lines.term);
    const line_sizes = bgzfBlockSizes(lines.stdout, &sizes);
    try std.testing.expectEqual(@as(u32, 8), line_sizes[0]);
    try std.testing.expectEqual(@as(u32, 0), line_sizes[line_sizes.len - 1]);
    var end: usize = 0;
    for (line_sizes[0 .. line_sizes.len - 1]) |size| {
        end += size;
        try std.testing.expect(size <= 65280 and (end == text.len or text[end - 1] == '\n'));
    }
    for ([_]usize{ 65_000, 66_000 }, [_]u32{ 65280, 8 }) |zero, first| {
        var holds_zero = text[0..70_000].*;
        holds_zero[zero] = 0;
        try tmp.dir.writeFile(io, .{ .sub_path = "zero", .data = &holds_zero });
        const cut = try Run.run(&.{ executable, "compress", "--format", "bgzf", "zero" }, tmp.dir);
        defer allocator.free(cut.stdout);
        defer allocator.free(cut.stderr);
        try std.testing.expectEqual(first, bgzfBlockSizes(cut.stdout, &sizes)[0]);
    }
    const binary = try Run.run(&.{ executable, "compress", "--format", "bgzf", "--binary", "text" }, tmp.dir);
    defer allocator.free(binary.stdout);
    defer allocator.free(binary.stderr);
    try std.testing.expectEqualSlices(u32, &.{ 65280, 65280, 150000 - 2 * 65280, 0 }, bgzfBlockSizes(binary.stdout, &sizes));
    try tmp.dir.writeFile(io, .{ .sub_path = "t.gz", .data = binary.stdout });
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.gz", .data = binary.stdout[0 .. binary.stdout.len - 28] });
    const warning = "zipir: cut.gz: warning: EOF marker is absent. The input may be truncated\n";
    const cases = .{
        .{ &.{ executable, "decompress", "t.gz" }, @as(u8, 0), text, "" },
        .{ &.{ executable, "test", "--max-output-bytes", "150000", "t.gz" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "test", "--max-output-bytes", "149999", "t.gz" }, @as(u8, 1), "", "zipir: t.gz: OutputLimitExceeded\n" },
        .{ &.{ executable, "decompress", "cut.gz" }, @as(u8, 0), text, warning },
        .{ &.{ executable, "decompress", "--format", "bgzf", "t.gz" }, @as(u8, 0), text, "" },
        .{ &.{ executable, "test", "--format", "bgzf", "plain.gz" }, @as(u8, 1), "", "zipir: plain.gz: NotBgzf\n" },
        .{ &.{ executable, "decompress", "--format", "bgzf", "cut.gz" }, @as(u8, 0), text, warning },
        .{ &.{ executable, "test", "cut.gz" }, @as(u8, 1), "", "zipir: cut.gz: MissingEofMarker\n" },
        .{ &.{ executable, "decompress", "--format", "gzip", "cut.gz" }, @as(u8, 0), text, "" },
        .{ &.{ executable, "bgzf", "index", "t.gz" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "bgzf", "index", "--", "t.gz" }, @as(u8, 1), "", "zipir: t.gz.gzi: PathAlreadyExists\n" },
        .{ &.{ executable, "bgzf", "index", "cut.gz" }, @as(u8, 0), "", warning },
        .{ &.{ executable, "bgzf", "index", "plain.gz" }, @as(u8, 1), "", "zipir: plain.gz: NotBgzf\n" },
    };
    inline for (cases) |case| {
        const result = try Run.run(case[0], tmp.dir);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case[1] }, result.term);
        try std.testing.expectEqualSlices(u8, case[2], result.stdout);
        try std.testing.expectEqualStrings(case[3], result.stderr);
    }
    var index: [40]u8 = undefined;
    const index_file = try tmp.dir.openFile(io, "t.gz.gzi", .{});
    defer index_file.close(io);
    var index_reader = index_file.readerStreaming(io, &.{});
    try index_reader.interface.readSliceAll(&index);
    try std.testing.expectEqual(@as(u64, index.len), (try index_file.stat(io)).size);
    const first_block = @as(u64, std.mem.readInt(u16, binary.stdout[16..18], .little)) + 1;
    try std.testing.expectEqual(@as(u64, 2), std.mem.readInt(u64, index[0..8], .little));
    try std.testing.expectEqual(first_block, std.mem.readInt(u64, index[8..16], .little));
    try std.testing.expectEqual(@as(u64, 65280), std.mem.readInt(u64, index[16..24], .little));
    try std.testing.expectEqual(@as(u64, 130560), std.mem.readInt(u64, index[32..40], .little));
    var cut_index: [index.len + 1]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &index, try tmp.dir.readFile(io, "cut.gz.gzi", &cut_index));
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(io, "plain.gz.gzi", .{}));
    try tmp.dir.writeFile(io, .{ .sub_path = "one", .data = "A" });
    const one = try Run.run(&.{ executable, "compress", "--format", "bgzf", "one" }, tmp.dir);
    defer allocator.free(one.stdout);
    defer allocator.free(one.stderr);
    const block = one.stdout[0 .. one.stdout.len - 28];
    const foreign = try std.mem.concat(allocator, u8, &.{ block[0..10], "\x0c\x00XY\x02\x00\x01\x02", block[12..16], &.{ @intCast(block.len + 5), 0 }, block[18..] });
    defer allocator.free(foreign);
    try tmp.dir.writeFile(io, .{ .sub_path = "foreign.gz", .data = foreign });
    try tmp.dir.writeFile(io, .{ .sub_path = "link.gz", .data = one.stdout });
    try tmp.dir.symLink(io, "elsewhere", "link.gz.gzi", .{});
    for ([_][]const []const u8{ &.{ executable, "test", "foreign.gz" }, &.{ executable, "bgzf", "index", "link.gz" } }, [_][]const u8{ "zipir: foreign.gz: MissingEofMarker\n", "zipir: link.gz.gzi: PathAlreadyExists\n" }) |argv, message| {
        const result = try Run.run(argv, tmp.dir);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqualStrings(message, result.stderr);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "elsewhere", .{}));
    const blocks = 9000;
    const many = try std.mem.concat(allocator, u8, &(@as([blocks][]const u8, @splat(block)) ++ .{one.stdout[block.len..]}));
    defer allocator.free(many);
    try tmp.dir.writeFile(io, .{ .sub_path = "many.gz", .data = many });
    const indexed = try Run.run(&.{ executable, "bgzf", "index", "many.gz" }, tmp.dir);
    defer allocator.free(indexed.stdout);
    defer allocator.free(indexed.stderr);
    try std.testing.expectEqualStrings("", indexed.stderr);
    const many_index = try tmp.dir.readFileAlloc(io, "many.gz.gzi", allocator, .unlimited);
    defer allocator.free(many_index);
    try std.testing.expectEqual(16 * blocks - 8, many_index.len);
    try std.testing.expectEqual(blocks - 1, std.mem.readInt(u64, many_index[0..8], .little));
    for (1..blocks) |i| {
        try std.testing.expectEqual(i * block.len, std.mem.readInt(u64, many_index[16 * i - 8 ..][0..8], .little));
        try std.testing.expectEqual(i, std.mem.readInt(u64, many_index[16 * i ..][0..8], .little));
    }
}

test "[cli] - [failure]: what a command decoded or listed before an error reaches standard output" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const text = "one line of text that zipir decodes before it reads the trailer\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "text", .data = text });
    const packed_result = try std.process.run(allocator, io, .{ .argv = &.{ executable, "compress", "text" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(packed_result.stdout);
    defer allocator.free(packed_result.stderr);
    const damaged = try allocator.dupe(u8, packed_result.stdout);
    defer allocator.free(damaged);
    damaged[damaged.len - 8] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "damaged.gz", .data = damaged });
    const decoded = try std.process.run(allocator, io, .{ .argv = &.{ executable, "decompress", "damaged.gz" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(decoded.stdout);
    defer allocator.free(decoded.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, decoded.term);
    try std.testing.expectEqualStrings(text, decoded.stdout);
    try std.testing.expectEqualStrings("zipir: damaged.gz: CrcMismatch\n", decoded.stderr);

    try tmp.dir.createDirPath(io, "d");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/a.txt", .data = "one\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/b.txt", .data = "two\n" });
    const archive = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "create", "--format", "none", "d/a.txt", "d/b.txt" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(archive.stdout);
    defer allocator.free(archive.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, archive.term);
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.tar", .data = archive.stdout[0..1100] });
    const listed = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "list", "cut.tar" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(listed.stdout);
    defer allocator.free(listed.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, listed.term);
    try std.testing.expect(std.mem.endsWith(u8, listed.stdout, " d/a.txt\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, listed.stdout, "\n"));
    try std.testing.expectEqualStrings("zipir: cut.tar: Truncated\n", listed.stderr);
}

test "[cli] - [output]: runs that share an output file, or append to one, write one after another with their messages" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.gz", .data = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\xff\x73\x04\x00\x8b\x9e\xd9\xd3\x01\x00\x00\x00" });
    try tmp.dir.writeFile(io, .{ .sub_path = "big", .data = &@as([1 << 20]u8, @splat('b')) });
    const archive = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "create", "--format", "none", "a.gz" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(archive.stdout);
    defer allocator.free(archive.stderr);
    try tmp.dir.writeFile(io, .{ .sub_path = "no-end.tar", .data = archive.stdout[0..1024] });
    const blocks = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "create", "--format", "bgzf", "a.gz" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(blocks.stdout);
    defer allocator.free(blocks.stderr);
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.tar.gz", .data = blocks.stdout[0 .. blocks.stdout.len - 28] });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared", .data = "" });
    const shared = try tmp.dir.openFile(io, "shared", .{ .mode = .write_only });
    defer shared.close(io);
    const appended: std.Io.File = .{
        .handle = try std.posix.openat(tmp.dir.handle, "appended", .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600),
        .flags = .{ .nonblocking = false },
    };
    defer appended.close(io);
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    for ([_][]const []const u8{
        &.{ executable, "decompress", "a.gz" },
        &.{ executable, "tar", "create", "--format", "none", "big" },
        &.{ executable, "tar", "list", "no-end.tar" },
        &.{ executable, "tar", "list", "cut.tar.gz" },
        &.{ executable, "test", "missing" },
        &.{ executable, "compress", "a.gz" },
    }) |argv| {
        const apart = try std.process.run(allocator, io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(apart.stdout);
        defer allocator.free(apart.stderr);
        try expected.writer.print("{s}{s}|", .{ apart.stdout, apart.stderr });
        for ([_]std.Io.File{ shared, appended }) |file| {
            var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .{ .file = file }, .stderr = .{ .file = file } });
            defer child.kill(io);
            try std.testing.expectEqual(apart.term, try child.wait(io));
            try file.writeStreamingAll(io, "|");
        }
    }
    for ([_][]const u8{ "shared", "appended" }) |name| {
        const held = try tmp.dir.readFileAlloc(io, name, allocator, .unlimited);
        defer allocator.free(held);
        try std.testing.expectEqualSlices(u8, expected.written(), held);
    }
}

test "[cli] - [failure]: an output without room is named, with the reason, when compressing to any format" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var noise: [200_000]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0);
    prng.random().bytes(&noise);
    try tmp.dir.writeFile(io, .{ .sub_path = "noise", .data = &noise });
    const full = try std.Io.Dir.openFileAbsolute(io, "/dev/full", .{ .mode = .write_only });
    defer full.close(io);
    for ([_][]const u8{ "gzip", "zlib", "deflate", "zstd", "lz4", "snappy", "bgzf" }) |format| {
        var child = try std.process.spawn(io, .{ .argv = &.{ executable, "compress", "--format", format, "noise" }, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .{ .file = full }, .stderr = .pipe });
        defer child.kill(io);
        try expectFailure(io, &child, "zipir: standard output: NoSpaceLeft\n");
    }
}

test "[cli] - [tar]: create, list, and test agree in every format, with the end-block policy and path checks" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "d/a.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "d/sub/b", .data = &@as([700]u8, @splat('x')) });
    try tmp.dir.symLink(io, "a.txt", "d/s", .{});
    for ([_][]const u8{ "d", "d/a.txt", "d/sub", "d/sub/b" }, [_]u32{ 0o755, 0o640, 0o700, 0o600 }) |path, mode| {
        try tmp.dir.setFilePermissions(io, path, @enumFromInt(mode), .{});
    }
    const link_mode: u32 = @intCast(@intFromEnum((try tmp.dir.statFile(io, "d/s", .{ .follow_symlinks = false })).permissions) & 0o777);
    var link_bits: [9]u8 = undefined;
    for (&link_bits, 0..) |*c, bit| c.* = if (link_mode & (@as(u32, 0o400) >> @intCast(bit)) != 0) "rwxrwxrwx"[bit] else '-';
    var expected_storage: [512]u8 = undefined;
    const expected = try std.fmt.bufPrint(&expected_storage,
        \\drwxr-xr-x 0 1970-01-01 00:00:00 d/
        \\-rw-r----- 6 1970-01-01 00:00:00 d/a.txt
        \\l{s} 0 1970-01-01 00:00:00 d/s -> a.txt
        \\drwx------ 0 1970-01-01 00:00:00 d/sub/
        \\-rw------- 700 1970-01-01 00:00:00 d/sub/b
        \\
    , .{&link_bits});
    const Run = struct {
        fn run(argv: []const []const u8, dir: std.Io.Dir) !std.process.RunResult {
            return std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir }, .stdout_limit = .limited(1 << 20) });
        }
    };
    var plain: ?[]u8 = null;
    defer if (plain) |bytes| allocator.free(bytes);
    inline for (.{ "gzip", "zlib", "zstd", "lz4", "snappy", "bgzf", "none" }) |format| {
        const created = try Run.run(&.{ executable, "tar", "create", "--format", format, "--fast", "d" }, tmp.dir);
        defer allocator.free(created.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, created.term);
        try std.testing.expectEqualStrings("", created.stderr);
        try tmp.dir.writeFile(io, .{ .sub_path = "d." ++ format, .data = created.stdout });
        if (std.mem.eql(u8, format, "none")) plain = created.stdout else allocator.free(created.stdout);
        const listed = try Run.run(&.{ executable, "tar", "list", "d." ++ format }, tmp.dir);
        defer allocator.free(listed.stdout);
        defer allocator.free(listed.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, listed.term);
        try std.testing.expectEqualStrings(expected, listed.stdout);
        try std.testing.expectEqualStrings("", listed.stderr);
        const tested = try Run.run(&.{ executable, "tar", "test", "d." ++ format }, tmp.dir);
        defer allocator.free(tested.stdout);
        defer allocator.free(tested.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, tested.term);
        try std.testing.expectEqualStrings("", tested.stdout);
        try std.testing.expectEqualStrings("", tested.stderr);
    }
    const archive = plain.?;
    try tmp.dir.writeFile(io, .{ .sub_path = "cut.tar", .data = archive[0 .. archive.len - 1024] });
    var corrupt: [512]u8 = archive[0..512].*;
    corrupt[0] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "corrupt.tar", .data = &corrupt });
    const cases = .{
        .{ &.{ executable, "tar", "test", "--format", "none", "--", "d.none" }, @as(u8, 0), "", "" },
        .{ &.{ executable, "tar", "list", "cut.tar" }, @as(u8, 0), expected, "zipir: cut.tar: warning: end-of-archive blocks are absent. The archive may be truncated\n" },
        .{ &.{ executable, "tar", "test", "cut.tar" }, @as(u8, 1), "", "zipir: cut.tar: MissingEndMarker\n" },
        .{ &.{ executable, "tar", "test", "--format", "none", "corrupt.tar" }, @as(u8, 1), "", "zipir: corrupt.tar: BadHeaderChecksum\n" },
        .{ &.{ executable, "tar", "test", "corrupt.tar" }, @as(u8, 2), "", "zipir: corrupt.tar: unknown input format; use --format\n" },
        .{ &.{ executable, "decompress", "d.none" }, @as(u8, 2), "", "zipir: d.none: unknown input format; use --format\n" },
        .{ &.{ executable, "tar", "create", "/d" }, @as(u8, 1), "", "zipir: /d: UnsafePath\n" },
        .{ &.{ executable, "tar", "create", "d/../d" }, @as(u8, 1), "", "zipir: d/../d: UnsafePath\n" },
        .{ &.{ executable, "tar", "list", "missing.tar" }, @as(u8, 1), "", "zipir: missing.tar: FileNotFound\n" },
    };
    inline for (cases) |case| {
        const result = try Run.run(case[0], tmp.dir);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = case[1] }, result.term);
        try std.testing.expectEqualStrings(case[2], result.stdout);
        try std.testing.expectEqualStrings(case[3], result.stderr);
    }
}

fn tarHeader(name: []const u8, link: []const u8, kind: u8, mode: u32, mtime: u64) ![512]u8 {
    var header: [512]u8 = @splat(0);
    @memcpy(header[0..name.len], name);
    @memcpy(header[157..][0..link.len], link);
    header[156] = kind;
    _ = try std.fmt.bufPrint(header[100..107], "{o:0>7}", .{mode});
    _ = try std.fmt.bufPrint(header[124..135], "{o:0>11}", .{0});
    _ = try std.fmt.bufPrint(header[136..147], "{o:0>11}", .{mtime});
    @memset(header[148..156], ' ');
    var sum: u32 = 0;
    for (header) |byte| sum += byte;
    _ = try std.fmt.bufPrint(header[148..155], "{o:0>6}\x00", .{sum});
    return header;
}

test "[cli] - [tar]: list prints special mode bits as GNU tar does, times in UTC, and nothing for an empty archive" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const entries = [_]struct { u32, u64, []const u8 }{
        .{ 0o4755, 951_782_399, "-rwsr-xr-x 0 2000-02-28 23:59:59 x\n" },
        .{ 0o2640, 951_782_400, "-rw-r-S--- 0 2000-02-29 00:00:00 x\n" },
        .{ 0o1777, 1_709_251_199, "-rwxrwxrwt 0 2024-02-29 23:59:59 x\n" },
        .{ 0o1776, 1_709_251_200, "-rwxrwxrwT 0 2024-03-01 00:00:00 x\n" },
        .{ 0o4644, 1_735_689_599, "-rwSr--r-- 0 2024-12-31 23:59:59 x\n" },
        .{ 0o7000, 4_102_444_800, "---S--S--T 0 2100-01-01 00:00:00 x\n" },
    };
    var archive: [512 * (entries.len + 2)]u8 = @splat(0);
    for (entries, 0..) |entry, i| archive[512 * i ..][0..512].* = try tarHeader("x", "", '0', entry[0], entry[1]);
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    var random = std.Random.DefaultPrng.init(9);
    var times: std.Io.Writer.Allocating = .init(allocator);
    defer times.deinit();
    for (0..1000) |_| {
        const seconds = random.random().uintLessThan(u64, 1 << 33);
        const instant: std.time.epoch.EpochSeconds = .{ .secs = seconds };
        const day = instant.getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const clock = instant.getDaySeconds();
        try times.writer.writeAll(&try tarHeader("x", "", '0', 0o644, seconds));
        try expected.writer.print("-rw-r--r-- 0 {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} x\n", .{ day.year, month.month.numeric(), month.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute() });
    }
    try times.writer.writeAll(&archive);
    for (entries) |entry| try expected.writer.writeAll(entry[2]);
    try tmp.dir.writeFile(io, .{ .sub_path = "times.tar", .data = times.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "empty.tar", .data = &@as([1024]u8, @splat(0)) });
    for ([_]struct { []const u8, []const u8 }{
        .{ "times.tar", expected.written() },
        .{ "empty.tar", "" },
    }) |case| {
        const result = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "list", case[0] }, .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqualStrings("", result.stderr);
        try std.testing.expectEqualStrings(case[1], result.stdout);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    }
}

test "[cli] - [tar]: list prints names and link targets as GNU tar does: control characters, the backslash, and bytes that are no UTF-8 as escapes" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const names = [_][2][]const u8{
        .{ "\x01\x07\x08\t\n\x0b\x0c\r\x1b[2J\\\x7f ~", "\\001\\a\\b\\t\\n\\v\\f\\r\\033[2J\\\\\\177 ~" },
        .{ "\xc3\xa9\xc2\xa0a\xe2\x82\xac\xf0\x9f\xa7\xac", "\xc3\xa9\xc2\xa0a\xe2\x82\xac\xf0\x9f\xa7\xac" },
        .{ "\xc2\x9b31m", "\\302\\23331m" },
        .{ "\x9b31m \xe4\xf6 \xff\xc3", "\\23331m \\344\\366 \\377\\303" },
        .{ "\xe2\x82\xc3\xa9\xed\xa0\x80", "\\342\\202\xc3\xa9\\355\\240\\200" },
    };
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    var expected: std.Io.Writer.Allocating = .init(allocator);
    defer expected.deinit();
    for (names) |name| {
        try archive.writer.writeAll(&try tarHeader(name[0], "", '0', 0o644, 0));
        try archive.writer.writeAll(&try tarHeader("s", name[0], '2', 0o777, 0));
        try expected.writer.print("-rw-r--r-- 0 1970-01-01 00:00:00 {s}\nlrwxrwxrwx 0 1970-01-01 00:00:00 s -> {s}\n", .{ name[1], name[1] });
    }
    try archive.writer.splatByteAll(0, 1024);
    try tmp.dir.writeFile(io, .{ .sub_path = "names.tar", .data = archive.written() });
    const listed = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "list", "names.tar" }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(listed.stdout);
    defer allocator.free(listed.stderr);
    try std.testing.expectEqualStrings("", listed.stderr);
    try std.testing.expectEqualStrings(expected.written(), listed.stdout);
}

test "[cli] - [usage]: a wrong argument is named, and the help stands for a missing one" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    const help = try std.process.run(allocator, io, .{ .argv = &.{ executable, "--help" } });
    defer allocator.free(help.stdout);
    defer allocator.free(help.stderr);
    try std.testing.expect(std.mem.startsWith(u8, help.stdout, "Usage: zipir compress "));
    for ([_]struct { ?[]const u8, []const []const u8 }{
        .{ "unknown", &.{"unknown"} },
        .{ "list", &.{ "list", "a.tar" } },
        .{ "-h", &.{"-h"} },
        .{ null, &.{ "compress", "--help" } },
        .{ null, &.{ "--help", "compress" } },
        .{ "--max-output-bytes", &.{ "decompress", "--max-output-bytes" } },
        .{ "-1", &.{ "test", "--max-output-bytes", "-1" } },
        .{ "1M", &.{ "test", "--max-output-bytes", "1M" } },
        .{ "--max-output-bytes", &.{ "compress", "--max-output-bytes", "1" } },
        .{ "two", &.{ "test", "one", "two" } },
        .{ "two", &.{ "compress", "one", "two" } },
        .{ "--unknown", &.{ "decompress", "--unknown" } },
        .{ "--best", &.{ "compress", "--best", "one" } },
        .{ "--level", &.{ "compress", "--level" } },
        .{ "0", &.{ "compress", "--level", "0" } },
        .{ "2", &.{ "compress", "--level", "2" } },
        .{ "6", &.{ "compress", "--level", "6" } },
        .{ "10", &.{ "compress", "--level", "10" } },
        .{ "256", &.{ "compress", "--level", "256" } },
        .{ "-1", &.{ "compress", "--level", "-1" } },
        .{ "--level", &.{ "compress", "--level", "1", "--level", "9" } },
        .{ "--level", &.{ "compress", "--even", "--level", "5" } },
        .{ "--level", &.{ "decompress", "--level", "5" } },
        .{ "--dense", &.{ "compress", "--fast", "--dense" } },
        .{ "--fast", &.{ "compress", "--level", "1", "--fast" } },
        .{ "--fast", &.{ "decompress", "--fast" } },
        .{ "--dense", &.{ "test", "--dense" } },
        .{ "auto", &.{ "compress", "--format", "auto" } },
        .{ "xz", &.{ "compress", "--format", "xz" } },
        .{ "Gzip", &.{ "decompress", "--format", "Gzip" } },
        .{ "", &.{ "test", "--format", "" } },
        .{ "none", &.{ "decompress", "--format", "none" } },
        .{ "--format", &.{ "decompress", "--format" } },
        .{ "--format", &.{ "decompress", "--format", "zlib", "--format", "zlib" } },
        .{ "--binary", &.{ "compress", "--binary" } },
        .{ "--binary", &.{ "compress", "--format", "zlib", "--binary" } },
        .{ "--binary", &.{ "decompress", "--binary" } },
        .{ "--binary", &.{ "compress", "--format", "bgzf", "--binary", "--binary" } },
        .{ null, &.{"bgzf"} },
        .{ null, &.{ "bgzf", "index" } },
        .{ "b", &.{ "bgzf", "index", "a", "b" } },
        .{ "frob", &.{ "bgzf", "frob", "a" } },
        .{ "-x", &.{ "bgzf", "index", "-x" } },
        .{ "-", &.{ "bgzf", "index", "-" } },
        .{ null, &.{"tar"} },
        .{ null, &.{ "tar", "create" } },
        .{ "frob", &.{ "tar", "frob" } },
        .{ "compress", &.{ "tar", "compress" } },
        .{ "b", &.{ "tar", "list", "a", "b" } },
        .{ "-x", &.{ "tar", "list", "-x" } },
        .{ "--level", &.{ "tar", "list", "--level", "5" } },
        .{ "--dense", &.{ "tar", "list", "--dense" } },
        .{ "--max-output-bytes", &.{ "tar", "list", "--max-output-bytes", "1" } },
        .{ "deflate", &.{ "tar", "list", "--format", "deflate" } },
        .{ "--format", &.{ "tar", "list", "--format", "none", "--format", "none" } },
        .{ "auto", &.{ "tar", "create", "--format", "auto", "d" } },
        .{ "--even", &.{ "tar", "create", "--fast", "--even", "d" } },
        .{ "2", &.{ "tar", "create", "--level", "2", "d" } },
    }) |case| {
        const argv = try std.mem.concat(allocator, []const u8, &.{ &.{executable}, case[1] });
        defer allocator.free(argv);
        const bad = try std.process.run(allocator, io, .{ .argv = argv });
        defer allocator.free(bad.stdout);
        defer allocator.free(bad.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad.term);
        try std.testing.expectEqualStrings("", bad.stdout);
        var buffer: [80]u8 = undefined;
        const named = if (case[0]) |word| try std.fmt.bufPrint(&buffer, "zipir: {s}: wrong argument; see zipir --help\n", .{word}) else help.stdout;
        try std.testing.expectEqualStrings(named, bad.stderr);
    }
}

test "[cli] - [failure]: an index without room names the reason, and leaves no part of itself" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.gz", .data = "\x1f\x8b\x08\x04\x00\x00\x00\x00\x00\xff\x06\x00BC\x02\x00\x1b\x00\x03\x00\x00\x00\x00\x00\x00\x00\x00\x00" });
    const result = try std.process.run(allocator, io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' XFSZ && ulimit -f 0 && exec \"$0\" bgzf index a.gz", executable }, .cwd = .{ .dir = tmp.dir } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try std.testing.expectEqualStrings("zipir: a.gz.gzi: FileTooBig\n", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "a.gz.gzi", .{}));
}

test "[cli] - [failure]: a file that cannot be read is named, with the reason, also inside a folder that is packed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/sub");
    if (builtin.os.tag == .linux) try std.testing.expectEqual(0, std.os.linux.mknodat(tmp.dir.handle, "d/pipe", std.os.linux.S.IFIFO | 0o600, 0));
    const skipped = if (builtin.os.tag == .linux) "zipir: d/pipe: warning: skipped, not a file, directory, or link\n" else "";
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ executable, "decompress" }, "zipir: Truncated\n" },
        .{ &.{ executable, "compress", "d" }, "zipir: d: IsDir\n" },
        .{ &.{ executable, "decompress", "--format", "gzip", "d" }, "zipir: d: IsDir\n" },
        .{ &.{ executable, "tar", "list", "d" }, "zipir: d: IsDir\n" },
        .{ &.{ executable, "bgzf", "index", "d" }, "zipir: d: IsDir\n" },
        .{ &.{ executable, "tar", "create", "d", "d/sub/gone" }, skipped ++ "zipir: d/sub/gone: FileNotFound\n" },
    }) |case| {
        const result = try std.process.run(allocator, io, .{ .argv = case[0], .cwd = .{ .dir = tmp.dir } });
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
        try std.testing.expectEqualStrings(case[1], result.stderr);
    }
}

test "[cli] - [tar]: an archive written into the folder it packs, or named as a path, leaves itself out with a warning" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/sub");
    var noise: [300_000]u8 = undefined;
    var random = std.Random.DefaultPrng.init(3);
    random.random().bytes(&noise);
    for ([_][]const u8{ "d/a", "d/z" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = &noise });
    const warning = "zipir: d/sub/self.tar: warning: skipped, it is the archive itself\n";
    for ([_][]const []const u8{ &.{"d"}, &.{ "d/a", "d/sub/self.tar", "d/z" } }, [_]usize{ 4, 2 }) |paths, entries| {
        for ([_][]const u8{ "none", "gzip", "zstd" }) |format| {
            const archive = try tmp.dir.createFile(io, "d/sub/self.tar", .{});
            defer archive.close(io);
            const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ executable, "tar", "create", "--format", format }, paths });
            defer allocator.free(argv);
            var child = try std.process.spawn(io, .{ .argv = argv, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .{ .file = archive }, .stderr = .pipe });
            defer child.kill(io);
            var buffer: [256]u8 = undefined;
            var stderr = child.stderr.?.readerStreaming(io, &.{});
            try std.testing.expectEqualStrings(warning, buffer[0..try stderr.interface.readSliceShort(&buffer)]);
            try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
            const listed = try std.process.run(allocator, io, .{ .argv = &.{ executable, "tar", "list", "d/sub/self.tar" }, .cwd = .{ .dir = tmp.dir } });
            defer allocator.free(listed.stdout);
            defer allocator.free(listed.stderr);
            try std.testing.expectEqualStrings("", listed.stderr);
            try std.testing.expectEqual(entries, std.mem.count(u8, listed.stdout, "\n"));
            try std.testing.expectEqual(null, std.mem.find(u8, listed.stdout, "self.tar"));
        }
    }
}

test "[cli] - [tar]: a folder that a link replaces while it is packed is read on, and the link is not followed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d/sub/deep");
    try tmp.dir.createDirPath(io, "outside/deep");
    const large = try allocator.alloc(u8, 1 << 20);
    defer allocator.free(large);
    @memset(large, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "d/sub/a", .data = large });
    for ([_][]const u8{ "d/sub/deep/b", "d/sub/f" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "inside" });
    for ([_][]const u8{ "outside/deep/b", "outside/f" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "secret" });
    var child = try std.process.spawn(io, .{ .argv = &.{ executable, "tar", "create", "--format", "none", "d" }, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
    defer child.kill(io);
    var stdout = child.stdout.?.readerStreaming(io, &.{});
    var archive: std.Io.Writer.Allocating = .init(allocator);
    defer archive.deinit();
    try stdout.interface.streamExact(&archive.writer, 1);
    try tmp.dir.rename("d/sub", tmp.dir, "kept", io);
    try tmp.dir.symLink(io, "../outside", "d/sub", .{});
    _ = try stdout.interface.streamRemaining(&archive.writer);
    var stderr = child.stderr.?.readerStreaming(io, &.{});
    var buffer: [256]u8 = undefined;
    try std.testing.expectEqualStrings("", buffer[0..try stderr.interface.readSliceShort(&buffer)]);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
    try std.testing.expectEqual(0, std.mem.count(u8, archive.written(), "secret"));
    try std.testing.expectEqual(2, std.mem.count(u8, archive.written(), "inside"));
}

test "[cli] - [tar]: folders deeper than the soft limit of open files are packed" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const levels = 100;
    try tmp.dir.createDirPath(io, &@as([2 * levels]u8, @bitCast(@as([levels][2]u8, @splat("d/".*)))));
    const created = try std.process.run(allocator, io, .{ .argv = &.{ "/bin/sh", "-c", "ulimit -Sn 32 && exec \"$0\" tar create --format none d", executable }, .cwd = .{ .dir = tmp.dir }, .stdout_limit = .limited(1 << 20) });
    defer allocator.free(created.stdout);
    defer allocator.free(created.stderr);
    try std.testing.expectEqualStrings("", created.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, created.term);
    try std.testing.expect(created.stdout.len > 512 * levels);
}

test "[cli] - [tar]: a file that changes while it is packed is a warning, and one that shrinks an error" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    const executable = try std.Io.Dir.cwd().realPathFileAlloc(io, COMMAND, allocator);
    defer allocator.free(executable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d");
    const large = try allocator.alloc(u8, 1 << 20);
    defer allocator.free(large);
    @memset(large, 'a');
    for ([_]enum { grown, rewritten, shrunk }{ .grown, .rewritten, .shrunk }) |change| {
        try tmp.dir.writeFile(io, .{ .sub_path = "d/log", .data = large });
        const file = try tmp.dir.openFile(io, "d/log", .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(0) } });
        var child = try std.process.spawn(io, .{ .argv = &.{ executable, "tar", "create", "--format", "none", "d" }, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .pipe });
        defer child.kill(io);
        var stdout = child.stdout.?.readerStreaming(io, &.{});
        var archive: std.Io.Writer.Allocating = .init(allocator);
        defer archive.deinit();
        try stdout.interface.streamExact(&archive.writer, 1);
        switch (change) {
            .grown => try file.setLength(io, large.len + 1),
            .rewritten => try file.writePositionalAll(io, "b", large.len - 1),
            .shrunk => try file.setLength(io, large.len / 2),
        }
        _ = try stdout.interface.streamRemaining(&archive.writer);
        var stderr = child.stderr.?.readerStreaming(io, &.{});
        var buffer: [256]u8 = undefined;
        const message = buffer[0..try stderr.interface.readSliceShort(&buffer)];
        try std.testing.expectEqualStrings(if (change == .shrunk) "zipir: d/log: SourceTooShort\n" else "zipir: d/log: warning: changed while it was read\n", message);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = @intFromBool(change == .shrunk) }, try child.wait(io));
        if (change != .shrunk) try std.testing.expectEqual(512 + 512 + large.len + 1024, archive.written().len);
    }
}
