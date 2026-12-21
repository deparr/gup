const std = @import("std");
const builtin = @import("builtin");
const download_urls = @import("download_urls");

const Config = @import("Config.zig");
const Cache = @import("Cache.zig");
const fetch = @import("fetch.zig");
const installer = @import("installer.zig");
const progress = @import("progress.zig");

const log = std.log.default;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const environ = init.environ_map;
    if (builtin.target.os.tag == .windows) {
        var handle = std.os.windows.CONSOLE.USER_IO.SET_CP(.Output, 65001);
        const status = try handle.operate(io, null);
        if (status != .SUCCESS) {
            log.warn("unable to enable unicode code page, unicode might display incorrectly", .{});
        }
    }

    const args = try init.minimal.args.toSlice(arena);
    const config = Config.parse(arena, environ, args[1..]) catch |err| {
        switch (err) {
            error.NoCacheDir => {
                log.err(
                    "unable to resolve a cache dir. Either pass --cache-dir, or ensure one of these is set to a valid path: GUP_CACHE_DIR, XDG_CACHE_HOME (unix), HOME (unix), or LOCALAPPDATA (windows)",
                    .{},
                );
            },
            error.UnknownArg, error.UnknownCommand, error.InvalidArg => {
                log.info("try 'gup help [COMMAND]' for more info", .{});
            },
            else => log.err("{t}", .{err}),
        }
        std.process.exit(1);
    };

    if (config.command == .help) {
        try std.Io.File.stdout().writeStreamingAll(io, config.command.help);
        return;
    }

    var cache = try Cache.init(io, config.cache_dir, config.verbose);
    defer cache.deinit(io);
    switch (config.command) {
        .install => |install_options| {
            try installer.installPackage(io, gpa, cache, install_options, config.verbose, config.dry_run);
        },
        .fetch => |fetch_options| {
            try fetch.fetchPackageOptions(io, gpa, cache, fetch_options, config.verbose, config.dry_run);
        },
        .cache => |cache_options| {
            try cache.command(io, cache_options, config.verbose, config.dry_run);
        },
        .help => unreachable,
    }
}
