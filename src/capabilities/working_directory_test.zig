const std = @import("std");
const Session = @import("test_session.zig").Session;
const capabilities = @import("../capabilities.zig");
const alloc = std.testing.allocator;
const clear = "\x1b]7501;state=clear\x1b\\";

test "OSC 7 restores the latest directory without a NUL sentinel" {
    var session: Session = .{};
    try session.init();
    defer session.deinit();

    const empty = try session.snapshot();
    defer alloc.free(empty);

    try std.testing.expectEqualStrings(clear, empty);
    try std.testing.expect(session.term.getPwd() == null);
    session.stream.nextSlice("\x1b]7;file://localhost/old\x07\x1b]7;file://otherhost/new%20directory\x1b\\");
    const restored = try session.snapshot();
    defer alloc.free(restored);

    try std.testing.expectEqualStrings("\x1b]7;file://otherhost/new%20directory\x1b\\" ++ clear, restored);
    try std.testing.expectEqualStrings("file://otherhost/new%20directory", session.term.getPwd().?);
    try std.testing.expect(std.mem.indexOfScalar(u8, restored, 0) == null);
    try std.testing.expectEqualStrings("", session.input.items);
}

test "OSC 7 waits for the whole message across every split" {
    for ([_][]const u8{ "\x07", "\x1b\\" }) |terminator| {
        const message = try std.fmt.allocPrint(alloc, "\x1b]7;file://localhost/tmp{s}", .{terminator});
        defer alloc.free(message);

        for (0..message.len) |split| {
            var session: Session = .{};
            try session.init();
            defer session.deinit();

            session.stream.nextSlice(message[0..split]);

            // Ghostty accepts ST at ESC, before consuming the final backslash.
            const accepted_at = message.len - terminator.len + 1;
            if (split < accepted_at) {
                try std.testing.expect(session.term.getPwd() == null);
                try std.testing.expectEqualStrings("", session.metadata.directory_uri);
            }

            session.stream.nextSlice(message[split..]);
            try std.testing.expectEqualStrings("file://localhost/tmp", session.term.getPwd().?);
            try std.testing.expectEqualStrings("file://localhost/tmp", session.metadata.directory_uri);
            try std.testing.expectEqualStrings("/tmp", session.metadata.local_directory);
            const restored = try session.snapshot();
            defer alloc.free(restored);

            try std.testing.expectEqualStrings("\x1b]7;file://localhost/tmp\x1b\\" ++ clear, restored);
        }
    }
}

test "OSC 7 follows terminal reset without keeping an older directory" {
    var session: Session = .{};
    try session.init();
    defer session.deinit();

    session.stream.nextSlice("\x1b]7;file://localhost/old\x07\x1bc");
    try std.testing.expect(session.term.getPwd() == null);
    const cleared = try session.snapshot();
    defer alloc.free(cleared);

    try std.testing.expectEqualStrings(clear, cleared);
    session.stream.nextSlice("\x1b]7;file://localhost/recovered\x07");
    const recovered = try session.snapshot();
    defer alloc.free(recovered);

    try std.testing.expectEqualStrings("\x1b]7;file://localhost/recovered\x1b\\" ++ clear, recovered);
}

test "directory metadata starts from the launch path and follows accepted terminal reports" {
    var session: Session = .{};
    try session.init();
    defer session.deinit();

    capabilities.initMetadata(&session.metadata, "/tmp/launch directory");
    try std.testing.expect(std.mem.endsWith(u8, session.metadata.directory_uri, "/tmp/launch%20directory"));
    try std.testing.expectEqualStrings("/tmp/launch directory", session.metadata.local_directory);
    const before_report = try session.snapshot();
    defer alloc.free(before_report);
    try std.testing.expectEqualStrings(clear, before_report);

    session.stream.nextSlice("\x1b]7;file://localhost/tmp/new%20directory\x07");
    try std.testing.expectEqualStrings("file://localhost/tmp/new%20directory", session.metadata.directory_uri);
    try std.testing.expectEqualStrings("/tmp/new directory", session.metadata.local_directory);

    session.stream.nextSlice("\x1b]7;file://some-remote-box/home/me\x07");
    try std.testing.expectEqualStrings("file://some-remote-box/home/me", session.metadata.directory_uri);
    try std.testing.expectEqualStrings("", session.metadata.local_directory);
}

test "invalid reports and terminal reset preserve the last usable directory metadata" {
    var session: Session = .{};
    try session.init();
    defer session.deinit();

    session.stream.nextSlice("\x1b]7;file://localhost/tmp/known\x07" ++
        "\x1b]7;http://localhost/not-a-directory\x07\x1bc");
    try std.testing.expectEqualStrings("file://localhost/tmp/known", session.metadata.directory_uri);
    try std.testing.expectEqualStrings("/tmp/known", session.metadata.local_directory);
    try std.testing.expect(session.term.getPwd() == null);
    const restored = try session.snapshot();
    defer alloc.free(restored);
    try std.testing.expectEqualStrings(clear, restored);
}
