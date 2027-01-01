//! Session information shared by terminal capabilities and the daemon.
//! Capabilities update it; the daemon reads it for session listings and launches.
//!
//! Keep this value at a stable address; its slices point into its buffers.
const std = @import("std");

/// Directory URI to display, including its host.
directory_uri: []const u8 = "",
/// Local path to open when launching a session; empty for a remote host.
local_directory: []const u8 = "",
directory_uri_buf: [std.fs.max_path_bytes]u8 = undefined,
local_directory_buf: [std.fs.max_path_bytes]u8 = undefined,
