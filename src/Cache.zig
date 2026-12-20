const std = @import("std");
const builtin = @import("builtin");
const Config = @import("Config.zig");
const hex = @import("hex.zig");

const Cache = @This();

const Io = std.Io;
const PackageSpec = Config.PackageSpec;
const Version = Config.Version;
const CacheCommand = Config.Cache;
const path = std.fs.path;
const Sha512 = std.crypto.hash.sha2.Sha512;

const log = std.log.scoped(.cache);

pub const hash_file_name = "sha512-sums.txt";

root: Io.Dir,

pub fn init(io: std.Io, environ: *std.process.Environ.Map, override_dir: ?[]const u8, verbose: bool) !Cache {
    const root_prefix = "gup";

    var root_path_buf: [256]u8 = undefined;
    const root_path = blk: {
        if (override_dir) |override| break :blk override;
        if (environ.get("GUP_CACHE_HOME")) |gup_cache| break :blk gup_cache;
        const joiner = joiner: switch (builtin.target.os.tag) {
            .windows => {
                if (environ.get("LOCALAPPDATA")) |local_app_data| break :joiner path.fmtJoin(&.{ local_app_data, root_prefix });
                return error.NoCacheDir;
            },
            else => {
                if (environ.get("XDG_CACHE_HOME")) |xdg_cache| break :joiner path.fmtJoin(&.{ xdg_cache, root_prefix });
                if (environ.get("HOME")) |home| break :joiner path.fmtJoin(&.{ home, ".cache", root_prefix });
                return error.NoCacheDir;
            },
        };
        break :blk try std.mem.print(&root_path_buf, "{f}", .{joiner});
    };

    const root_dir = std.Io.Dir.cwd().createDirPathOpen(io, root_path, .{ .open_options = .{ .follow_symlinks = true, .iterate = true } }) catch |err| {
        log.err("opening cache ({s}): {t}", .{ root_path, err });
        return error.CacheInit;
    };

    if (verbose)
        log.info("using cache dir {s}", .{root_path});

    return .{ .root = root_dir };
}

pub fn deinit(self: *Cache, io: Io) void {
    self.root.close(io);
    self.* = undefined;
}

pub fn command(self: Cache, io: Io, options: CacheCommand, verbose: bool, dry_run: bool) !void {
    switch (options.sub_command) {
        .list => try self.list(io, options.versions),
        .clean => try self.clean(io, options.versions, verbose, dry_run),
    }
}

pub fn packageIsValid(self: Cache, io: std.Io, spec: PackageSpec) !bool {
    var path_buf: [256]u8 = undefined;
    const version_dir_path = try versionDirName(&path_buf, spec.version);
    const version_dir = self.root.openDir(io, version_dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer version_dir.close(io);

    const package_file = version_dir.openFile(io, spec.slug, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer package_file.close(io);

    const hash_file = version_dir.openFile(io, hash_file_name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer hash_file.close(io);

    var package_digest: [Sha512.digest_length]u8 = undefined;
    var stream_buf: [1024 * 16]u8 = undefined;
    var package_reader = package_file.reader(io, &stream_buf);

    var hash_buf: [1024 * 16]u8 = undefined;
    var hashing = std.Io.Writer.Hashing(Sha512).init(&hash_buf);

    _ = try package_reader.interface.streamRemaining(&hashing.writer);
    try hashing.writer.flush();
    hashing.hasher.final(&package_digest);

    const target_checksum_id = try std.mem.print(&path_buf, "Godot_v{f}_{s}", .{
        std.fmt.alt(spec.version, .formatFlavor),
        spec.slug
    });
    log.debug("target_checksum_id {s}", .{target_checksum_id});
    var reader = hash_file.reader(io, &stream_buf);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;
        var iter = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const true_digest = iter.next() orelse continue;
        var id = iter.next() orelse continue;
        if (id.len > 0 and id[0] == '*') id = id[1..];

        if (!std.mem.eql(u8, id, target_checksum_id)) continue;

        const decoded_digest = hex.encode(&package_digest, Sha512.digest_length * 2);
        return std.ascii.eqlIgnoreCase(&decoded_digest, true_digest);
    }

    return false;
}

pub fn openPackageFile(self: Cache, io: std.Io, version: Version, sub_path: []const u8) !std.Io.File {
    var version_name_buf: [64]u8 = undefined;
    const version_name = try versionDirName(&version_name_buf, version);
    var path_buf: [256]u8 = undefined;
    const package_path = try std.mem.print(&path_buf, "{s}/{s}", .{ version_name, sub_path });
    return self.root.openFile(io, package_path, .{});
}

pub fn removePackageFile(self: Cache, io: std.Io, version: Version, sub_path: []const u8) !void {
    var version_name_buf: [64]u8 = undefined;
    const version_name = try versionDirName(&version_name_buf, version);
    var path_buf: [256]u8 = undefined;
    const package_path = try std.mem.print(&path_buf, "{s}/{s}", .{ version_name, sub_path });
    try self.root.deleteFile(io, package_path);
}

const Writer = struct {
    dir: Io.Dir,
    file: Io.File,
    final_name: []const u8,
    tmp_name_buf: [std.fs.max_name_bytes]u8,
    tmp_len: usize,
    closed: bool = false,

    pub fn tmpName(self: *const Writer) []const u8 {
        return self.tmp_name_buf[0..self.tmp_len];
    }

    pub fn commit(self: *Writer, io: Io) !void {
        self.file.close(io);
        self.dir.rename(self.tmpName(), self.dir, self.final_name, io) catch |err| {
            self.dir.deleteFile(io, self.tmpName()) catch {};
            self.dir.close(io);
            self.closed = true;
            return err;
        };
        self.dir.close(io);
        self.closed = true;
    }

    pub fn abort(self: *Writer, io: Io) void {
        if (self.closed) return;
        self.file.close(io);
        self.dir.deleteFile(io, self.tmpName()) catch {};
        self.dir.close(io);
        self.closed = true;
    }
};

pub fn fileWriter(self: Cache, io: Io, version: Version, final_name: []const u8) !Writer {
    var path_buf: [256]u8 = undefined;
    const version_path = try versionDirName(&path_buf, version);
    const version_dir = try self.root.createDirPathOpen(io, version_path, .{});
    errdefer version_dir.close(io);

    const tmp_name = try std.mem.print(&path_buf, "{s}.tmp", .{final_name});
    const tmp_file = try version_dir.createFile(io, tmp_name, .{ .truncate = true });

    var writer = Writer{
        .dir = version_dir,
        .file = tmp_file,
        .final_name = final_name,
        .tmp_name_buf = undefined,
        .tmp_len = tmp_name.len,
    };
    @memcpy(writer.tmp_name_buf[0..tmp_name.len], tmp_name);

    return writer;
}

const HumanSize = struct {
    count: u64,
    magnitude: enum {
        bytes,
        kilo,
        mega,
        giga,

        fn fromBytes(b: u64) @This() {
            return switch (b) {
                0...1023 => .bytes,
                1024...1048575 => .kilo,
                1048576...1073741823 => .mega,
                else => .giga,
            };
        }

        fn char(self: @This()) u8 {
            return switch (self) {
                .bytes => 'B',
                .kilo => 'K',
                .mega => 'M',
                .giga => 'G',
            };
        }
    },

    pub fn format(self: HumanSize, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{d}{c}", .{ self.count, self.magnitude.char() });
    }
};

fn readableSize(size: u64) HumanSize {
    var power: u64 = 1;
    while (size / (power * 1024) > 0) power *= 1024;
    return .{
        .count = size / power,
        .magnitude = .fromBytes(power),
    };
}

fn versionDirName(buf: []u8, v: Version) ![]const u8 {
    return std.mem.print(buf, "{f}", .{std.fmt.alt(v, .formatFlavor)});
}

fn list(self: Cache, io: Io, versions: ?[]Version) !void {
    var out_buf: [2048]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    const writer = &stdout.interface;

    try writer.print("gup cache:\n", .{});
    var root_total: u64 = 0;

    if (versions) |vs| {
        for (vs) |v| {
            var name_buf: [64]u8 = undefined;
            const name = try versionDirName(&name_buf, v);
            root_total += try self.listDir(io, writer, name);
        }
    } else {
        var iter = self.root.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .directory) {
                log.warn("stray file in cache root: {s}", .{entry.name});
                continue;
            }
            _ = Version.parse(entry.name) catch continue;
            root_total += try self.listDir(io, writer, entry.name);
        }
    }

    if (root_total > 0)
        try writer.print("total_size: {f}\n", .{readableSize(root_total)});
    try writer.flush();
}

fn listDir(self: Cache, io: Io, writer: *Io.Writer, dir_name: []const u8) !u64 {
    var dir = self.root.openDir(io, dir_name, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            try writer.print("  {s}/  0B (not cached)\n\n", .{dir_name});
            return 0;
        },
        else => return err,
    };
    defer dir.close(io);

    var dir_total: u64 = 0;
    var max_name_len: usize = 0;
    var count: usize = 0;
    var iter = dir.iterateAssumeFirstIteration();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        dir_total += stat.size;
        max_name_len = @max(max_name_len, entry.name.len);
        count += 1;
    }

    try writer.print("  {s}/", .{dir_name});
    _ = try writer.splatByte(' ', max_name_len -| dir_name.len + 1);
    try writer.print("  {f}\n", .{readableSize(dir_total)});

    var i: usize = 0;
    iter = dir.iterate();
    while (try iter.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        i += 1;
        try writer.print("  {s} {s}", .{ if (i < count) "├" else "└", entry.name });
        _ = try writer.splatByte(' ', max_name_len - entry.name.len);
        try writer.print("  {f}\n", .{readableSize(stat.size)});
    }

    try writer.writeByte('\n');

    return dir_total;
}

fn clean(self: Cache, io: Io, versions: ?[]Version, verbose: bool, dry_run: bool) !void {
    if (versions) |vs| {
        for (vs) |v| {
            var name_buf: [64]u8 = undefined;
            const name = try versionDirName(&name_buf, v);
            try self.cleanDir(io, name, verbose, dry_run);
        }
        return;
    }

    var it = self.root.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) {
            log.warn("stray file in cache root: {s}", .{entry.name});
            continue;
        }
        _ = Version.parse(entry.name) catch {
            log.warn("unrecognized version in cache: {s}/", .{entry.name});
            continue;
        };
        try self.cleanDir(io, entry.name, verbose, dry_run);
    }
}

fn cleanDir(self: Cache, io: Io, dir_name: []const u8, verbose: bool, dry_run: bool) !void {
    if (dry_run) {
        log.info("would remove: {s}/", .{dir_name});
        return;
    }
    if (verbose) log.info("removing {s}/", .{dir_name});
    self.root.deleteTree(io, dir_name) catch |err| {
        log.err("deleting {s}: {t}", .{ dir_name, err });
        return err;
    };
}
