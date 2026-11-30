const std = @import("std");

const Allocator = std.mem.Allocator;
const soh: u8 = 1;

/// Splits a TCP byte stream into complete FIX frames (`8=...|9=n|...|10=nnn|`).
/// Push whatever bytes the socket produced, then call `next` until it returns null.
pub const Framer = struct {
    allocator: Allocator,
    buffer: std.ArrayList(u8),
    max_frame_len: usize,

    pub const Error = error{ GarbledMessage, FrameTooLarge };

    pub fn init(allocator: Allocator, max_frame_len: usize) Framer {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).init(allocator),
            .max_frame_len = max_frame_len,
        };
    }

    pub fn deinit(self: *Framer) void {
        self.buffer.deinit();
    }

    pub fn push(self: *Framer, bytes: []const u8) !void {
        try self.buffer.appendSlice(bytes);
    }

    /// Returns the next complete frame (caller owns it), or null if more bytes are needed.
    /// On error the offending data is discarded so the caller may disconnect or continue.
    pub fn next(self: *Framer) !?[]u8 {
        const buf = self.buffer.items;
        if (buf.len == 0) return null;
        if (buf.len >= 2 and !std.mem.startsWith(u8, buf, "8=")) return self.garbled();
        if (buf.len < 2 and !std.mem.startsWith(u8, "8=", buf)) return self.garbled();
        if (buf.len < 2) return null;

        const first_end = std.mem.indexOfScalar(u8, buf, soh) orelse return self.checkSize(null);
        const rest = buf[first_end + 1 ..];
        const len_end_rel = std.mem.indexOfScalar(u8, rest, soh) orelse return self.checkSize(null);
        const len_field = rest[0..len_end_rel];
        if (!std.mem.startsWith(u8, len_field, "9=") or len_field.len <= 2) return self.garbled();
        const body_len = std.fmt.parseInt(usize, len_field[2..], 10) catch return self.garbled();

        const body_start = first_end + 1 + len_end_rel + 1;
        const total = std.math.add(usize, body_start, body_len) catch return self.garbled();
        const full = std.math.add(usize, total, 7) catch return self.garbled();
        if (full > self.max_frame_len) {
            self.buffer.clearRetainingCapacity();
            return error.FrameTooLarge;
        }
        if (buf.len < full) return null;
        if (!std.mem.eql(u8, buf[total .. total + 3], "10=") or buf[full - 1] != soh) return self.garbled();

        const frame = try self.allocator.dupe(u8, buf[0..full]);
        self.buffer.replaceRangeAssumeCapacity(0, full, &.{});
        return frame;
    }

    fn checkSize(self: *Framer, _: ?u8) !?[]u8 {
        if (self.buffer.items.len > self.max_frame_len) {
            self.buffer.clearRetainingCapacity();
            return error.FrameTooLarge;
        }
        return null;
    }

    fn garbled(self: *Framer) Error {
        self.buffer.clearRetainingCapacity();
        return error.GarbledMessage;
    }
};

test "splits a stream into frames across arbitrary chunk boundaries" {
    const a = "8=FIX.4.4\x019=5\x0135=D\x0110=183\x01";
    const stream = a ++ a;
    var framer = Framer.init(std.testing.allocator, 4096);
    defer framer.deinit();

    var count: usize = 0;
    for (stream) |byte| {
        try framer.push(&.{byte});
        while (try framer.next()) |frame| {
            defer std.testing.allocator.free(frame);
            try std.testing.expectEqualStrings(a, frame);
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
}

test "rejects garbage and oversized frames" {
    var framer = Framer.init(std.testing.allocator, 64);
    defer framer.deinit();
    try framer.push("hello world");
    try std.testing.expectError(error.GarbledMessage, framer.next());

    try framer.push("8=FIX.4.4\x019=9999\x01");
    try std.testing.expectError(error.FrameTooLarge, framer.next());

    try framer.push("8=FIX.4.4\x019=x\x01");
    try std.testing.expectError(error.GarbledMessage, framer.next());
}
