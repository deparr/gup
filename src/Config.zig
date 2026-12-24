const std = @import("std");
const builtin = @import("builtin");
const download_urls = @import("download_urls");

const mem = std.mem;
const Allocator = mem.Allocator;

const log = std.log.scoped(.config);

const Config = @This();

pub const ParseError = error{
    InvalidVersion,
    InvalidPackageSpec,
    InvalidArg,
    MissingRequiredArg,
    MissingValue,
    MissingHomeVar,
    UnknownCommand,
    UnknownArg,
    NoCacheDir,
} || mem.Allocator.Error;

command: Command,
verbose: bool,
dry_run: bool,
cache_dir: []const u8,

pub fn parse(arena: Allocator, env: *std.process.Environ.Map, args: []const []const u8) ParseError!Config {
    var config = Config.initDefault();
    try config.applyEnv(arena, env);
    try config.parseCli(arena, env, args);
    try config.finalize(arena, env);
    return config;
}

fn initDefault() Config {
    return .{
        .command = .{ .help = Config.usage },
        .verbose = builtin.optimize == .debug,
        .dry_run = false,
        .cache_dir = "",
    };
}

fn applyEnv(self: *Config, arena: Allocator, env: *std.process.Environ.Map) !void {
    if (env.get("GUP_VERBOSE")) |verbose| {
        self.verbose = readBoolOption(verbose);
    }
    if (env.get("GUP_DRY_RUN")) |dry_run| {
        self.dry_run = readBoolOption(dry_run);
    }
    if (env.get("GUP_CACHE_DIR")) |cache_dir| {
        self.cache_dir = cache_dir;
    } else {
        const root_prefix = "gup";
        const path = std.fs.path;
        const joiner = blk: switch (builtin.os.tag) {
            .windows => {
                if (env.get("LOCALAPPDATA")) |local_app_data| break :blk path.fmtJoin(&.{ local_app_data, root_prefix });
                return error.NoCacheDir;
            },
            else => {
                if (env.get("XDG_CACHE_HOME")) |xdg_cache| break :blk path.fmtJoin(&.{ xdg_cache, root_prefix });
                if (env.get("HOME")) |home| break :blk path.fmtJoin(&.{ home, ".cache", root_prefix });
                return error.NoCacheDir;
            },
        };

        self.cache_dir = try std.fmt.allocPrint(arena, "{f}", .{joiner});
    }
}

fn parseCli(self: *Config, arena: Allocator, env: *std.process.Environ.Map, args: []const []const u8) !void {
    // check for --help separately to always get the right help message
    // and avoid invalid or missing arg errors
    for (args) |arg| {
        if (argKind(arg) == .positional) continue;
        const option = parseArg(arg).option;
        if (option.isKey("help", "h")) {
            self.command = .{ .help = commandHelp(args) };
            return;
        }
    }
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const parsed = parseArg(args[i]);
        switch (parsed) {
            .positional => |cmd| {
                const tag = std.meta.stringToEnum(Command.Tag, cmd) orelse {
                    log.err("Unknown command: {s}, try 'gup help'", .{cmd});
                    return error.UnknownCommand;
                };

                const command_args = args[i + 1 ..];
                self.command = switch (tag) {
                    .help => .{ .help = commandHelp(command_args) },
                    .install => .{ .install = try Install.parse(env, command_args, self) },
                    .fetch => .{ .fetch = try Fetch.parse(env, command_args, self) },
                    .cache => .{ .cache = try Cache.parse(arena, env, command_args, self) },
                };

                // assume sub command finishes parsing args
                break;
            },
            .option => |opt| {
                if (try self.applyOpt(opt, args, &i)) continue;
                unknownArgLog(opt.raw, "gup");
                return error.UnknownArg;
            },
        }
    }
}

fn finalize(self: *Config, arena: Allocator, env: *std.process.Environ.Map) !void {
    self.cache_dir = try expandHome(arena, env, self.cache_dir);
    if (self.cache_dir.len == 0) return error.NoCacheDir;

    switch (self.command) {
        .install => |*install| {
            install.dir = try expandHome(arena, env, install.dir);
            switch (install.install_source) {
                .local => |p| install.install_source = .{ .local = try expandHome(arena, env, p) },
                .remote => {},
            }
        },
        .cache, .fetch, .help => {},
    }
}

fn commandHelp(args: []const []const u8) []const u8 {
    for (args) |arg| {
        if (argKind(arg) != .positional) continue;
        if (strcmp(arg, "install")) return Install.usage;
        if (strcmp(arg, "fetch")) return Fetch.usage;
        if (strcmp(arg, "cache")) return Cache.usage;
    }
    return Config.usage;
}

fn applyOpt(self: *Config, opt: Opt, args: []const []const u8, i: *usize) !bool {
    if (opt.isKey("verbose", "V")) {
        self.verbose = opt.boolValue();
        return true;
    }
    if (opt.isKey("dry-run", "n")) {
        self.dry_run = opt.boolValue();
        return true;
    }
    if (opt.isKey("cache", "C")) {
        self.cache_dir = try opt.strValue(args, i);
        return true;
    }

    return false;
}

pub const usage = std.fmt.comptimePrint(
    \\Usage: gup [OPTIONS] COMMAND [COMMAND_OPTIONS]
    \\
    \\options:
    \\   --verbose,      -V  Be more verbose
    \\   --dry-run,      -n  Print actions that would be taken, but do not take them
    \\   --cache=[STR],  -C  Override the default package cache directory
    \\
    \\commands:
    \\  help     Print this menu and command options
    \\  install  Unpack a godot package onto this machine, fetching it if needed
    \\  fetch    Fetch a godot package and store it in the package cache
    \\  cache    Manage the gup package cache
    \\
    \\Use 'gup help [command]' to see command options
    \\
    \\build:{t}-{s}
    \\
, .{ builtin.optimize, @import("build_info").git });

pub const Command = union(Tag) {
    install: Install,
    fetch: Fetch,
    help: []const u8,
    cache: Cache,

    pub const Tag = enum {
        install,
        fetch,
        help,
        cache,
    };
};

pub const Install = struct {
    spec: PackageSpec,
    install_source: Location,
    dir: []const u8,
    link_name: []const u8,
    self_contained: bool,
    setup_links: bool,
    disallow_fetch: bool,
    force_fetch: bool,

    pub const Location = union(enum) {
        local: []const u8,
        remote: void,
    };

    fn parse(env: *std.process.Environ.Map, args: []const []const u8, global: *Config) !Install {
        var install = Install.initDefault();
        install.applyEnv(env);

        var seen_version = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            switch (parseArg(args[i])) {
                .positional => |arg| {
                    if (seen_version) {
                        log.warn("ignoring extra positional arg: {s}", .{arg});
                    } else {
                        seen_version = true;
                        install.spec.version = Version.parse(arg) catch |err| {
                            Version.logParseErr(err, arg);
                            return error.InvalidVersion;
                        };
                    }
                },
                .option => |opt| {
                    if (try global.applyOpt(opt, args, &i)) continue;
                    if (try install.spec.applyOpt(opt, args, &i)) continue;
                    if (try install.applyOpt(opt, args, &i)) continue;
                    unknownArgLog(opt.raw, "install");
                    return error.UnknownArg;
                },
            }
        }

        if (install.install_source == .remote and install.spec.version.equal(.empty)) {
            requiredArgLog("VERSION", "install");
            return error.MissingRequiredArg;
        }

        try install.spec.setSlug();
        return install;
    }

    fn initDefault() Install {
        return .{
            .spec = .default,
            .install_source = .{ .remote = {} },
            .dir = if (builtin.target.os.tag == .windows) "~/AppData/Local/Programs/gup" else "~/.local/bin",
            .link_name = "godot",
            .setup_links = true,
            .self_contained = false,
            .disallow_fetch = false,
            .force_fetch = false,
        };
    }

    fn applyEnv(self: *Install, env: *std.process.Environ.Map) void {
        self.spec.applyEnv(env);
        if (env.get("GUP_INSTALL_DIR")) |install_dir| {
            self.dir = install_dir;
        }
        if (env.get("GUP_LINK_NAME")) |link_name| {
            self.link_name = link_name;
        }
        if (env.get("GUP_SETUP_LINKS")) |setup_links| {
            self.setup_links = readBoolOption(setup_links);
        }
        if (env.get("GUP_SELF_CONTAINED")) |self_contained| {
            self.self_contained = readBoolOption(self_contained);
        }
        if (env.get("GUP_DISALLOW_FETCH")) |disallow_fetch| {
            self.disallow_fetch = readBoolOption(disallow_fetch);
        }
        if (env.get("GUP_FORCE_FETCH")) |force_fetch| {
            self.force_fetch = readBoolOption(force_fetch);
        }
    }

    fn applyOpt(self: *Install, opt: Opt, args: []const []const u8, i: *usize) !bool {
        if (opt.isKey("dir", "d")) {
            self.dir = try opt.strValue(args, i);
            return true;
        }
        if (opt.isKey("setup-links", "l")) {
            self.setup_links = opt.boolValue();
            return true;
        }
        if (opt.isKey("link-name", "o")) {
            self.link_name = try opt.strValue(args, i);
            return true;
        }
        if (opt.isKey("from-zip", "z")) {
            self.install_source = .{ .local = try opt.strValue(args, i) };
            return true;
        }
        if (opt.isKey("self-contained", "S")) {
            self.self_contained = opt.boolValue();
            return true;
        }
        if (opt.isKey("disallow-fetch", "D")) {
            self.disallow_fetch = opt.boolValue();
            return true;
        }
        if (opt.isKey("force-fetch", "f")) {
            self.force_fetch = opt.boolValue();
            return true;
        }

        return false;
    }

    pub const usage =
        \\Usage: gup install VERSION [OPTIONS]
        \\
        \\VERSION is a semantic version optionally followed by a tag:
        \\  4.7.1 OR 4.7.1-stable OR 4.8-dev3
        \\
        \\options:
        \\  --platform=[V],       -p  Specify a platform [windows, linux, macos, web, android, horizon, pico] (host)
        \\  --arch=[V],           -a  Specify an architecture [x64, x32, arm64, arm32, universal] (host)
        \\  --script=[V],         -s  Specify script support [gdscript*, dotnet]
        \\  --dir=[STR],          -d  Specify install location (win: %LOCALAPPDATA%/Programs/gup, else: ~/.local/bin)
        \\  --setup-links=[BOOL], -l  Create symlinks to installed binaries
        \\  --link-name=[STR],    -o  Base name for symlinks when using --setup-links
        \\  --from-zip=[STR],     -z  Unpack a zip at [STR] instead of using gup's cache
        \\  --self-contained,     -S  Install godot in self-contained mode
        \\  --disallow-fetch,     -D  Disallow fetching from remote if specified package is missing from the cache (false)
        \\  --force-fetch,        -f  Always attempt to fetch from remote, regardless of cache state
        \\
    ;
};

pub const Cache = struct {
    sub_command: SubCommand,
    versions: ?[]Version,

    fn parse(arena: std.mem.Allocator, env: *std.process.Environ.Map, args: []const []const u8, global: *Config) !Cache {
        var cache = Cache.initDefault();
        cache.applyEnv(env);

        var versions = std.ArrayList(Version).empty;
        var seen_sub_cmd = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            switch (parseArg(args[i])) {
                .positional => |arg| {
                    if (!seen_sub_cmd) {
                        cache.sub_command = std.meta.stringToEnum(SubCommand, arg) orelse {
                            log.err("Unknown sub-command {s} try 'gup help cache'", .{arg});
                            return error.UnknownCommand;
                        };
                        seen_sub_cmd = true;
                        continue;
                    }

                    const version = Version.parse(arg) catch |err| {
                        Version.logParseErr(err, arg);
                        return error.InvalidVersion;
                    };
                    try versions.append(arena, version);
                },
                .option => |opt| {
                    if (try global.applyOpt(opt, args, &i)) continue;
                    if (try cache.applyOpt(opt, args, &i)) continue;
                    unknownArgLog(opt.raw, "cache");
                    return error.UnknownArg;
                },
            }
        }

        if (versions.items.len > 0)
            cache.versions = try versions.toOwnedSlice(arena);

        return cache;
    }

    fn initDefault() Cache {
        return .{ .sub_command = .list, .versions = null };
    }

    fn applyEnv(self: *Cache, env: *std.process.Environ.Map) void {
        _ = self;
        _ = env;
    }

    fn applyOpt(self: *Cache, opt: Opt, args: []const []const u8, i: *usize) !bool {
        _ = self;
        _ = opt;
        _ = args;
        _ = i;
        return false;
    }

    pub const usage =
        \\Usage: gup cache [OPTIONS] [COMMAND] [VERSIONS]
        \\
        \\VERSIONS are semantic versions optionally followed by a tag:
        \\  4.7.1 OR 4.7.1-stable OR 4.8-dev3
        \\
        \\commands:
        \\  list*  Print cache tree and disk usage
        \\  clean  Remove cache tree
        \\
    ;

    pub const SubCommand = enum { list, clean };
};

pub const Fetch = struct {
    spec: PackageSpec,
    source_host: SourceHost,
    force: bool,

    fn parse(env: *std.process.Environ.Map, args: []const []const u8, global: *Config) !Fetch {
        var fetch = Fetch.initDefault();
        fetch.applyEnv(env);

        var seen_version = false;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            switch (parseArg(args[i])) {
                .positional => |arg| {
                    if (seen_version) {
                        log.warn("ignoring extra positional arg: {s}", .{arg});
                    } else {
                        seen_version = true;
                        fetch.spec.version = Version.parse(arg) catch |err| {
                            Version.logParseErr(err, arg);
                            return error.InvalidVersion;
                        };
                    }
                },
                .option => |opt| {
                    if (try global.applyOpt(opt, args, &i)) continue;
                    if (try fetch.spec.applyOpt(opt, args, &i)) continue;
                    if (try fetch.applyOpt(opt, args, &i)) continue;
                    unknownArgLog(opt.raw, "fetch");
                    return error.UnknownArg;
                },
            }
        }

        if (fetch.spec.version.equal(.empty)) {
            requiredArgLog("VERSION", "fetch");
            return error.MissingRequiredArg;
        }
        try fetch.spec.setSlug();

        return fetch;
    }

    fn initDefault() Fetch {
        return .{
            .spec = .default,
            .source_host = .github,
            .force = false,
        };
    }

    fn applyEnv(self: *Fetch, env: *std.process.Environ.Map) void {
        self.spec.applyEnv(env);
        if (env.get("GUP_SOURCE_HOST")) |sh_str| {
            if (enumFromEnv(SourceHost, "GUP_SOURCE_HOST", sh_str)) |sh| {
                self.source_host = sh;
            }
        }

        if (env.get("GUP_FORCE_FETCH")) |force| {
            self.force = readBoolOption(force);
        }
    }

    fn applyOpt(self: *Fetch, opt: Opt, args: []const []const u8, i: *usize) !bool {
        if (opt.isKey("force", "f")) {
            self.force = opt.boolValue();
            return true;
        }

        if (opt.isKey("source", "u")) {
            self.source_host = try opt.enumValue(SourceHost, args, i) orelse {
                log.err("cannot parse '{s}' as SourceHost", .{args[i.*]});
                return error.InvalidArg;
            };
            return true;
        }

        return false;
    }

    pub const usage =
        \\Usage: gup fetch VERSION [OPTIONS]
        \\
        \\VERSION is a semantic version optionally followed by a tag:
        \\  gup install 4.7.1 OR gup install 4.8-dev3
        \\
        \\options:
        \\  --platform=[V], -p  Specify a platform [windows, linux, macos, web, android, horizon, pico] (host)
        \\  --arch=[V],     -a  Specify an architecture [x64, x32, arm64, arm32, universal] (host)
        \\  --script=[V],   -s  Specify script support [gdscript*, dotnet]
        \\  --source=[V]    -u  Which source to download packages from [github*, godotorg]
        \\  --force,        -f  Always fetch and overwrite any cached packages
        \\
    ;
};

pub const PackageSpec = struct {
    version: Version,
    arch: Arch,
    platform: Platform,
    script: Script,
    slug: []const u8,

    const default: PackageSpec = .{
        .version = .empty,
        .arch = switch (builtin.target.cpu.arch) {
            .x86_64 => .x64,
            .x86 => .x32,
            .aarch64 => .arm64,
            .arm => .arm32,
            else => .x64,
        },
        .platform = switch (builtin.target.os.tag) {
            .windows => .windows,
            .linux => .linux,
            .macos => .macos,
            else => .windows,
        },
        .script = .gdscript,
        .slug = "",
    };

    fn applyEnv(self: *PackageSpec, env: *std.process.Environ.Map) void {
        if (env.get("GUP_VERSION")) |version_str| {
            if (Version.parse(version_str)) |version| {
                self.version = version;
            } else |err| {
                log.warn("GUP_VERSION={s} failed to parse: {t}", .{ version_str, err });
            }
        }
        if (env.get("GUP_ARCH")) |arch_str| {
            if (enumFromEnv(Arch, "GUP_ARCH", arch_str)) |arch| {
                self.arch = arch;
            }
        }
        if (env.get("GUP_PLATFORM")) |platform_str| {
            if (enumFromEnv(Platform, "GUP_PLATFORM", platform_str)) |platform| {
                self.platform = platform;
            }
        }
        if (env.get("GUP_SCRIPT")) |script_str| {
            if (enumFromEnv(Script, "GUP_SCRIPT", script_str)) |script| {
                self.script = script;
            }
        }
    }

    fn applyOpt(self: *PackageSpec, opt: Opt, args: []const []const u8, i: *usize) !bool {
        if (opt.isKey("platform", "p")) {
            self.platform = try opt.enumValue(Platform, args, i) orelse {
                log.err("cannot parse '{s}' as Platform", .{args[i.*]});
                return error.InvalidArg;
            };
            return true;
        }
        if (opt.isKey("arch", "a")) {
            self.arch = try opt.enumValue(Arch, args, i) orelse {
                log.err("cannot parse '{s}' as Arch", .{args[i.*]});
                return error.InvalidArg;
            };
            return true;
        }
        if (opt.isKey("script", "s")) {
            self.script = try opt.enumValue(Script, args, i) orelse {
                log.err("cannot parse '{s}' as Script", .{args[i.*]});
                return error.InvalidArg;
            };
            return true;
        }
        return false;
    }

    fn setSlug(self: *PackageSpec) !void {
        // these are so messy
        // there is next to no consistency between filenames
        // just hardcode them all, will be as brittle as trying to do it
        // more granularly
        const maybe_slug = switch (self.platform) {
            .pico => "android_editor_picoos.apk",
            .horizon => "android_editor_horizonos.apk",
            .android => "android_editor.apk",
            .web => "web_editor.zip",
            .windows => switch (self.script) {
                .dotnet => switch (self.arch) {
                    .x64 => "mono_win64.zip",
                    .x32 => "mono_win32.zip",
                    .arm64 => "mono_windows_arm64.zip",
                    .arm32, .universal => null,
                },
                .gdscript => switch (self.arch) {
                    .x64 => "win64.exe.zip",
                    .x32 => "win32.exe.zip",
                    .arm64 => "windows_arm64.exe.zip",
                    .arm32, .universal => null,
                },
            },
            .linux => switch (self.script) {
                .dotnet => switch (self.arch) {
                    .x64 => "mono_linux_x86_64.zip",
                    .x32 => "mono_linux_x86_32.zip",
                    .arm64 => "mono_linux_arm64.zip",
                    .arm32 => "mono_linux_arm32.zip",
                    .universal => null,
                },
                .gdscript => switch (self.arch) {
                    .x64 => "linux.x86_64.zip",
                    .x32 => "linux.x86_32.zip",
                    .arm64 => "linux.arm64.zip",
                    .arm32 => "linux.arm32.zip",
                    .universal => null,
                },
            },
            .macos => switch (self.script) {
                .gdscript => "macos.universal.zip",
                .dotnet => "mono_macos.universal.zip",
            },
        };

        if (maybe_slug == null) {
            log.err("unable to make slug from spec: {f}-{s}_{t}_{t}_{t}", .{
                self.version,
                self.version.flavor,
                self.script,
                self.platform,
                self.arch,
            });
            return error.InvalidPackageSpec;
        }

        self.slug = maybe_slug.?;
    }

    pub fn isStable(self: *const PackageSpec) bool {
        return std.mem.eql(u8, self.version.flavor, "stable");
    }
};

pub const Platform = enum {
    windows,
    linux,
    macos,
    web,
    android,
    horizon,
    pico,
};

pub const Arch = enum {
    x64,
    x32,
    arm64,
    arm32,
    universal,
};

pub const Script = enum {
    gdscript,
    dotnet,
};

pub const SourceHost = enum {
    github,
    godotorg,
};

pub const Version = struct {
    major: u32,
    minor: u32,
    patch: ?u32,
    flavor: []const u8,

    pub const empty: Version = .{ .major = 0, .minor = 0, .patch = 0, .flavor = "" };

    // todo string lifetimes, right now this parses from env and clis
    // so should be fine to just ignore them
    pub fn parse(str: []const u8) !Version {
        var flavor: []const u8 = "stable";
        var nums: []const u8 = str;
        if (std.mem.findScalar(u8, str, '-')) |dash| {
            flavor = str[dash + 1 ..];
            nums = str[0..dash];
        }
        if (flavor.len == 0) return error.MissingFlavor;
        for (flavor) |c| switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_' => {},
            else => return error.InvalidFlavor,
        };

        var it = std.mem.splitScalar(u8, nums, '.');
        const major = try parseNum(it.first()) orelse return error.MissingMajor;
        const minor = try parseNum(it.next()) orelse return error.MissingMinor;
        const patch = try parseNum(it.next());
        if (patch != null and it.peek() != null) return error.TrailingSegment;

        return .{
            .major = major,
            .minor = minor,
            .patch = patch,
            .flavor = flavor,
        };
    }

    const ParseError = error{
        MissingFlavor,
        MissingMajor,
        MissingMinor,
        TrailingSegment,
        InvalidNumber,
        InvalidFlavor,
    };

    fn logParseErr(err: Version.ParseError, str: []const u8) void {
        switch (err) {
            error.MissingFlavor => log.err("expected flavor after '-' in '{s}'", .{str}),
            error.MissingMajor => log.err("missing major version number in '{s}'", .{str}),
            error.MissingMinor => log.err("missing minor version number in '{s}'", .{str}),
            error.TrailingSegment => log.err("trailing number segments in '{s}'", .{str}),
            error.InvalidNumber => log.err("invalid number in '{s}'", .{str}),
            error.InvalidFlavor => log.err("flavor contains invalid characters in '{s}'", .{str}),
        }
    }

    pub fn format(self: Version, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d}", .{ self.major, self.minor });
        if (self.patch) |p| {
            try writer.print(".{d}", .{p});
        }
    }

    pub fn formatFlavor(self: Version, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}.{d}", .{ self.major, self.minor });
        if (self.patch) |p| {
            try writer.print(".{d}", .{p});
        }
        try writer.print("-{s}", .{self.flavor});
    }

    pub fn equal(self: Version, other: Version) bool {
        return self.major == other.major and
            self.minor == other.minor and
            self.patch == other.patch and
            strcmp(self.flavor, other.flavor);
    }

    fn parseNum(str: ?[]const u8) Version.ParseError!?u32 {
        if (str == null) return null;

        return std.fmt.parseInt(u32, str.?, 10) catch error.InvalidNumber;
    }
};

const Opt = struct {
    raw: []const u8,
    key: []const u8,
    value: ?[]const u8,

    fn boolValue(self: Opt) bool {
        return if (self.value) |v| readBoolOption(v) else true;
    }

    fn strValue(self: Opt, args: []const []const u8, i: *usize) ![]const u8 {
        if (self.value) |v| return v;
        i.* += 1;
        if (i.* >= args.len or argKind(args[i.*]) != .positional) return error.MissingValue;
        return args[i.*];
    }

    fn enumValue(self: Opt, Tag: type, args: []const []const u8, i: *usize) !?Tag {
        if (self.value) |v|
            return std.meta.stringToEnum(Tag, v);
        i.* += 1;
        if (i.* >= args.len or argKind(args[i.*]) != .positional) return error.MissingValue;
        return std.meta.stringToEnum(Tag, args[i.*]);
    }

    fn isKey(self: Opt, long: []const u8, short: []const u8) bool {
        return strcmp(self.key, long) or strcmp(self.key, short);
    }
};

const Arg = union(enum) {
    positional: []const u8,
    option: Opt,
};

fn parseArg(arg: []const u8) Arg {
    return switch (argKind(arg)) {
        .positional => .{ .positional = arg },
        .short => .{ .option = splitKeyValue(arg, arg[1..]) },
        .long => .{ .option = splitKeyValue(arg, arg[2..]) },
    };
}

fn argKind(arg: []const u8) enum { short, long, positional } {
    if (mem.startsWith(u8, arg, "--")) return .long;
    if (mem.startsWith(u8, arg, "-")) return .short;
    return .positional;
}

fn splitKeyValue(raw: []const u8, maybe_pair: []const u8) Opt {
    const eq = mem.findScalar(u8, maybe_pair, '=') orelse
        return .{ .raw = raw, .key = maybe_pair, .value = null };
    return .{ .raw = raw, .key = maybe_pair[0..eq], .value = maybe_pair[eq + 1 ..] };
}

fn enumFromEnv(Tag: type, env_key: []const u8, env_value: []const u8) ?Tag {
    if (std.meta.stringToEnum(Tag, env_value)) |value| {
        return value;
    }
    log.warn("{s} exists but does not contain a valid value ({s}), falling back to default", .{ env_key, env_value });
    return null;
}

fn readBoolOption(value: []const u8) bool {
    return strcmp(value, "1") or
        std.ascii.eqlIgnoreCase(value, "yes") or
        std.ascii.eqlIgnoreCase(value, "true");
}

fn expandHome(arena: std.mem.Allocator, environ: *std.process.Environ.Map, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path) or path.len < 1 or path[0] != '~') {
        return path;
    }

    const home = switch (builtin.target.os.tag) {
        .windows => environ.get("USERPROFILE"),
        else => environ.get("HOME"),
    } orelse return error.MissingHomeVar;

    return std.fs.path.join(arena, &.{ home, path[1..] });
}

fn strcmp(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b);
}

fn requiredArgLog(arg: []const u8, command: []const u8) void {
    log.err("missing required arg {s}, try 'gup help {s}'", .{ arg, command });
}

fn unknownArgLog(arg: []const u8, command: []const u8) void {
    log.err("unknown {s} arg: {s}", .{ command, arg });
}
