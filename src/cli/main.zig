//! Streams gzip, BGZF, zlib, raw DEFLATE, zstd, LZ4, and Snappy files and standard input through zipir, and lists,
//! tests, and creates tar archives in those formats or plain. `--format auto` tries a plain tar header first (tar
//! commands), then `zipir.detect`, and tells BGZF from gzip by the first member's `BC` subfield; input under two
//! bytes is truncated gzip. Workspaces other than BGZF's come from the page allocator without a fill, so the zstd
//! reader's 8 MiB window cap costs only what a frame touches. A zstd frame records the size that a regular file of
//! 128 KiB or more reports; the compressor counts shorter input itself, so a small wrong report does no harm. A
//! compressor that fails while standard output has no error was given another number of bytes than the file reported,
//! which is `InputSizeChanged`. Standard output and error are written at the position they share with other commands.
//! `tar list` prints GNU `tar -tv --full-time`'s line without the owner column, in UTC, with its escapes in names.
//! `tar create` opens entries through the handle of their folder, one for each level, so it follows no symlink on the
//! way; it refuses absolute and `..` names, writes contents in byte order of names, detects no hardlinks (`File.Stat`
//! has no device number), and copies file data itself: the kernel's copy refuses appended output.

const std = @import("std");
const zipir = @import("zipir");

const USAGE =
    \\Usage: zipir compress [--format FORMAT] [--binary] [--fast|--even|--dense] [--] [FILE|-]
    \\       zipir decompress [--format auto|FORMAT] [--max-output-bytes N] [--] [FILE|-]
    \\       zipir test [--format auto|FORMAT] [--max-output-bytes N] [--] [FILE|-]
    \\       zipir bgzf index [--] FILE
    \\       zipir tar list|test [--format auto|FORMAT|none] [--] [FILE|-]
    \\       zipir tar create [--format FORMAT|none] [--fast|--even|--dense] [--] PATH...
    \\       zipir --version
    \\       zipir --help
    \\
    \\FORMAT is gzip, zlib, deflate, zstd, lz4, or snappy (framed, as in .sz files). compress and tar take
    \\bgzf as well, and tar does not take deflate.
    \\compress writes gzip to stdout unless --format says otherwise; --even is the default preset,
    \\--fast trades size for speed, and --dense speed for size.
    \\BGZF blocks end at text lines, as bgzip's do, unless the first 64 KiB hold a NUL byte or --binary is given.
    \\decompress writes to stdout; test verifies and discards output.
    \\--format auto, the default for decompress and test, detects every format but raw DEFLATE,
    \\which has no signature and needs --format deflate; --format gzip reads BGZF as plain gzip.
    \\BGZF input without its EOF marker is a warning for decompress and an error for test.
    \\bgzf index writes FILE.gzi, the index bgzip -r writes, and never replaces an existing one.
    \\tar list prints mode, size, UTC time, and name per entry; tar test checks every header and the end blocks.
    \\tar --format auto also detects a plain archive (none); an archive without end blocks is a warning
    \\for list and an error for test. tar create writes an archive of PATH... (relative, without ..) to
    \\stdout, gzip unless --format says otherwise, with owner 0 and time 0; hardlinked files are stored whole.
    \\FILE defaults to stdin. Concatenated gzip members, zstd frames, LZ4 frames, and Snappy streams are read
    \\as one; zstd frames with windows up to 8 MiB are decoded.
    \\Corrupt, truncated, or trailing data returns a nonzero status.
    \\Output may be partial on failure. Input files are preserved.
    \\
;

const ZSTD_PLEDGE_MIN = 1 << 17;

var zstd_window_refused = false;

const NO_EOF_MARKER = "warning: EOF marker is absent. The input may be truncated";

const Messages = struct {
    io: std.Io,
    about: ?[]const u8 = null,
    cause: ?anyerror = null,

    fn say(self: Messages, comptime format: []const u8, args: anytype) !void {
        var buffer: [1024]u8 = undefined;
        var stderr = std.Io.File.stderr().writerStreaming(self.io, &buffer);
        try stderr.interface.writeAll("zipir: ");
        if (self.about) |name| try stderr.interface.print("{f}: ", .{Name{ .bytes = name }});
        try stderr.interface.print(format ++ "\n", args);
        try stderr.interface.flush();
    }
};

const WINDOW_HINT = "the frame needs a window over 8 MiB, as zstd --long and --ultra write; " ++
    "decompress it with zstd -d, or in a program with zipir.zstd.SliceDecoder, which takes any window";

pub fn main(init: std.process.Init.Minimal) void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    var messages: Messages = .{ .io = io };
    const status = run(io, init.args, &messages) catch |err| failed: {
        messages.say("{s}", .{@errorName(messages.cause orelse err)}) catch {};
        if (zstd_window_refused) messages.say(WINDOW_HINT, .{}) catch {};
        break :failed @as(u8, 1);
    };
    if (status != 0) std.process.exit(status);
}

const Name = struct {
    bytes: []const u8,

    pub fn format(self: Name, out: *std.Io.Writer) !void {
        var written: usize = 0;
        var i: usize = 0;
        while (i < self.bytes.len) {
            const plain = printable(self.bytes[i..]);
            i += plain;
            if (plain != 0) continue;
            const byte = self.bytes[i];
            try out.writeAll(self.bytes[written..i]);
            i += 1;
            written = i;
            switch (byte) {
                '\\' => try out.writeAll("\\\\"),
                7...13 => try out.writeAll(&.{ '\\', "abtnvfr"[byte - 7] }),
                else => try out.print("\\{o:0>3}", .{byte}),
            }
        }
        try out.writeAll(self.bytes[written..]);
    }

    fn printable(bytes: []const u8) usize {
        if (bytes[0] < 128) return @intFromBool(bytes[0] >= ' ' and bytes[0] != '\\' and bytes[0] != 127);
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 0;
        if (len > bytes.len or !std.unicode.utf8ValidateSlice(bytes[0..len])) return 0;
        return if (bytes[0] == 0xc2 and bytes[1] < 0xa0) 0 else len;
    }
};

const Verb = enum { compress, decompress, @"test", list, create };

fn run(io: std.Io, process_args: std.process.Args, messages: *Messages) !u8 {
    const allocator = std.heap.page_allocator;
    const args = try process_args.toSlice(allocator);
    var output_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    return dispatch(io, allocator, args, &stdout, messages) catch |err| {
        if (err == error.WriteFailed and stdout.err != null) {
            messages.about = "standard output";
            messages.cause = stdout.err;
        }
        stdout.interface.flush() catch {};
        return err;
    };
}

fn dispatch(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8, stdout: *std.Io.File.Writer, messages: *Messages) !u8 {
    const out = &stdout.interface;
    const command = if (args.len > 1) args[1] else "--version";
    if (args.len <= 2 and std.mem.eql(u8, command, "--version")) {
        const version = zipir.version;
        try out.print("zipir {d}.{d}.{d}\n", .{ version.major, version.minor, version.patch });
        try out.flush();
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, command, "--help")) {
        try out.writeAll(USAGE);
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, command, "bgzf")) return bgzfIndex(io, allocator, args[2..], messages);
    const tar = std.mem.eql(u8, command, "tar");
    if (tar and args.len == 2) return usage(messages, null);
    const name = if (tar) args[2] else command;
    const verb = std.meta.stringToEnum(Verb, name) orelse return usage(messages, name);
    if (verb != .@"test" and tar != (verb == .list or verb == .create)) return usage(messages, name);
    var options: Options = .{};
    defer options.paths.deinit(allocator);
    if (try options.parse(allocator, args[if (tar) 3 else 2..], verb, tar)) |wrong| return usage(messages, wrong);
    const paths = options.paths.items;
    if (verb == .create) {
        if (paths.len == 0) return usage(messages, null);
        try createArchive(io, allocator, paths, options, out, messages);
        try out.flush();
        return 0;
    }
    if (paths.len > 1) return usage(messages, paths[1]);
    const stdin = paths.len == 0 or std.mem.eql(u8, paths[0], "-");
    if (!stdin) messages.about = paths[0];
    const file = if (stdin) std.Io.File.stdin() else try std.Io.Dir.cwd().openFile(io, paths[0], .{});
    defer if (!stdin) file.close(io);
    var input_buffer: [65536]u8 = undefined;
    const looks_for_lines = verb == .compress and std.meta.eql(options.format, .bgzf);
    var reader = file.readerStreaming(io, input_buffer[0..if (looks_for_lines) input_buffer.len else input_buffer.len / 2]);
    const size = if (stdin or verb != .compress) 0 else try regularSize(io, file);
    return convert(allocator, &reader.interface, verb, tar, options, size, stdout, messages) catch |err| {
        if (err == error.ReadFailed) messages.cause = reader.err;
        return err;
    };
}

fn convert(allocator: std.mem.Allocator, input: *std.Io.Reader, verb: Verb, tar: bool, options: Options, size: u64, stdout: *std.Io.File.Writer, messages: *Messages) !u8 {
    const out = &stdout.interface;
    if (verb == .compress) {
        pack(allocator, input, options, size, out) catch |err| {
            return if (err == error.WriteFailed and stdout.err == null) error.InputSizeChanged else err;
        };
        try out.flush();
        return 0;
    }
    const format = options.format orelse try detect(input, tar) orelse {
        try messages.say("unknown input format; use --format", .{});
        return 2;
    };
    const verify = verb == .@"test";
    if (tar) return readArchive(messages, allocator, input, format, verify, out);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const writer = if (verify) &discard.writer else out;
    const complete = try unpack(allocator, input, format, options.max_output_bytes orelse std.math.maxInt(u64), verify, writer);
    try writer.flush();
    if (!complete) try messages.say(NO_EOF_MARKER, .{});
    return 0;
}

const Options = struct {
    format: ?Kind = null,
    preset: ?zipir.Preset = null,
    max_output_bytes: ?u64 = null,
    binary: bool = false,
    paths: std.ArrayList([]const u8) = .empty,

    fn parse(options: *Options, allocator: std.mem.Allocator, args: []const [:0]const u8, verb: Verb, tar: bool) !?[]const u8 {
        const writes = verb == .compress or verb == .create;
        var has_format = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--")) {
                for (args[i + 1 ..]) |path| try options.paths.append(allocator, path);
                break;
            }
            if (arg.len < 2 or arg[0] != '-') {
                try options.paths.append(allocator, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "--binary")) {
                if (verb != .compress or options.binary) return arg;
                options.binary = true;
                continue;
            }
            const preset = if (std.mem.startsWith(u8, arg, "--")) std.meta.stringToEnum(zipir.Preset, arg[2..]) else null;
            if (preset != null) {
                if (!writes or options.preset != null) return arg;
                options.preset = preset;
                continue;
            }
            i += 1;
            if (i == args.len) return arg;
            const value = args[i];
            if (std.mem.eql(u8, arg, "--format")) {
                if (has_format) return arg;
                has_format = true;
                if (!writes and std.mem.eql(u8, value, "auto")) continue;
                options.format = formatNamed(value, writes, tar) orelse return value;
            } else if (std.mem.eql(u8, arg, "--level")) {
                if (!writes or options.preset != null) return arg;
                options.preset = std.enums.fromInt(zipir.Preset, std.fmt.parseInt(u8, value, 10) catch return value) orelse return value;
            } else if (std.mem.eql(u8, arg, "--max-output-bytes")) {
                if (writes or tar or options.max_output_bytes != null) return arg;
                options.max_output_bytes = std.fmt.parseInt(u64, value, 10) catch return value;
            } else return arg;
        }
        if (options.binary and !std.meta.eql(options.format, .bgzf)) return "--binary";
        return null;
    }

    fn formatNamed(name: []const u8, writes: bool, tar: bool) ?Kind {
        if (std.mem.eql(u8, name, "none")) return if (tar) .plain else null;
        if (std.mem.eql(u8, name, "bgzf")) return if (tar or writes) .bgzf else null;
        const codec = std.meta.stringToEnum(zipir.Format, name) orelse return null;
        return if (tar and codec == .deflate) null else .{ .codec = codec };
    }
};

fn regularSize(io: std.Io, file: std.Io.File) !u64 {
    const info = try file.stat(io);
    return if (info.kind == .file) info.size else 0;
}

fn pack(allocator: std.mem.Allocator, input: *std.Io.Reader, options: Options, size: u64, out: *std.Io.Writer) !void {
    const preset = options.preset orelse .even;
    switch (options.format orelse Kind{ .codec = .gzip }) {
        .codec => |codec| switch (codec) {
            inline else => |known| {
                const encoder = try createWorkspace(zipir.Compressor(known));
                defer destroyWorkspace(encoder);
                try encoder.init(out, .{ .preset = preset });
                if (known == .zstd and size >= ZSTD_PLEDGE_MIN) encoder.pledge(size);
                try compressAll(encoder, input);
            },
        },
        .bgzf => {
            const head = input.peekGreedy(input.buffer.len) catch |err| switch (err) {
                error.EndOfStream => input.buffered(),
                error.ReadFailed => return err,
            };
            const encoder = try allocator.create(zipir.bgzf.Compressor);
            defer allocator.destroy(encoder);
            try encoder.init(out, .{ .preset = preset, .split = if (options.binary or std.mem.findScalar(u8, head, 0) != null) .fill else .lines });
            compressAll(encoder, input) catch |err| return encoder.err orelse err;
        },
        .plain => _ = try input.streamRemaining(out),
    }
}

fn unpack(allocator: std.mem.Allocator, input: *std.Io.Reader, format: Kind, max_output_bytes: u64, verify: bool, out: *std.Io.Writer) !bool {
    switch (format) {
        .codec => |codec| switch (codec) {
            inline else => |known| {
                const decoder = try createWorkspace(zipir.Decompressor(known));
                defer destroyWorkspace(decoder);
                decompressAll(decoder, input, out, .{ .max_output_bytes = max_output_bytes }) catch |err| {
                    if (known == .zstd and err == error.WindowTooLarge) zstd_window_refused = true;
                    return err;
                };
            },
        },
        .bgzf => {
            const decoder = try allocator.create(zipir.bgzf.Decompressor);
            defer allocator.destroy(decoder);
            decompressAll(decoder, input, out, .{ .max_output_bytes = max_output_bytes, .require_eof_marker = true }) catch |err| {
                return if (verify or err != error.MissingEofMarker) err else false;
            };
        },
        .plain => _ = try input.streamRemaining(out),
    }
    return true;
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

const Kind = union(enum) { codec: zipir.Format, bgzf, plain };

fn detect(reader: *std.Io.Reader, archive: bool) !?Kind {
    if (archive) {
        if (reader.peek(512)) |block| {
            if (zipir.tar.isHeader(block[0..512]) or std.mem.allEqual(u8, block, 0)) return .plain;
        } else |err| switch (err) {
            error.EndOfStream => {},
            error.ReadFailed => return err,
        }
    }
    _ = reader.peek(2) catch |err| switch (err) {
        error.EndOfStream => return .{ .codec = .gzip },
        error.ReadFailed => return err,
    };
    const format = try zipir.detect(reader) orelse return null;
    return if (format == .gzip and try isBgzf(reader)) .bgzf else .{ .codec = format };
}

fn isBgzf(reader: *std.Io.Reader) !bool {
    const fixed = reader.peek(12) catch |err| switch (err) {
        error.EndOfStream => return false,
        error.ReadFailed => return err,
    };
    if (fixed[3] & 4 == 0) return false;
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

fn bgzfIndex(io: std.Io, allocator: std.mem.Allocator, args: []const [:0]const u8, messages: *Messages) !u8 {
    if (args.len != 0 and !std.mem.eql(u8, args[0], "index")) return usage(messages, args[0]);
    if (args.len < 2) return usage(messages, null);
    const literal = args.len == 3 and std.mem.eql(u8, args[1], "--");
    if (args.len != @as(usize, if (literal) 3 else 2)) return usage(messages, args[args.len - 1]);
    const path = args[args.len - 1];
    if (!literal and path.len > 0 and path[0] == '-') return usage(messages, path);
    messages.about = path;
    const cwd = std.Io.Dir.cwd();
    const file = try cwd.openFile(io, path, .{});
    defer file.close(io);
    const name = try std.fmt.allocPrint(allocator, "{s}.gzi", .{path});
    if (cwd.access(io, name, .{})) |_| {
        messages.about = name;
        return error.PathAlreadyExists;
    } else |_| {}
    var buffer: [65536]u8 = undefined;
    var reader = file.reader(io, &buffer);
    var scanner = zipir.bgzf.scan(&reader.interface, .{});
    var builder: zipir.bgzf.IndexBuilder = .init(&.{});
    defer allocator.free(builder.entries);
    while (scanner.next() catch |err| {
        if (err == error.ReadFailed) messages.cause = reader.err;
        return err;
    }) |block| {
        if (builder.len == builder.entries.len) builder.entries = try allocator.realloc(builder.entries, @max(4096, 2 * builder.len));
        try builder.add(block.coffset, block.data_size);
    }
    if (!scanner.eof_marker) try messages.say(NO_EOF_MARKER, .{});
    messages.about = name;
    const out = try cwd.createFile(io, name, .{ .exclusive = true });
    errdefer cwd.deleteFile(io, name) catch {};
    defer out.close(io);
    var out_buffer: [4096]u8 = undefined;
    var writer = out.writer(io, &out_buffer);
    errdefer messages.cause = writer.err;
    try zipir.bgzf.writeIndex(&writer.interface, builder.slice());
    try writer.interface.flush();
    return 0;
}

fn readArchive(messages: *Messages, allocator: std.mem.Allocator, input: *std.Io.Reader, format: Kind, verify: bool, stdout: *std.Io.Writer) !u8 {
    var name: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var link: [zipir.tar.MAX_NAME + 1]u8 = undefined;
    var lister: Lister = .{ .out = if (verify) null else stdout };
    var archive: zipir.tar.Reader(Lister) = .init(&lister, .{ .name = &name, .link = &link });
    const complete = unpack(allocator, input, format, std.math.maxInt(u64), verify, &archive.writer) catch |err| {
        if (err == error.WriteFailed) _ = try archive.finish();
        return err;
    };
    const summary = try archive.finish();
    try stdout.flush();
    if (!complete) try messages.say(NO_EOF_MARKER, .{});
    if (summary.end_marker) return 0;
    if (verify) return error.MissingEndMarker;
    try messages.say("warning: end-of-archive blocks are absent. The archive may be truncated", .{});
    return 0;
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
        try out.print("-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {f}", .{ time.month, time.day, time.hour, time.minute, time.second, Name{ .bytes = e.name } });
        switch (e.kind) {
            .symlink => try out.print(" -> {f}", .{Name{ .bytes = e.link_name }}),
            .hardlink => try out.print(" link to {f}", .{Name{ .bytes = e.link_name }}),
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

fn createArchive(io: std.Io, allocator: std.mem.Allocator, paths: []const []const u8, options: Options, stdout: *std.Io.Writer, messages: *Messages) !void {
    for (paths) |path| if (!safePath(path)) {
        messages.about = path;
        return error.UnsafePath;
    };
    std.process.raiseFileDescriptorLimit();
    const output = std.Io.File.stdout().stat(io) catch null;
    var tree: Tree = .{ .io = io, .messages = messages, .output = if (output) |file| file.inode else null, .allocator = allocator, .roots = paths };
    defer tree.deinit();
    var buffer: [65536]u8 = undefined;
    var archive: zipir.tar.Writer(Tree) = .init(&tree, &buffer, .{});
    pack(allocator, &archive.reader, options, 0, stdout) catch |err| {
        if (err == error.ReadFailed) _ = archive.finish() catch |reason| {
            messages.about = allocator.dupe(u8, tree.path.items) catch null;
            if (reason == error.ReadFailed) messages.cause = tree.file_reader.err;
            return reason;
        };
        return err;
    };
}

fn safePath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/') return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return false;
    return true;
}

const Tree = struct {
    io: std.Io,
    messages: *Messages,
    output: ?std.Io.File.INode,
    allocator: std.mem.Allocator,
    roots: []const []const u8,
    root_index: usize = 0,
    stack: std.ArrayList(Frame) = .empty,
    path: std.ArrayList(u8) = .empty,
    link: [zipir.tar.MAX_NAME + 1]u8 = undefined,
    file: ?std.Io.File = null,
    stat: std.Io.File.Stat = undefined,
    file_reader: std.Io.File.Reader = undefined,
    read_buffer: [65536]u8 = undefined,

    const Frame = struct { dir: std.Io.Dir, prefix_len: usize, bytes: []u8, spans: []Span, next: usize };
    const Span = struct { start: usize, len: usize };

    fn deinit(self: *Tree) void {
        if (self.file) |f| f.close(self.io);
        for (self.stack.items) |frame| self.freeFrame(frame);
        self.stack.deinit(self.allocator);
        self.path.deinit(self.allocator);
    }

    pub fn next(self: *Tree) !?zipir.tar.Entry {
        if (self.file) |f| {
            const now = try f.stat(self.io);
            if (now.size != self.stat.size or now.mtime.nanoseconds != self.stat.mtime.nanoseconds) try self.warn("changed while it was read");
            f.close(self.io);
            self.file = null;
        }
        while (true) {
            var parent: std.Io.Dir = .cwd();
            var name: []const u8 = undefined;
            if (self.stack.items.len != 0) {
                const top = &self.stack.items[self.stack.items.len - 1];
                if (top.next == top.spans.len) {
                    self.path.shrinkRetainingCapacity(top.prefix_len);
                    self.freeFrame(top.*);
                    _ = self.stack.pop();
                    continue;
                }
                const span = top.spans[top.next];
                parent = top.dir;
                name = top.bytes[span.start..][0..span.len];
                top.next += 1;
                self.path.shrinkRetainingCapacity(top.prefix_len);
                try self.path.append(self.allocator, '/');
                try self.path.appendSlice(self.allocator, name);
            } else {
                if (self.root_index == self.roots.len) return null;
                self.path.clearRetainingCapacity();
                try self.path.appendSlice(self.allocator, std.mem.trimEnd(u8, self.roots[self.root_index], "/"));
                self.root_index += 1;
                name = self.path.items;
            }
            if (try self.visit(parent, name)) |entry| return entry;
        }
    }

    pub fn data(self: *Tree) *std.Io.Reader {
        return &self.file_reader.interface;
    }

    fn visit(self: *Tree, parent: std.Io.Dir, name: []const u8) !?zipir.tar.Entry {
        const path = self.path.items;
        const stat = try parent.statFile(self.io, name, .{ .follow_symlinks = false });
        const mode: u32 = @intCast(@intFromEnum(stat.permissions) & 0o7777);
        switch (stat.kind) {
            .directory => {
                const dir = try parent.openDir(self.io, name, .{ .iterate = true, .follow_symlinks = false });
                errdefer dir.close(self.io);
                var bytes: std.ArrayList(u8) = .empty;
                defer bytes.deinit(self.allocator);
                var spans: std.ArrayList(Span) = .empty;
                defer spans.deinit(self.allocator);
                var it = dir.iterate();
                while (try it.next(self.io)) |e| {
                    try spans.append(self.allocator, .{ .start = bytes.items.len, .len = e.name.len });
                    try bytes.appendSlice(self.allocator, e.name);
                }
                std.sort.heap(Span, spans.items, bytes.items, lessThan);
                try self.path.append(self.allocator, '/');
                try self.stack.ensureUnusedCapacity(self.allocator, 1);
                const names = try bytes.toOwnedSlice(self.allocator);
                errdefer self.allocator.free(names);
                self.stack.appendAssumeCapacity(.{ .dir = dir, .prefix_len = path.len, .bytes = names, .spans = try spans.toOwnedSlice(self.allocator), .next = 0 });
                return .{ .name = self.path.items, .link_name = "", .kind = .directory, .size = 0, .mode = mode, .mtime = 0 };
            },
            .sym_link => {
                const n = try parent.readLink(self.io, name, &self.link);
                return .{ .name = path, .link_name = self.link[0..n], .kind = .symlink, .size = 0, .mode = mode, .mtime = 0 };
            },
            .file => {
                if (self.isOutput(stat)) {
                    try self.warn("skipped, it is the archive itself");
                    return null;
                }
                const file = try parent.openFile(self.io, name, .{ .follow_symlinks = false });
                self.file = file;
                self.stat = stat;
                self.file_reader = file.readerStreaming(self.io, &self.read_buffer);
                self.file_reader.mode = .streaming_simple;
                return .{ .name = path, .link_name = "", .kind = .file, .size = stat.size, .mode = mode, .mtime = 0 };
            },
            else => {
                try self.warn("skipped, not a file, directory, or link");
                return null;
            },
        }
    }

    fn warn(self: *Tree, what: []const u8) !void {
        self.messages.about = self.path.items;
        defer self.messages.about = null;
        try self.messages.say("warning: {s}", .{what});
    }

    fn isOutput(self: *Tree, stat: std.Io.File.Stat) bool {
        if (self.output != stat.inode) return false;
        const output = std.Io.File.stdout().stat(self.io) catch return false;
        return output.kind == .file and output.size == stat.size and
            output.mtime.nanoseconds == stat.mtime.nanoseconds and output.ctime.nanoseconds == stat.ctime.nanoseconds;
    }

    fn freeFrame(self: *Tree, frame: Frame) void {
        frame.dir.close(self.io);
        self.allocator.free(frame.bytes);
        self.allocator.free(frame.spans);
    }

    fn lessThan(bytes: []const u8, a: Span, b: Span) bool {
        return std.mem.lessThan(u8, bytes[a.start..][0..a.len], bytes[b.start..][0..b.len]);
    }
};

fn usage(messages: *Messages, wrong: ?[]const u8) !u8 {
    if (wrong != null and !std.mem.eql(u8, wrong.?, "--help")) {
        messages.about = wrong;
        try messages.say("wrong argument; see zipir --help", .{});
    } else {
        var stderr = std.Io.File.stderr().writerStreaming(messages.io, &.{});
        try stderr.interface.writeAll(USAGE);
    }
    return 2;
}
