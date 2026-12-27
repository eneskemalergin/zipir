//! The `std.Io.Reader` every decompressor is: decoded bytes are read from the workspace's own buffer, and a call asks
//! `input` for more only when it has none to return. A `Framing` declares `Check`, `DecompressOptions` (with
//! `trailing_data`), `DecompressError`, `min_input_buffer`, `init`, `header` (true when a stream follows), and
//! `trailer`; either is undone and run again when it would ask too early, so it changes its `Framing` last. One with
//! `max_stream_bytes` decodes each stream whole before it is readable, and starts one only with room for more, so an
//! oversized one fails its limit; without room the buffer ends at the unread bytes, and std takes it for full. It may
//! declare `streamError`, `streamSize` (its packed bytes, asked after each `header`), `VirtualOffset`, and `seeking`
//! (for `seek`, `seekUncompressed`, `tell`). An input with a buffer under `min_input_buffer` is read by a `Staging`
//! one, which may take bytes past the stream; with `.leave` it is `InputBufferTooSmall`. `SliceDecoder` decodes one
//! stream, or all if the `Framing` has `slice_options`, into `output`, which is also the history and must not overlap
//! `input` (asserted); `output` past the returned length, or after an error, is unspecified. Outputs under
//! `SMALL_OUTPUT` decode on the stack with the fast loop's room, so running past `output` is reported in stream order.

const std = @import("std");
const engine = @import("../engine/decode.zig");
const codes = @import("../engine/codes.zig");
const copy = @import("../kernel/copy.zig");
const wrongCall = @import("../kernel/wrong_call.zig").wrongCall;

pub const TrailingData = enum { reject, leave };

pub const Options = struct {
    max_output_bytes: u64 = std.math.maxInt(u64),
    trailing_data: TrailingData = .reject,
};

pub const Error = error{ InputBufferTooSmall, PeekTooLarge };

pub fn Staging(comptime size: usize) type {
    return struct {
        const Self = @This();

        reader: std.Io.Reader,
        input: *std.Io.Reader,
        buffer: [size]u8,

        const vtable: std.Io.Reader.VTable = .{ .stream = forward };

        pub fn open(self: *Self, input: *std.Io.Reader) *std.Io.Reader {
            self.input = input;
            if (input.buffer.len >= size) return input;
            self.reader = .{ .vtable = &vtable, .buffer = &self.buffer, .seek = 0, .end = 0 };
            return &self.reader;
        }

        fn forward(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *Self = @alignCast(@fieldParentPtr("reader", r));
            return self.input.stream(w, limit);
        }
    };
}

pub fn Face(
    comptime Self: type,
    comptime fill: fn (*Self, []u8) std.Io.Reader.Error!usize,
    comptime makeRoom: fn (*Self, usize) std.Io.Reader.RebaseError!void,
) type {
    return struct {
        pub const vtable: std.Io.Reader.VTable = .{ .stream = stream, .discard = discard, .readVec = readVec, .rebase = rebase };

        pub fn fail(self: *Self, e: Self.DecompressError) error{ReadFailed} {
            self.err = e;
            return error.ReadFailed;
        }

        fn settled(r: *std.Io.Reader) error{ReadFailed}!*Self {
            const self: *Self = @alignCast(@fieldParentPtr("reader", r));
            if (self.err != null) return error.ReadFailed;
            if (@hasField(Self, "deferred")) if (self.deferred) |e| return fail(self, e);
            return self;
        }

        fn readVec(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
            return fill(try settled(r), data[0]);
        }

        fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
            if (r.seek == 0 and r.end == r.buffer.len) {
                const n = try w.write(limit.slice(r.buffer));
                r.seek += n;
                return n;
            }
            _ = try fill(try settled(r), "");
            return 0;
        }

        fn discard(r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
            _ = try fill(try settled(r), "");
            const n = limit.minInt(r.end - r.seek);
            r.seek += n;
            return n;
        }

        fn rebase(r: *std.Io.Reader, capacity: usize) std.Io.Reader.RebaseError!void {
            return makeRoom(try settled(r), capacity);
        }
    };
}

pub fn Decompressor(comptime Framing: type) type {
    return struct {
        const Self = @This();
        const Check = Framing.Check;
        const whole_streams = @hasDecl(Framing, "max_stream_bytes");
        const min_room = if (whole_streams) Framing.max_stream_bytes + 1 else codes.WINDOW;
        const positioned = @hasField(Framing, "seeking");
        pub const DecompressOptions = Framing.DecompressOptions;
        pub const DecompressError = Framing.DecompressError;

        reader: std.Io.Reader,
        err: ?DecompressError,
        framing: Framing,
        decoder: engine.Decoder align(8),
        staging: Staging(Framing.min_input_buffer),
        session: engine.Session(Check),
        br: engine.BitReader,
        check: Check,
        phase: Phase,
        deferred: ?DecompressError,
        log: if (positioned) BlockLog else void,

        const Phase = enum { header, body, done };

        const face = Face(Self, fill, makeRoom);

        pub fn init(self: *Self, input: *std.Io.Reader, options: DecompressOptions) void {
            self.reader = .{ .vtable = &face.vtable, .buffer = &self.decoder.buffer, .seek = 0, .end = 0 };
            self.err = null;
            const small = input.buffer.len < Framing.min_input_buffer;
            self.deferred = if (small and options.trailing_data == .leave) error.InputBufferTooSmall else null;
            self.session = .{ .tables = &self.decoder.tables, .storage = &self.decoder.buffer, .max_output_bytes = options.max_output_bytes };
            if (whole_streams) self.session.max_stream_bytes = Framing.max_stream_bytes;
            self.br = .{ .reader = self.staging.open(input) };
            self.framing = Framing.init(options);
            self.phase = .header;
            if (positioned) self.log = .{};
        }

        pub const seek = if (@hasField(Framing, "seeking")) seekVirtual else @compileError("only BGZF seeks");

        pub const seekUncompressed = if (@hasField(Framing, "seeking")) seekIndexed else @compileError("only BGZF seeks");

        pub const tell = if (@hasField(Framing, "seeking")) tellVirtual else @compileError("only BGZF tells");

        fn tellVirtual(self: *Self) error{PositionUnavailable}!Framing.VirtualOffset {
            const at = self.session.base + self.reader.seek;
            const log = &self.log;
            if (at < log.lost) return error.PositionUnavailable;
            while (log.cursor < log.count) : (log.cursor += 1) {
                const entry = log.entries[(log.first + log.cursor) % BlockLog.capacity];
                if (at < entry.start + entry.size()) return virtual(entry.place.coffset, at - entry.start);
            }
            return virtual(log.next, 0);
        }

        fn virtual(coffset: u64, uoffset: u64) error{PositionUnavailable}!Framing.VirtualOffset {
            return .{ .coffset = std.math.cast(u48, coffset) orelse return error.PositionUnavailable, .uoffset = @intCast(uoffset) };
        }

        fn seekVirtual(self: *Self, source: *std.Io.File.Reader, offset: Framing.VirtualOffset) DecompressError!void {
            return self.seekTo(source, offset.coffset, offset.uoffset, true);
        }

        fn seekIndexed(self: *Self, source: *std.Io.File.Reader, entries: []const Framing.IndexEntry, uoffset: u64) DecompressError!void {
            var low: usize = 0;
            var high: usize = entries.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (entries[mid].uoffset <= uoffset) low = mid + 1 else high = mid;
            }
            const coffset: u64 = if (low == 0) 0 else entries[low - 1].coffset;
            const from: u64 = if (low == 0) 0 else entries[low - 1].uoffset;
            return self.seekTo(source, coffset, uoffset - from, false);
        }

        fn seekTo(self: *Self, source: *std.Io.File.Reader, coffset: u64, skip: u64, in_block: bool) DecompressError!void {
            if (self.staging.input != &source.interface) wrongCall("seek needs the reader that init got");
            const options = self.framing.options;
            source.seekTo(coffset) catch return self.refuse(error.ReadFailed);
            self.init(&source.interface, options);
            self.framing.seeking = true;
            self.log.base = coffset;
            self.log.next = coffset;
            const r = &self.reader;
            const reached = if (skip == 0) r.fill(1) else r.discardAll64(skip);
            reached catch |e| switch (e) {
                error.EndOfStream => {},
                error.ReadFailed => return self.err.?,
            };
            if (in_block and self.framing.first_size < skip) return self.refuse(error.BadVirtualOffset);
        }

        fn refuse(self: *Self, e: DecompressError) DecompressError {
            self.err = e;
            self.reader.end = self.reader.seek;
            return e;
        }

        fn fill(self: *Self, _: []u8) std.Io.Reader.Error!usize {
            const r = &self.reader;
            if (self.phase == .done) return error.EndOfStream;
            if (whole_streams) {
                if (r.seek == 0 and r.end == r.buffer.len) return face.fail(self, error.PeekTooLarge);
                r.buffer = &self.decoder.buffer;
            }
            if (r.buffer.len - r.end < min_room) {
                r.seek -= self.session.rebaseKeeping(r.seek, if (whole_streams) 0 else codes.WINDOW);
                r.end = self.session.out_pos;
            }
            const start = r.end;
            while (true) {
                switch (self.phase) {
                    .header => {
                        if (r.buffer.len - self.session.out_pos < (if (whole_streams) min_room else 1)) break;
                        if (positioned and !self.log.makeRoom(self.session.base + r.seek, r.end > start)) break;
                        const at = self.br.mark(r.end > start);
                        const found = self.framing.header(&self.br);
                        if (self.br.back(at)) break;
                        const more = found catch |e| return self.fault(e, start);
                        if (!more) {
                            self.phase = .done;
                            self.br.release();
                            break;
                        }
                        self.check = Check.init();
                        if (@hasDecl(Framing, "streamSize")) self.session.stream_size = self.framing.streamSize();
                        self.session.begin(&self.br, &self.check);
                        self.phase = .body;
                    },
                    .body => {
                        const stop = (if (whole_streams) self.session.run() else self.session.runPast(start)) catch |e| {
                            if (!whole_streams) r.end = self.session.out_pos;
                            const renamed = if (@hasDecl(Framing, "streamError")) self.framing.streamError(e, self.session.stream_start) else e;
                            return self.fault(renamed, start);
                        };
                        if (stop != .end) {
                            std.debug.assert(!whole_streams);
                            r.end = self.session.out_pos;
                            break;
                        }
                        const at = self.br.mark(!whole_streams and self.session.out_pos > start);
                        self.framing.trailer(&self.br, &self.check, self.session.position() - self.session.stream_start) catch |e| {
                            if (!whole_streams) r.end = self.session.out_pos;
                            if (self.br.back(at)) break;
                            return self.fault(e, start);
                        };
                        if (positioned) self.log.add(self.session.stream_start, self.session.position() - self.session.stream_start, self.framing.current.start, self.framing.current.block_size);
                        r.end = self.session.out_pos;
                        self.phase = .header;
                    },
                    .done => unreachable,
                }
            }
            if (r.end != start) return 0;
            if (self.phase == .done) return error.EndOfStream;
            if (!whole_streams) return face.fail(self, error.PeekTooLarge);
            r.buffer = r.buffer[0..r.end];
            return 0;
        }

        fn fault(self: *Self, e: DecompressError, start: usize) std.Io.Reader.Error!usize {
            self.br.release();
            if (self.reader.end == start) return face.fail(self, e);
            self.deferred = e;
            return 0;
        }

        fn makeRoom(self: *Self, capacity: usize) std.Io.Reader.RebaseError!void {
            const r = &self.reader;
            if (whole_streams) r.buffer = &self.decoder.buffer;
            r.seek -= self.session.rebaseKeeping(r.seek, if (whole_streams) 0 else codes.WINDOW);
            r.end = self.session.out_pos;
            if (r.buffer.len - r.seek < capacity and self.phase != .done) return face.fail(self, error.PeekTooLarge);
        }
    };
}

const BlockLog = struct {
    const capacity = 16;
    const Entry = struct {
        start: u64,
        place: packed struct(u64) { last: u16, coffset: u48 },

        fn size(self: Entry) u64 {
            return @as(u64, self.place.last) + 1;
        }
    };

    entries: [capacity]Entry = undefined,
    first: usize = 0,
    count: usize = 0,
    cursor: usize = 0,
    base: u64 = 0,
    next: u64 = 0,
    lost: u64 = 0,

    fn add(self: *BlockLog, at: u64, size: u64, start: u64, block_size: u64) void {
        if (size == 0) return;
        std.debug.assert(self.count < capacity and size <= 1 << 16);
        const coffset = self.base + start;
        self.next = coffset + block_size;
        const place = std.math.cast(u48, coffset) orelse {
            self.lost = at + size;
            return;
        };
        self.entries[(self.first + self.count) % capacity] = .{ .start = at, .place = .{ .last = @intCast(size - 1), .coffset = place } };
        self.count += 1;
    }

    fn drop(self: *BlockLog) void {
        self.first = (self.first + 1) % capacity;
        self.count -= 1;
        self.cursor -|= 1;
    }

    fn makeRoom(self: *BlockLog, at: u64, progressed: bool) bool {
        while (self.count != 0) {
            const oldest = self.entries[self.first];
            if (oldest.start + oldest.size() > at) break;
            self.drop();
        }
        if (self.count < capacity) return true;
        if (progressed) return false;
        const oldest = self.entries[self.first];
        self.lost = oldest.start + oldest.size();
        self.drop();
        return true;
    }
};

comptime {
    std.debug.assert(@sizeOf(BlockLog.Entry) == 16);
}

const SMALL_OUTPUT = 16384;

pub fn SliceDecoder(comptime Framing: type) type {
    return struct {
        const Self = @This();
        const Check = Framing.Check;

        tables: engine.Tables = undefined,

        pub fn decode(self: *Self, input: []const u8, output: []u8) Framing.SliceError!usize {
            copy.requireApart(input, output);
            if (output.len >= SMALL_OUTPUT) return @errorCast(self.decodeInto(input, output, output.len));
            var scratch: [SMALL_OUTPUT + engine.FAST_ROOM]u8 = undefined;
            const n = try @as(Framing.SliceError!usize, @errorCast(self.decodeInto(input, scratch[0 .. output.len + engine.FAST_ROOM], output.len)));
            @memcpy(output[0..n], scratch[0..n]);
            return n;
        }

        fn decodeInto(self: *Self, input: []const u8, storage: []u8, room: usize) Framing.DecompressError!usize {
            var reader = std.Io.Reader.fixed(input);
            var br: engine.BitReader = .{ .reader = &reader };
            const many = @hasDecl(Framing, "slice_options");
            var framing = Framing.init(if (many) Framing.slice_options else .{});
            _ = try framing.header(&br);
            var session: engine.Session(Check) = .{ .tables = &self.tables, .storage = storage, .max_output_bytes = std.math.maxInt(u64) };
            while (true) {
                var check = Check.init();
                session.begin(&br, &check);
                const stop = session.run() catch |err| return if (session.out_pos > room) error.OutputLimitExceeded else err;
                if (stop == .full or session.out_pos > room) return error.OutputLimitExceeded;
                try framing.trailer(&br, &check, session.position() - session.stream_start);
                if (!try framing.header(&br) or !many) return session.out_pos;
            }
        }
    };
}
