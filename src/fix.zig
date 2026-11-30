const std = @import("std");

const Allocator = std.mem.Allocator;

pub const session = @import("session.zig");
pub const Session = session.Session;
pub const Framer = @import("framer.zig").Framer;
const soh: u8 = 1;

pub const Message = struct {
    allocator: Allocator,
    begin_string: []u8,
    fields: std.ArrayList(Field),

    pub const Field = struct {
        tag: u32,
        value: []u8,
    };

    pub fn init(allocator: Allocator, begin_string: []const u8) !Message {
        if (begin_string.len == 0 or std.mem.indexOfScalar(u8, begin_string, soh) != null) {
            return error.InvalidBeginString;
        }

        return .{
            .allocator = allocator,
            .begin_string = try allocator.dupe(u8, begin_string),
            .fields = std.ArrayList(Field).init(allocator),
        };
    }

    pub fn deinit(self: *Message) void {
        for (self.fields.items) |field| {
            self.allocator.free(field.value);
        }
        self.fields.deinit();
        self.allocator.free(self.begin_string);
    }

    pub fn add(self: *Message, tag: u32, value: []const u8) !void {
        if (tag == 0 or tag == 8 or tag == 9 or tag == 10 or
            std.mem.indexOfScalar(u8, value, soh) != null)
        {
            return error.InvalidField;
        }

        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.fields.append(.{ .tag = tag, .value = owned_value });
    }

    pub fn get(self: *const Message, tag: u32) ?[]const u8 {
        for (self.fields.items) |field| {
            if (field.tag == tag) return field.value;
        }
        return null;
    }

    pub fn encode(self: *const Message, allocator: Allocator) ![]u8 {
        if (self.fields.items.len == 0 or self.fields.items[0].tag != 35 or
            self.fields.items[0].value.len == 0)
        {
            return error.InvalidMessage;
        }

        var body = std.ArrayList(u8).init(allocator);
        defer body.deinit();

        for (self.fields.items) |field| {
            try appendField(allocator, &body, field.tag, field.value);
        }

        var frame = std.ArrayList(u8).init(allocator);
        defer frame.deinit();

        try frame.appendSlice("8=");
        try frame.appendSlice(self.begin_string);
        try frame.append(soh);
        try frame.appendSlice("9=");
        const body_length = try std.fmt.allocPrint(allocator, "{d}", .{body.items.len});
        defer allocator.free(body_length);
        try frame.appendSlice(body_length);
        try frame.append(soh);
        try frame.appendSlice(body.items);

        var checksum: usize = 0;
        for (frame.items) |byte| {
            checksum = (checksum + byte) % 256;
        }
        try frame.appendSlice("10=");
        try frame.append(@as(u8, '0') + @as(u8, @intCast(checksum / 100)));
        try frame.append(@as(u8, '0') + @as(u8, @intCast((checksum / 10) % 10)));
        try frame.append(@as(u8, '0') + @as(u8, @intCast(checksum % 10)));
        try frame.append(soh);

        return try allocator.dupe(u8, frame.items);
    }

    pub fn parse(allocator: Allocator, bytes: []const u8) !Message {
        const first_end = std.mem.indexOfScalar(u8, bytes, soh) orelse return error.InvalidMessage;
        const begin_field = bytes[0..first_end];
        if (!std.mem.startsWith(u8, begin_field, "8=") or begin_field.len <= 2) {
            return error.InvalidBeginString;
        }

        const length_start = first_end + 1;
        const length_end_relative = std.mem.indexOfScalar(u8, bytes[length_start..], soh) orelse
            return error.InvalidBodyLength;
        const length_end = length_start + length_end_relative;
        const length_field = bytes[length_start..length_end];
        if (!std.mem.startsWith(u8, length_field, "9=") or length_field.len <= 2) {
            return error.InvalidBodyLength;
        }
        if (!isDecimal(length_field[2..])) return error.InvalidBodyLength;
        const body_length = std.fmt.parseInt(usize, length_field[2..], 10) catch
            return error.InvalidBodyLength;

        const body_start = length_end + 1;
        if (body_start > bytes.len or body_length > bytes.len - body_start) {
            return error.InvalidMessage;
        }
        const checksum_start = body_start + body_length;
        if (bytes.len - checksum_start != 7 or
            !std.mem.eql(u8, bytes[checksum_start .. checksum_start + 3], "10=") or
            bytes[checksum_start + 6] != soh)
        {
            return error.InvalidMessage;
        }
        const checksum_field = bytes[checksum_start + 3 .. checksum_start + 6];
        if (!isDecimal(checksum_field)) return error.InvalidChecksum;
        const expected_checksum = std.fmt.parseInt(usize, checksum_field, 10) catch
            return error.InvalidChecksum;
        if (expected_checksum > 255) return error.InvalidChecksum;

        var actual_checksum: usize = 0;
        for (bytes[0..checksum_start]) |byte| {
            actual_checksum = (actual_checksum + byte) % 256;
        }
        if (actual_checksum != expected_checksum) return error.InvalidChecksum;

        var message = try Message.init(allocator, begin_field[2..]);
        errdefer message.deinit();
        const body = bytes[body_start..checksum_start];
        var offset: usize = 0;
        while (offset < body.len) {
            const field_end_relative = std.mem.indexOfScalar(u8, body[offset..], soh) orelse
                return error.InvalidField;
            const field_end = offset + field_end_relative;
            const field = body[offset..field_end];
            const separator = std.mem.indexOfScalar(u8, field, '=') orelse return error.InvalidField;
            if (!isDecimal(field[0..separator])) return error.InvalidField;
            const tag = std.fmt.parseInt(u32, field[0..separator], 10) catch return error.InvalidField;
            try message.add(tag, field[separator + 1 ..]);
            offset = field_end + 1;
        }

        if (message.fields.items.len == 0 or message.fields.items[0].tag != 35 or
            message.fields.items[0].value.len == 0)
        {
            return error.InvalidMessage;
        }

        return message;
    }

    fn appendField(allocator: Allocator, buffer: *std.ArrayList(u8), tag: u32, value: []const u8) !void {
        const tag_text = try std.fmt.allocPrint(allocator, "{d}", .{tag});
        defer allocator.free(tag_text);
        try buffer.appendSlice(tag_text);
        try buffer.append('=');
        try buffer.appendSlice(value);
        try buffer.append(soh);
    }
};

fn isDecimal(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    for (bytes) |byte| {
        if (byte < '0' or byte > '9') return false;
    }
    return true;
}

test "encodes and parses a FIX message" {
    const allocator = std.testing.allocator;
    var message = try Message.init(allocator, "FIX.4.4");
    defer message.deinit();
    try message.add(35, "D");
    try message.add(49, "SENDER");

    const wire = try message.encode(allocator);
    defer allocator.free(wire);

    var parsed = try Message.parse(allocator, wire);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("FIX.4.4", parsed.begin_string);
    try std.testing.expectEqualStrings("D", parsed.get(35).?);
    try std.testing.expectEqualStrings("SENDER", parsed.get(49).?);
}

test "encodes the standard body length and checksum" {
    const allocator = std.testing.allocator;
    var message = try Message.init(allocator, "FIX.4.4");
    defer message.deinit();
    try message.add(35, "D");

    const wire = try message.encode(allocator);
    defer allocator.free(wire);
    try std.testing.expectEqualStrings(
        "8=FIX.4.4\x019=5\x0135=D\x0110=183\x01",
        wire,
    );
}

test "rejects a message with an incorrect checksum" {
    const wire = "8=FIX.4.4\x019=5\x0135=D\x0110=182\x01";
    try std.testing.expectError(
        error.InvalidChecksum,
        Message.parse(std.testing.allocator, wire),
    );
}

test "rejects malformed or reserved fields" {
    var message = try Message.init(std.testing.allocator, "FIX.4.4");
    defer message.deinit();
    try std.testing.expectError(error.InvalidField, message.add(10, "000"));
    try std.testing.expectError(error.InvalidField, message.add(35, "D\x01"));
}

test "preserves repeated fields in their original order" {
    const allocator = std.testing.allocator;
    var message = try Message.init(allocator, "FIX.4.4");
    defer message.deinit();
    try message.add(35, "D");
    try message.add(58, "first");
    try message.add(58, "second");

    const wire = try message.encode(allocator);
    defer allocator.free(wire);
    var parsed = try Message.parse(allocator, wire);
    defer parsed.deinit();

    try std.testing.expectEqual(@as(usize, 3), parsed.fields.items.len);
    try std.testing.expectEqualStrings("first", parsed.fields.items[1].value);
    try std.testing.expectEqualStrings("second", parsed.fields.items[2].value);
}

test "requires a non-empty message type field" {
    var message = try Message.init(std.testing.allocator, "FIX.4.4");
    defer message.deinit();
    try std.testing.expectError(error.InvalidMessage, message.encode(std.testing.allocator));

    try message.add(35, "");
    try std.testing.expectError(error.InvalidMessage, message.encode(std.testing.allocator));
}

test {
    _ = session;
    _ = @import("framer.zig");
}
