//! Handles OSC 7 working-directory reports for zmx. It updates the directory
//! used for session listings and new sessions, and replays the reported
//! directory on reconnect and in VT history.
//!
//! Reports can name directories on another host, for example inside SSH.
//! zmx displays that location, but only uses directories on the daemon's
//! own host when starting new sessions.
//!
//! https://ghostty.org/docs/vt/osc/7
const std = @import("std");
const testing = std.testing;
const ghostty = @import("ghostty-vt");
const api = @import("../capabilities.zig");
const SessionMetadata = @import("../session_metadata.zig");
const Self = @This();

metadata: *SessionMetadata,

pub fn initMetadata(metadata: *SessionMetadata, initial_directory: ?[]const u8) void {
    updateMetadata(metadata, initial_directory);
}

pub fn deinit(_: *Self, _: std.mem.Allocator) void {}

pub fn observe(self: *Self, _: std.mem.Allocator, event: api.Event, _: *api.Reply) void {
    switch (event) {
        .pwd_changed => |term| updateMetadata(self.metadata, term.getPwd()),
        else => {},
    }
}

pub fn restore(_: *Self, term: *const ghostty.Terminal, writer: *std.Io.Writer) !void {
    try writeHistory(term, writer);
}

pub fn writeHistory(term: *const ghostty.Terminal, writer: *std.Io.Writer) !void {
    const pwd = term.getPwd() orelse return;
    if (pwd.len == 0) return;
    // getPwd excludes the NUL sentinel: https://github.com/neurosnap/zmx/issues/222
    try writer.print("\x1b]7;{s}\x1b\\", .{pwd});
}

fn updateMetadata(metadata: *SessionMetadata, reported: ?[]const u8) void {
    const value = reported orelse return;
    if (value.len != 0 and std.mem.eql(u8, metadata.directory_uri, value)) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const hostname = std.posix.gethostname(&host_buf) catch "";
    const cwd = parseOsc7Cwd(&buf, value, hostname) orelse {
        std.log.warn("ignoring unusable cwd={s}", .{value});
        return;
    };

    metadata.directory_uri = if (std.fs.path.isAbsolute(value))
        toOsc7Cwd(&metadata.directory_uri_buf, value, hostname) orelse return
    else blk: {
        if (value.len > metadata.directory_uri_buf.len) return;
        @memcpy(metadata.directory_uri_buf[0..value.len], value);
        break :blk metadata.directory_uri_buf[0..value.len];
    };

    if (cwd.is_local and cwd.path.len <= metadata.local_directory_buf.len) {
        @memcpy(metadata.local_directory_buf[0..cwd.path.len], cwd.path);
        metadata.local_directory = metadata.local_directory_buf[0..cwd.path.len];
    } else {
        metadata.local_directory = "";
    }
    std.log.info("set cwd={s} path={s}", .{ metadata.directory_uri, metadata.local_directory });
}

const Cwd = struct {
    path: []const u8,
    is_local: bool,
};

fn parseOsc7Cwd(buf: []u8, value: []const u8, hostname: []const u8) ?Cwd {
    if (value.len == 0) return null;

    if (std.fs.path.isAbsolute(value)) {
        if (value.len > buf.len) return null;
        @memcpy(buf[0..value.len], value);
        return .{ .path = buf[0..value.len], .is_local = true };
    }

    const uri = std.Uri.parse(value) catch return null;
    if (!std.mem.eql(u8, uri.scheme, "file") and
        !std.mem.eql(u8, uri.scheme, "kitty-shell-cwd")) return null;

    const decoded = uri.path.toRaw(buf) catch return null;
    if (!std.fs.path.isAbsolute(decoded)) return null;
    const path = if (decoded.ptr == buf.ptr) decoded else blk: {
        if (decoded.len > buf.len) return null;
        std.mem.copyForwards(u8, buf[0..decoded.len], decoded);
        break :blk buf[0..decoded.len];
    };

    return .{ .path = path, .is_local = isLocalHost(uri.host, hostname) };
}

fn isLocalHost(host: ?std.Uri.Component, hostname: []const u8) bool {
    const component = host orelse return true;
    var host_buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const value = component.toRaw(&host_buf) catch return false;
    if (value.len == 0) return true;
    if (std.ascii.eqlIgnoreCase(value, "localhost")) return true;
    if (std.ascii.eqlIgnoreCase(value, hostname)) return true;
    const value_label = value[0 .. std.mem.indexOfScalar(u8, value, '.') orelse value.len];
    const host_label = hostname[0 .. std.mem.indexOfScalar(u8, hostname, '.') orelse hostname.len];
    return host_label.len > 0 and std.ascii.eqlIgnoreCase(value_label, host_label);
}

fn toOsc7Cwd(buf: []u8, path: []const u8, hostname: []const u8) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print("file://{s}", .{hostname}) catch return null;
    std.Uri.Component.percentEncode(&w, path, isPathChar) catch return null;
    return w.buffered();
}

fn isPathChar(c: u8) bool {
    return switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9' => true,
        '-', '.', '_', '~', '/', ':', '@' => true,
        else => false,
    };
}

test "parseOsc7Cwd" {
    const Case = struct {
        name: []const u8,
        value: []const u8,
        hostname: []const u8,
        expected: ?Cwd,
    };

    const cases = [_]Case{
        .{
            .name = "local file uri",
            .value = "file://myhost/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "percent-encoded path is decoded",
            .value = "file://myhost/tmp/zmx%20spaced%20dir",
            .hostname = "myhost",
            .expected = .{ .path = "/tmp/zmx spaced dir", .is_local = true },
        },
        .{
            .name = "kitty scheme",
            .value = "kitty-shell-cwd://myhost/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "remote host keeps the path but is not local",
            .value = "file://otherhost/home/me",
            .hostname = "myhost",
            .expected = .{ .path = "/home/me", .is_local = false },
        },
        .{
            .name = "empty host means local",
            .value = "file:///private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "localhost means local",
            .value = "file://localhost/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "fqdn matches a short hostname",
            .value = "file://myhost.local/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "short host matches an fqdn hostname",
            .value = "file://myhost/private/tmp",
            .hostname = "myhost.lan",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "host comparison ignores case",
            .value = "file://MyHost/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "plain absolute path passes through",
            .value = "/private/tmp",
            .hostname = "myhost",
            .expected = .{ .path = "/private/tmp", .is_local = true },
        },
        .{
            .name = "empty value",
            .value = "",
            .hostname = "myhost",
            .expected = null,
        },
        .{
            .name = "relative path",
            .value = "some/dir",
            .hostname = "myhost",
            .expected = null,
        },
        .{
            .name = "unsupported scheme",
            .value = "http://myhost/private/tmp",
            .hostname = "myhost",
            .expected = null,
        },
        .{
            .name = "uri without a path",
            .value = "file://myhost",
            .hostname = "myhost",
            .expected = null,
        },
    };

    for (cases) |c| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const actual = parseOsc7Cwd(&buf, c.value, c.hostname);
        testing.expectEqualDeep(c.expected, actual) catch |err| {
            std.debug.print("case: {s}\n", .{c.name});
            return err;
        };
    }
}

test "parseOsc7Cwd result survives the source value changing" {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var value: [32]u8 = undefined;
    const src = "file://myhost/private/tmp";
    @memcpy(value[0..src.len], src);

    const cwd = parseOsc7Cwd(&buf, value[0..src.len], "myhost") orelse
        return error.TestUnexpectedNull;

    @memset(&value, 'x');
    try testing.expectEqualDeep(Cwd{ .path = "/private/tmp", .is_local = true }, cwd);
}

test "parseOsc7Cwd rejects a path longer than the buffer" {
    var buf: [8]u8 = undefined;
    try testing.expectEqual(
        @as(?Cwd, null),
        parseOsc7Cwd(&buf, "file://myhost/a/very/long/path", "myhost"),
    );
    try testing.expectEqual(
        @as(?Cwd, null),
        parseOsc7Cwd(&buf, "/a/very/long/path", "myhost"),
    );
}

test "toOsc7Cwd" {
    const Case = struct {
        name: []const u8,
        path: []const u8,
        expected: ?[]const u8,
    };

    const cases = [_]Case{
        .{
            .name = "plain path",
            .path = "/private/tmp",
            .expected = "file://myhost/private/tmp",
        },
        .{
            .name = "space is encoded",
            .path = "/tmp/zmx spaced dir",
            .expected = "file://myhost/tmp/zmx%20spaced%20dir",
        },
        .{
            .name = "percent is encoded so it round-trips",
            .path = "/tmp/100%",
            .expected = "file://myhost/tmp/100%25",
        },
        .{
            .name = "unreserved characters are left alone",
            .path = "/tmp/a-b_c.d~e",
            .expected = "file://myhost/tmp/a-b_c.d~e",
        },
    };

    for (cases) |c| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        testing.expectEqualDeep(c.expected, toOsc7Cwd(&buf, c.path, "myhost")) catch |err| {
            std.debug.print("case: {s}\n", .{c.name});
            return err;
        };
    }
}

test "toOsc7Cwd returns null when the result would not fit" {
    var buf: [8]u8 = undefined;
    try testing.expectEqual(
        @as(?[]const u8, null),
        toOsc7Cwd(&buf, "/a/very/long/path", "myhost"),
    );
}

test "toOsc7Cwd round-trips through parseOsc7Cwd" {
    const paths = [_][]const u8{
        "/private/tmp",
        "/tmp/zmx spaced dir",
        "/tmp/100%",
        "/tmp/a-b_c.d~e",
        "/tmp/quote'and\"dquote",
    };

    for (paths) |path| {
        var enc_buf: [std.fs.max_path_bytes]u8 = undefined;
        const uri = toOsc7Cwd(&enc_buf, path, "myhost") orelse
            return error.TestUnexpectedNull;

        var dec_buf: [std.fs.max_path_bytes]u8 = undefined;
        testing.expectEqualDeep(
            Cwd{ .path = path, .is_local = true },
            parseOsc7Cwd(&dec_buf, uri, "myhost"),
        ) catch |err| {
            std.debug.print("path: {s} uri: {s}\n", .{ path, uri });
            return err;
        };
    }
}
