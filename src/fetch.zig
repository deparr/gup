const std = @import("std");
const download_urls = @import("download_urls");
const Config = @import("Config.zig");
const progress = @import("progress.zig");
const Cache = @import("Cache.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const PackageSpec = Config.PackageSpec;
const SourceHost = Config.SourceHost;
const Version = Config.Version;
const FetchOptions = Config.Fetch;

const log = std.log.scoped(.fetch);

pub fn fetchPackageOptions(io: Io, gpa: Allocator, cache: Cache, options: FetchOptions, verbose: bool, dry_run: bool) !void {
    if (!options.force and try cache.packageIsValid(io, options.spec)) {
        if (verbose)
            log.debug("cache hit on {s}", .{options.spec.slug});
        if (dry_run)
            log.info("package is in cache, would not attempt to fetch", .{});
        return;
    }

    if (dry_run) {
        var uri_buf: [1024]u8 = undefined;
        const uri_str = try makeUri(&uri_buf, options.spec, options.source_host);
        log.info("would attempt to fetch from remote: {s}", .{uri_str});
        return;
    }

    try fetchPackage(io, gpa, cache, options.spec, options.source_host, options.force);
}

pub fn fetchPackage(io: Io, gpa: Allocator, cache: Cache, spec: PackageSpec, source: ?SourceHost, was_forced: bool) !void {
    var uri_buf: [1024]u8 = undefined;
    const uri = if (source) |sh|
        try makeUri(&uri_buf, spec, sh)
    else
        try makeGithubUri(&uri_buf, spec); // we should always have a source here

    const pretty_print = Io.File.stdout().isTty(io) catch false;

    var pending = try cache.fileWriter(io, spec.version, spec.slug);
    errdefer pending.abort(io);

    var io_buf: [2048]u8 = undefined;
    var writer = pending.file.writer(io, &io_buf);
    try fetchRemote(io, gpa, uri, &writer.interface, pretty_print);
    try pending.commit(io);

    if (was_forced) {
        try fetchPackageSums(io, gpa, cache, spec.version, pretty_print);
    } else {
        if (cache.openPackageFile(io, spec.version, Cache.hash_file_name)) |f| {
            f.close(io);
        } else |err| switch (err) {
            error.FileNotFound => {
                try fetchPackageSums(io, gpa, cache, spec.version, pretty_print);
            },
            else => {
                log.err("unable to open {f} checksum file: {t}", .{ spec.version, err });
                return err;
            },
        }
    }

    if (!try cache.packageIsValid(io, spec)) {
        log.err(
            "failed to validate fetched package: {f}; if this persists, retry with --force-fetch",
            .{std.fmt.alt(spec.version, .formatFlavor)},
        );
        try cache.removePackageFile(io, spec.version, spec.slug);
        return error.ChecksumMismatch;
    }
}

fn fetchPackageSums(io: Io, gpa: Allocator, cache: Cache, version: Version, pretty_print: bool) !void {
    var pending = try cache.fileWriter(io, version, Cache.hash_file_name);
    errdefer pending.abort(io);
    var iobuf: [2048]u8 = undefined;
    var writer = pending.file.writer(io, &iobuf);
    var uri_buf: [1024]u8 = undefined;
    const uri = try hashFileUri(&uri_buf, version);
    try fetchRemote(io, gpa, uri, &writer.interface, pretty_print);
    try pending.commit(io);
}

fn fetchRemote(io: Io, gpa: Allocator, uri: []const u8, writer: *std.Io.Writer, display_progress: bool) !void {
    log.info("fetching remote: {s}", .{uri});

    var client = std.http.Client{ .io = io, .allocator = gpa };
    defer client.deinit();

    var req = try client.request(.GET, try std.Uri.parse(uri), .{ .keep_alive = false });
    defer req.deinit();
    try req.sendBodiless();

    var head_buf: [8192]u8 = undefined;
    var res = try req.receiveHead(&head_buf);
    if (res.head.status != .ok) {
        log.err("http error: {t} {?s}", .{ res.head.status, res.head.status.phrase() });
        return error.FetchError;
    }

    log.debug("remote file has len: {?d}", .{res.head.content_length});

    var disp_buf: [64]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &disp_buf);
    var disp_writer = &stdout.interface;
    var spinner = progress.Spinner.init(io);

    if (display_progress) disp_writer.writeAll("\x1b[?25l") catch {}; // hide cursor;
    defer if (display_progress) {
        // clear line, show cursor
        disp_writer.writeAll("\x1b[2K\r\x1b[?25h") catch {};
        disp_writer.flush() catch {};
    };

    var body_buf: [1024 * 16]u8 = undefined;
    var body_reader = res.reader(&body_buf);
    var written: usize = 0;
    const megabyte = 1024 * 1024;
    const total = (res.head.content_length orelse 0) / megabyte;
    while (true) {
        const chunk = body_reader.stream(writer, .unlimited) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        written += chunk;
        if (display_progress) {
            disp_writer.print(
                "\x1b[2K\r {s} downloading ... {d}MB / {d}MB",
                .{ spinner.next(io), written / megabyte, total },
            ) catch {};
            disp_writer.flush() catch {};
        }
    }
    try writer.flush();
}

pub fn makeUri(buf: []u8, spec: PackageSpec, source: SourceHost) ![]const u8 {
    return switch (source) {
        .github => makeGithubUri(buf, spec),
        .godotorg => makeGodotOrgUri(buf, spec),
    };
}

pub fn hashFileUri(buf: []u8, version: Version) ![]const u8 {
    return std.mem.print(
        buf,
        "{s}/{f}-{s}/SHA512-SUMS.txt",
        .{ download_urls.github, version, version.flavor },
    );
}

pub fn makeGithubUri(buf: []u8, spec: PackageSpec) ![]const u8 {
    return std.mem.print(
        buf,
        "{[url]s}/{[version]f}-{[flavor]s}/Godot_v{[version]f}-{[flavor]s}_{[slug]s}",
        .{ .url = download_urls.github, .version = spec.version, .flavor = spec.version.flavor, .slug = spec.slug },
    );
}

pub fn makeGodotOrgUri(buf: []u8, spec: PackageSpec) ![]const u8 {
    return std.mem.print(
        buf,
        "{s}?version={f}&flavor={s}&slug={s}&platform={s}",
        .{ download_urls.godotorg, spec.version, spec.version.flavor, spec.slug, platformQuery(spec) },
    );
}

pub fn platformQuery(spec: PackageSpec) []const u8 {
    return switch (spec.platform) {
        .android => "android.apk",
        .pico => "android.picoos",
        .horizon => "android.horizonos",
        .web => "web",
        .windows => switch (spec.arch) {
            .x64 => "windows.64",
            .x32 => "windows.32",
            .arm64 => "windows.arm64",
            .arm32, .universal => unreachable,
        },
        .linux => switch (spec.arch) {
            .x64 => "linux.64",
            .x32 => "linux.32",
            .arm64 => "linux.arm64",
            .arm32 => "linux.arm32",
            .universal => unreachable,
        },
        .macos => "macos.universal",
    };
}

