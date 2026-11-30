const std = @import("std");
const fix = @import("fix.zig");

const Allocator = std.mem.Allocator;
const Message = fix.Message;

pub const State = enum { disconnected, logon_sent, active, logout_sent };

pub const Config = struct {
    begin_string: []const u8 = "FIX.4.4",
    sender_comp_id: []const u8,
    target_comp_id: []const u8,
    heartbeat_interval_s: u32 = 30,
};

pub const Callbacks = struct {
    context: ?*anyopaque = null,
    on_logon: ?*const fn (?*anyopaque) void = null,
    on_logout: ?*const fn (?*anyopaque) void = null,
    from_app: ?*const fn (?*anyopaque, *const Message) void = null,
};

pub const Error = error{
    CompIdMismatch,
    MissingField,
    InvalidSequenceNumber,
    UnexpectedMessage,
    SessionNotActive,
};

/// Transport-agnostic FIX session. Feed received frames to `onBytes`,
/// drive timeouts with `onTimer`, and drain frames to send via `takeOutbound`.
pub const Session = struct {
    allocator: Allocator,
    config: Config,
    callbacks: Callbacks,
    state: State = .disconnected,
    next_sender_seq: u64 = 1,
    next_target_seq: u64 = 1,
    last_sent_ms: i64 = 0,
    last_received_ms: i64 = 0,
    test_request_pending: bool = false,
    outbox: std.ArrayList([]u8),
    /// Every sent frame by sequence number, used to answer ResendRequests.
    sent: std.AutoHashMap(u64, []u8),

    pub fn init(allocator: Allocator, config: Config, callbacks: Callbacks) Session {
        return .{
            .allocator = allocator,
            .config = config,
            .callbacks = callbacks,
            .outbox = std.ArrayList([]u8).init(allocator),
            .sent = std.AutoHashMap(u64, []u8).init(allocator),
        };
    }

    pub fn deinit(self: *Session) void {
        for (self.outbox.items) |frame| self.allocator.free(frame);
        self.outbox.deinit();
        var it = self.sent.valueIterator();
        while (it.next()) |frame| self.allocator.free(frame.*);
        self.sent.deinit();
    }

    /// Pops the oldest frame awaiting transmission. Caller owns the result.
    pub fn takeOutbound(self: *Session) ?[]u8 {
        if (self.outbox.items.len == 0) return null;
        return self.outbox.orderedRemove(0);
    }

    /// Initiator side: queue a Logon and wait for the counterparty's reply.
    pub fn initiate(self: *Session, now_ms: i64) !void {
        if (self.state != .disconnected) return error.UnexpectedMessage;
        try self.sendLogon(now_ms);
        self.state = .logon_sent;
        self.last_received_ms = now_ms;
    }

    pub fn logout(self: *Session, now_ms: i64, text: ?[]const u8) !void {
        if (self.state != .active) return error.SessionNotActive;
        try self.sendLogout(now_ms, text);
        self.state = .logout_sent;
    }

    /// Queue an application message with the given MsgType and body fields.
    pub fn sendApp(self: *Session, now_ms: i64, msg_type: []const u8, body: []const Message.Field) !void {
        if (self.state != .active) return error.SessionNotActive;
        try self.send(now_ms, msg_type, body);
    }

    pub fn onBytes(self: *Session, now_ms: i64, bytes: []const u8) !void {
        var msg = try Message.parse(self.allocator, bytes);
        defer msg.deinit();

        const sender = msg.get(49) orelse return error.MissingField;
        const target = msg.get(56) orelse return error.MissingField;
        if (!std.mem.eql(u8, sender, self.config.target_comp_id) or
            !std.mem.eql(u8, target, self.config.sender_comp_id))
        {
            return error.CompIdMismatch;
        }
        const msg_type = msg.get(35).?;
        const seq = try parseU64(msg.get(34) orelse return error.MissingField);
        self.last_received_ms = now_ms;
        self.test_request_pending = false;

        if (rejectedInState(self.state, msg_type)) return error.UnexpectedMessage;

        const is_reset = std.mem.eql(u8, msg_type, "4");
        const is_gap_fill = if (msg.get(123)) |v| std.mem.eql(u8, v, "Y") else false;

        if (seq < self.next_target_seq) {
            const poss_dup = if (msg.get(43)) |v| std.mem.eql(u8, v, "Y") else false;
            if (poss_dup or (is_reset and !is_gap_fill)) {
                if (is_reset) try self.handleSequenceReset(&msg);
                return;
            }
            try self.sendLogout(now_ms, "MsgSeqNum too low");
            self.disconnect();
            return error.InvalidSequenceNumber;
        }
        if (seq > self.next_target_seq and !(is_reset and !is_gap_fill)) {
            var buf: [20]u8 = undefined;
            const begin = try std.fmt.bufPrint(&buf, "{d}", .{self.next_target_seq});
            try self.send(now_ms, "2", &.{
                .{ .tag = 7, .value = @constCast(begin) },
                .{ .tag = 16, .value = @constCast("0") },
            });
            return;
        }

        try self.dispatch(now_ms, msg_type, &msg);
    }

    /// Emits heartbeats / test requests and detects a dead counterparty.
    pub fn onTimer(self: *Session, now_ms: i64) !void {
        if (self.state != .active) return;
        const hb_ms: i64 = @as(i64, self.config.heartbeat_interval_s) * 1000;
        if (now_ms - self.last_received_ms > @divFloor(hb_ms * 12, 5)) {
            self.disconnect();
            return;
        }
        if (now_ms - self.last_received_ms > @divFloor(hb_ms * 6, 5) and !self.test_request_pending) {
            try self.send(now_ms, "1", &.{.{ .tag = 112, .value = @constCast("TEST") }});
            self.test_request_pending = true;
        } else if (now_ms - self.last_sent_ms >= hb_ms) {
            try self.send(now_ms, "0", &.{});
        }
    }

    pub fn disconnect(self: *Session) void {
        const was_connected = self.state != .disconnected;
        self.state = .disconnected;
        self.test_request_pending = false;
        if (was_connected) {
            if (self.callbacks.on_logout) |cb| cb(self.callbacks.context);
        }
    }

    fn rejectedInState(state: State, msg_type: []const u8) bool {
        const is_logon = std.mem.eql(u8, msg_type, "A");
        const is_logout = std.mem.eql(u8, msg_type, "5");
        return switch (state) {
            .disconnected => !is_logon,
            .logon_sent => !is_logon and !is_logout,
            .active, .logout_sent => false,
        };
    }

    fn dispatch(self: *Session, now_ms: i64, msg_type: []const u8, msg: *const Message) !void {
        if (std.mem.eql(u8, msg_type, "4")) {
            try self.handleSequenceReset(msg);
            return;
        }
        self.next_target_seq += 1;
        if (std.mem.eql(u8, msg_type, "A")) {
            try self.handleLogon(now_ms);
        } else if (std.mem.eql(u8, msg_type, "0")) {
            // Heartbeat: liveness already recorded.
        } else if (std.mem.eql(u8, msg_type, "1")) {
            const id = msg.get(112) orelse return error.MissingField;
            try self.send(now_ms, "0", &.{.{ .tag = 112, .value = @constCast(id) }});
        } else if (std.mem.eql(u8, msg_type, "2")) {
            try self.handleResendRequest(now_ms, msg);
        } else if (std.mem.eql(u8, msg_type, "5")) {
            if (self.state != .logout_sent) try self.sendLogout(now_ms, null);
            self.disconnect();
        } else if (self.callbacks.from_app) |cb| {
            cb(self.callbacks.context, msg);
        }
    }

    fn handleLogon(self: *Session, now_ms: i64) !void {
        switch (self.state) {
            .disconnected => {
                try self.sendLogon(now_ms);
                self.state = .active;
            },
            .logon_sent => self.state = .active,
            else => return error.UnexpectedMessage,
        }
        if (self.callbacks.on_logon) |cb| cb(self.callbacks.context);
    }

    fn handleSequenceReset(self: *Session, msg: *const Message) !void {
        const new_seq = try parseU64(msg.get(36) orelse return error.MissingField);
        if (new_seq < self.next_target_seq) return error.InvalidSequenceNumber;
        self.next_target_seq = new_seq;
    }

    /// Replays the requested range from the sent-message store. Application
    /// messages are resent with PossDupFlag(43)=Y and OrigSendingTime(122);
    /// runs of administrative messages (or missing ones) become gap fills.
    fn handleResendRequest(self: *Session, now_ms: i64, msg: *const Message) !void {
        const begin = try parseU64(msg.get(7) orelse return error.MissingField);
        const end_raw = try parseU64(msg.get(16) orelse "0");
        if (self.next_sender_seq == 1) return;
        const last = self.next_sender_seq - 1;
        const end = if (end_raw == 0 or end_raw > last) last else end_raw;
        if (begin == 0 or begin > end) return;

        var gap_start: ?u64 = null;
        var seq = begin;
        while (seq <= end) : (seq += 1) {
            var original: ?Message = null;
            defer if (original) |*m| m.deinit();
            if (self.sent.get(seq)) |frame| {
                var m = try Message.parse(self.allocator, frame);
                if (isAdmin(m.get(35).?)) {
                    m.deinit();
                } else {
                    original = m;
                }
            }
            if (original) |*m| {
                if (gap_start) |start| {
                    try self.queueGapFill(now_ms, start, seq);
                    gap_start = null;
                }
                try self.resendApp(now_ms, seq, m);
            } else if (gap_start == null) {
                gap_start = seq;
            }
        }
        if (gap_start) |start| try self.queueGapFill(now_ms, start, end + 1);
    }

    fn queueGapFill(self: *Session, now_ms: i64, start: u64, new_seq: u64) !void {
        var buf: [20]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "{d}", .{new_seq});
        _ = try self.queue(now_ms, start, "4", &.{
            .{ .tag = 123, .value = @constCast("Y") },
            .{ .tag = 36, .value = @constCast(text) },
        }, true, null);
    }

    fn resendApp(self: *Session, now_ms: i64, seq: u64, original: *const Message) !void {
        var body = std.ArrayList(Message.Field).init(self.allocator);
        defer body.deinit();
        for (original.fields.items) |f| {
            switch (f.tag) {
                35, 49, 56, 34, 43, 52, 122 => {},
                else => try body.append(f),
            }
        }
        _ = try self.queue(now_ms, seq, original.get(35).?, body.items, true, original.get(52));
    }

    fn sendLogon(self: *Session, now_ms: i64) !void {
        var buf: [12]u8 = undefined;
        const hb = try std.fmt.bufPrint(&buf, "{d}", .{self.config.heartbeat_interval_s});
        try self.send(now_ms, "A", &.{
            .{ .tag = 98, .value = @constCast("0") },
            .{ .tag = 108, .value = @constCast(hb) },
        });
    }

    fn sendLogout(self: *Session, now_ms: i64, text: ?[]const u8) !void {
        if (text) |t| {
            try self.send(now_ms, "5", &.{.{ .tag = 58, .value = @constCast(t) }});
        } else {
            try self.send(now_ms, "5", &.{});
        }
    }

    fn send(self: *Session, now_ms: i64, msg_type: []const u8, body: []const Message.Field) !void {
        try self.sendRaw(now_ms, msg_type, body, false);
    }

    fn sendRaw(self: *Session, now_ms: i64, msg_type: []const u8, body: []const Message.Field, poss_dup: bool) !void {
        const frame = try self.queue(now_ms, self.next_sender_seq, msg_type, body, poss_dup, null);
        // The store keeps its own copy so resends survive the caller freeing the outbound frame.
        const stored = try self.allocator.dupe(u8, frame);
        errdefer self.allocator.free(stored);
        if (try self.sent.fetchPut(self.next_sender_seq, stored)) |old| self.allocator.free(old.value);
        self.next_sender_seq += 1;
    }

    /// Encodes a frame with an explicit sequence number and appends it to the outbox.
    fn queue(self: *Session, now_ms: i64, seq: u64, msg_type: []const u8, body: []const Message.Field, poss_dup: bool, orig_sending_time: ?[]const u8) ![]const u8 {
        var msg = try Message.init(self.allocator, self.config.begin_string);
        defer msg.deinit();
        var seq_buf: [20]u8 = undefined;
        const seq_text = try std.fmt.bufPrint(&seq_buf, "{d}", .{seq});
        var time_buf: [17]u8 = undefined;
        try msg.add(35, msg_type);
        try msg.add(49, self.config.sender_comp_id);
        try msg.add(56, self.config.target_comp_id);
        try msg.add(34, seq_text);
        if (poss_dup) try msg.add(43, "Y");
        try msg.add(52, formatTime(&time_buf, @divFloor(now_ms, 1000)));
        if (orig_sending_time) |t| try msg.add(122, t);
        for (body) |field| try msg.add(field.tag, field.value);

        const frame = try msg.encode(self.allocator);
        errdefer self.allocator.free(frame);
        try self.outbox.append(frame);
        self.last_sent_ms = now_ms;
        return frame;
    }
};

fn isAdmin(msg_type: []const u8) bool {
    if (msg_type.len != 1) return false;
    return switch (msg_type[0]) {
        'A', '0', '1', '2', '3', '4', '5' => true,
        else => false,
    };
}

fn parseU64(text: []const u8) !u64 {
    return std.fmt.parseInt(u64, text, 10) catch error.InvalidSequenceNumber;
}

fn formatTime(buf: *[17]u8, secs: i64) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(secs, 0)) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}:{d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
}

const testing = std.testing;

const TestCtx = struct {
    logons: u32 = 0,
    logouts: u32 = 0,
    app: u32 = 0,

    fn onLogon(p: ?*anyopaque) void {
        const self: *TestCtx = @ptrCast(@alignCast(p.?));
        self.logons += 1;
    }
    fn onLogout(p: ?*anyopaque) void {
        const self: *TestCtx = @ptrCast(@alignCast(p.?));
        self.logouts += 1;
    }
    fn fromApp(p: ?*anyopaque, _: *const Message) void {
        const self: *TestCtx = @ptrCast(@alignCast(p.?));
        self.app += 1;
    }
};

fn pump(from: *Session, to: *Session, now_ms: i64) !void {
    while (from.takeOutbound()) |frame| {
        defer from.allocator.free(frame);
        try to.onBytes(now_ms, frame);
    }
}

fn callbacksFor(ctx: *TestCtx) Callbacks {
    return .{ .context = ctx, .on_logon = TestCtx.onLogon, .on_logout = TestCtx.onLogout, .from_app = TestCtx.fromApp };
}

fn connectedPair(ia: *Session, ac: *Session) !void {
    try ia.initiate(0);
    try pump(ia, ac, 0);
    try pump(ac, ia, 0);
}

test "initiator and acceptor complete logon, exchange app message, and logout" {
    var ic = TestCtx{};
    var ac = TestCtx{};
    var initiator = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B" }, callbacksFor(&ic));
    defer initiator.deinit();
    var acceptor = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A" }, callbacksFor(&ac));
    defer acceptor.deinit();

    try connectedPair(&initiator, &acceptor);
    try testing.expectEqual(State.active, initiator.state);
    try testing.expectEqual(State.active, acceptor.state);
    try testing.expectEqual(@as(u32, 1), ic.logons);
    try testing.expectEqual(@as(u32, 1), ac.logons);

    var px = [_]u8{ 'X', 'Y', 'Z' };
    try initiator.sendApp(2_000, "D", &.{.{ .tag = 55, .value = &px }});
    try pump(&initiator, &acceptor, 2_000);
    try testing.expectEqual(@as(u32, 1), ac.app);
    try testing.expectEqual(@as(u64, 3), acceptor.next_target_seq);

    try initiator.logout(3_000, null);
    try pump(&initiator, &acceptor, 3_000);
    try pump(&acceptor, &initiator, 3_000);
    try testing.expectEqual(State.disconnected, initiator.state);
    try testing.expectEqual(State.disconnected, acceptor.state);
    try testing.expectEqual(@as(u32, 1), ac.logouts);
}

test "test request is answered with heartbeat echoing the id" {
    var ic = TestCtx{};
    var ac = TestCtx{};
    var a = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B" }, callbacksFor(&ic));
    defer a.deinit();
    var b = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A" }, callbacksFor(&ac));
    defer b.deinit();
    try connectedPair(&a, &b);

    try a.send(10, "1", &.{.{ .tag = 112, .value = @constCast("ID1") }});
    try pump(&a, &b, 10);
    const reply = b.takeOutbound().?;
    defer testing.allocator.free(reply);
    var parsed = try Message.parse(testing.allocator, reply);
    defer parsed.deinit();
    try testing.expectEqualStrings("0", parsed.get(35).?);
    try testing.expectEqualStrings("ID1", parsed.get(112).?);
}

test "sequence gap triggers a resend request and low sequence disconnects" {
    var ic = TestCtx{};
    var ac = TestCtx{};
    var a = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B" }, callbacksFor(&ic));
    defer a.deinit();
    var b = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A" }, callbacksFor(&ac));
    defer b.deinit();
    try connectedPair(&a, &b);

    a.next_sender_seq += 2; // simulate lost messages
    try a.sendApp(5, "D", &.{});
    try pump(&a, &b, 5);
    const req = b.takeOutbound().?;
    defer testing.allocator.free(req);
    var parsed = try Message.parse(testing.allocator, req);
    defer parsed.deinit();
    try testing.expectEqualStrings("2", parsed.get(35).?);
    try testing.expectEqualStrings("2", parsed.get(7).?);
    try testing.expectEqual(@as(u32, 0), ac.app);

    a.next_sender_seq = 1;
    try a.sendApp(6, "D", &.{});
    try testing.expectError(error.InvalidSequenceNumber, pump(&a, &b, 6));
    try testing.expectEqual(State.disconnected, b.state);
    while (b.takeOutbound()) |f| testing.allocator.free(f);
}

test "heartbeat, test request and timeout driven by onTimer" {
    var ic = TestCtx{};
    var ac = TestCtx{};
    var a = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B", .heartbeat_interval_s = 10 }, callbacksFor(&ic));
    defer a.deinit();
    var b = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A", .heartbeat_interval_s = 10 }, callbacksFor(&ac));
    defer b.deinit();
    try connectedPair(&a, &b);

    try a.onTimer(10_000);
    const hb = a.takeOutbound().?;
    defer testing.allocator.free(hb);
    var hb_msg = try Message.parse(testing.allocator, hb);
    defer hb_msg.deinit();
    try testing.expectEqualStrings("0", hb_msg.get(35).?);

    try a.onTimer(13_000);
    const tr = a.takeOutbound().?;
    defer testing.allocator.free(tr);
    var parsed = try Message.parse(testing.allocator, tr);
    defer parsed.deinit();
    try testing.expectEqualStrings("1", parsed.get(35).?);

    try a.onTimer(25_000);
    try testing.expectEqual(State.disconnected, a.state);
    try testing.expectEqual(@as(u32, 1), ic.logouts);
}

test "rejects mismatched comp ids and pre-logon traffic" {
    var ic = TestCtx{};
    var a = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B" }, callbacksFor(&ic));
    defer a.deinit();
    var other = Session.init(testing.allocator, .{ .sender_comp_id = "X", .target_comp_id = "A" }, callbacksFor(&ic));
    defer other.deinit();
    try other.initiate(0);
    try testing.expectError(error.CompIdMismatch, pump(&other, &a, 0));

    var b = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A" }, callbacksFor(&ic));
    defer b.deinit();
    b.state = .active;
    try b.send(0, "0", &.{});
    try testing.expectError(error.UnexpectedMessage, pump(&b, &a, 0));
}

test "resend request replays app messages and gap-fills admin messages" {
    var ic = TestCtx{};
    var ac = TestCtx{};
    var a = Session.init(testing.allocator, .{ .sender_comp_id = "A", .target_comp_id = "B" }, callbacksFor(&ic));
    defer a.deinit();
    var b = Session.init(testing.allocator, .{ .sender_comp_id = "B", .target_comp_id = "A" }, callbacksFor(&ac));
    defer b.deinit();
    try connectedPair(&a, &b);

    // b sent seq 1 (Logon, admin) then an app message (seq 2).
    try b.sendApp(1_000, "8", &.{.{ .tag = 55, .value = @constCast("IBM") }});
    while (b.takeOutbound()) |f| testing.allocator.free(f);

    try a.send(5_000, "2", &.{ .{ .tag = 7, .value = @constCast("1") }, .{ .tag = 16, .value = @constCast("0") } });
    try pump(&a, &b, 5_000);

    const fill = b.takeOutbound().?;
    defer testing.allocator.free(fill);
    var fm = try Message.parse(testing.allocator, fill);
    defer fm.deinit();
    try testing.expectEqualStrings("4", fm.get(35).?);
    try testing.expectEqualStrings("Y", fm.get(123).?);
    try testing.expectEqualStrings("1", fm.get(34).?);
    try testing.expectEqualStrings("2", fm.get(36).?);

    const resent = b.takeOutbound().?;
    defer testing.allocator.free(resent);
    var rm = try Message.parse(testing.allocator, resent);
    defer rm.deinit();
    try testing.expectEqualStrings("8", rm.get(35).?);
    try testing.expectEqualStrings("2", rm.get(34).?);
    try testing.expectEqualStrings("Y", rm.get(43).?);
    try testing.expectEqualStrings("IBM", rm.get(55).?);
    try testing.expect(rm.get(122) != null);
    try testing.expectEqual(@as(u64, 3), b.next_sender_seq);
}
