const std = @import("std");
const builtin = @import("builtin");
const zigniter = @import("zigniter");

const win_console = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn SetConsoleOutputCP(wCodePageID: u32) callconv(.winapi) i32;
} else struct {};

const Command = enum {
    prepare,
    launch,
    java,
    auth,
    install,
    instance,
    versions,
    loaders,
    mrpack,
    curseforge,
    mod,
    rpc,
};

const AuthSubcommand = enum {
    ms,
    yggdrasil,
    refresh,
    list,
    delete,
};

const InstanceSubcommand = enum { create, list, launch, info, delete };
const CurseForgeSubcommand = enum { search, import };
const MrpackSubcommand = enum { import };
const ModSubcommand = enum { search, versions, install, list, remove };

const CliOptions = struct {
    cmd: Command = .prepare,
    auth_sub: ?AuthSubcommand = null,
    instance_sub: ?InstanceSubcommand = null,
    instance_name: ?[]const u8 = null,
    saw_name_flag: bool = false,
    mrpack_sub: ?MrpackSubcommand = null,
    mrpack_path: ?[]const u8 = null,
    curseforge_sub: ?CurseForgeSubcommand = null,
    curseforge_arg: ?[]const u8 = null,
    mod_sub: ?ModSubcommand = null,
    mod_arg1: ?[]const u8 = null,
    mod_arg2: ?[]const u8 = null,
    mod_type: ?zigniter.modrinth.ProjectType = null,
    mod_game_version: ?[]const u8 = null,
    mod_version_id: ?[]const u8 = null,
    mod_limit: u32 = 20,
    with_optional: bool = false,
    no_optional: bool = false,
    overwrite: bool = false,
    loader_kind: ?zigniter.modloaders.Kind = null,
    loader_version: ?[]const u8 = null,
    jvm_args: std.ArrayList([]const u8) = .empty,
    game_args: std.ArrayList([]const u8) = .empty,
    window_width: ?u32 = null,
    window_height: ?u32 = null,
    saw_ram: bool = false,
    auth_server_url: ?[]const u8 = null,
    client_id: ?[]const u8 = null,
    password: ?[]const u8 = null,
    password_stdin: bool = false,
    save_account: []const u8 = "default",
    account_name: ?[]const u8 = null,
    access_token: ?[]const u8 = null,
    custom_auth_url: ?[]const u8 = null,
    version: []const u8 = "latest",
    saw_version: bool = false,
    username: []const u8 = "Player",
    saw_username: bool = false,
    uuid: ?[]const u8 = null,
    root_dir: []const u8 = ".zigniter-data",
    instance_dir: ?[]const u8 = null,
    ram_mb: u32 = 4096,
    java_path: ?[]const u8 = null,
    offline: bool = false,
    help: bool = false,
};

const CliParseError = error{
    MissingFlagValue,
    InvalidRamValue,
    UnknownFlag,
    UnexpectedArgument,
    OfflineNotSupportedForPrepare,
    OfflineNotSupportedForAuth,
    ConflictingPasswordFlags,
    InvalidAuthSubcommand,
    MissingAuthArguments,
    InvalidModloader,
    InvalidInstanceSubcommand,
    InvalidMrpackSubcommand,
    InvalidCurseForgeSubcommand,
    InvalidModSubcommand,
    InvalidProjectType,
    InvalidLimitValue,
    InvalidWindowSize,
    OutOfMemory,
};

fn parseArgs(a: std.mem.Allocator, args: []const []const u8) CliParseError!CliOptions {
    var opts: CliOptions = .{};
    errdefer opts.jvm_args.deinit(a);
    errdefer opts.game_args.deinit(a);
    var saw_cmd = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.help = true;
            return opts;
        } else if (std.mem.eql(u8, arg, "--offline")) {
            opts.offline = true;
        } else if (std.mem.eql(u8, arg, "--username")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.username = args[i];
            opts.saw_username = true;
        } else if (std.mem.eql(u8, arg, "--password")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.password = args[i];
        } else if (std.mem.eql(u8, arg, "--password-stdin")) {
            opts.password_stdin = true;
        } else if (std.mem.eql(u8, arg, "--client-id")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.client_id = args[i];
        } else if (std.mem.eql(u8, arg, "--save")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.save_account = args[i];
        } else if (std.mem.eql(u8, arg, "--account")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.account_name = args[i];
        } else if (std.mem.eql(u8, arg, "--access-token")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.access_token = args[i];
        } else if (std.mem.eql(u8, arg, "--auth-url")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.custom_auth_url = args[i];
        } else if (std.mem.eql(u8, arg, "--uuid")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.uuid = args[i];
        } else if (std.mem.eql(u8, arg, "--root")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.root_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--instance")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.instance_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--name")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.instance_name = args[i];
            opts.saw_name_flag = true;
        } else if (std.mem.eql(u8, arg, "--no-optional")) {
            opts.no_optional = true;
        } else if (std.mem.eql(u8, arg, "--overwrite")) {
            opts.overwrite = true;
        } else if (std.mem.eql(u8, arg, "--with-optional")) {
            opts.with_optional = true;
        } else if (std.mem.eql(u8, arg, "--game")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.mod_game_version = args[i];
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.mod_version_id = args[i];
        } else if (std.mem.eql(u8, arg, "--type")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.mod_type = std.meta.stringToEnum(zigniter.modrinth.ProjectType, args[i]) orelse return error.InvalidProjectType;
        } else if (std.mem.eql(u8, arg, "--limit")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.mod_limit = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidLimitValue;
            if (opts.mod_limit == 0 or opts.mod_limit > 100) return error.InvalidLimitValue;
        } else if (std.mem.eql(u8, arg, "--ram")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.ram_mb = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidRamValue;
            if (opts.ram_mb == 0) return error.InvalidRamValue;
            opts.saw_ram = true;
        } else if (std.mem.eql(u8, arg, "--loader")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.loader_version = args[i];
        } else if (std.mem.eql(u8, arg, "--modloader")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.loader_kind = std.meta.stringToEnum(zigniter.modloaders.Kind, args[i]) orelse return error.InvalidModloader;
        } else if (std.mem.eql(u8, arg, "--jvm-arg") or std.mem.eql(u8, arg, "--game-arg")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            const list = if (std.mem.eql(u8, arg, "--jvm-arg")) &opts.jvm_args else &opts.game_args;
            try list.append(a, args[i]);
        } else if (std.mem.eql(u8, arg, "--width") or std.mem.eql(u8, arg, "--height")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            const dimension = std.fmt.parseInt(u32, args[i], 10) catch return error.InvalidWindowSize;
            if (dimension == 0) return error.InvalidWindowSize;
            if (std.mem.eql(u8, arg, "--width")) opts.window_width = dimension else opts.window_height = dimension;
        } else if (std.mem.eql(u8, arg, "--java")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.java_path = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            if (!saw_cmd and std.mem.eql(u8, arg, "launch")) {
                opts.cmd = .launch;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "prepare")) {
                opts.cmd = .prepare;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "java")) {
                opts.cmd = .java;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "auth")) {
                opts.cmd = .auth;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "install")) {
                opts.cmd = .install;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "instance")) {
                opts.cmd = .instance;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "versions")) {
                opts.cmd = .versions;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "loaders")) {
                opts.cmd = .loaders;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "mrpack")) {
                opts.cmd = .mrpack;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "curseforge")) {
                opts.cmd = .curseforge;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "mod")) {
                opts.cmd = .mod;
                saw_cmd = true;
            } else if (!saw_cmd and std.mem.eql(u8, arg, "rpc")) {
                opts.cmd = .rpc;
                saw_cmd = true;
            } else if (opts.cmd == .mrpack and opts.mrpack_sub == null) {
                opts.mrpack_sub = std.meta.stringToEnum(MrpackSubcommand, arg) orelse return error.InvalidMrpackSubcommand;
            } else if (opts.cmd == .mrpack and opts.mrpack_path == null) {
                opts.mrpack_path = arg;
            } else if (opts.cmd == .curseforge and opts.curseforge_sub == null) {
                opts.curseforge_sub = std.meta.stringToEnum(CurseForgeSubcommand, arg) orelse return error.InvalidCurseForgeSubcommand;
            } else if (opts.cmd == .curseforge and opts.curseforge_arg == null) {
                opts.curseforge_arg = arg;
            } else if (opts.cmd == .mod and opts.mod_sub == null) {
                opts.mod_sub = std.meta.stringToEnum(ModSubcommand, arg) orelse return error.InvalidModSubcommand;
            } else if (opts.cmd == .mod and opts.mod_arg1 == null) {
                opts.mod_arg1 = arg;
            } else if (opts.cmd == .mod and opts.mod_arg2 == null) {
                opts.mod_arg2 = arg;
            } else if ((opts.cmd == .install or opts.cmd == .loaders) and opts.loader_kind == null) {
                opts.loader_kind = std.meta.stringToEnum(zigniter.modloaders.Kind, arg) orelse return error.InvalidModloader;
            } else if (opts.cmd == .instance and opts.instance_sub == null) {
                opts.instance_sub = std.meta.stringToEnum(InstanceSubcommand, arg) orelse return error.InvalidInstanceSubcommand;
            } else if (opts.cmd == .instance and opts.instance_sub != .list and opts.instance_name == null) {
                opts.instance_name = arg;
            } else if (opts.cmd == .auth and opts.auth_sub == null) {
                if (std.mem.eql(u8, arg, "ms")) {
                    opts.auth_sub = .ms;
                } else if (std.mem.eql(u8, arg, "yggdrasil")) {
                    opts.auth_sub = .yggdrasil;
                } else if (std.mem.eql(u8, arg, "refresh")) {
                    opts.auth_sub = .refresh;
                } else if (std.mem.eql(u8, arg, "list")) {
                    opts.auth_sub = .list;
                } else if (std.mem.eql(u8, arg, "delete")) {
                    opts.auth_sub = .delete;
                } else {
                    return error.InvalidAuthSubcommand;
                }
            } else if (opts.cmd == .auth and opts.auth_sub == .yggdrasil and opts.auth_server_url == null) {
                opts.auth_server_url = arg;
            } else if (opts.cmd == .auth and (opts.auth_sub == .delete or opts.auth_sub == .refresh) and opts.account_name == null) {
                opts.account_name = arg;
            } else if (opts.cmd != .auth and !opts.saw_version) {
                opts.version = arg;
                opts.saw_version = true;
            } else {
                return error.UnexpectedArgument;
            }
        }
    }

    if (opts.cmd == .prepare and opts.offline) {
        return error.OfflineNotSupportedForPrepare;
    }
    if (opts.cmd == .auth) {
        if (opts.offline) return error.OfflineNotSupportedForAuth;
        const sub = opts.auth_sub orelse return error.InvalidAuthSubcommand;
        if (sub == .yggdrasil) {
            if (opts.password != null and opts.password_stdin) {
                return error.ConflictingPasswordFlags;
            }
            if (opts.password) |pw| {
                if (pw.len == 0) return error.MissingAuthArguments;
            }
            if (opts.auth_server_url == null or !opts.saw_username or (opts.password == null and !opts.password_stdin)) {
                return error.MissingAuthArguments;
            }
        } else if (sub == .delete and opts.account_name == null) {
            return error.MissingAuthArguments;
        }
    }

    if ((opts.cmd == .java or opts.cmd == .versions or opts.cmd == .rpc) and opts.offline) {
        return error.UnexpectedArgument;
    }
    if (opts.cmd == .rpc and opts.saw_version) {
        return error.UnexpectedArgument;
    }
    if ((opts.cmd == .install or opts.cmd == .loaders) and (opts.loader_kind == null or !opts.saw_version or opts.offline)) {
        return error.UnexpectedArgument;
    }
    if (opts.cmd == .versions and opts.saw_version) {
        if (!std.mem.eql(u8, opts.version, "release") and
            !std.mem.eql(u8, opts.version, "snapshot") and
            !std.mem.eql(u8, opts.version, "all"))
        {
            return error.UnexpectedArgument;
        }
    }
    if (opts.cmd == .instance) {
        const sub = opts.instance_sub orelse return error.InvalidInstanceSubcommand;
        if (sub != .launch and opts.offline) return error.UnexpectedArgument;
        if ((sub == .list or sub == .info or sub == .delete) and opts.saw_version) return error.UnexpectedArgument;
        if (sub != .list and opts.instance_name == null) return error.UnexpectedArgument;
        if (sub == .create and opts.loader_kind != null and !opts.saw_version) return error.UnexpectedArgument;
    }
    if (opts.cmd == .mrpack) {
        if (opts.offline or opts.saw_version) return error.UnexpectedArgument;
        if (opts.mrpack_sub == null or opts.mrpack_path == null) return error.UnexpectedArgument;
    } else if (opts.cmd == .curseforge) {
        const sub = opts.curseforge_sub orelse return error.InvalidCurseForgeSubcommand;
        if (opts.offline or opts.saw_version or opts.mod_version_id != null or opts.with_optional)
            return error.UnexpectedArgument;
        switch (sub) {
            .search => {
                if (opts.no_optional or opts.overwrite or opts.saw_name_flag or opts.saw_ram or opts.account_name != null)
                    return error.UnexpectedArgument;
            },
            .import => {
                if (opts.curseforge_arg == null or opts.mod_type != null or opts.mod_game_version != null or
                    opts.loader_kind != null or opts.mod_limit != 20) return error.UnexpectedArgument;
            },
        }
    } else if (opts.no_optional or opts.overwrite or opts.saw_name_flag) {
        return error.UnexpectedArgument;
    }
    if (opts.cmd == .mod) {
        if (opts.offline or opts.saw_version) return error.UnexpectedArgument;
        const sub = opts.mod_sub orelse return error.InvalidModSubcommand;
        switch (sub) {
            .search => if (opts.mod_arg2 != null) return error.UnexpectedArgument,
            .versions, .list => if (opts.mod_arg1 == null or opts.mod_arg2 != null) return error.UnexpectedArgument,
            .install, .remove => if (opts.mod_arg1 == null or opts.mod_arg2 == null) return error.UnexpectedArgument,
        }
    } else if (opts.cmd != .curseforge and (opts.mod_type != null or opts.mod_game_version != null or opts.mod_version_id != null or opts.with_optional or opts.mod_limit != 20)) {
        return error.UnexpectedArgument;
    }
    if (opts.loader_version != null) {
        const allow_loader = opts.cmd == .install or (opts.cmd == .instance and opts.instance_sub == .create and opts.loader_kind != null);
        if (!allow_loader) return error.UnexpectedArgument;
    }
    if (opts.window_width != null or opts.window_height != null) {
        const allow_window = opts.cmd == .launch or
            (opts.cmd == .instance and (opts.instance_sub == .create or opts.instance_sub == .launch));
        if (!allow_window) return error.UnexpectedArgument;
    }
    if ((opts.window_width == null) != (opts.window_height == null)) {
        if (opts.cmd != .instance or opts.instance_sub != .launch) return error.InvalidWindowSize;
    }
    return opts;
}

const EventState = struct {
    game_exit_code: i32 = 0,
};

fn utf8SafePrefixLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var i = max_bytes;
    while (i > 0 and (text[i] & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

fn onEvent(event: zigniter.Event, userdata: ?*anyopaque) void {
    const state: ?*EventState = if (userdata) |ud| @ptrCast(@alignCast(ud)) else null;
    switch (event.type) {
        .stage => std.debug.print("\n[STAGE] {s}\n", .{event.text}),
        .progress => {
            if (event.total == 0 or event.total == 100 or event.current == event.total or event.current % 25 == 0) {
                var pad_buf: [44]u8 = @splat(' ');
                const max_len = utf8SafePrefixLen(event.text, pad_buf.len);
                @memcpy(pad_buf[0..max_len], event.text[0..max_len]);
                std.debug.print("\r[PROGRESS] {d}/{d} ({s})", .{ event.current, event.total, &pad_buf });
                if (event.total > 0 and event.current == event.total) {
                    std.debug.print("\n", .{});
                }
            }
        },
        .game_log => std.debug.print("[GAME] {s}\n", .{event.text}),
        .exit => {
            if (state) |s| s.game_exit_code = event.code;
            std.debug.print("[EXIT] Game exited with code={d}\n", .{event.code});
        },
        .err => std.debug.print("[ERROR {d}] {s}\n", .{ event.code, event.text }),
        .auth_code => {},
        .crash_report => {
            var stack_buf: [8192]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&stack_buf);
            const CrashView = struct {
                category: []const u8,
                summary: []const u8,
                suggestion: []const u8,
                crash_report_path: ?[]const u8 = null,
                evidence: ?[]const u8 = null,
            };
            if (std.json.parseFromSlice(CrashView, fba.allocator(), event.text, .{ .ignore_unknown_fields = true })) |parsed| {
                const v = parsed.value;
                std.debug.print("\n[CRASH] Category: {s}\n[CRASH] Summary: {s}\n[CRASH] Suggestion: {s}\n", .{
                    v.category,
                    v.summary,
                    v.suggestion,
                });
                if (v.evidence) |ev| std.debug.print("[CRASH] Evidence: {s}\n", .{ev});
                if (v.crash_report_path) |rp| std.debug.print("[CRASH] Report: {s}\n", .{rp});
            } else |_| {
                std.debug.print("\n[CRASH] {s}\n", .{event.text});
            }
        },
    }
}

fn onDeviceCode(info: zigniter.auth.DeviceCodeInfo, _: ?*anyopaque) void {
    std.debug.print(
        "\n=== Microsoft Sign-In ===\nOpen: {s}\nCode: {s}\n(Expires in {d}s)\n=========================\n",
        .{ info.verification_uri, info.user_code, info.expires_in },
    );
}

fn printUsage() void {
    std.debug.print(
        \\Usage: zigniter [command] [arguments] [options]
        \\
        \\Commands:
        \\  prepare [version]                 Prepare game files and Java (default command)
        \\  launch [version]                  Prepare and launch Minecraft
        \\  versions [release|snapshot|all]   List Minecraft versions from Mojang manifest
        \\  loaders <loader> <game-version>   List available mod loader versions
        \\  install <loader> <game-version>    Install a mod loader and print the version ID
        \\  instance create <name> [version]   Save a named instance
        \\  instance list                     List instance names and version IDs
        \\  instance info <name>              Print an instance profile JSON
        \\  instance delete <name>            Delete a named instance
        \\  instance launch <name> [version]   Launch a named instance with optional overrides
        \\  curseforge search [query]         Search CurseForge (CURSEFORGE_API_KEY)
        \\  curseforge import <file.zip>      Import a CurseForge modpack into an instance
        \\  mrpack import <file.mrpack>       Import a Modrinth modpack into an instance
        \\  mod search [query]                Search Modrinth projects
        \\  mod versions <project>            List compatible Modrinth project versions
        \\  mod install <instance> <project>  Install a Modrinth mod/pack item with dependencies
        \\  mod list <instance>               List tracked Modrinth content in an instance
        \\  mod remove <instance> <target>    Remove a tracked Modrinth item by ID or filename
        \\  rpc                               Run JSON-RPC 2.0 server over stdin/stdout
        \\  java [major]                      Check for compatible system Java (default: 25)
        \\  auth ms                           Sign in with a Microsoft device code
        \\  auth yggdrasil <url>              Sign in with a Yggdrasil provider
        \\  auth refresh                      Refresh a saved account
        \\  auth list                         List saved account names
        \\  auth delete <name>                Delete a saved account
        \\
        \\Version and instance options:
        \\  --root <dir>                      Shared cache directory (default: .zigniter-data)
        \\  --instance <dir>                  Game directory for a direct launch
        \\  --modloader <loader>              Install a loader when creating an instance
        \\  --loader <version>                Pin the loader version
        \\  --ram <MB>                        Maximum JVM heap (default: 4096 MB)
        \\  --java <path>                     Path to the Java executable
        \\  --width <pixels> --height <pixels>  Set the game window size
        \\  --jvm-arg <argument>              Add a JVM argument (repeatable)
        \\  --game-arg <argument>             Add a game argument (repeatable)
        \\  --offline                         Launch with cached files and credentials
        \\  --name <name>                     Override instance name for modpack import
        \\  --no-optional                     Skip optional files during modpack import
        \\  --overwrite                       Allow import into an existing instance
        \\  --game <version>                  Filter Modrinth query or override game version
        \\  --version <id>                    Pin Modrinth version ID on mod install
        \\  --type <mod|resourcepack|shader|modpack>  Catalog project type
        \\  --limit <1..100>                  Max search results (default: 20)
        \\  --with-optional                   Also install optional Modrinth dependencies
        \\
        \\Account options:
        \\  --username <name>                 Player or Yggdrasil login name (default: Player)
        \\  --password <password>             Password for auth yggdrasil
        \\  --password-stdin                  Read the Yggdrasil password from standard input
        \\  --client-id <id>                  Override the Microsoft OAuth client ID
        \\  --save <name>                     Name under which to save the account (default: default)
        \\  --account <name>                  Use a saved account
        \\  --access-token <token>            Override the access token for launch
        \\  --auth-url <url>                  Use a Yggdrasil URL with authlib-injector
        \\  --uuid <uuid>                     Override the generated offline player UUID
        \\
        \\Loaders: fabric, quilt, forge, neoforge
        \\Use -h or --help to show this message.
        \\
    , .{});
}

fn printAuthError(err: anyerror) void {
    const msg = switch (err) {
        error.MinecraftNotOwned => "This Microsoft account does not own Minecraft: Java Edition.",
        error.MinecraftProfileMissing => "Minecraft profile not found (launch the game once or create a profile on minecraft.net).",
        error.XboxAccountMissing => "This Microsoft account has no Xbox profile. Sign in at xbox.com first.",
        error.XboxLiveUnavailable => "Xbox Live is unavailable in your region.",
        error.XboxAdultVerificationRequired => "Adult verification is required on this Xbox account.",
        error.XboxChildAccountRestricted => "This child account must be added to a Microsoft Family.",
        error.AuthDeclined => "Sign-in was declined by the user.",
        error.AuthExpired => "Device code or token expired. Please try again.",
        error.InvalidAppRegistration => "Microsoft OAuth client_id is not approved for Minecraft authentication.",
        error.UnsafeAuthUrl => "Unsafe authentication server URL (HTTPS is required except for localhost/127.0.0.1).",
        error.NoProfileSelected => "No Minecraft profile is available on this Yggdrasil account.",
        error.InvalidAuthResponse => "Received an unexpected or malformed response from the authentication server.",
        error.FileNotFound => "Saved account file not found.",
        else => @errorName(err),
    };
    std.debug.print("\n[ERROR] Authentication failed: {s}\n", .{msg});
}

pub fn main(init: std.process.Init) !u8 {
    if (builtin.os.tag == .windows) {
        _ = win_console.SetConsoleOutputCP(65001);
    }

    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    const opts = parseArgs(init.arena.allocator(), args) catch |err| {
        std.debug.print("[ERROR] Invalid CLI arguments: {s}\n\n", .{@errorName(err)});
        printUsage();
        return 1;
    };

    if (opts.help) {
        printUsage();
        return 0;
    }

    if (opts.cmd == .java) {
        const major = if (opts.saw_version)
            std.fmt.parseInt(u32, opts.version, 10) catch {
                std.debug.print("[ERROR] Invalid Java major version: '{s}'\n", .{opts.version});
                return 1;
            }
        else
            25;

        if (zigniter.java.findSystemJava(gpa, io, init.environ_map, major)) |path| {
            defer gpa.free(path);
            std.debug.print("[JAVA] Found system Java {d}: {s}\n", .{ major, path });
            return 0;
        } else {
            std.debug.print(
                "[JAVA] System Java {d} not found (will auto-download via Mojang/Adoptium on prepare)\n",
                .{major},
            );
            return 1;
        }
    }

    var state: EventState = .{};
    const engine = try zigniter.Engine.init(gpa, .{
        .root_dir = opts.root_dir,
        .on_event = onEvent,
        .userdata = &state,
        .environ_map = init.environ_map,
    });
    defer engine.deinit();

    if (opts.cmd == .rpc) {
        zigniter.rpc.serveStdio(engine) catch |err| {
            std.debug.print("\n[ERROR] rpc failed: {s}\n", .{@errorName(err)});
            return 1;
        };
        return 0;
    }

    if (opts.cmd == .curseforge) {
        return runCurseForge(engine, opts) catch |err| {
            std.debug.print("\n[ERROR] curseforge failed: {s}\n", .{@errorName(err)});
            return 1;
        };
    }

    if (opts.cmd == .versions or opts.cmd == .loaders or opts.cmd == .install or opts.cmd == .instance or opts.cmd == .mrpack or opts.cmd == .mod) {
        runProfileCommand(engine, opts) catch |err| {
            std.debug.print("\n[ERROR] {s} failed: {s}\n", .{ @tagName(opts.cmd), @errorName(err) });
            return 1;
        };
        return if (state.game_exit_code == 0) 0 else 1;
    }

    if (opts.cmd == .auth) {
        const sub = opts.auth_sub.?;
        switch (sub) {
            .ms => {
                var acc = engine.loginMicrosoft(.{
                    .client_id = opts.client_id,
                    .on_device_code = onDeviceCode,
                }) catch |err| {
                    printAuthError(err);
                    return 1;
                };
                defer acc.deinit(gpa);

                engine.saveAccount(opts.save_account, acc) catch |err| {
                    std.debug.print("\n[ERROR] Failed to save account '{s}': {s}\n", .{ opts.save_account, @errorName(err) });
                    return 1;
                };
                std.debug.print("\n[AUTH] Saved Microsoft account '{s}': {s} ({s})\n", .{
                    opts.save_account,
                    acc.username,
                    acc.uuid,
                });
            },
            .yggdrasil => {
                var stdin_pw_buf: [4096]u8 = undefined;
                defer std.crypto.secureZero(u8, &stdin_pw_buf);

                const effective_password = opts.password orelse blk: {
                    var read_buf: [1024]u8 = undefined;
                    var fr = std.Io.File.stdin().reader(io, &read_buf);
                    var total_len: usize = 0;
                    while (total_len < stdin_pw_buf.len) {
                        const n = try fr.interface.readSliceShort(stdin_pw_buf[total_len..]);
                        if (n == 0) break;
                        total_len += n;
                    }
                    const trimmed = std.mem.trimEnd(u8, stdin_pw_buf[0..total_len], "\r\n");
                    if (trimmed.len == 0) {
                        std.debug.print("\n[ERROR] Empty password read from standard input.\n", .{});
                        return 1;
                    }
                    break :blk trimmed;
                };

                var acc = engine.authenticateYggdrasil(
                    opts.auth_server_url.?,
                    opts.username,
                    effective_password,
                ) catch |err| {
                    printAuthError(err);
                    return 1;
                };
                defer acc.deinit(gpa);

                engine.saveAccount(opts.save_account, acc) catch |err| {
                    std.debug.print("\n[ERROR] Failed to save account '{s}': {s}\n", .{ opts.save_account, @errorName(err) });
                    return 1;
                };
                std.debug.print("\n[AUTH] Saved Yggdrasil account '{s}': {s} ({s})\n", .{
                    opts.save_account,
                    acc.username,
                    acc.uuid,
                });
            },
            .refresh => {
                const name = opts.account_name orelse opts.save_account;
                var acc = engine.loadAccount(name) catch |err| {
                    printAuthError(err);
                    return 1;
                };
                defer acc.deinit(gpa);

                const updated = engine.refreshAccount(&acc) catch |err| {
                    printAuthError(err);
                    return 1;
                };
                if (updated) {
                    engine.saveAccount(name, acc) catch |err| {
                        std.debug.print("\n[ERROR] Failed to save account '{s}': {s}\n", .{ name, @errorName(err) });
                        return 1;
                    };
                    std.debug.print("\n[AUTH] Refreshed account '{s}': {s} ({s})\n", .{
                        name,
                        acc.username,
                        acc.uuid,
                    });
                } else {
                    std.debug.print("\n[AUTH] Account '{s}' is still valid: {s} ({s})\n", .{
                        name,
                        acc.username,
                        acc.uuid,
                    });
                }
            },
            .list => {
                const names = engine.listAccounts() catch |err| {
                    std.debug.print("\n[ERROR] Failed to list accounts: {s}\n", .{@errorName(err)});
                    return 1;
                };
                defer {
                    for (names) |n| gpa.free(n);
                    gpa.free(names);
                }
                var buffer: [4096]u8 = undefined;
                var stdout = std.Io.File.stdout().writer(io, &buffer);
                for (names) |n| try stdout.interface.print("{s}\n", .{n});
                try stdout.interface.flush();
            },
            .delete => {
                const name = opts.account_name.?;
                engine.deleteAccount(name) catch |err| {
                    std.debug.print("\n[ERROR] Failed to delete account '{s}': {s}\n", .{ name, @errorName(err) });
                    return 1;
                };
                std.debug.print("[AUTH] Deleted account '{s}'\n", .{name});
            },
        }
        return 0;
    }

    var loaded_acc: ?zigniter.Account = null;
    defer if (loaded_acc) |*a| a.deinit(gpa);

    if (opts.cmd == .launch) {
        if (opts.account_name) |acc_name| {
            loaded_acc = engine.loadAccount(acc_name) catch |err| {
                std.debug.print("\n[ERROR] Failed to load account '{s}': {s}\n", .{ acc_name, @errorName(err) });
                return 1;
            };
        }
    }

    engine.resetCancel();
    if (opts.cmd == .prepare or !opts.offline) {
        engine.prepareVersionLocked(opts.version) catch |err| {
            std.debug.print("\n[ERROR] Failed to prepare version '{s}': {s}\n", .{ opts.version, @errorName(err) });
            return 1;
        };
    }

    if (opts.cmd == .launch) {
        if (loaded_acc) |*acc| {
            if (!opts.offline) {
                if (engine.refreshAccount(acc)) |updated| {
                    if (updated) {
                        engine.saveAccount(opts.account_name.?, acc.*) catch {};
                    }
                } else |err| {
                    std.debug.print(
                        "\n[WARN] Failed to refresh account '{s}' ({s}); launching with cached token.\n",
                        .{ opts.account_name.?, @errorName(err) },
                    );
                }
            }
        }

        const effective_user = if (opts.saw_username)
            opts.username
        else if (loaded_acc) |a|
            a.username
        else
            opts.username;
        const gen_uuid = if (opts.uuid == null and loaded_acc == null)
            try zigniter.mojang.offlineUuid(gpa, effective_user)
        else
            null;
        defer if (gen_uuid) |u| gpa.free(u);

        const effective_uuid = opts.uuid orelse if (loaded_acc) |a| a.uuid else gen_uuid.?;
        const effective_token = opts.access_token orelse if (loaded_acc) |a| a.access_token else null;
        const effective_auth_url = opts.custom_auth_url orelse if (loaded_acc) |a| a.custom_auth_url else null;

        const inst_dir = opts.instance_dir orelse blk: {
            break :blk try std.fmt.allocPrint(gpa, "{s}/instances/default", .{opts.root_dir});
        };
        defer if (opts.instance_dir == null) gpa.free(inst_dir);

        engine.launchPrepared(.{
            .instance_dir = inst_dir,
            .version_id = opts.version,
            .username = effective_user,
            .uuid = effective_uuid,
            .access_token = effective_token,
            .custom_auth_url = effective_auth_url,
            .ram_mb = opts.ram_mb,
            .java_path = opts.java_path,
            .jvm_args = opts.jvm_args.items,
            .game_args = opts.game_args.items,
            .window_width = opts.window_width,
            .window_height = opts.window_height,
            .offline = opts.offline,
            .environ_map = init.environ_map,
        }) catch |err| switch (err) {
            error.JavaNotFound => {
                std.debug.print("\n[ERROR] Java executable not found. Install Java or pass --java <path>\n", .{});
                return 1;
            },
            error.VersionNotPrepared => {
                std.debug.print("\n[ERROR] Version '{s}' is not prepared locally. Run without --offline first.\n", .{opts.version});
                return 1;
            },
            error.AuthlibInjectorFailed => {
                std.debug.print("\n[ERROR] authlib-injector is unavailable (run without --offline once to cache it).\n", .{});
                return 1;
            },
            else => {
                std.debug.print("\n[ERROR] Launch failed: {s}\n", .{@errorName(err)});
                return 1;
            },
        };

        if (state.game_exit_code != 0) {
            return 1;
        }
    }

    try std.Io.File.stdout().writeStreamingAll(io, "\nZigniter finished successfully!\n");
    return 0;
}

fn runCurseForge(engine: *zigniter.Engine, opts: CliOptions) !u8 {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(engine.io(), &buffer);
    const writer = &stdout.interface;
    switch (opts.curseforge_sub.?) {
        .search => {
            const project_type = std.meta.stringToEnum(zigniter.curseforge.ProjectType, @tagName(opts.mod_type orelse .mod)) orelse
                return error.InvalidProjectType;
            const result = try engine.searchCurseForge(.{
                .query = opts.curseforge_arg orelse "",
                .project_type = project_type,
                .game_version = opts.mod_game_version,
                .loader = opts.loader_kind,
                .limit = opts.mod_limit,
            });
            defer result.deinit();
            for (result.response.data) |project| {
                try writer.print("{s}\t{d}\t{d}\t{s}\n", .{ project.slug, project.id, project.downloadCount, project.name });
            }
        },
        .import => {
            const result = try engine.importCurseForge(.{
                .archive_path = opts.curseforge_arg.?,
                .instance_name = opts.instance_name,
                .include_optional = !opts.no_optional,
                .ram_mb = if (opts.saw_ram) opts.ram_mb else null,
                .account_name = opts.account_name,
                .overwrite = opts.overwrite,
            });
            defer result.deinit();
            switch (result.response.status) {
                .imported => try writer.print("{s}\t{s}\n", .{ result.response.instance_name, result.response.version_id.? }),
                .manual_download_required => {
                    try writer.writeAll("Download the listed CurseForge files and run the import again.\n");
                    for (result.response.manual_files) |file| {
                        const filename = file.filename orelse "Filename unavailable";
                        try writer.print("{s} (project {d}, file {d})\n  {s}\n", .{ filename, file.project_id, file.file_id, file.website_url });
                        switch (file.destination_kind) {
                            .file => try writer.print("  Save to {s}\n", .{file.destination}),
                            .folder => try writer.print("  Place one file in mods/, resourcepacks/, or shaderpacks/ under {s}\n", .{file.destination}),
                        }
                    }
                    try writer.flush();
                    return 2;
                },
            }
        },
    }
    try writer.flush();
    return 0;
}

fn runProfileCommand(engine: *zigniter.Engine, opts: CliOptions) !void {
    const a = engine.allocator;
    const io = engine.io();
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    const writer = &stdout.interface;
    if (opts.cmd == .versions) {
        const raw = try engine.fetchManifestJson();
        defer a.free(raw);
        const parsed = try std.json.parseFromSlice(zigniter.mojang.VersionManifest, a, raw, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const mode = if (opts.saw_version) opts.version else "release";
        const show_releases = std.mem.eql(u8, mode, "release") or std.mem.eql(u8, mode, "all");
        const show_snapshots = std.mem.eql(u8, mode, "snapshot") or std.mem.eql(u8, mode, "all");
        for (parsed.value.versions) |entry| {
            const is_release = std.mem.eql(u8, entry.type, "release");
            if ((is_release and show_releases) or (!is_release and show_snapshots)) {
                const tag = if (std.mem.eql(u8, entry.id, parsed.value.latest.release))
                    " [latest]"
                else if (std.mem.eql(u8, entry.id, parsed.value.latest.snapshot))
                    " [snapshot]"
                else
                    "";
                try writer.print("{s}\t{s}{s}\n", .{ entry.id, entry.type, tag });
            }
        }
    } else if (opts.cmd == .loaders) {
        const versions = try engine.listModloaderVersions(opts.loader_kind.?, opts.version);
        defer versions.deinit();
        for (versions.value) |v| {
            try writer.print("{s}\t{s}\n", .{ v.version, if (v.stable) "stable" else "beta" });
        }
    } else if (opts.cmd == .install) {
        const installed = try engine.installModloader(opts.loader_kind.?, opts.version, opts.loader_version);
        defer installed.deinit(a);
        try writer.print("{s}\n", .{installed.id});
    } else if (opts.cmd == .mrpack) {
        const imported = try engine.importMrpack(.{
            .mrpack_path = opts.mrpack_path.?,
            .instance_name = opts.instance_name,
            .include_optional = !opts.no_optional,
            .ram_mb = if (opts.saw_ram) opts.ram_mb else null,
            .account_name = opts.account_name,
            .overwrite = opts.overwrite,
        });
        defer imported.deinit(a);
        try writer.print("{s}\t{s}\n", .{ imported.instance_name, imported.version_id });
    } else if (opts.cmd == .mod) {
        switch (opts.mod_sub.?) {
            .search => {
                const res = try engine.searchModrinth(.{
                    .query = opts.mod_arg1 orelse "",
                    .project_type = opts.mod_type orelse .mod,
                    .game_version = opts.mod_game_version,
                    .loader = opts.loader_kind,
                    .limit = opts.mod_limit,
                });
                defer res.deinit();
                for (res.response.hits) |hit| {
                    try writer.print("{s}\t{s}\t{d}\t{s}\n", .{ hit.slug, hit.project_id, hit.downloads, hit.title });
                }
            },
            .versions => {
                const vers = try engine.listModrinthVersions(opts.mod_arg1.?, opts.mod_game_version, opts.loader_kind);
                defer vers.deinit();
                for (vers.items) |v| {
                    try writer.print("{s}\t{s}\t{s}\n", .{ v.id, v.version_number, v.version_type });
                }
            },
            .install => {
                const res = try engine.installModrinthProject(.{
                    .instance_name = opts.mod_arg1.?,
                    .project = opts.mod_arg2.?,
                    .version_id = opts.mod_version_id,
                    .project_type = opts.mod_type orelse .mod,
                    .game_version = opts.mod_game_version,
                    .loader = opts.loader_kind,
                    .include_optional = opts.with_optional,
                });
                defer res.deinit();
                for (res.installed) |item| {
                    try writer.print("{s}\t{s}\t{s}\n", .{ item.project_id, item.version_number, item.filename });
                }
            },
            .list => {
                const list = try engine.listInstanceMods(opts.mod_arg1.?);
                defer list.deinit();
                for (list.items) |item| {
                    try writer.print("{s}\t{s}\t{s}\t{s}\n", .{ item.project_id, @tagName(item.project_type), item.version_number, item.filename });
                }
            },
            .remove => {
                try engine.removeInstanceMod(opts.mod_arg1.?, opts.mod_arg2.?);
                try writer.print("{s}\n", .{opts.mod_arg2.?});
            },
        }
    } else switch (opts.instance_sub.?) {
        .create => {
            const name = opts.instance_name.?;
            if (engine.loadInstance(name)) |config| {
                config.deinit();
                return error.InstanceAlreadyExists;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            const installed = if (opts.loader_kind) |kind| try engine.installModloader(kind, opts.version, opts.loader_version) else null;
            defer if (installed) |profile| profile.deinit(a);
            try engine.saveInstance(.{
                .name = name,
                .version_id = if (installed) |profile| profile.id else opts.version,
                .modloader = if (installed) |profile| .{ .type = opts.loader_kind.?, .version = profile.loader_version } else null,
                .ram_mb = if (opts.saw_ram) opts.ram_mb else null,
                .java_path = opts.java_path,
                .account_name = opts.account_name,
                .jvm_args = opts.jvm_args.items,
                .game_args = opts.game_args.items,
                .window_width = opts.window_width,
                .window_height = opts.window_height,
            });
            try writer.print("{s}\n", .{name});
        },
        .list => {
            const profiles = try engine.listInstances();
            defer profiles.deinit();
            for (profiles.items) |profile| try writer.print("{s}\t{s}\n", .{ profile.name, profile.version_id });
        },
        .info => {
            const config = try engine.loadInstance(opts.instance_name.?);
            defer config.deinit();
            const raw = try std.json.Stringify.valueAlloc(a, config.value, .{
                .whitespace = .indent_2,
                .emit_null_optional_fields = false,
            });
            defer a.free(raw);
            try writer.print("{s}\n", .{raw});
        },
        .delete => {
            try engine.deleteInstance(opts.instance_name.?);
            try writer.print("{s}\n", .{opts.instance_name.?});
        },
        .launch => try engine.launchInstance(opts.instance_name.?, .{
            .version_id = if (opts.saw_version) opts.version else null,
            .username = if (opts.saw_username) opts.username else null,
            .uuid = opts.uuid,
            .access_token = opts.access_token,
            .custom_auth_url = opts.custom_auth_url,
            .ram_mb = if (opts.saw_ram) opts.ram_mb else null,
            .java_path = opts.java_path,
            .account_name = opts.account_name,
            .jvm_args = if (opts.jvm_args.items.len > 0) opts.jvm_args.items else null,
            .game_args = if (opts.game_args.items.len > 0) opts.game_args.items else null,
            .window_width = opts.window_width,
            .window_height = opts.window_height,
            .offline = opts.offline,
        }),
    }
    try writer.flush();
}

test "parseArgs supports flags in any position, auth commands and rejects invalid combinations" {
    const argv1 = [_][]const u8{ "zigniter", "--root", "cache", "launch", "1.21.11", "--offline", "--ram", "2048", "--account", "main" };
    const o1 = try parseArgs(std.testing.allocator, &argv1);
    try std.testing.expectEqual(Command.launch, o1.cmd);
    try std.testing.expectEqualStrings("1.21.11", o1.version);
    try std.testing.expect(o1.saw_version);
    try std.testing.expectEqualStrings("cache", o1.root_dir);
    try std.testing.expect(o1.offline);
    try std.testing.expectEqual(@as(u32, 2048), o1.ram_mb);
    try std.testing.expectEqualStrings("main", o1.account_name.?);

    const argv_ms = [_][]const u8{ "zigniter", "auth", "ms", "--save", "alt" };
    const o_ms = try parseArgs(std.testing.allocator, &argv_ms);
    try std.testing.expectEqual(Command.auth, o_ms.cmd);
    try std.testing.expectEqual(AuthSubcommand.ms, o_ms.auth_sub.?);
    try std.testing.expectEqualStrings("alt", o_ms.save_account);

    const argv_yg = [_][]const u8{ "zigniter", "auth", "yggdrasil", "https://ely.by", "--username", "test", "--password", "secret" };
    const o_yg = try parseArgs(std.testing.allocator, &argv_yg);
    try std.testing.expectEqual(Command.auth, o_yg.cmd);
    try std.testing.expectEqual(AuthSubcommand.yggdrasil, o_yg.auth_sub.?);
    try std.testing.expectEqualStrings("https://ely.by", o_yg.auth_server_url.?);

    const argv_yg_stdin = [_][]const u8{ "zigniter", "auth", "yggdrasil", "https://ely.by", "--username", "test", "--password-stdin" };
    const o_yg_stdin = try parseArgs(std.testing.allocator, &argv_yg_stdin);
    try std.testing.expect(o_yg_stdin.password_stdin);

    const argv_yg_conflict = [_][]const u8{ "zigniter", "auth", "yggdrasil", "https://ely.by", "--username", "test", "--password", "secret", "--password-stdin" };
    try std.testing.expectError(error.ConflictingPasswordFlags, parseArgs(std.testing.allocator, &argv_yg_conflict));

    const argv_auth_off = [_][]const u8{ "zigniter", "auth", "ms", "--offline" };
    try std.testing.expectError(error.OfflineNotSupportedForAuth, parseArgs(std.testing.allocator, &argv_auth_off));

    const argv_yg_missing = [_][]const u8{ "zigniter", "auth", "yggdrasil", "https://ely.by" };
    try std.testing.expectError(error.MissingAuthArguments, parseArgs(std.testing.allocator, &argv_yg_missing));

    const argv_bad = [_][]const u8{ "zigniter", "--unknown" };
    try std.testing.expectError(error.UnknownFlag, parseArgs(std.testing.allocator, &argv_bad));

    const argv_ram = [_][]const u8{ "zigniter", "--ram", "abc" };
    try std.testing.expectError(error.InvalidRamValue, parseArgs(std.testing.allocator, &argv_ram));

    const argv_prep_off = [_][]const u8{ "zigniter", "prepare", "1.21.11", "--offline" };
    try std.testing.expectError(error.OfflineNotSupportedForPrepare, parseArgs(std.testing.allocator, &argv_prep_off));

    const argv_ram_zero = [_][]const u8{ "zigniter", "--ram", "0" };
    try std.testing.expectError(error.InvalidRamValue, parseArgs(std.testing.allocator, &argv_ram_zero));

    const argv_ver_off = [_][]const u8{ "zigniter", "versions", "--offline" };
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(std.testing.allocator, &argv_ver_off));
}

test "CLI accepts a pinned modloader and explicit named instance settings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const install = try parseArgs(a, &.{ "zigniter", "install", "fabric", "26.3", "--loader", "0.20.1" });
    try std.testing.expectEqual(Command.install, install.cmd);
    try std.testing.expectEqual(zigniter.modloaders.Kind.fabric, install.loader_kind.?);
    try std.testing.expectEqualStrings("0.20.1", install.loader_version.?);
    const launch = try parseArgs(a, &.{
        "zigniter", "instance", "launch",   "Test world", "--offline", "--ram",     "2048",
        "--width",  "1280",     "--height", "720",        "--jvm-arg", "-Dfoo=bar",
    });
    try std.testing.expectEqual(InstanceSubcommand.launch, launch.instance_sub.?);
    try std.testing.expectEqualStrings("Test world", launch.instance_name.?);
    try std.testing.expect(launch.offline and launch.saw_ram);
    try std.testing.expectEqual(@as(u32, 2048), launch.ram_mb);
    try std.testing.expectEqualStrings("-Dfoo=bar", launch.jvm_args.items[0]);

    const vers = try parseArgs(a, &.{ "zigniter", "versions", "snapshot" });
    try std.testing.expectEqual(Command.versions, vers.cmd);
    try std.testing.expectEqualStrings("snapshot", vers.version);
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "versions", "invalid" }));

    const loaders = try parseArgs(a, &.{ "zigniter", "loaders", "forge", "1.20.1" });
    try std.testing.expectEqual(Command.loaders, loaders.cmd);
    try std.testing.expectEqual(zigniter.modloaders.Kind.forge, loaders.loader_kind.?);
    try std.testing.expectEqualStrings("1.20.1", loaders.version);

    const auth_del = try parseArgs(a, &.{ "zigniter", "auth", "delete", "main" });
    try std.testing.expectEqual(AuthSubcommand.delete, auth_del.auth_sub.?);
    try std.testing.expectEqualStrings("main", auth_del.account_name.?);

    const inst_del = try parseArgs(a, &.{ "zigniter", "instance", "delete", "Test world" });
    try std.testing.expectEqual(InstanceSubcommand.delete, inst_del.instance_sub.?);
    try std.testing.expectEqualStrings("Test world", inst_del.instance_name.?);

    const auth_ref = try parseArgs(a, &.{ "zigniter", "auth", "refresh", "main" });
    try std.testing.expectEqual(AuthSubcommand.refresh, auth_ref.auth_sub.?);
    try std.testing.expectEqualStrings("main", auth_ref.account_name.?);

    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "instance", "create", "Vanilla", "1.21.1", "--loader", "0.16.0" }));
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "prepare", "1.21.1", "--width", "800", "--height", "600" }));

    const cf_search = try parseArgs(a, &.{ "zigniter", "curseforge", "search", "sodium", "--game", "1.21.1", "--modloader", "fabric" });
    try std.testing.expectEqual(Command.curseforge, cf_search.cmd);
    try std.testing.expectEqual(CurseForgeSubcommand.search, cf_search.curseforge_sub.?);
    try std.testing.expectEqualStrings("sodium", cf_search.curseforge_arg.?);
    const cf_import = try parseArgs(a, &.{ "zigniter", "curseforge", "import", "pack.zip", "--name", "Example", "--no-optional" });
    try std.testing.expectEqual(CurseForgeSubcommand.import, cf_import.curseforge_sub.?);
    try std.testing.expectEqualStrings("pack.zip", cf_import.curseforge_arg.?);
    try std.testing.expect(cf_import.no_optional);
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "curseforge", "import" }));

    const mr = try parseArgs(a, &.{ "zigniter", "mrpack", "import", "pack.mrpack", "--name", "MyPack", "--no-optional", "--overwrite", "--ram", "6144" });
    try std.testing.expectEqual(Command.mrpack, mr.cmd);
    try std.testing.expectEqual(MrpackSubcommand.import, mr.mrpack_sub.?);
    try std.testing.expectEqualStrings("pack.mrpack", mr.mrpack_path.?);
    try std.testing.expectEqualStrings("MyPack", mr.instance_name.?);
    try std.testing.expect(mr.no_optional and mr.overwrite);
    try std.testing.expectEqual(@as(u32, 6144), mr.ram_mb);
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "launch", "--no-optional" }));
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "instance", "create", "--name", "Foo", "Bar", "1.21.1" }));

    const ms = try parseArgs(a, &.{ "zigniter", "mod", "search", "sodium", "--game", "1.21.1", "--modloader", "fabric", "--limit", "5" });
    try std.testing.expectEqual(Command.mod, ms.cmd);
    try std.testing.expectEqual(ModSubcommand.search, ms.mod_sub.?);
    try std.testing.expectEqualStrings("sodium", ms.mod_arg1.?);
    try std.testing.expectEqualStrings("1.21.1", ms.mod_game_version.?);
    try std.testing.expectEqual(@as(u32, 5), ms.mod_limit);

    const mi = try parseArgs(a, &.{ "zigniter", "mod", "install", "MyPack", "lithium", "--with-optional", "--version", "abc" });
    try std.testing.expectEqual(ModSubcommand.install, mi.mod_sub.?);
    try std.testing.expectEqualStrings("MyPack", mi.mod_arg1.?);
    try std.testing.expectEqualStrings("lithium", mi.mod_arg2.?);
    try std.testing.expect(mi.with_optional);
    try std.testing.expectEqualStrings("abc", mi.mod_version_id.?);

    const rpc_opts = try parseArgs(a, &.{ "zigniter", "rpc", "--root", "cache" });
    try std.testing.expectEqual(Command.rpc, rpc_opts.cmd);
    try std.testing.expectEqualStrings("cache", rpc_opts.root_dir);
    try std.testing.expectError(error.UnexpectedArgument, parseArgs(a, &.{ "zigniter", "rpc", "--offline" }));
}
