const std = @import("std");
const builtin = @import("builtin");
const Cache = @import("Cache.zig");
const fetch = @import("fetch.zig");
const Config = @import("Config.zig");

const Io = std.Io;
const mem = std.mem;
const path = std.fs.path;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.install);
const InstallOptions = Config.Install;

pub fn installPackage(io: Io, gpa: Allocator, cache: Cache, options: InstallOptions, verbose: bool, dry_run: bool) !void {
    if (dry_run) {
        switch (options.install_source) {
            .local => |local_path| log.info("would attempt to extract from local file: {s}", .{local_path}),
            .remote => {
                var buf: [256]u8 = undefined;
                log.info("would attempt to fetch from remote: {s}", .{try fetch.makeGithubUri(&buf, options.spec)});
            },
        }
        log.info("would attempt to extract to: {s}", .{options.dir});
        return;
    }

    const spec = options.spec;

    const cwd = std.Io.Dir.cwd();
    var buf: [4096]u8 = undefined;
    var zip_file = blk: switch (options.install_source) {
        .local => |local_path| {
            log.info("unpacking local zip: {s}", .{local_path});
            break :blk try cwd.openFile(io, local_path, .{});
        },
        .remote => {
            if (!options.force_fetch and try cache.packageIsValid(io, spec)) {
                if (verbose) log.debug("cache hit on {s}", .{spec.slug});
                break :blk try cache.openPackageFile(io, spec.version, spec.slug);
            }

            if (options.disallow_fetch) {
                log.err("need to fetch v{f}-{s}, but fetching was disallowed", .{ spec.version, spec.version.flavor });
                return error.FetchDisallowed;
            }

            try fetch.fetchPackage(io, gpa, cache, spec, .github, options.force_fetch);

            break :blk try cache.openPackageFile(io, spec.version, spec.slug);
        },
    };

    errdefer zip_file.close(io);
    var zip_reader = zip_file.reader(io, &buf);
    try zip_reader.seekTo(0);

    const dest_dir = try std.Io.Dir.cwd().createDirPathOpen(io, options.dir, .{});
    errdefer dest_dir.close(io);

    log.info("extracting to {s}", .{options.dir});

    var extracted = std.ArrayList([]const u8).empty;
    defer {
        for (extracted.items) |p| gpa.free(p);
        extracted.deinit(gpa);
    }
    {
        var filename_buf: [512]u8 = undefined;
        var iter = try std.zip.Iterator.init(&zip_reader);
        while (try iter.next()) |entry| {
            const name = try entry.getFilename(&zip_reader, &filename_buf, .{});
            if (!isValidEntryName(name)) {
                log.err("aborting extract, potenially unsafe zip entry: {f}", .{std.ascii.hexEscape(name, .lower)});
                return error.InvalidZipEntry;
            }
        }
    }
    {
        var filename_buf: [512]u8 = undefined;
        var iter = try std.zip.Iterator.init(&zip_reader);
        while (try iter.next()) |entry| {
            entry.extract(&zip_reader, .{}, &filename_buf, dest_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    const name = filename_buf[0..entry.filename_len];
                    if (verbose) log.info("{s} already exists, skipping", .{name});
                    if (name.len > 0 and name[name.len - 1] != '/')
                        try extracted.append(gpa, try gpa.dupe(u8, name));
                    continue;
                },
                else => {
                    log.err("while extracting: {t}", .{err});
                    continue;
                },
            };
            const name = filename_buf[0..entry.filename_len];
            if (verbose) log.info("extracted {s}", .{name});
            if (name.len > 0 and name[name.len - 1] != '/')
                try extracted.append(gpa, try gpa.dupe(u8, name));
        }
    }

    var linked: usize = 0;
    for (extracted.items) |name| {
        if (!isMainBinary(name, options.spec.platform)) continue;
        if (verbose) log.info("found main bin: {s}", .{name});
        makeExecutable(io, dest_dir, name, options.spec.platform) catch |err| {
            log.warn("unable to set executable permissions on '{s}': {t}", .{ name, err });
        };
        if (options.setup_links) {
            const made_link = linkBinary(io, dest_dir, name, options.link_name) catch |err| blk: {
                log.err("unable to create symlink for {s}: {t}", .{ name, err });
                break :blk false;
            };
            linked += @intFromBool(made_link);
        }
    }

    if (options.setup_links) {
        switch (spec.platform) {
            .android,
            .web,
            .pico,
            .horizon,
            => log.warn("setup-links was given but this platform has nothing to link", .{}),
            .linux,
            .macos,
            .windows,
            => if (linked == 0)
                log.warn("no binaries were symlinked", .{})
            else
                log.info("symlinked {d} binaries as {s}*", .{ linked, options.link_name }),
        }
    }

    if (options.self_contained) {
        if (dest_dir.createFile(io, "_sc_", .{})) |sc| {
            sc.close(io);
            log.info("installed in self-contained mode, remove '_sc_' from install dir to revert", .{});
        } else |err| switch (err) {
            error.PathAlreadyExists => {},
            else => log.err("unable to create self contained marker: {t}", .{err}),
        }
    }

    zip_file.close(io);
    dest_dir.close(io);
}

fn isValidEntryName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '/') return false;

    const trimmed = if (name[name.len - 1] == '/') name[0 .. name.len - 1] else name;
    if (trimmed.len == 0) return false;

    var it = mem.splitScalar(u8, trimmed, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (strcmp(seg, ".") or strcmp(seg, "..")) return false;
        for (seg) |c| switch (c) {
            0...0x1f, 0x7f, '\\', ':' => return false,
            else => {},
        };
    }
    return true;
}

fn isMainBinary(name: []const u8, platform: Config.Platform) bool {
    if (name.len == 0) return false;
    const last = name[name.len - 1];
    if (last == '/' or last == '\\') return false;

    const base = path.basename(name);
    const ext = path.extension(base);

    return switch (platform) {
        .windows => strcmp(ext, ".exe") and mem.startsWith(u8, base, "Godot"),
        .linux => mem.startsWith(u8, base, "Godot") and
            (strcmp(ext, ".x86_64") or
                strcmp(ext, ".x86_32") or
                strcmp(ext, ".arm64") or
                strcmp(ext, ".arm32")),
        .macos => strcmp(base, "Godot") and
            mem.find(u8, name, "Contents/MacOS/") != null,
        .android, .web, .horizon, .pico => false,
    };
}

fn strcmp(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

fn makeExecutable(io: Io, dir: Io.Dir, name: []const u8, platform: Config.Platform) !void {
    // only linux and macos binaries need to set permissions
    switch (platform) {
        .linux, .macos => {},
        .windows, .android, .pico, .horizon, .web => return,
    }

    // host windows never needs to set permissions
    if (builtin.target.os.tag == .windows) return;

    try dir.setFilePermissions(io, name, .fromMode(0o755), .{});
}

fn linkBinary(io: Io, dir: Io.Dir, name: []const u8, link_name: []const u8) !bool {
    if (!strcmp(link_name, path.basename(link_name))) {
        log.err("link-name must not be a path", .{});
        return false;
    }
    const is_console = mem.find(u8, path.basename(name), "console") != null;
    const suffix = if (is_console) "_console" else "";
    const ext = if (builtin.target.os.tag == .windows) ".exe" else "";
    const basename = if (builtin.target.os.tag == .windows) blk: {
        if (std.ascii.eqlIgnoreCase(path.extension(link_name), ".exe"))
            break :blk link_name[0 .. link_name.len - 4];
        break :blk link_name;
    } else link_name;

    if (basename.len == 0) {
        log.err("link-name must not be empty", .{});
        return false;
    }

    var symlink_name_buf: [std.fs.max_name_bytes]u8 = undefined;
    const symlink_name = try mem.print(&symlink_name_buf, "{s}{s}{s}", .{ basename, suffix, ext });

    if (dir.statFile(io, symlink_name, .{ .follow_symlinks = false })) |stat| {
        if (stat.kind != .sym_link) {
            log.warn("won't remove non-symlink '{s}' to link to '{s}'", .{ symlink_name, name });
            return false;
        }

        // windows fails on dir.symLink if name already exists
        dir.deleteFile(io, symlink_name) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            log.warn("did not link, unable to stat previous symlink: {t}", .{err});
            return err;
        },
    }

    try dir.symLink(io, name, symlink_name, .{});
    return true;
}
