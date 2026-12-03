//! Streams gzip, BGZF, zlib, raw DEFLATE, and zstd files and standard input through zipir, and lists, tests, and
//! creates tar archives in those formats or plain. `--format auto` tries a plain tar header first (tar commands),
//! then gzip (BGZF by its first member's `BC` subfield), zlib by its header, and zstd by its frame or skippable
//! frame magic; input under two bytes is truncated gzip. gzip, zlib, raw DEFLATE, and zstd workspaces come from the
//! page allocator without a fill, so the zstd reader's 8 MiB window cap costs only what a frame touches. A zstd frame
//! records the size that a regular file of 128 KiB or more reports; the compressor counts shorter input itself, so a
//! small wrong report does no harm. A compressor that fails while standard output has no error was given another
//! number of bytes than the file reported, which is `InputSizeChanged`.
//! `tar list` prints GNU `tar -tv --full-time`'s line without the owner column, in UTC. `tar create` never follows
//! symlinks, refuses absolute and `..` names, writes directory contents in byte order of names, and does not detect
//! hardlinks (`std.Io.File.Stat` has no device number).

const std = @import("std");
const zipir = @import("zipir");

const USAGE =
    \\Usage: zipir compress [--format gzip|zlib|deflate|zstd|bgzf] [--binary] [--fast|--even|--dense] [--] [FILE|-]
    \\       zipir decompress [--format auto|gzip|zlib|deflate|zstd] [--max-output-bytes N] [--] [FILE|-]
    \\       zipir test [--format auto|gzip|zlib|deflate|zstd] [--max-output-bytes N] [--] [FILE|-]
    \\       zipir bgzf index [--] FILE
    \\       zipir tar list|test [--format auto|gzip|zlib|zstd|bgzf|none] [--] [FILE|-]
    \\       zipir tar create [--format gzip|zlib|zstd|bgzf|none] [--fast|--even|--dense] [--] PATH...
    \\       zipir --version
    \\       zipir --help
    \\
    \\compress writes gzip to stdout unless --format says otherwise; --even is the default preset,
    \\--fast trades size for speed, and --dense speed for size.
    \\BGZF blocks end at text lines, as bgzip's do, unless the first 64 KiB hold a NUL byte or --binary is given.
    \\decompress writes to stdout; test verifies and discards output.
    \\--format auto, the default for decompress and test, detects gzip, BGZF, zlib, and zstd;
    \\raw DEFLATE has no signature and needs --format deflate; --format gzip reads BGZF as plain gzip.
    \\BGZF input without its EOF marker is a warning for decompress and an error for test.
    \\bgzf index writes FILE.gzi, the index bgzip -r writes, and never replaces an existing one.
    \\tar list prints mode, size, UTC time, and name per entry; tar test checks every header and the end blocks.
    \\tar --format auto also detects a plain archive (none); an archive without end blocks is a warning
    \\for list and an error for test. tar create writes an archive of PATH... (relative, without ..) to
    \\stdout, gzip unless --format says otherwise, with owner 0 and time 0; hardlinked files are stored whole.
    \\FILE defaults to stdin. Concatenated gzip members and zstd frames are supported; zstd frames with
    \\windows up to 8 MiB are decoded.
    \\Corrupt, truncated, or trailing data returns a nonzero status.
    \\Output may be partial on failure. Input files are preserved.
    \\
;

const ZSTD_PLEDGE_MIN = 1 << 17;

var zstd_window_refused = false;

const WINDOW_HINT = "zipir: the frame needs a window over 8 MiB, as zstd --long and --ultra write; " ++
    "decompress it with zstd -d, or in a program with zipir.zstd.SliceDecoder, which takes any window\n";

pub fn main(init: std.process.Init.Minimal) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    const status = run(io, init.args) catch |err| failed: {
        var buffer: [256]u8 = undefined;
        var stderr = std.Io.File.stderr().writer(io, &buffer);
        stderr.interface.print("zipir: {s}\n", .{@errorName(err)}) catch {};
        if (zstd_window_refused) stderr.interface.writeAll(WINDOW_HINT) catch {};
        stderr.interface.flush() catch {};
        break :failed @as(u8, 1);
    };
    if (status != 0) std.process.exit(status);
}

fn run(io: std.Io, process_args: std.process.Args) !u8 {
    const allocator = std.heap.page_allocator;
    const args = try process_args.toSlice(allocator);
    defer allocator.free(args);
    var output_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &output_buffer);
    errdefer stdout.interface.flush() catch {};
    if (args.len <= 1 or (args.len == 2 and std.mem.eql(u8, args[1], "--version"))) {
        try stdout.interface.print("zipir {d}.{d}.{d}\n", .{
            zipir.version.major, zipir.version.minor, zipir.version.patch,
        });
        try stdout.interface.flush();
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try stdout.interface.writeAll(USAGE);
        try stdout.interface.flush();
        return 0;
    }
    if (std.mem.eql(u8, args[1], "bgzf")) return bgzfIndex(io, allocator, args[2..]);
    if (std.mem.eql(u8, args[1], "tar")) return tarCommand(io, allocator, args[2..], &stdout.interface);
    const verify = std.mem.eql(u8, args[1], "test");
    const compress = std.mem.eql(u8, args[1], "compress");
    if (!compress and !verify and !std.mem.eql(u8, args[1], "decompress")) return usage(io);
    var path: ?[]const u8 = null;
    var format: ?zipir.Format = null;
    var max_output_bytes: u64 = std.math.maxInt(u64);
    var compress_options: zipir.gzip.CompressOptions = .{};
    var literal = false;
    var bgzf_output = false;
    var binary = false;
    var has_format = false;
    var has_limit = false;
    var has_preset = false;
    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!literal and std.mem.eql(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--format")) {
            if (has_format or i + 1 == args.len) return usage(io);
            i += 1;
            if (std.mem.eql(u8, args[i], "auto")) {
                if (compress) return usage(io);
            } else if (std.mem.eql(u8, args[i], "bgzf")) {
                if (!compress) return usage(io);
                bgzf_output = true;
            } else format = std.meta.stringToEnum(zipir.Format, args[i]) orelse return usage(io);
            has_format = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--max-output-bytes")) {
            if (compress or has_limit or i + 1 == args.len) return usage(io);
            i += 1;
            max_output_bytes = std.fmt.parseInt(u64, args[i], 10) catch return usage(io);
            has_limit = true;
            continue;
        }
        if (!literal and presetFlag(arg) != null) {
            if (!compress or has_preset) return usage(io);
            compress_options.preset = presetFlag(arg).?;
            has_preset = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--level")) {
            if (!compress or has_preset or i + 1 == args.len) return usage(io);
            i += 1;
            const number = std.fmt.parseInt(u8, args[i], 10) catch return usage(io);
            compress_options.preset = std.enums.fromInt(zipir.Preset, number) orelse return usage(io);
            has_preset = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--binary")) {
            if (!compress or binary) return usage(io);
            binary = true;
            continue;
        }
        if (path != null or (!literal and arg.len > 1 and arg[0] == '-')) return usage(io);
        path = arg;
    }
    if (binary and !bgzf_output) return usage(io);
    const input_path = path orelse "-";
    const stdin = std.mem.eql(u8, input_path, "-");
    const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, input_path, .{});
    defer if (!stdin) file.close(io);
    var input_buffer: [32768]u8 = undefined;
    var reader = file.readerStreaming(io, &input_buffer);
    if (bgzf_output) {
        try compressBgzf(io, allocator, file, &stdout.interface, compress_options.preset, binary);
        try stdout.interface.flush();
        return 0;
    }
    if (compress) {
        switch (format orelse .gzip) {
            inline else => |selected| {
                const encoder = try createWorkspace(zipir.Compressor(selected));
                defer destroyWorkspace(encoder);
                try encoder.init(&stdout.interface, compress_options);
                if (comptime selected == .zstd) {
                    if (!stdin) {
                        const info = try file.stat(io);
                        if (info.kind == .file and info.size >= ZSTD_PLEDGE_MIN) encoder.pledge(info.size);
                    }
                }
                compressAll(encoder, &reader.interface) catch |err| {
                    return if (err == error.WriteFailed and stdout.err == null) error.InputSizeChanged else err;
                };
            },
        }
        try stdout.interface.flush();
        return 0;
    }
    const input: Input = if (format) |known| .{ .codec = known } else try detect(&reader.interface, false) orelse return unknownFormat(io);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const writer = if (verify) &discard.writer else &stdout.interface;
    if (input == .plain) return unknownFormat(io);
    if (input == .codec) {
        switch (input.codec) {
            inline else => |known| {
                const decoder = try createWorkspace(zipir.Decompressor(known));
                defer destroyWorkspace(decoder);
                try decodeAll(known, decoder, &reader.interface, writer, .{ .max_output_bytes = max_output_bytes });
            },
        }
        try writer.flush();
        return 0;
    }
    try decompressBgzf(io, allocator, &reader.interface, writer, max_output_bytes, verify);
    return 0;
}

fn createWorkspace(comptime T: type) !*T {
    const bytes = std.heap.page_allocator.rawAlloc(@sizeOf(T), .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @ptrCast(@alignCast(bytes));
}

fn destroyWorkspace(workspace: anytype) void {
    const T = @TypeOf(workspace.*);
    std.heap.page_allocator.rawFree(@as([*]u8, @ptrCast(workspace))[0..@sizeOf(T)], .of(T), @returnAddress());
}

fn decompressAll(decoder: anytype, input: *std.Io.Reader, out: *std.Io.Writer, options: std.meta.Child(@TypeOf(decoder)).DecompressOptions) !void {
    decoder.init(input, options);
    _ = decoder.reader.streamRemaining(out) catch |err| return switch (err) {
        error.ReadFailed => decoder.err.?,
        error.WriteFailed => error.WriteFailed,
    };
}

fn compressAll(encoder: anytype, input: *std.Io.Reader) !void {
    _ = try input.streamRemaining(&encoder.writer);
    _ = try encoder.finish();
}

const Input = union(enum) { codec: zipir.Format, bgzf, plain };

fn detect(reader: *std.Io.Reader, archive: bool) !?Input {
    if (archive) {
        if (reader.peek(512)) |block| {
            if (zipir.tar.isHeader(block[0..512]) or std.mem.allEqual(u8, block, 0)) return .plain;
        } else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return err,
        }
    }
    const head = reader.peek(2) catch |err| switch (err) {
        error.EndOfStream => return .{ .codec = .gzip },
        error.ReadFailed => return err,
    };
    if (head[0] == 0x1f and head[1] == 0x8b) return if (try isBgzf(reader)) .bgzf else .{ .codec = .gzip };
    if (head[0] & 0x0f == 8 and head[0] >> 4 <= 7 and (@as(u16, head[0]) << 8 | head[1]) % 31 == 0) return .{ .codec = .zlib };
    if (reader.peek(4)) |magic| {
        const word = std.mem.readInt(u32, magic[0..4], .little);
        if (word == 0xFD2FB528 or word & 0xFFFFFFF0 == 0x184D2A50) return .{ .codec = .zstd };
    } else |err| switch (err) {
        error.EndOfStream => {},
        error.ReadFailed => return err,
    }
    return null;
}

fn unknownFormat(io: std.Io) !u8 {
    var buffer: [128]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buffer);
    try stderr.interface.writeAll("zipir: unknown input format; use --format\n");
    try stderr.interface.flush();
    return 2;
}

fn isBgzf(reader: *std.Io.Reader) !bool {
    const fixed = reader.peek(12) catch |err| switch (err) {
        error.EndOfStream => return false,
        error.ReadFailed => return err,
    };
    if (fixed[0] != 0x1f or fixed[1] != 0x8b or fixed[3] & 4 == 0) return false;
    const header_len = 12 + @as(usize, std.mem.readInt(u16, fixed[10..12], .little));
    if (header_len > reader.buffer.len) return false;
    const header = reader.peek(header_len) catch |err| switch (err) {
        error.EndOfStream => return false,
        error.ReadFailed => return err,
    };
    var i: usize = 12;
    while (i + 4 <= header.len) {
        const len = std.mem.readInt(u16, header[i + 2 ..][0..2], .little);
        if (header[i] == 'B' and header[i + 1] == 'C' and len == 2) return true;
        i += 4 + len;
    }
    return false;
}

fn compressBgzf(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File, out: *std.Io.Writer, preset: zipir.Preset, binary: bool) !void {
    var buffer: [65536]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    const head = reader.interface.peekGreedy(buffer.len) catch |err| switch (err) {
        error.EndOfStream => reader.interface.buffered(),
        error.ReadFailed => return err,
    };
    const split: zipir.bgzf.Split = if (binary or std.mem.findScalar(u8, head, 0) != null) .fill else .lines;
    const encoder = try allocator.create(zipir.bgzf.Compressor);
    defer allocator.destroy(encoder);
    try encoder.init(out, .{ .preset = preset, .split = split });
    compressAll(encoder, &reader.interface) catch |err| return encoder.err orelse err;
}

fn bgzfIndex(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    if (args.len < 2 or !std.mem.eql(u8, args[0], "index")) return usage(io);
    const literal = args.len == 3 and std.mem.eql(u8, args[1], "--");
    if (args.len != @as(usize, if (literal) 3 else 2)) return usage(io);
    const path = args[args.len - 1];
    if (!literal and path.len > 0 and path[0] == '-') return usage(io);
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [65536]u8 = undefined;
    var count: usize = 0;
    {
        var reader = file.reader(io, &buffer);
        var scanner = zipir.bgzf.scan(&reader.interface, .{});
        while (try scanner.next()) |block| count += @intFromBool(block.data_size != 0);
    }
    const entries = try allocator.alloc(zipir.bgzf.IndexEntry, count);
    defer allocator.free(entries);
    var builder: zipir.bgzf.IndexBuilder = .init(entries);
    var reader = file.reader(io, &buffer);
    var scanner = zipir.bgzf.scan(&reader.interface, .{});
    while (try scanner.next()) |block| try builder.add(block.coffset, block.data_size);
    const name = try std.fmt.allocPrint(allocator, "{s}.gzi", .{path});
    defer allocator.free(name);
    const out = try cwd.createFile(io, name, .{ .exclusive = true });
    errdefer cwd.deleteFile(io, name) catch {};
    defer out.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = out.writer(io, &out_buffer);
    try zipir.bgzf.writeIndex(&writer.interface, builder.slice());
    try writer.interface.flush();
    return 0;
}

fn decompressBgzf(io: std.Io, allocator: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer, max_output_bytes: u64, verify: bool) !void {
    const decoder = try allocator.create(zipir.bgzf.Decompressor);
    defer allocator.destroy(decoder);
    try decompressAll(decoder, reader, writer, .{ .max_output_bytes = max_output_bytes, .require_eof_marker = verify });
    try writer.flush();
    if (decoder.framing.eof_marker) return;
    var buffer: [128]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buffer);
    try stderr.interface.writeAll("zipir: warning: EOF marker is absent. The input may be truncated\n");
    try stderr.interface.flush();
}

fn tarCommand(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8, stdout: *std.Io.Writer) !u8 {
    if (args.len == 0) return usage(io);
    const create = std.mem.eql(u8, args[0], "create");
    const verify = std.mem.eql(u8, args[0], "test");
    if (!create and !verify and !std.mem.eql(u8, args[0], "list")) return usage(io);
    var input: ?Input = null;
    var preset: zipir.Preset = .even;
    var has_format = false;
    var has_preset = false;
    var literal = false;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (!literal and std.mem.eql(u8, arg, "--")) {
            literal = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--format")) {
            if (has_format or i + 1 == args.len) return usage(io);
            i += 1;
            input = if (std.mem.eql(u8, args[i], "none")) .plain else if (std.mem.eql(u8, args[i], "bgzf")) .bgzf else if (std.mem.eql(u8, args[i], "gzip")) .{ .codec = .gzip } else if (std.mem.eql(u8, args[i], "zlib")) .{ .codec = .zlib } else if (std.mem.eql(u8, args[i], "zstd")) .{ .codec = .zstd } else if (!create and std.mem.eql(u8, args[i], "auto")) null else return usage(io);
            has_format = true;
            continue;
        }
        if (!literal and presetFlag(arg) != null) {
            if (!create or has_preset) return usage(io);
            preset = presetFlag(arg).?;
            has_preset = true;
            continue;
        }
        if (!literal and std.mem.eql(u8, arg, "--level")) {
            if (!create or has_preset or i + 1 == args.len) return usage(io);
            i += 1;
            const value = std.fmt.parseInt(u8, args[i], 10) catch return usage(io);
            preset = std.enums.fromInt(@TypeOf(preset), value) orelse return usage(io);
            has_preset = true;
            continue;
        }
        if (!literal and arg.len > 1 and arg[0] == '-') return usage(io);
        try paths.append(allocator, arg);
    }
    if (create) {
        if (paths.items.len == 0) return usage(io);
        try createArchive(io, allocator, paths.items, input orelse .{ .codec = .gzip }, preset, stdout);
        try stdout.flush();
        return 0;
    }
    if (paths.items.len > 1) return usage(io);
    const input_path = if (paths.items.len == 1) paths.items[0] else "-";
    const stdin = std.mem.eql(u8, input_path, "-");
    const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, input_path, .{});
    defer if (!stdin) file.close(io);
    var input_buffer: [32768]u8 = undefined;
    var reader = file.readerStreaming(io, &input_buffer);
    const selected = input orelse try detect(&reader.interface, true) orelse return unknownFormat(io);
    var name: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var link: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var lister: Lister = .{ .out = if (verify) null else stdout };
    var archive: zipir.tar.Reader(Lister) = .init(&lister, .{ .name = &name, .link = &link });
    readArchive(io, allocator, &reader.interface, selected, &archive.writer, verify) catch |err| {
        if (err == error.WriteFailed) _ = try archive.finish();
        return err;
    };
    const summary = try archive.finish();
    try stdout.flush();
    if (summary.end_marker) return 0;
    if (verify) return error.MissingEndMarker;
    var buffer: [128]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buffer);
    try stderr.interface.writeAll("zipir: warning: end-of-archive blocks are absent. The archive may be truncated\n");
    try stderr.interface.flush();
    return 0;
}

fn decodeAll(comptime format: zipir.Format, decoder: anytype, reader: *std.Io.Reader, writer: *std.Io.Writer, options: std.meta.Child(@TypeOf(decoder)).DecompressOptions) !void {
    decompressAll(decoder, reader, writer, options) catch |err| {
        if (format == .zstd and err == error.WindowTooLarge) zstd_window_refused = true;
        return err;
    };
}

fn readArchive(io: std.Io, allocator: std.mem.Allocator, reader: *std.Io.Reader, input: Input, archive: *std.Io.Writer, verify: bool) !void {
    switch (input) {
        .codec => |codec| switch (codec) {
            inline else => |known| {
                const decoder = try createWorkspace(zipir.Decompressor(known));
                defer destroyWorkspace(decoder);
                try decodeAll(known, decoder, reader, archive, .{});
            },
        },
        .bgzf => try decompressBgzf(io, allocator, reader, archive, std.math.maxInt(u64), verify),
        .plain => while (true) {
            const bytes = reader.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return err,
            };
            try archive.writeAll(bytes);
            reader.toss(bytes.len);
        },
    }
}

const Lister = struct {
    out: ?*std.Io.Writer,

    pub fn entry(self: *Lister, e: zipir.tar.Entry) !zipir.tar.Action {
        const out = self.out orelse return .skip;
        var mode: [10]u8 = undefined;
        mode[0] = switch (e.kind) {
            .file => '-',
            .directory => 'd',
            .symlink => 'l',
            .hardlink => 'h',
            .char_device => 'c',
            .block_device => 'b',
            .fifo => 'p',
            .other => '?',
        };
        for (0..9) |bit| {
            const set = e.mode & (@as(u32, 0o400) >> @intCast(bit)) != 0;
            mode[1 + bit] = if (set) "rwxrwxrwx"[bit] else '-';
        }
        for ([_]u32{ 0o4000, 0o2000, 0o1000 }, [_]usize{ 3, 6, 9 }, [_]u8{ 's', 's', 't' }) |flag, at, letter| {
            if (e.mode & flag != 0) mode[at] = if (mode[at] == 'x') letter else std.ascii.toUpper(letter);
        }
        const time = civil(e.mtime);
        try out.print("{s} {d} ", .{ &mode, e.size });
        if (time.year >= 0) try out.print("{d:0>4}", .{@as(u64, @intCast(time.year))}) else try out.print("{d}", .{time.year});
        try out.print("-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s}", .{ time.month, time.day, time.hour, time.minute, time.second, e.name });
        switch (e.kind) {
            .symlink => try out.print(" -> {s}", .{e.link_name}),
            .hardlink => try out.print(" link to {s}", .{e.link_name}),
            else => {},
        }
        try out.writeByte('\n');
        return .skip;
    }

    pub fn data(self: *Lister, bytes: []const u8) !void {
        _ = self;
        _ = bytes;
    }

    pub fn entryEnd(self: *Lister) !void {
        _ = self;
    }
};

const Civil = struct { year: i64, month: u8, day: u8, hour: u8, minute: u8, second: u8 };

fn civil(seconds: i64) Civil {
    const days = @divFloor(seconds, 86400);
    const rest: u32 = @intCast(@mod(seconds, 86400));
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const day = doy - @divFloor(153 * mp + 2, 5) + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = yoe + era * 400 + @intFromBool(month <= 2),
        .month = @intCast(month),
        .day = @intCast(day),
        .hour = @intCast(rest / 3600),
        .minute = @intCast(rest / 60 % 60),
        .second = @intCast(rest % 60),
    };
}

fn presetFlag(arg: []const u8) ?zipir.Preset {
    if (!std.mem.startsWith(u8, arg, "--")) return null;
    return std.meta.stringToEnum(zipir.Preset, arg[2..]);
}

fn createArchive(io: std.Io, allocator: std.mem.Allocator, paths: []const []const u8, output: Input, preset: zipir.Preset, stdout: *std.Io.Writer) !void {
    for (paths) |path| if (!safePath(path)) return error.UnsafePath;
    var tree: Tree = .{ .io = io, .allocator = allocator, .roots = paths };
    defer tree.deinit();
    var buffer: [65536]u8 = undefined;
    var archive: zipir.tar.Writer(Tree) = .init(&tree, &buffer, .{});
    writeArchive(allocator, &archive.reader, output, preset, stdout) catch |err| {
        if (err == error.ReadFailed) _ = try archive.finish();
        return err;
    };
}

fn writeArchive(allocator: std.mem.Allocator, archive: *std.Io.Reader, output: Input, preset: zipir.Preset, stdout: *std.Io.Writer) !void {
    switch (output) {
        .codec => |codec| switch (codec) {
            inline else => |known| {
                const encoder = try createWorkspace(zipir.Compressor(known));
                defer destroyWorkspace(encoder);
                try encoder.init(stdout, .{ .preset = preset });
                try compressAll(encoder, archive);
            },
        },
        .bgzf => {
            const encoder = try allocator.create(zipir.bgzf.Compressor);
            defer allocator.destroy(encoder);
            try encoder.init(stdout, .{ .preset = preset });
            compressAll(encoder, archive) catch |err| return encoder.err orelse err;
        },
        .plain => _ = try archive.streamRemaining(stdout),
    }
}

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

const Tree = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    roots: []const []const u8,
    root_index: usize = 0,
    stack: std.ArrayList(Frame) = .empty,
    path: std.ArrayList(u8) = .empty,
    link: [zipir.tar.MAX_NAME + 1]u8 = undefined,
    file: ?std.Io.File = null,
    file_reader: std.Io.File.Reader = undefined,
    read_buffer: [65536]u8 = undefined,

    const Frame = struct { prefix_len: usize, bytes: []u8, spans: []Span, next: usize };
    const Span = struct { start: usize, len: usize };

    fn deinit(self: *Tree) void {
        if (self.file) |f| f.close(self.io);
        for (self.stack.items) |frame| self.freeFrame(frame);
        self.stack.deinit(self.allocator);
        self.path.deinit(self.allocator);
    }

    pub fn next(self: *Tree) !?zipir.tar.Entry {
        if (self.file) |f| {
            f.close(self.io);
            self.file = null;
        }
        while (true) {
            if (self.stack.items.len != 0) {
                const top = &self.stack.items[self.stack.items.len - 1];
                if (top.next == top.spans.len) {
                    self.path.shrinkRetainingCapacity(top.prefix_len);
                    self.freeFrame(top.*);
                    _ = self.stack.pop();
                    continue;
                }
                const span = top.spans[top.next];
                const name = top.bytes[span.start..][0..span.len];
                top.next += 1;
                self.path.shrinkRetainingCapacity(top.prefix_len);
                try self.path.append(self.allocator, '/');
                try self.path.appendSlice(self.allocator, name);
            } else {
                if (self.root_index == self.roots.len) return null;
                self.path.clearRetainingCapacity();
                try self.path.appendSlice(self.allocator, std.mem.trimEnd(u8, self.roots[self.root_index], "/"));
                self.root_index += 1;
            }
            if (try self.visit()) |entry| return entry;
        }
    }

    pub fn data(self: *Tree) *std.Io.Reader {
        return &self.file_reader.interface;
    }

    fn visit(self: *Tree) !?zipir.tar.Entry {
        const cwd = std.Io.Dir.cwd();
        const path = self.path.items;
        const stat = try cwd.statFile(self.io, path, .{ .follow_symlinks = false });
        const mode: u32 = @intCast(@intFromEnum(stat.permissions) & 0o7777);
        switch (stat.kind) {
            .directory => {
                var dir = try cwd.openDir(self.io, path, .{ .iterate = true });
                defer dir.close(self.io);
                var bytes: std.ArrayList(u8) = .empty;
                defer bytes.deinit(self.allocator);
                var spans: std.ArrayList(Span) = .empty;
                defer spans.deinit(self.allocator);
                var it = dir.iterate();
                while (try it.next(self.io)) |e| {
                    try spans.append(self.allocator, .{ .start = bytes.items.len, .len = e.name.len });
                    try bytes.appendSlice(self.allocator, e.name);
                }
                std.mem.sort(Span, spans.items, bytes.items, lessThan);
                var frame: Frame = .{ .prefix_len = path.len, .bytes = try bytes.toOwnedSlice(self.allocator), .spans = &.{}, .next = 0 };
                frame.spans = spans.toOwnedSlice(self.allocator) catch |err| {
                    self.allocator.free(frame.bytes);
                    return err;
                };
                self.stack.append(self.allocator, frame) catch |err| {
                    self.freeFrame(frame);
                    return err;
                };
                try self.path.append(self.allocator, '/');
                return .{ .name = self.path.items, .link_name = "", .kind = .directory, .size = 0, .mode = mode, .mtime = 0 };
            },
            .sym_link => {
                const n = try cwd.readLink(self.io, path, &self.link);
                return .{ .name = path, .link_name = self.link[0..n], .kind = .symlink, .size = 0, .mode = mode, .mtime = 0 };
            },
            .file => {
                const file = try cwd.openFile(self.io, path, .{});
                self.file = file;
                self.file_reader = file.readerStreaming(self.io, &self.read_buffer);
                if (stat.size < 1 << 20) self.file_reader.mode = .streaming_simple;
                return .{ .name = path, .link_name = "", .kind = .file, .size = stat.size, .mode = mode, .mtime = 0 };
            },
            else => {
                var buffer: [256]u8 = undefined;
                var stderr = std.Io.File.stderr().writer(self.io, &buffer);
                try stderr.interface.print("zipir: warning: skipped {s}: not a file, directory, or link\n", .{path});
                try stderr.interface.flush();
                return null;
            },
        }
    }

    fn freeFrame(self: *Tree, frame: Frame) void {
        self.allocator.free(frame.bytes);
        self.allocator.free(frame.spans);
    }

    fn lessThan(bytes: []const u8, a: Span, b: Span) bool {
        return std.mem.lessThan(u8, bytes[a.start..][0..a.len], bytes[b.start..][0..b.len]);
    }
};

fn usage(io: std.Io) !u8 {
    var buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(io, &buffer);
    try stderr.interface.writeAll(USAGE);
    try stderr.interface.flush();
    return 2;
}
