const std = @import("std");
const builtin = @import("builtin");
const Config = @import("Config.zig");
const hex = @import("hex.zig");

const Cache = @This();

const Io = std.Io;
const Allocator = std.mem.Allocator;
const PackageSpec = Config.PackageSpec;
const Version = Config.Version;
const CacheCommand = Config.Command.Cache;
const path = std.fs.path;
const assert = std.debug.assert;
const Sha512 = std.crypto.hash.sha2.Sha512;

const log = std.log.scoped(.cache);

pub const hash_file_name = "sha512-sums.txt";

root: Io.Dir,

pub fn init(io: std.Io, environ: *std.process.Environ.Map, override_dir: ?[]const u8, verbose: bool) !Cache {
    const root_prefix = "gup";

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
        var buf: [256]u8 = undefined;
        break :blk try std.mem.print(&buf, "{f}", .{joiner});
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

pub fn command(self: Cache, io: Io, gpa: Allocator, options: CacheCommand, verbose: bool, dry_run: bool) !void {
    switch (options.sub_command) {
        .list => try self.list(io, gpa, options.versions, verbose),
        .clean => try self.clean(io, gpa, options.versions, verbose, dry_run),
    }
}

pub fn packageIsValid(self: Cache, io: std.Io, spec: PackageSpec) !bool {
    var path_buf: [256]u8 = undefined;
    const version_dir_path = try std.mem.print(&path_buf, "{f}-{s}", .{ spec.version, spec.version.flavor });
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

    var reader = hash_file.reader(io, &stream_buf);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
        var iter = std.mem.tokenizeScalar(u8, trimmed, ' ');
        const true_digest = iter.next() orelse return false;
        const id = iter.next() orelse return false;

        if (std.mem.find(u8, id, spec.slug) == null) continue;

        const decoded_digest = hex.encode(&package_digest, Sha512.digest_length * 2);
        return std.ascii.eqlIgnoreCase(&decoded_digest, true_digest);
    }

    return false;
}

pub fn openPackageFile(self: Cache, io: std.Io, version: Version, sub_path: []const u8) !std.Io.File {
    var path_buf: [256]u8 = undefined;
    const package_path = try std.mem.print(&path_buf, "{f}-{s}/{s}", .{ version, version.flavor, sub_path });
    return self.root.openFile(io, package_path, .{});
}

const Writer = struct {
    dir: Io.Dir,
    file: Io.File,
    final_name: []const u8,
    tmp_name_buf: [std.fs.max_name_bytes]u8,
    tmp_len: usize,

    pub fn tmpName(self: *const Writer) []const u8 {
        return self.tmp_name_buf[0..self.tmp_len];
    }

    pub fn commit(self: *Writer, io: Io) !void {
        self.file.close(io);
        defer self.dir.close(io);
        try self.dir.rename(self.tmpName(), self.dir, self.final_name, io);
    }

    pub fn abort(self: *Writer, io: Io) void {
        self.file.close(io);
        self.dir.deleteFile(io, self.tmpName()) catch {};
        self.dir.close(io);
    }
};

pub fn fileWriter(self: Cache, io: Io, version: Version, final_name: []const u8) !Writer {
    var path_buf: [256]u8 = undefined;
    const version_path = try std.mem.print(&path_buf, "{f}-{s}", .{ version, version.flavor });
    const version_dir = try self.root.createDirPathOpen(io, version_path, .{});

    const tmp_name = try std.mem.print(&path_buf, "{s}.tmp", .{ final_name });
    const tmp_file = try version_dir.createFile(io, tmp_name, .{ .truncate = true });

    var writer = Writer{
        .dir = version_dir,
        .file = tmp_file,
        .final_name = final_name,
        .tmp_name_buf = undefined,
        .tmp_len = tmp_name.len
    };
    @memcpy(writer.tmp_name_buf[0..tmp_name.len], tmp_name);

    return writer;
}

const CacheFileInfo = struct {
    path: []const u8,
    size: u64,
};

const CacheDirInfo = struct {
    path: []const u8,
    files: std.ArrayList(CacheFileInfo),

    fn deinit(self: *CacheDirInfo, gpa: Allocator) void {
        gpa.free(self.path);
        for (self.files.items) |f| gpa.free(f.path);
        self.files.deinit(gpa);
    }
};

const HumanSize = struct {
    count: usize,
    magnitude: enum {
        bytes,
        kilo,
        mega,
        giga,

        fn fromBytes(b: usize) @This() {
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

fn readableSize(size: usize) HumanSize {
    var power: usize = 1;
    while (size / (power * 1024) > 0) power *= 1024;
    return .{
        .count = size / power,
        .magnitude = .fromBytes(power),
    };
}

fn list(self: Cache, io: Io, gpa: Allocator, versions: ?[]Version, verbose: bool) !void {
    const max_depth = 10;
    _ = verbose;

    var root_path_buf: [256]u8 = undefined;
    // todo docs advise against Dir.realPath()
    const root_path_len = try self.root.realPath(io, &root_path_buf);

    var iter = try self.root.walkSelectively(gpa);
    defer iter.deinit();

    var root_info = try std.ArrayList(CacheDirInfo).initCapacity(gpa, 10);
    defer {
        for (root_info.items) |*d| d.deinit(gpa);
        root_info.deinit(gpa);
    }

    var version_str_buf: [64]u8 = undefined;
    while (try iter.next(io)) |entry| {
        if (entry.depth() > max_depth) {
            log.warn("cache list max depth reached", .{});
            break;
        }

        switch (entry.kind) {
            .directory => {
                // todo man I hate this
                if (versions) |vs| {
                    for (vs) |v| {
                        const version_str = try std.mem.print(&version_str_buf, "{f}", .{std.fmt.alt(v, .formatFlavor)});
                        if (std.mem.eql(u8, version_str, entry.path)) {
                            try iter.enter(io, entry);
                            try root_info.append(gpa, .{
                                .path = try gpa.dupe(u8, entry.path),
                                .files = .empty,
                            });
                        }
                    }
                } else {
                    try iter.enter(io, entry);
                    try root_info.append(gpa, .{
                        .path = try gpa.dupe(u8, entry.path),
                        .files = .empty,
                    });
                }
            },
            .file => {
                const dir = path.dirname(entry.path) orelse ".";
                var dir_info = for (root_info.items) |*dir_info| {
                    if (std.mem.eql(u8, dir_info.path, dir)) break dir_info;
                } else {
                    log.warn("missing dir info '{s}' for file '{s}'", .{ dir, entry.path });
                    continue;
                };
                const stat = try entry.dir.statFile(io, entry.basename, .{});
                try dir_info.files.append(gpa, .{
                    .path = try gpa.dupe(u8, entry.basename),
                    .size = stat.size,
                });
            },
            else => {},
        }
    }

    var out_buf: [2048]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    var writer = &stdout.interface;

    try writer.print("gup cache '{s}':\n", .{root_path_buf[0..root_path_len]});
    var root_total_size: u64 = 0;
    for (root_info.items) |dir_info| {
        var dir_total_size: u64 = 0;
        var biggest_file_name_len: usize = 0;
        for (dir_info.files.items) |item| {
            dir_total_size += item.size;
            biggest_file_name_len = @max(item.path.len, biggest_file_name_len);
        }

        try writer.print("  {s}/", .{dir_info.path});
        _ = try writer.splatByte(' ', biggest_file_name_len -| dir_info.path.len + 1);
        try writer.print("  {f}\n", .{readableSize(dir_total_size)});

        for (dir_info.files.items, 0..) |item, i| {
            if (i < dir_info.files.items.len - 1)
                try writer.print("  ├ {s}", .{item.path})
            else
                try writer.print("  └ {s}", .{item.path});
            _ = try writer.splatByte(' ', biggest_file_name_len - item.path.len);
            try writer.print("  {f}\n", .{readableSize(item.size)});
        }

        try writer.writeByte('\n');
        root_total_size += dir_total_size;
    }
    try writer.print("total_size: {f}\n", .{readableSize(root_total_size)});
    try writer.flush();
}

fn clean(self: Cache, io: Io, gpa: Allocator, versions: ?[]Version, verbose: bool, dry_run: bool) !void {
    _ = gpa;

    var root_path_buf: [256]u8 = undefined;
    // todo docs advise against Dir.realPath()
    const root_path_len = try self.root.realPath(io, &root_path_buf);
    const root_path = root_path_buf[0..root_path_len];

    if (versions) |vs| {
        if (dry_run) {
            for (vs) |v| log.info("would attempt to recursively delete directory: {s}/{f}", .{ root_path, std.fmt.alt(v, .formatFlavor) });
        } else {
            var version_str_buf: [64]u8 = undefined;
            for (vs) |v| {
                const version_str = try std.mem.print(&version_str_buf, "{f}", .{std.fmt.alt(v, .formatFlavor)});
                if (verbose)
                    log.info("deleting {s}/{f}/* ...", .{ root_path, std.fmt.alt(v, .formatFlavor) });
                // todo should this try?
                try self.root.deleteTree(io, version_str);
            }
        }
        return;
    }

    if (dry_run) {
        log.info("would attempt to recursively delete directory: {s}", .{root_path});
        return;
    }

    var iter = self.root.iterate();
    while (try iter.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (verbose)
                    log.info("deleting {s}/{s}/* ...", .{ root_path, entry.name });
                try self.root.deleteTree(io, entry.name);
            },
            else => log.warn("skipping non directory from cache clean: {s}", .{entry.name}),
        }
    }
}
