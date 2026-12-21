const std = @import("std");
const Io = std.Io;

pub const Spinner = struct {
    pub const frames = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏";
    pub const frame1 = "⠋";
    pub const frame_count = frames.len / frame1.len;

    frame_idx: usize,
    last_rendered: Io.Timestamp,

    pub fn init(io: Io) Spinner {
        return .{
            .frame_idx = 0,
            .last_rendered = .now(io, .awake),
        };
    }

    pub fn next(self: *Spinner, io: Io) []const u8 {
        const frame = frames[self.frame_idx * frame1.len ..][0..frame1.len];
        const now: Io.Timestamp = .now(io, .awake);
        if (self.last_rendered.durationTo(now).toMilliseconds() > 100) {
            self.frame_idx = (self.frame_idx + 1) % frame_count;
            self.last_rendered = now;
        }
        return frame;
    }
};

pub const Bar = struct {
    pub const bar_filled = "█";
    pub const bar_empty = "░";

    estimate: usize,
    current: usize,
    stdout: Io.File,
    buf: Io.Writer.Allocating,
    last_rendered: Io.Timestamp,

    pub fn init(io: Io, gpa: std.mem.Allocator, estimate: usize, stdout: Io.File) !Bar {
        return .{
            .current = 0,
            .estimate = @max(1, estimate),
            .stdout = stdout,
            // 12 bar segments * 3 bytes each + | end caps
            .buf = try .initCapacity(gpa, 3 * 12 + 2),
            .last_rendered = .now(io, .awake),
        };
    }

    pub fn deinit(self: *Bar) void {
        self.buf.deinit();
    }

    pub fn render(self: *Bar, io: Io) !void {
        const now: Io.Timestamp = .now(io, .awake);
        if (self.last_rendered.durationTo(now).toMilliseconds() < 100) {
            return;
        }
        self.last_rendered = now;

        self.buf.clearRetainingCapacity();
        const writer = &self.buf.writer;
        const fill = @min(12, 12 * self.current / self.estimate);
        try writer.writeByte('\r');
        try writer.writeByte('|');
        try writer.splatBytesAll(bar_filled, fill);
        try writer.splatBytesAll(bar_empty, 12 - fill);
        try writer.writeAll("|\x1b[K");
        try self.stdout.writeStreamingAll(io, self.buf.written());
    }
};
