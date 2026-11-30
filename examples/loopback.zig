//! Shows how to embed quickfixz in an application. The library is
//! transport-agnostic: here two sessions talk through in-memory "sockets",
//! but in a real program you would feed `Framer` from a TCP socket and write
//! frames returned by `Session.takeOutbound` back to it.
const std = @import("std");
const fix = @import("quickfixz");

const App = struct {
    name: []const u8,

    fn onLogon(p: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(p.?));
        std.debug.print("[{s}] logged on\n", .{self.name});
    }
    fn onLogout(p: ?*anyopaque) void {
        const self: *App = @ptrCast(@alignCast(p.?));
        std.debug.print("[{s}] logged out\n", .{self.name});
    }
    fn fromApp(p: ?*anyopaque, msg: *const fix.Message) void {
        const self: *App = @ptrCast(@alignCast(p.?));
        std.debug.print("[{s}] received MsgType={s} Symbol={s}\n", .{ self.name, msg.get(35).?, msg.get(55) orelse "-" });
    }
};

/// Moves everything `from` wants to send through a framer into `to`.
fn deliver(allocator: std.mem.Allocator, from: *fix.Session, framer: *fix.Framer, to: *fix.Session, now_ms: i64) !void {
    while (from.takeOutbound()) |bytes| {
        defer allocator.free(bytes);
        try framer.push(bytes); // as if read from a socket
        while (try framer.next()) |frame| {
            defer allocator.free(frame);
            try to.onBytes(now_ms, frame);
        }
    }
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var client_app = App{ .name = "client" };
    var server_app = App{ .name = "server" };
    const client_cb = fix.session.Callbacks{ .context = &client_app, .on_logon = App.onLogon, .on_logout = App.onLogout, .from_app = App.fromApp };
    const server_cb = fix.session.Callbacks{ .context = &server_app, .on_logon = App.onLogon, .on_logout = App.onLogout, .from_app = App.fromApp };

    var client = fix.Session.init(allocator, .{ .sender_comp_id = "CLIENT", .target_comp_id = "SERVER" }, client_cb);
    defer client.deinit();
    var server = fix.Session.init(allocator, .{ .sender_comp_id = "SERVER", .target_comp_id = "CLIENT" }, server_cb);
    defer server.deinit();
    var to_server = fix.Framer.init(allocator, 1 << 20);
    defer to_server.deinit();
    var to_client = fix.Framer.init(allocator, 1 << 20);
    defer to_client.deinit();

    var now: i64 = std.time.milliTimestamp();
    try client.initiate(now);
    try deliver(allocator, &client, &to_server, &server, now);
    try deliver(allocator, &server, &to_client, &client, now);

    now += 1000;
    try client.sendApp(now, "D", &.{
        .{ .tag = 55, .value = @constCast("IBM") },
        .{ .tag = 54, .value = @constCast("1") },
        .{ .tag = 38, .value = @constCast("100") },
    });
    try deliver(allocator, &client, &to_server, &server, now);

    // Call onTimer periodically (e.g. once a second) to send heartbeats.
    try client.onTimer(now + 1000);

    try client.logout(now + 2000, null);
    try deliver(allocator, &client, &to_server, &server, now + 2000);
    try deliver(allocator, &server, &to_client, &client, now + 2000);
}
