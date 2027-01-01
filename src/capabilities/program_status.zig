//! Handles OSC 7501 Program Status for zmx by remembering the latest task reports
//! and replaying them when a terminal reconnects. This preserves status updates
//! sent while no terminal was attached.
//!
//! OSC 7501 lets programs report whether they are working, waiting for input,
//! or finished. Terminals can display this information however they see fit.
//! A program and its subtasks can report independently. For example, these
//! report bodies can all describe the same session at once:
//!
//! ```text
//! "state=idle"
//! "state=working:id=build"
//! "state=blocked:id=build/test:kind=permission"
//! ```
//!
//! Here the main program is idle, `build` is working, and its subtask `build/test`
//! needs permission. The slash separates a task from its subtask.
//!
//! https://www.superlogical.com/rex/docs/build/program-status
const std = @import("std");
const ghostty = @import("ghostty-vt");
const Report = ghostty.osc.Command.ProgramStatus.Report;
const api = @import("../capabilities.zig");
const Self = @This();

records: Records = .{},

pub fn deinit(self: *Self, alloc: std.mem.Allocator) void {
    self.records.deinit(alloc);
}

pub fn observe(self: *Self, alloc: std.mem.Allocator, event: api.Event, reply: *api.Reply) void {
    switch (event) {
        .action => |action| switch (action) {
            .program_status => |status| switch (status) {
                .report => |report| self.records.updateFromReport(alloc, report) catch |err| {
                    std.log.warn("could not save OSC 7501 task record err={s}", .{@errorName(err)});
                },
                .query => |terminator| {
                    // Answer support queries while detached; an attached terminal answers for itself.
                    // https://www.superlogical.com/rex/docs/build/program-status#feature-detection
                    const prefix = "\x1b]7501;" ++ ghostty.osc.program_status.query_reply;
                    _ = reply.send(switch (terminator) {
                        .bel => prefix ++ "\x07",
                        .st => prefix ++ "\x1b\\",
                    });
                },
            },

            // A full reset removes every task record. A soft reset leaves them intact.
            // https://www.superlogical.com/rex/docs/build/program-status#records-and-ids
            .full_reset => self.records.updateFromReport(alloc, .{ .state = .clear, .data = "state=clear" }) catch unreachable,
            else => {},
        },
        .semantic_prompt => |prompt| {
            if (prompt.kind == .prompt_start) self.records.removeWorkingAndBlocked(alloc);
        },
        .pwd_changed => {},
    }
}

pub fn restore(self: *Self, _: *const ghostty.Terminal, writer: *std.Io.Writer) !void {
    try self.records.writeReplay(writer);
}

const Records = struct {
    // https://www.superlogical.com/rex/docs/build/program-status#limits
    const max_records = 256;

    items: std.ArrayList(Report) = .empty,

    // After a missed update, wait for a full clear or reset before replaying.
    has_unsaved_update: bool = false,

    fn deinit(self: *Records, alloc: std.mem.Allocator) void {
        self.removeTaskAndChildren(alloc, null);
        self.items.deinit(alloc);
    }

    // Each report replaces the task's entire record; omitted fields are forgotten.
    // https://www.superlogical.com/rex/docs/build/program-status#records-and-ids
    fn updateFromReport(self: *Records, alloc: std.mem.Allocator, report: Report) !void {
        const id = report.readOption(.id);
        if (report.state == .clear) {
            self.removeTaskAndChildren(alloc, id);
            if (id == null) {
                self.has_unsaved_update = false;
            }

            return;
        }

        errdefer self.has_unsaved_update = true;

        // Ghostty reuses report.data; copy it before replacing the saved record.
        const data = try alloc.dupe(u8, report.data);
        errdefer alloc.free(data);

        try self.items.ensureTotalCapacity(alloc, @min(max_records, self.items.items.len + 1));

        for (self.items.items, 0..) |old, index| {
            if (taskIdsMatch(old.readOption(.id), id)) {
                self.removeAt(alloc, index);
                break;
            }
        }

        if (self.items.items.len == max_records) {
            // Remove the least recently updated task when the record limit is reached.
            // https://www.superlogical.com/rex/docs/build/program-status#limits
            self.removeAt(alloc, 0);
        }

        self.items.appendAssumeCapacity(.{ .state = report.state, .data = data });
    }

    // A new shell prompt clears 'working' and 'blocked' records.
    // 'done' and 'error' survive; we also keep 'idle', as the protocol permits.
    // https://www.superlogical.com/rex/docs/build/program-status#states
    fn removeWorkingAndBlocked(self: *Records, alloc: std.mem.Allocator) void {
        var index: usize = 0;
        while (index < self.items.items.len) {
            switch (self.items.items[index].state) {
                .working, .blocked => self.removeAt(alloc, index),
                else => index += 1,
            }
        }
    }

    fn writeReplay(self: *const Records, writer: *std.Io.Writer) !void {
        if (self.has_unsaved_update) {
            return;
        }

        // Clear the terminal's old task records before sending the saved ones.
        // This also removes stale statuses when the saved list is empty.
        // https://www.superlogical.com/rex/docs/build/program-status#states
        try writer.writeAll("\x1b]7501;state=clear\x1b\\");
        for (self.items.items) |report| {
            try writer.print("\x1b]7501;{s}\x1b\\", .{report.data});
        }
    }

    // Clearing a task also clears its subtasks, even without a parent record.
    // With no id, clear every record.
    // https://www.superlogical.com/rex/docs/build/program-status#states
    fn removeTaskAndChildren(self: *Records, alloc: std.mem.Allocator, id: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.items.items.len) {
            var matches = true;
            if (id) |task_id| {
                matches = false;
                if (self.items.items[index].readOption(.id)) |report_id| {
                    const same_task = std.mem.eql(u8, task_id, report_id);

                    const child_task = report_id.len > task_id.len and
                        std.mem.startsWith(u8, report_id, task_id) and
                        report_id[task_id.len] == '/';
                    matches = same_task or child_task;
                }
            }

            if (matches) {
                self.removeAt(alloc, index);
            } else {
                index += 1;
            }
        }
    }

    fn removeAt(self: *Records, alloc: std.mem.Allocator, index: usize) void {
        alloc.free(self.items.orderedRemove(index).data);
    }

    fn taskIdsMatch(first_id: ?[]const u8, second_id: ?[]const u8) bool {
        if (first_id == null) {
            return second_id == null;
        }

        return second_id != null and std.mem.eql(u8, first_id.?, second_id.?);
    }
};
